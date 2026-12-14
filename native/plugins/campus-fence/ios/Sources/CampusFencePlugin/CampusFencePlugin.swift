import Capacitor
import CoreLocation
import Foundation
import UIKit

/// CampusFence — geofence wake-up for the Mikata auto-attendance feature.
///
/// Design (2026-12-08, replaces the continuous background watcher on iOS):
/// - The JS side registers a few generous CLCircularRegions ("fences")
///   covering the campus. Region monitoring is done by iOS itself, so no
///   location updates run while the app is in the background and the iOS
///   location arrow does NOT stay lit.
/// - When the device enters a fence, iOS wakes (or relaunches, if the app
///   was terminated) the app; this plugin then takes ONE one-shot fix via
///   `requestLocation()` and hands it to JS as a `fenceEnter` event. The JS
///   side runs the exact same precise judgement (`geoOnCampusAt`) and
///   attendance gate as the foreground path, so the generous fence radius
///   never decides attendance by itself.
/// - Coordinates are used for that single judgement only and are never
///   sent anywhere. Since master45, a fence entry (timestamp + region
///   id) and its one-shot fix are persisted in a durable UserDefaults
///   queue (capped, entries older than 24 h dropped) so an entry that
///   wakes a TERMINATED app is not lost when the process is suspended
///   again before JS attaches; the queue is cleared as soon as the JS
///   side drains it via `getPendingFixes()`. Nothing else is stored.
/// - master47 (2026-12-14): restart-probability hardening.
///   (a) Significant Location Change monitoring runs alongside region
///   monitoring while fences are enabled: an SLC wake delivers a
///   location with no one-shot in flight, and that fix is routed
///   through the same persist/deliver path (entry-window eligible
///   when it falls inside a persisted fence, "manual" otherwise).
///   (b) `checkFenceStates` lets JS re-ask `requestState` for the
///   persisted fences on every launch / listener attach, not only
///   at fresh registration — so a user who force-quit the app and
///   later reopens it by hand while already inside a fence still
///   gets an entry + judgement.
///   Honest limit: per Apple DTS, a user swipe force-quit can set a
///   flag that blocks ALL background launches (region and SLC
///   alike); there is no documented workaround. These measures
///   maximise the chance of a wake where iOS allows one, and the
///   requestState fallback covers the manual-reopen case.
/// - master48 (2026-12-14): start-time attendance semantics. The JS
///   judgement is anchored at each period's start time, so it needs
///   a durable timestamped record of exits as well as entries:
///   regions now notify on exit, CLMonitor unsatisfy and SLC
///   outside-fixes feed the same exit path, and every entry/exit is
///   appended to a stay-event log (`campusFence.stayEvents.v1`) that
///   JS pulls via `getStayEvents` together with the authorization,
///   the registered flag and `monitoringSince` (when monitoring was
///   first registered — JS only treats "no events today" as proven
///   absence when monitoring predates today and authorization is
///   "always"; anything indeterminate records nothing).
/// - `startUpdatingLocation` is never called anywhere in this plugin.
/// - `requestCurrentFix` (Komazawa master42, 2026-12-12) lets JS ask
///   for the same one-shot fix on demand — used when the map tab
///   opens, so an off-campus user (for whom no fence entry can ever
///   fire) still gets a real position for the map's status line
///   instead of "not acquired" forever. The fix is resolved to the
///   waiting call AND delivered through the normal fenceEnter path,
///   so the JS judgement is identical.
///
/// Terminated-app relaunch: region definitions + the enabled flag are kept
/// in UserDefaults. On `load()` (which also runs when iOS relaunches the
/// app for a region event) monitoring is restored and `requestState` is
/// asked for each region; an `.inside` answer is treated as an entry, the
/// resulting fix is buffered, and the JS side drains it via
/// `getPendingFixes()` right after its boot-time `registerFences` call.
@objc(CampusFencePlugin)
public class CampusFencePlugin: CAPPlugin, CAPBridgedPlugin, CLLocationManagerDelegate {
    public let identifier = "CampusFencePlugin"
    public let jsName = "CampusFence"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "registerFences", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "unregisterFences", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getPendingFixes", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "checkFenceStates", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getStayEvents", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getMonitorState", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getAuthorizationStatus", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestCurrentFix", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "openAppSettings", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "requestAlwaysAuthorization", returnType: CAPPluginReturnPromise)
    ]

    private let defaultsRegionsKey = "campusFence.regions.v1"
    private let defaultsEnabledKey = "campusFence.enabled.v1"
    private let defaultsPendingKey = "campusFence.pendingFixes.v1"
    private let defaultsEntriesKey = "campusFence.pendingEntries.v1"
    private let defaultsLastEntryKey = "campusFence.lastEntryByRegion.v1"
    private let defaultsStayEventsKey = "campusFence.stayEvents.v1"
    private let defaultsMonitoringSinceKey = "campusFence.monitoringSince.v1"
    private let defaultsInsideKey = "campusFence.insideByRegion.v1"

    private let manager = CLLocationManager()
    private var managerReady = false

    /// Entry timestamps (epoch seconds) by region id for the entry
    /// whose one-shot fix is currently in flight, so the finished fix
    /// can carry `entryTime` for the JS attendance-window judgement.
    private var pendingEntryTimes: [String: Double] = [:]

    /// Last time a requestState-derived (.inside) entry was acted on,
    /// per region id (master47). At launch, load() + registerFences +
    /// the JS checkFenceStates call all ask requestState within
    /// seconds of each other; without this throttle one "already
    /// inside" answer would produce several identical entries.
    private var lastStateEntryAt: [String: Double] = [:]

    /// Last time ANY entry source (region crossing, state answer,
    /// CLMonitor event, retroactive replay) started a fix, per
    /// region id (master47). Several sources can report the same
    /// physical entry within seconds; one fix serves them all.
    private var lastEntryHandledAt: [String: Double] = [:]

    /// Exit counterparts (master48): last exit acted on per region,
    /// and last requestState-derived (.outside) exit per region.
    private var lastExitHandledAt: [String: Double] = [:]
    private var lastStateExitAt: [String: Double] = [:]

    /// CLMonitor helper holder (iOS 17+ only; kept as Any so the
    /// property itself needs no availability annotation on iOS
    /// 15/16). Round-56-style isolation (2026-12-14, mirroring
    /// Sophia round 56 after its CI Archive failure): the plugin
    /// class NEVER names the CLMonitor type, never awaits, and
    /// never calls an @available method from inside a closure —
    /// every CLMonitor interaction lives in CampusMonitorHelper at
    /// the end of this file, and the plugin only exchanges plain
    /// values with it. (The master47/48 inline version — an
    /// @available async method returning the CLMonitor actor,
    /// called from Task closures in merely runtime-guarded or
    /// availability-annotated plugin methods, a nested MonitorBox
    /// with `as?` casts to the CLMonitor-holding type, and
    /// `await monitor.events()` with function-call parentheses on
    /// the events async property — failed CI Archive with exit 65,
    /// run 49257358533.)
    private var monitorHelperHolder: Any?
    private let monitorName = "mikata.campus.fence.monitor"
    /// master51 crash-loop guard for the CLMonitor layer: process
    /// starts that reach helper creation are counted; surviving
    /// 20 s resets the counter (see monitorHelper()).
    private let defaultsCLMonStartsKey = "campusFence.clmon.starts.v1"
    private var clMonitorSessionDisabled = false
    private var clMonitorGuardScheduled = false

    /// One-shot fix state (at most one requestLocation in flight).
    private var fixInFlight = false
    private var fixRegionId: String = ""
    /// The JS call waiting on an on-demand one-shot fix
    /// (requestCurrentFix), if any. Resolved by finishFix, rejected
    /// by finishWithoutFix, alongside the fenceEnter delivery.
    private var oneShotCall: CAPPluginCall?
    private var fixTimeoutWork: DispatchWorkItem?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    // MARK: - Lifecycle

    @objc public override func load() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.manager.delegate = self
            self.manager.desiredAccuracy = kCLLocationAccuracyBest
            // Deliberately NOT set: allowsBackgroundLocationUpdates — that
            // flag is only for continuous updates, which this plugin never
            // starts. Region monitoring + one-shot fixes do not need it.
            self.managerReady = true
            self.restoreMonitoringIfNeeded(requestState: true)
        }
    }

    // MARK: - Plugin methods (called from JS)

    @objc func registerFences(_ call: CAPPluginCall) {
        guard let raw = call.getArray("regions"), !raw.isEmpty else {
            return call.reject("registerFences: 'regions' must be a non-empty array")
        }
        var regions: [PluginCallResultData] = []
        for item in raw {
            guard let dict = item as? [String: Any],
                  let lat = Self.doubleValue(dict["latitude"] ?? dict["lat"]),
                  let lon = Self.doubleValue(dict["longitude"] ?? dict["lon"]),
                  let radius = Self.doubleValue(dict["radiusM"] ?? dict["radius"]) else {
                return call.reject("registerFences: each region needs numeric latitude/longitude/radiusM")
            }
            let id = (dict["id"] as? String) ?? "campus"
            regions.append(["id": id, "latitude": lat, "longitude": lon, "radius": radius])
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve() }
            self.ensureManager()
            // Persist so a terminated app can restore monitoring on relaunch.
            UserDefaults.standard.set(regions, forKey: self.defaultsRegionsKey)
            UserDefaults.standard.set(true, forKey: self.defaultsEnabledKey)
            // master48: remember when fence monitoring was FIRST
            // registered; the JS absence rule (c) requires it to
            // predate today. Cleared by unregisterFences.
            if UserDefaults.standard.object(forKey: self.defaultsMonitoringSinceKey) == nil {
                UserDefaults.standard.set(
                    NSNumber(value: Int(Date().timeIntervalSince1970 * 1000)),
                    forKey: self.defaultsMonitoringSinceKey)
            }

            let status = self.manager.authorizationStatus
            if status == .notDetermined {
                // First ask. iOS shows the permission prompt; monitoring is
                // started from locationManagerDidChangeAuthorization once
                // the user decides.
                self.manager.requestAlwaysAuthorization()
            }
            let monitoring = self.startMonitoring(regions: regions)
            // If we are already inside a fence, that counts as an entry.
            for region in self.monitoredRegions(ours: regions) {
                self.manager.requestState(for: region)
            }
            call.resolve([
                "status": Self.authString(status),
                "monitoring": monitoring
            ])
        }
    }

    @objc func unregisterFences(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve() }
            self.ensureManager()
            let ids = Set(self.persistedRegions().map { $0["id"] as? String ?? "" })
            UserDefaults.standard.set(false, forKey: self.defaultsEnabledKey)
            UserDefaults.standard.removeObject(forKey: self.defaultsRegionsKey)
            for region in self.manager.monitoredRegions where ids.contains(region.identifier) {
                self.manager.stopMonitoring(for: region)
            }
            self.stopSignificantLocationMonitoring()
            if #available(iOS 17, *) {
                // master51: never create a helper just to tear down.
                if let helper = self.monitorHelperHolder as? CampusMonitorHelper {
                    helper.stopAndRemove(ids: Array(ids))
                }
            }
            UserDefaults.standard.removeObject(forKey: self.defaultsPendingKey)
            UserDefaults.standard.removeObject(forKey: self.defaultsEntriesKey)
            UserDefaults.standard.removeObject(forKey: self.defaultsMonitoringSinceKey)
            UserDefaults.standard.removeObject(forKey: self.defaultsInsideKey)
            self.pendingEntryTimes.removeAll()
            self.lastStateEntryAt.removeAll()
            call.resolve(["status": Self.authString(self.manager.authorizationStatus)])
        }
    }

    @objc func getPendingFixes(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve(["fixes": []]) }
            let fixes = self.loadPendingFixes()
            UserDefaults.standard.removeObject(forKey: self.defaultsPendingKey)
            call.resolve(["fixes": fixes])
        }
    }

    /// master47: JS asks this on every launch / listener attach.
    /// Re-runs the state query for fences restored from UserDefaults
    /// (plain relaunch, or a manual reopen after a force-quit), not
    /// only at fresh registration. An `.inside` answer flows through
    /// `didDetermineState` -> `handleEntry`, exactly like a real
    /// entry crossing: the entry is persisted first, then the
    /// one-shot fix is delivered or queued for the JS drain.
    @objc func checkFenceStates(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve(["status": "unknown"]) }
            self.ensureManager()
            self.restoreMonitoringIfNeeded(requestState: true)
            if #available(iOS 17, *) {
                self.retroCheckCLMonitor()
            }
            call.resolve(["status": Self.authString(self.manager.authorizationStatus)])
        }
    }

    // MARK: - Durable pending queue (master45)

    /// Fixes buffered for JS, persisted in UserDefaults so they
    /// survive process termination/suspension. Capped at 10; entries
    /// whose fix time is older than 24 h are dropped on read/write.
    private func loadPendingFixes() -> [PluginCallResultData] {
        let raw = UserDefaults.standard.array(forKey: defaultsPendingKey) as? [PluginCallResultData] ?? []
        let cutoff = Date().timeIntervalSince1970 * 1000 - 24 * 3600 * 1000
        return raw.filter { fix in
            guard let t = Self.doubleValue(fix["time"]) else { return false }
            return t >= cutoff
        }
    }

    private func appendPendingFix(_ fix: PluginCallResultData) {
        var fixes = loadPendingFixes()
        fixes.append(fix)
        if fixes.count > 10 {
            fixes.removeFirst(fixes.count - 10)
        }
        UserDefaults.standard.set(fixes, forKey: defaultsPendingKey)
    }

    /// Persists the entry event itself (region id + timestamp) BEFORE
    /// the one-shot fix starts, so even a fix that never completes
    /// leaves a durable record of the entry.
    private func persistEntry(regionId: String) {
        persistEntry(regionId: regionId, at: Date())
    }

    /// Entry persistence with an explicit event time (master47:
    /// CLMonitor retroactive replay passes the recorded event date,
    /// not "now"). Also updates the durable per-region last-entry
    /// store the CLMonitor comparison reads.
    private func persistEntry(regionId: String, at date: Date) {
        let now = date.timeIntervalSince1970
        pendingEntryTimes[regionId] = now
        var entries = UserDefaults.standard.array(forKey: defaultsEntriesKey) as? [PluginCallResultData] ?? []
        entries.append(["regionId": regionId, "time": NSNumber(value: Int(now * 1000))])
        if entries.count > 20 {
            entries.removeFirst(entries.count - 20)
        }
        UserDefaults.standard.set(entries, forKey: defaultsEntriesKey)
        var last = UserDefaults.standard.dictionary(forKey: defaultsLastEntryKey) as? [String: Double] ?? [:]
        last[regionId] = now
        UserDefaults.standard.set(last, forKey: defaultsLastEntryKey)
        // master48: the stay-event log is the JS judgement's source;
        // the entry goes there with the same (possibly retro) time.
        appendStayEvent(kind: "in", regionId: regionId, at: date)
    }

    private func lastHandledEntryTime(regionId: String) -> Double {
        let last = UserDefaults.standard.dictionary(forKey: defaultsLastEntryKey) as? [String: Double] ?? [:]
        return last[regionId] ?? 0
    }

    // MARK: - Stay-event log (master48)

    /// Durable entry/exit log the JS start-time judgement reads.
    /// Capped at 300 events; events older than 7 days are dropped on
    /// read/write. The per-region inside-state map is updated in the
    /// same write, so the SLC branch can tell "left the fence" from
    /// "was never in".
    private func loadStayEvents() -> [PluginCallResultData] {
        let raw = UserDefaults.standard.array(forKey: defaultsStayEventsKey) as? [PluginCallResultData] ?? []
        let cutoff = Date().timeIntervalSince1970 * 1000 - 7 * 24 * 3600 * 1000
        return raw.filter { ev in
            guard let t = Self.doubleValue(ev["time"]) else { return false }
            return t >= cutoff
        }
    }

    private func appendStayEvent(kind: String, regionId: String, at date: Date) {
        var events = loadStayEvents()
        events.append([
            "kind": kind,
            "regionId": regionId,
            "time": NSNumber(value: Int(date.timeIntervalSince1970 * 1000))
        ])
        if events.count > 300 {
            events.removeFirst(events.count - 300)
        }
        UserDefaults.standard.set(events, forKey: defaultsStayEventsKey)
        var inside = UserDefaults.standard.dictionary(forKey: defaultsInsideKey) as? [String: Bool] ?? [:]
        inside[regionId] = (kind == "in")
        UserDefaults.standard.set(inside, forKey: defaultsInsideKey)
    }

    /// Exit counterpart of handleEntry. The exit is persisted FIRST
    /// (same durability argument as entries), then delivered live to
    /// JS when it is listening. No one-shot fix is taken on exit: the
    /// start-time judgement needs the exit timestamp, not a position.
    private func handleExit(regionId: String) {
        handleExit(regionId: regionId, at: Date())
    }

    private func handleExit(regionId: String, at date: Date) {
        let now = Date().timeIntervalSince1970
        if let last = lastExitHandledAt[regionId], now - last < 60 { return }
        lastExitHandledAt[regionId] = now
        appendStayEvent(kind: "out", regionId: regionId, at: date)
        if hasListeners("fenceExit") {
            notifyListeners("fenceExit", data: [
                "regionId": regionId,
                "time": NSNumber(value: Int(date.timeIntervalSince1970 * 1000))
            ])
        }
    }

    /// master48: JS pulls the durable stay-event log plus the
    /// monitoring meta the start-time judgement needs: whether fences
    /// are registered (enabled + persisted regions), the current
    /// authorization, and monitoringSince (epoch ms, when fence
    /// monitoring was first registered; absent after unregister).
    @objc func getStayEvents(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                return call.resolve(["events": [], "registered": false])
            }
            self.ensureManager()
            var out: PluginCallResultData = [
                "events": self.loadStayEvents(),
                "authorization": Self.authString(self.manager.authorizationStatus),
                "registered": UserDefaults.standard.bool(forKey: self.defaultsEnabledKey) && !self.persistedRegions().isEmpty
            ]
            if let since = UserDefaults.standard.object(forKey: self.defaultsMonitoringSinceKey) as? NSNumber {
                out["monitoringSince"] = since
            }
            call.resolve(out)
        }
    }

    /// master50 (round55 port): the newest CLMonitor lastEvent
    /// across all fence conditions, as plain values for the JS
    /// reconcileMonitorState. The records themselves are computed
    /// by CampusMonitorHelper.fetchRecords (the same values
    /// retroCheckCLMonitor consumes); this method only picks the
    /// newest one. Pre-iOS 17 / no fences: state "unknown".
    @objc func getMonitorState(_ call: CAPPluginCall) {
        // master51: hop to the main queue like every other plugin
        // method. The master50 version ran on Capacitor's plugin
        // thread and touched monitorHelperHolder / created the
        // helper from there, racing the main-queue call sites.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve(["state": "unknown"]) }
            if #available(iOS 17.0, *) {
                let regions = self.persistedRegions()
                guard !regions.isEmpty, let helper = self.monitorHelper() else {
                    call.resolve(["state": "unknown"]); return
                }
                helper.sync(conditions: self.monitorConditions(regions: regions))
                helper.fetchRecords { records in
                    var best: (id: String, state: String, timeMs: Int)? = nil
                    for rec in records {
                        if best == nil || rec.timeMs > best!.timeMs { best = rec }
                    }
                    if let b = best {
                        call.resolve(["state": b.state, "time": Double(b.timeMs), "regionId": b.id])
                    } else {
                        call.resolve(["state": "unknown"])
                    }
                }
            } else {
                call.resolve(["state": "unknown"])
            }
        }
    }

    @objc func getAuthorizationStatus(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.resolve(["status": "unknown"]) }
            self.ensureManager()
            call.resolve(["status": Self.authString(self.manager.authorizationStatus)])
        }
    }

    /// Opens this app's page in iOS Settings (location permission etc.).
    /// Same implementation as Sophia's CampusFencePlugin.
    @objc func openAppSettings(_ call: CAPPluginCall) {
        DispatchQueue.main.async {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
            }
            call.resolve()
        }
    }

    /// Upgrade "when in use" to "always" (master44). JS calls this ONLY
    /// after the user agrees in the in-app explanation UI, because the
    /// iOS upgrade prompt can be shown just once. No-op (resolves the
    /// current status) unless the status is authorizedWhenInUse.
    @objc func requestAlwaysAuthorization(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else {
                return call.resolve(["status": "unknown"])
            }
            self.ensureManager()
            if self.manager.authorizationStatus == .authorizedWhenInUse {
                self.manager.requestAlwaysAuthorization()
            }
            call.resolve([
                "status": Self.authString(self.manager.authorizationStatus)
            ])
        }
    }

    /// On-demand one-shot fix (master42): same requestLocation flow
    /// as a fence entry, but started by JS (map tab open). Rejects
    /// with code "DENIED" when the app has no location permission,
    /// "BUSY" when another on-demand call is already waiting, and
    /// "UNAVAILABLE" when no fix could be obtained.
    @objc func requestCurrentFix(_ call: CAPPluginCall) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return call.reject("plugin unavailable", "UNAVAILABLE") }
            self.ensureManager()
            let status = self.manager.authorizationStatus
            if status == .denied || status == .restricted {
                return call.reject("location permission denied", "DENIED")
            }
            if self.oneShotCall != nil {
                return call.reject("a one-shot fix is already in flight", "BUSY")
            }
            self.oneShotCall = call
            self.beginOneShot(regionId: "manual")
        }
    }

    // MARK: - Region monitoring setup

    private func ensureManager() {
        if !managerReady {
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyBest
            managerReady = true
        }
    }

    private func persistedRegions() -> [PluginCallResultData] {
        return UserDefaults.standard.array(forKey: defaultsRegionsKey) as? [PluginCallResultData] ?? []
    }

    private func restoreMonitoringIfNeeded(requestState: Bool) {
        guard UserDefaults.standard.bool(forKey: defaultsEnabledKey) else { return }
        let regions = persistedRegions()
        guard !regions.isEmpty else { return }
        _ = startMonitoring(regions: regions)
        if requestState {
            for region in monitoredRegions(ours: regions) {
                manager.requestState(for: region)
            }
        }
    }

    /// Starts monitoring the given regions. Returns how many of them are
    /// now monitored. Does nothing when authorization is denied/restricted
    /// (region monitoring cannot work then; JS is told via the status).
    @discardableResult
    private func startMonitoring(regions: [PluginCallResultData]) -> Int {
        let status = manager.authorizationStatus
        guard status == .authorizedAlways || status == .authorizedWhenInUse else { return 0 }
        guard CLLocationManager.isMonitoringAvailable(for: CLCircularRegion.self) else { return 0 }
        var count = 0
        for region in monitoredRegions(ours: regions) {
            manager.startMonitoring(for: region)
            count += 1
        }
        startSignificantLocationMonitoring()
        syncCLMonitor(regions: regions)
        return count
    }

    // MARK: - CLMonitor glue (master47; isolated round-56 style)
    //
    // Deployment target is iOS 15, so the CLMonitor layer is
    // additive only: CLLocationManager region monitoring above
    // remains the primary mechanism on every version. CLMonitor
    // conditions and their last events are kept by the system
    // across launches, which is what makes the retroactive
    // comparison possible. ALL CLMonitor API use lives in
    // CampusMonitorHelper (end of file); the methods below are the
    // plugin-side glue only: runtime guards, plain-value hand-off,
    // and delegate-equivalent handling. No CLMonitor type is named
    // here and nothing in this class awaits.

    /// The persisted fences as plain values for the helper.
    private func monitorConditions(regions: [PluginCallResultData]) -> [(id: String, latitude: Double, longitude: Double, radius: Double)] {
        var out: [(id: String, latitude: Double, longitude: Double, radius: Double)] = []
        for dict in regions {
            guard let lat = Self.doubleValue(dict["latitude"] ?? dict["lat"]),
                  let lon = Self.doubleValue(dict["longitude"] ?? dict["lon"]),
                  let radius = Self.doubleValue(dict["radius"] ?? dict["radiusM"]) else { continue }
            out.append((id: (dict["id"] as? String) ?? "campus", latitude: lat, longitude: lon, radius: radius))
        }
        return out
    }

    @available(iOS 17.0, *)
    private func monitorHelper() -> CampusMonitorHelper? {
        if let existing = monitorHelperHolder as? CampusMonitorHelper {
            return existing
        }
        // master51 crash-loop guard: if the process keeps dying
        // shortly after CLMonitor creation, stop creating it. The
        // counter lives in UserDefaults, is incremented once per
        // process (at first creation), and is reset by a 20 s
        // survival timer; >3 short-lived starts disable the layer
        // for this session only. Region monitoring (the primary
        // layer) is unaffected either way.
        let startsKey = defaultsCLMonStartsKey
        if clMonitorSessionDisabled {
            scheduleCLMonitorGuardReset(startsKey: startsKey)
            return nil
        }
        let starts = UserDefaults.standard.integer(forKey: startsKey) + 1
        UserDefaults.standard.set(starts, forKey: startsKey)
        if starts > 3 {
            clMonitorSessionDisabled = true
            scheduleCLMonitorGuardReset(startsKey: startsKey)
            return nil
        }
        scheduleCLMonitorGuardReset(startsKey: startsKey)
        let helper = CampusMonitorHelper(name: monitorName)
        helper.onEvent = { [weak self] kind, regionId, timeMs in
            guard let self = self else { return }
            let date = Date(timeIntervalSince1970: Double(timeMs) / 1000)
            if kind == "entry" {
                // Same path as a retroactive replay: the entry is
                // persisted with the EVENT's own date, then a fresh
                // one-shot fix is taken for the JS judgement.
                self.handleRetroEntry(regionId: regionId, at: date)
            } else if kind == "exit" {
                self.handleExit(regionId: regionId, at: date)
            }
        }
        monitorHelperHolder = helper
        return helper
    }

    private func scheduleCLMonitorGuardReset(startsKey: String) {
        if clMonitorGuardScheduled { return }
        clMonitorGuardScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) {
            UserDefaults.standard.set(0, forKey: startsKey)
        }
    }

    /// Hands the current fence set to the helper, which (re)adds
    /// any missing conditions and consumes the event stream.
    private func syncCLMonitor(regions: [PluginCallResultData]) {
        if #available(iOS 17.0, *) {
            let conditions = monitorConditions(regions: regions)
            // master51: deferred start — CLMonitor setup runs a
            // few seconds after registration, never inside the
            // launch burst, and never if the crash-loop guard has
            // disabled the layer for this session.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self = self else { return }
                if #available(iOS 17.0, *) {
                    self.monitorHelper()?.sync(conditions: conditions)
                }
            }
        }
    }

    /// Retroactive recovery: for each fence, compare the system's
    /// recorded last event (fetched by the helper, delivered here
    /// as plain values on the main queue) with our own durable
    /// last-entry time. A satisfied lastEvent NEWER than anything
    /// we handled is an entry that happened while the app was
    /// terminated and was never delivered -> replay it with its
    /// own timestamp. Limit (documented by Apple): changes the
    /// system has not yet processed are not reflected in lastEvent,
    /// so this is a best-effort recovery, not a guarantee.
    private func retroCheckCLMonitor() {
        if #available(iOS 17.0, *) {
            let regions = persistedRegions()
            guard !regions.isEmpty else { return }
            guard let helper = monitorHelper() else { return }
            helper.sync(conditions: monitorConditions(regions: regions))
            helper.fetchRecords { [weak self] records in
                guard let self = self else { return }
                for rec in records {
                    guard rec.state == "satisfied" else { continue }
                    let date = Date(timeIntervalSince1970: Double(rec.timeMs) / 1000)
                    // Only same-day events can still matter to the
                    // JS start-time judgement; older ones are history.
                    guard Calendar.current.isDateInToday(date) else { continue }
                    if Double(rec.timeMs) / 1000 > self.lastHandledEntryTime(regionId: rec.id) + 1 {
                        self.handleRetroEntry(regionId: rec.id, at: date)
                    }
                }
            }
        }
    }

    /// master47: Significant Location Change runs alongside region
    /// monitoring while fences are enabled. SLC wakes the app on
    /// large movements (~500 m or more, cell-tower based) and — where
    /// iOS allows it — relaunches a terminated app, covering journeys
    /// where a region event was missed. It is not a continuous update
    /// stream: no `startUpdatingLocation`, and the location arrow
    /// does not stay lit. Stopped by `unregisterFences`.
    private func startSignificantLocationMonitoring() {
        let status = manager.authorizationStatus
        guard status == .authorizedAlways || status == .authorizedWhenInUse else { return }
        guard CLLocationManager.significantLocationChangeMonitoringAvailable() else { return }
        manager.startMonitoringSignificantLocationChanges()
    }

    private func stopSignificantLocationMonitoring() {
        manager.stopMonitoringSignificantLocationChanges()
    }

    private func monitoredRegions(ours regions: [PluginCallResultData]) -> [CLCircularRegion] {
        var result: [CLCircularRegion] = []
        for dict in regions {
            guard let lat = Self.doubleValue(dict["latitude"] ?? dict["lat"]),
                  let lon = Self.doubleValue(dict["longitude"] ?? dict["lon"]),
                  let radius = Self.doubleValue(dict["radius"] ?? dict["radiusM"]) else { continue }
            var r = radius
            let maxDistance = manager.maximumRegionMonitoringDistance
            if maxDistance > 0 {
                r = min(r, maxDistance)
            }
            r = max(r, 100) // iOS regions below ~100 m are unreliable
            let region = CLCircularRegion(
                center: CLLocationCoordinate2D(latitude: lat, longitude: lon),
                radius: r,
                identifier: (dict["id"] as? String) ?? "campus")
            region.notifyOnEntry = true
            // master48: exits are stay-log evidence for the
            // start-time judgement, so they notify too.
            region.notifyOnExit = true
            result.append(region)
        }
        return result
    }

    // MARK: - One-shot fix

    private func handleEntry(regionId: String) {
        let now = Date().timeIntervalSince1970
        if let last = lastEntryHandledAt[regionId], now - last < 60 { return }
        lastEntryHandledAt[regionId] = now
        // Persist the entry FIRST (master45): if iOS suspends the
        // relaunched process before the fix or the JS drain completes,
        // the entry and (below) its fix are already durable.
        persistEntry(regionId: regionId)
        beginBackgroundTask()
        beginOneShot(regionId: regionId)
    }

    /// master47: replay of an entry the CLMonitor layer recorded
    /// while the app was terminated. The entry is persisted with the
    /// EVENT's own timestamp, then a fresh one-shot fix is taken;
    /// finishFix attaches that entryTime, so the JS side applies
    /// the usual judgement; since master48 that is the start-time
    /// stay judgement, fed by the stay-event log this entry was
    /// persisted into (with the event's own timestamp).
    private func handleRetroEntry(regionId: String, at date: Date) {
        lastEntryHandledAt[regionId] = Date().timeIntervalSince1970
        persistEntry(regionId: regionId, at: date)
        beginBackgroundTask()
        beginOneShot(regionId: regionId)
    }

    /// Starts (or joins) the single in-flight one-shot fix. Shared
    /// by fence entries and by requestCurrentFix.
    private func beginOneShot(regionId: String) {
        if fixInFlight {
            // A fix is already on its way; it serves this request too.
            fixRegionId = regionId
            return
        }
        fixInFlight = true
        fixRegionId = regionId
        manager.requestLocation()
        let timeout = DispatchWorkItem { [weak self] in
            guard let self = self, self.fixInFlight else { return }
            // Fall back to the system's cached location if it is fresh and
            // precise enough; otherwise give up silently (unknown = no
            // record, same policy as the web path).
            if let cached = self.manager.location,
               cached.horizontalAccuracy >= 0, cached.horizontalAccuracy <= 250,
               Date().timeIntervalSince(cached.timestamp) <= 120 {
                self.finishFix(cached)
            } else {
                self.finishWithoutFix()
            }
        }
        fixTimeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 12, execute: timeout)
    }

    private func finishFix(_ location: CLLocation) {
        fixInFlight = false
        fixTimeoutWork?.cancel()
        fixTimeoutWork = nil
        var fix: PluginCallResultData = [
            "regionId": fixRegionId,
            "latitude": location.coordinate.latitude,
            "longitude": location.coordinate.longitude,
            "accuracy": location.horizontalAccuracy,
            "time": NSNumber(value: Int(location.timestamp.timeIntervalSince1970 * 1000))
        ]
        if let entryTs = pendingEntryTimes[fixRegionId],
           abs(location.timestamp.timeIntervalSince1970 - entryTs) <= 600 {
            fix["entryTime"] = NSNumber(value: Int(entryTs * 1000))
            pendingEntryTimes.removeValue(forKey: fixRegionId)
        }
        if hasListeners("fenceEnter") {
            notifyListeners("fenceEnter", data: fix)
        } else {
            appendPendingFix(fix)
        }
        if let pending = oneShotCall {
            oneShotCall = nil
            pending.resolve(fix)
        }
        endBackgroundTask()
    }

    private func finishWithoutFix() {
        fixInFlight = false
        fixTimeoutWork?.cancel()
        fixTimeoutWork = nil
        if let pending = oneShotCall {
            oneShotCall = nil
            let status = manager.authorizationStatus
            if status == .denied || status == .restricted {
                pending.reject("location permission denied", "DENIED")
            } else {
                pending.reject("no location fix available", "UNAVAILABLE")
            }
        }
        endBackgroundTask()
    }

    private func beginBackgroundTask() {
        if backgroundTask != .invalid { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "CampusFenceFix") { [weak self] in
            self?.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        if backgroundTask != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }
    }

    // MARK: - CLLocationManagerDelegate

    public func locationManager(_ manager: CLLocationManager, didEnterRegion region: CLRegion) {
        handleEntry(regionId: region.identifier)
    }

    public func locationManager(_ manager: CLLocationManager, didExitRegion region: CLRegion) {
        handleExit(regionId: region.identifier)
    }

    public func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
        if state == .inside {
            // master47: launch-time requestState calls cluster
            // (load / registerFences / checkFenceStates); collapse
            // repeated "already inside" answers per region into one
            // entry. Real crossings arrive via didEnterRegion and
            // are never throttled.
            let now = Date().timeIntervalSince1970
            if let last = lastStateEntryAt[region.identifier], now - last < 120 { return }
            lastStateEntryAt[region.identifier] = now
            handleEntry(regionId: region.identifier)
        } else if state == .outside {
            // master48: an "outside" state answer is exit evidence
            // for the stay log (throttled like state entries, so the
            // launch-time requestState cluster collapses into one).
            let now = Date().timeIntervalSince1970
            if let last = lastStateExitAt[region.identifier], now - last < 120 { return }
            lastStateExitAt[region.identifier] = now
            handleExit(regionId: region.identifier)
        }
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        if location.horizontalAccuracy < 0 { return } // invalid fix; keep waiting for the timeout fallback
        if fixInFlight {
            finishFix(location)
            return
        }
        // master47: no one-shot in flight -> this delivery is a
        // Significant Location Change wake. Route it through the
        // same judgement path as a fence entry.
        handleSignificantLocationFix(location)
    }

    /// A Significant Location Change delivery: if the fix falls
    /// inside a persisted fence it counts as an entry for that fence
    /// (persisted first, `entryTime` attached, entry-window eligible
    /// on the JS side); anywhere else it is delivered as a plain
    /// "manual" position update, which the JS side uses for the
    /// current-period judgement and the map, exactly like an
    /// on-demand fix. Stale cached locations delivered when SLC
    /// (re)starts are ignored.
    private func handleSignificantLocationFix(_ location: CLLocation) {
        guard Date().timeIntervalSince(location.timestamp) <= 300 else { return }
        var containingId: String? = nil
        for dict in persistedRegions() {
            guard let lat = Self.doubleValue(dict["latitude"] ?? dict["lat"]),
                  let lon = Self.doubleValue(dict["longitude"] ?? dict["lon"]),
                  let radius = Self.doubleValue(dict["radius"] ?? dict["radiusM"]) else { continue }
            let centre = CLLocation(latitude: lat, longitude: lon)
            if location.distance(from: centre) <= radius {
                containingId = (dict["id"] as? String) ?? "campus"
                break
            }
        }
        if let regionId = containingId {
            persistEntry(regionId: regionId)
            fixRegionId = regionId
        } else {
            // master48: an SLC fix outside every fence while a region
            // was marked inside is exit evidence for the stay log.
            let inside = UserDefaults.standard.dictionary(forKey: defaultsInsideKey) as? [String: Bool] ?? [:]
            for (id, isIn) in inside where isIn {
                handleExit(regionId: id)
            }
            fixRegionId = "manual"
        }
        finishFix(location)
    }

    public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let clError = error as? CLError {
            switch clError.code {
            case .locationUnknown:
                return // transient; the one-shot request may still deliver
            case .denied:
                notifyListeners("fenceAuth", data: ["status": Self.authString(manager.authorizationStatus)])
                finishWithoutFix()
                return
            default:
                return
            }
        }
    }

    public func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        // A failed region simply never fires. Nothing to record or show;
        // the precise judgement is unaffected.
    }

    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        notifyListeners("fenceAuth", data: ["status": Self.authString(status)])
        if status == .authorizedAlways || status == .authorizedWhenInUse {
            // Permission arrived (or was upgraded) after registration:
            // start monitoring the persisted fences now. No requestState
            // here — the JS foreground flow does its own immediate check.
            restoreMonitoringIfNeeded(requestState: false)
        }
    }

    // MARK: - Helpers

    private static func authString(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .authorizedAlways: return "always"
        case .authorizedWhenInUse: return "whenInUse"
        case .denied: return "denied"
        case .restricted: return "restricted"
        case .notDetermined: return "notDetermined"
        @unknown default: return "unknown"
        }
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        return nil
    }
}

// MARK: - CLMonitor helper (iOS 17+)

/// Owns every CLMonitor interaction for CampusFencePlugin.
///
/// Round-56-style isolation (mirrors Sophia round 56): the
/// master47/48 inline version put the CLMonitor code inside the
/// plugin class — an @available async method returning the
/// CLMonitor actor, called from Task closures, a nested MonitorBox
/// class holding the monitor with `as?` casts back to it in
/// plugin methods, and `await monitor.events()` (function-call
/// parentheses on the `events` async property) — and CI Archive
/// failed with exit 65 (run 49257358533, 3 failures). Here the
/// whole surface is one @available class: the monitor is a stored
/// property (no Any boxing of the monitor itself, no casts), async
/// work runs in the helper's own internal Tasks, and the plugin
/// only ever sees plain values (condition geometry in;
/// kind + regionId + event-time ms, and record state + time out;
/// always delivered on the main queue).
///
/// master51 crash-hardening (2026-12-14): this class is NOT an
/// actor, and the master50 version mutated `monitor` / `eventsTask`
/// / `sessionHolder` from several concurrent Tasks plus the main
/// queue with no synchronisation — a data race on every launch,
/// when register + state check + JS reconcile fire together. Now
/// ALL mutable state is guarded by one NSLock: monitor creation is
/// single-flight, the events subscription is generation-guarded,
/// sync() coalesces, and repeated stream failures disable the
/// layer for the session instead of taking the app down. The
/// CLLocationManager region layer does not depend on this class
/// and keeps working if the layer is disabled.
@available(iOS 17.0, *)
final class CampusMonitorHelper {
    /// Called on the main queue for each monitor event: kind is
    /// "entry" (condition satisfied) or "exit" (unsatisfied),
    /// timeMs is the EVENT's own date (the actual transition time).
    var onEvent: ((String, String, Int) -> Void)?

    private let name: String
    /// Guards every mutable property below. Held only for brief
    /// synchronous check-and-set sections — never across an await.
    private let lock = NSLock()
    private var monitor: CLMonitor?
    private var creatingTask: Task<CLMonitor, Never>?
    private var createGeneration = 0
    private var eventsTask: Task<Void, Never>?
    private var eventsGeneration = 0
    private var syncTask: Task<Void, Never>?
    private var pendingConditions: [(id: String, latitude: Double, longitude: Double, radius: Double)]?
    private var streamFailures = 0
    private var disabled = false
    /// CLServiceSession (iOS 18+), boxed as Any so this iOS 17
    /// class needs no iOS 18-annotated stored property. Only ever
    /// touched under `lock`.
    private var sessionHolder: Any?

    init(name: String) {
        self.name = name
    }

    /// (Re)adds any missing fence conditions and starts consuming
    /// the events stream (once). Safe to call repeatedly and from
    /// any queue: calls coalesce — the latest conditions win and a
    /// single sync Task drains them.
    func sync(conditions: [(id: String, latitude: Double, longitude: Double, radius: Double)]) {
        startEventsIfNeeded()
        lock.lock()
        if disabled { lock.unlock(); return }
        pendingConditions = conditions
        if syncTask != nil { lock.unlock(); return }
        syncTask = Task { [weak self] in
            guard let self = self else { return }
            await self.runSyncLoop()
        }
        lock.unlock()
    }

    private func runSyncLoop() async {
        while true {
            lock.lock()
            let conditions = pendingConditions
            pendingConditions = nil
            if conditions == nil {
                syncTask = nil
                lock.unlock()
                return
            }
            lock.unlock()
            guard let conditions = conditions else { continue }
            guard let monitor = await ensureMonitor() else {
                lock.lock()
                syncTask = nil
                lock.unlock()
                return
            }
            let ids = await monitor.identifiers
            for c in conditions where !ids.contains(c.id) {
                let condition = CLMonitor.CircularGeographicCondition(
                    center: CLLocationCoordinate2D(latitude: c.latitude, longitude: c.longitude),
                    radius: max(c.radius, 100))
                await monitor.add(condition, identifier: c.id)
            }
        }
    }

    /// Stops consuming events and removes the given conditions
    /// (used by unregisterFences). State is snapshotted under the
    /// lock and generations are bumped first, so Tasks still in
    /// flight can neither resurrect the monitor nor clear state
    /// belonging to a later registration.
    func stopAndRemove(ids: [String]) {
        lock.lock()
        eventsGeneration += 1
        createGeneration += 1
        eventsTask?.cancel()
        eventsTask = nil
        syncTask?.cancel()
        syncTask = nil
        pendingConditions = nil
        creatingTask = nil
        let existing = monitor
        monitor = nil
        sessionHolder = nil
        lock.unlock()
        if let monitor = existing {
            Task {
                for id in ids {
                    await monitor.remove(id)
                }
            }
        }
    }

    /// Reads every registered condition's record and reports each
    /// lastEvent as (id, state, timeMs) on the main queue. A
    /// disabled / unavailable layer reports an empty list.
    func fetchRecords(completion: @escaping ([(id: String, state: String, timeMs: Int)]) -> Void) {
        Task { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            guard let monitor = await self.ensureMonitor() else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let ids = await monitor.identifiers
            var out: [(id: String, state: String, timeMs: Int)] = []
            for id in ids {
                if let record = await monitor.record(for: id) {
                    let ev = record.lastEvent
                    let state: String
                    switch ev.state {
                    case .satisfied: state = "satisfied"
                    case .unsatisfied: state = "unsatisfied"
                    default: state = "unknown"
                    }
                    out.append((id: id, state: state, timeMs: Int(ev.date.timeIntervalSince1970 * 1000)))
                }
            }
            DispatchQueue.main.async {
                completion(out)
            }
        }
    }

    private func startEventsIfNeeded() {
        lock.lock()
        if disabled || eventsTask != nil { lock.unlock(); return }
        eventsGeneration += 1
        let gen = eventsGeneration
        let task = Task { [weak self] in
            guard let self = self else { return }
            guard let monitor = await self.ensureMonitor() else {
                self.clearEventsTask(generation: gen)
                return
            }
            // CLMonitor.Events is a THROWING async sequence: iterating
            // it requires `try`, and the thrown error must be handled
            // (Sophia round57, from the real CI log: "call can throw,
            // but the error is not handled" — the f package's run
            // 49259152454 failed Archive with the same statement).
            // On error the stream is dead; the generation-guarded
            // clearing lets a later start subscribe again, and
            // repeated failures disable the layer for the session.
            do {
                for try await event in await monitor.events {
                    let kind: String
                    switch event.state {
                    case .satisfied: kind = "entry"
                    case .unsatisfied: kind = "exit"
                    default: continue
                    }
                    let timeMs = Int(event.date.timeIntervalSince1970 * 1000)
                    let regionId = event.identifier
                    let handler = self.onEvent
                    DispatchQueue.main.async {
                        handler?(kind, regionId, timeMs)
                    }
                }
                self.noteStreamEnded(generation: gen)
            } catch {
                self.noteStreamEnded(generation: gen)
            }
        }
        eventsTask = task
        lock.unlock()
    }

    private func clearEventsTask(generation gen: Int) {
        lock.lock()
        if eventsGeneration == gen { eventsTask = nil }
        lock.unlock()
    }

    private func noteStreamEnded(generation gen: Int) {
        lock.lock()
        if eventsGeneration == gen { eventsTask = nil }
        streamFailures += 1
        if streamFailures >= 3 { disabled = true }
        lock.unlock()
    }

    /// Returns the process's single monitor, creating it if
    /// needed. Single-flight: concurrent callers await the SAME
    /// creation Task, and the finished monitor is stored only if
    /// the creation generation is unchanged (a stopAndRemove in
    /// between wins). Returns nil when the layer is disabled.
    private func ensureMonitor() async -> CLMonitor? {
        let task: Task<CLMonitor, Never>
        let gen: Int
        lock.lock()
        if disabled { lock.unlock(); return nil }
        if let existing = monitor { lock.unlock(); return existing }
        gen = createGeneration
        if let creating = creatingTask {
            task = creating
        } else {
            let monitorName = name
            let t = Task { () -> CLMonitor in
                return await CLMonitor(monitorName)
            }
            creatingTask = t
            task = t
        }
        lock.unlock()
        let created = await task.value
        lock.lock()
        if createGeneration == gen && creatingTask != nil {
            monitor = created
            creatingTask = nil
            if #available(iOS 18.0, *) {
                // Background event delivery on iOS 18+ expects the
                // app to hold a service session for Always access.
                if sessionHolder == nil {
                    sessionHolder = CLServiceSession(authorization: .always)
                }
            }
        }
        lock.unlock()
        return created
    }
}
