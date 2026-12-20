import Capacitor
import CoreLocation
import Foundation
import UIKit
import WebKit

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
/// - master52 (2026-12-14): crash unification. The master51
///   speculative hardening of the CLMonitor layer (lock-guarded
///   state, single-flight creation, generation guards, sync
///   coalescing, stream-failure session disable, deferred start,
///   crash-loop kill switch, main-queue hop in getMonitorState) is
///   REMOVED; the layer is aligned section by section to Sophia
///   round57/58, whose Swift builds and is stable on device.
///   Komazawa-only parts (durable pending queue, stay-event log,
///   checkFenceStates, multi-fence conditions) are kept, structured
///   like Sophia's nearest equivalents.
/// - master53 (2026-12-14): legacy-monitor safety (Aoyama
///   master62). The CLMonitor name switches to a FRESH name
///   ("mikata.campus.fence.monitor.v2"); the legacy monitor
///   (the pre-v2 name, in use since master47) is never opened,
///   mutated or removed by this build — its system-persisted
///   conditions and records are abandoned untouched, because
///   Aoyama traced its latest-build startup crash to startup
///   code touching exactly that legacy monitor state. Monitor
///   creation is single-flight, fetchRecords never creates a
///   monitor, and the first record read from the fresh monitor
///   only establishes the reconcile baseline (see the helper).
/// - master57 (2026-12-16): full-chain audit (record -> retain ->
///   judge). Stay-event retention 7 d / 300 -> 21 d / 1000 (the
///   14-day judgement window must never outlive its evidence);
///   pending-fix cap 10 -> 50, entry queue cap 20 -> 200;
///   retroCheckCLMonitor is no longer today-only (14-day window);
///   a CHANGED CLMonitor record now updates the reconcile
///   baseline and is reported exactly once; getMonitorState
///   returns every condition's record (records[]), not only the
///   newest; SLC fence containment uses circle overlap including
///   the fix's accuracy radius. Desk evidence only until the
///   fixes are proven on a real device.
/// - `startUpdatingLocation` is never called anywhere in this plugin.
/// - `requestCurrentFix` (Komazawa master42, 2026-12-12) lets JS ask
///   for the same one-shot fix on demand — used when the map tab
///   opens, so an off-campus user (for whom no fence entry can ever
///   fire) still gets a real position for the map's status line
///   instead of "not acquired" forever. The fix is resolved to the
///   waiting call AND delivered through the normal fenceEnter path,
///   so the JS judgement is identical.
/// - master58 (2026-12-21): stale-web-content guard. Yasuhiro
///   installed build 50 (= web master74) yet the app still showed
///   the previous build's cells / no-swipe state. On the first
///   launch after the app version/build changes, load() removes
///   ONLY the WKWebView HTTP caches (disk + memory) from the
///   default website data store, so a new build can never be
///   served the previous build's cached web files. No other
///   website data type is touched — app data and the Firebase
///   Auth session survive; see clearWebHTTPCacheIfBuildChanged().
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
    private let defaultsSLCKey = "campusFence.slc.v1"
    private let defaultsMonitorKey = "campusFence.clmonitor.v1"
    /// master58: last launched app "short (build)" string — the gate
    /// for the one-time WKWebView HTTP-cache clear on build change.
    private let defaultsLaunchedBuildKey = "mikata.launchedBuild.v1"

    /// True while Significant Location Change monitoring is running in
    /// this process (Sophia round54 shape). The persisted flag
    /// (defaultsSLCKey) records that it should be restored on relaunch.
    private var slcActive = false

    /// True while the CLMonitor layer has been started in this process
    /// (Sophia round55 shape); the persisted flag (defaultsMonitorKey)
    /// records that it should be restored on relaunch.
    private var monitorActive = false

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

    /// The CLMonitor identity (master53): a FRESH name. The legacy
    /// monitor (the pre-v2 name, master47-52) is never opened or
    /// removed by this build; its system-side conditions and
    /// records are abandoned untouched.
    private let monitorName = "mikata.campus.fence.monitor.v2"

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
        clearWebHTTPCacheIfBuildChanged()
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

    /// master58 (2026-12-21): on the first launch after the app
    /// version/build changes, remove ONLY the WKWebView HTTP caches
    /// (disk + memory) from the default website data store, so the
    /// new build can never be served the previous build's cached
    /// web files. The removal set contains exactly those two cache
    /// types and nothing else: local storage, session storage,
    /// IndexedDB, cookies and all other website data types are
    /// left untouched, so app data and the Firebase Auth session
    /// (IndexedDB-backed web persistence) survive. Gated by a
    /// UserDefaults record of the last launched "short (build)"
    /// string; launches of the same build do nothing.
    private func clearWebHTTPCacheIfBuildChanged() {
        let info = Bundle.main.infoDictionary
        let short = (info?["CFBundleShortVersionString"] as? String) ?? ""
        let build = (info?["CFBundleVersion"] as? String) ?? ""
        let current = short + " (" + build + ")"
        let defaults = UserDefaults.standard
        if defaults.string(forKey: defaultsLaunchedBuildKey) == current { return }
        defaults.set(current, forKey: defaultsLaunchedBuildKey)
        let cacheTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
        WKWebsiteDataStore.default().removeData(
            ofTypes: cacheTypes,
            modifiedSince: Date(timeIntervalSince1970: 0)) { }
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
            self.startSLCIfAppropriate()
            self.startMonitorIfAppropriate()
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
            self.stopSLC()
            self.stopMonitor()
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
    /// survive process termination/suspension. Capped at 50
    /// (master57: was 10 — a busy week of fence crossings could
    /// push an unjudged entry's fix out before JS drained it);
    /// entries whose fix time is older than 24 h are dropped on
    /// read/write (a fix's entryTime is only attachable within
    /// minutes, and the durable entry/stay records are the actual
    /// judgement evidence — the fix queue is a delivery buffer).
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
        if fixes.count > 50 {
            fixes.removeFirst(fixes.count - 50)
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
        if entries.count > 200 {
            entries.removeFirst(entries.count - 200)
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
    /// Capped at 1000 events; events older than 21 days are dropped
    /// on read/write (master57: was 300 events / 7 days — SHORTER
    /// than the JS 14-day judgement window, so evidence for days
    /// 8-14 was destroyed before it could ever be judged. 21 days
    /// = the 14-day window + a 7-day margin for a device that
    /// stays closed over a holiday week; at roughly 10 in/out
    /// events per campus day, 1000 events is about 50 campus
    /// days, so the age rule binds first in practice). The
    /// per-region inside-state map is updated in the same write,
    /// so the SLC branch can tell "left the fence" from
    /// "was never in".
    private func loadStayEvents() -> [PluginCallResultData] {
        let raw = UserDefaults.standard.array(forKey: defaultsStayEventsKey) as? [PluginCallResultData] ?? []
        let cutoff = Date().timeIntervalSince1970 * 1000 - 21 * 24 * 3600 * 1000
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
        if events.count > 1000 {
            events.removeFirst(events.count - 1000)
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

    /// master50 (round55 port): the CLMonitor lastEvents across
    /// all fence conditions, as plain values for the JS
    /// reconcileMonitorState. Sophia round55/57 shape: called
    /// directly (no queue hop — the master51 main-queue hop is
    /// removed), it (re)starts the monitor layer if appropriate and
    /// reports "unknown" unless fences are enabled and permission
    /// is Always. The records themselves are computed by
    /// CampusMonitorHelper.fetchRecords. master57: the result now
    /// carries every record (records[]) alongside the legacy
    /// newest-only fields. Pre-iOS 17: state "unknown".
    @objc func getMonitorState(_ call: CAPPluginCall) {
        if #available(iOS 17.0, *) {
            startMonitorIfAppropriate()
            guard UserDefaults.standard.bool(forKey: defaultsEnabledKey),
                  manager.authorizationStatus == .authorizedAlways else {
                return call.resolve(["state": "unknown"])
            }
            let conditions = monitorConditions(regions: persistedRegions())
            guard !conditions.isEmpty else {
                return call.resolve(["state": "unknown"])
            }
            monitorHelper().fetchRecords(conditions: conditions) { records in
                // master57: return EVERY condition's record, not
                // only the newest — a today's entry for one campus
                // was hidden behind a later exit record and never
                // reached the JS reconcile. The legacy newest
                // state/time/regionId fields are kept for old JS.
                var arr: [PluginCallResultData] = []
                var best: (id: String, state: String, timeMs: Int)? = nil
                for rec in records {
                    arr.append(["state": rec.state, "time": Double(rec.timeMs), "regionId": rec.id])
                    if best == nil || rec.timeMs > best!.timeMs { best = rec }
                }
                if let b = best {
                    call.resolve(["state": b.state, "time": Double(b.timeMs), "regionId": b.id, "records": arr])
                } else {
                    call.resolve(["state": "unknown", "records": arr])
                }
            }
        } else {
            call.resolve(["state": "unknown"])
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
        // SLC / CLMonitor were running before this process died:
        // restore them too (Sophia round54/55 shape).
        if UserDefaults.standard.bool(forKey: defaultsSLCKey) {
            startSLCIfAppropriate()
        }
        if UserDefaults.standard.bool(forKey: defaultsMonitorKey) {
            startMonitorIfAppropriate()
        }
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
    private func monitorHelper() -> CampusMonitorHelper {
        if let existing = monitorHelperHolder as? CampusMonitorHelper {
            return existing
        }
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

    /// Starts CLMonitor alongside the fences when attendance is
    /// enabled and the app holds authorizedAlways (background
    /// relaunch and record keeping need Always; under WhenInUse
    /// the fences + requestState fallback already cover the
    /// launch path). Sophia round55 shape.
    private func startMonitorIfAppropriate() {
        guard UserDefaults.standard.bool(forKey: defaultsEnabledKey) else { return }
        guard manager.authorizationStatus == .authorizedAlways else { return }
        guard !monitorActive else { return }
        if #available(iOS 17.0, *) {
            monitorActive = true
            UserDefaults.standard.set(true, forKey: defaultsMonitorKey)
            monitorHelper().start(conditions: monitorConditions(regions: persistedRegions()))
        }
    }

    private func stopMonitor() {
        UserDefaults.standard.set(false, forKey: defaultsMonitorKey)
        monitorActive = false
        if #available(iOS 17.0, *) {
            if let helper = monitorHelperHolder as? CampusMonitorHelper {
                helper.stop(ids: persistedRegions().map { $0["id"] as? String ?? "campus" })
            }
        }
        monitorHelperHolder = nil
    }

    /// Retroactive recovery (Komazawa-only, kept): for each fence,
    /// compare the system's recorded last event (fetched by the
    /// helper, delivered here as plain values on the main queue)
    /// with our own durable last-entry time. A satisfied lastEvent
    /// NEWER than anything we handled is an entry that happened
    /// while the app was terminated and was never delivered ->
    /// replay it with its own timestamp. Limit (documented by
    /// Apple): changes the system has not yet processed are not
    /// reflected in lastEvent, so this is a best-effort recovery,
    /// not a guarantee.
    private func retroCheckCLMonitor() {
        if #available(iOS 17.0, *) {
            let regions = persistedRegions()
            guard !regions.isEmpty else { return }
            monitorHelper().fetchRecords(conditions: monitorConditions(regions: regions)) { [weak self] records in
                guard let self = self else { return }
                for rec in records {
                    guard rec.state == "satisfied" else { continue }
                    let date = Date(timeIntervalSince1970: Double(rec.timeMs) / 1000)
                    // master57: the window matches the JS drain —
                    // 14 days back, never the future. (Was: today
                    // only, the last today-only gate in the chain;
                    // a past-day entry replayed here is judged by
                    // the JS drain on its own date.)
                    let cutoff = Date().addingTimeInterval(-14 * 24 * 3600)
                    guard date >= cutoff && date <= Date() else { continue }
                    if Double(rec.timeMs) / 1000 > self.lastHandledEntryTime(regionId: rec.id) + 1 {
                        self.handleRetroEntry(regionId: rec.id, at: date)
                    }
                }
            }
        }
    }

    // MARK: - Significant Location Change (master47; Sophia round54 shape)

    /// Starts SLC monitoring when attendance is enabled and the app
    /// holds authorizedAlways. Under WhenInUse SLC is deliberately
    /// NOT started: it cannot relaunch a terminated app in that
    /// state, so it would add nothing over the fences; it starts
    /// automatically from locationManagerDidChangeAuthorization if
    /// the user upgrades to Always later.
    private func startSLCIfAppropriate() {
        guard UserDefaults.standard.bool(forKey: defaultsEnabledKey) else { return }
        guard manager.authorizationStatus == .authorizedAlways else { return }
        guard CLLocationManager.significantLocationChangeMonitoringAvailable() else { return }
        if !slcActive {
            manager.startMonitoringSignificantLocationChanges()
            slcActive = true
        }
        UserDefaults.standard.set(true, forKey: defaultsSLCKey)
    }

    private func stopSLC() {
        if slcActive {
            manager.stopMonitoringSignificantLocationChanges()
            slcActive = false
        }
        UserDefaults.standard.set(false, forKey: defaultsSLCKey)
    }

    /// Handles a location delivered by SLC (i.e. NOT by the one-shot
    /// requestLocation machinery). Sophia round54 contract: stale
    /// cached locations (>10 min) say nothing about being here now,
    /// and a delivery duplicating the newest stored fix (within
    /// 2 min — a fence entry and an SLC delivery for the same
    /// arrival typically land seconds apart) is dropped.
    /// Komazawa adaptation (flagged): the "stored fix" is the
    /// durable pending-fix queue, and fence containment routes the
    /// fix into the stay log — inside a fence it is persisted as
    /// that fence's entry (event-time stamped) and delivered as its
    /// fix; outside every fence it closes any open stay (exit
    /// evidence, master48) and is delivered as a "manual" update.
    private func handleSLCLocation(_ location: CLLocation) {
        if location.horizontalAccuracy < 0 { return }
        if Date().timeIntervalSince(location.timestamp) > 600 { return }
        let tsMs = Int(location.timestamp.timeIntervalSince1970 * 1000)
        if let lastFix = loadPendingFixes().last,
           let lastTs = Self.doubleValue(lastFix["time"]),
           abs(Double(tsMs) - lastTs) <= 120000 {
            return // a fence fix for this arrival is already stored
        }
        var containingId: String? = nil
        for dict in persistedRegions() {
            guard let lat = Self.doubleValue(dict["latitude"] ?? dict["lat"]),
                  let lon = Self.doubleValue(dict["longitude"] ?? dict["lon"]),
                  let radius = Self.doubleValue(dict["radius"] ?? dict["radiusM"]) else { continue }
            let centre = CLLocation(latitude: lat, longitude: lon)
            // master57: circle overlap including the fix's accuracy
            // radius (was: point-only), matching the JS
            // geoOnCampusAtAcc approach — an indoor SLC fix with
            // 65-165 m of error whose point lands just outside the
            // fence still produces its entry evidence.
            if location.distance(from: centre) <= radius + max(location.horizontalAccuracy, 0) {
                containingId = (dict["id"] as? String) ?? "campus"
                break
            }
        }
        var fix: PluginCallResultData = [
            "latitude": location.coordinate.latitude,
            "longitude": location.coordinate.longitude,
            "accuracy": location.horizontalAccuracy,
            "time": NSNumber(value: tsMs)
        ]
        if let regionId = containingId {
            persistEntry(regionId: regionId, at: location.timestamp)
            fix["regionId"] = regionId
            fix["entryTime"] = NSNumber(value: tsMs)
        } else {
            let inside = UserDefaults.standard.dictionary(forKey: defaultsInsideKey) as? [String: Bool] ?? [:]
            for (id, isIn) in inside where isIn {
                handleExit(regionId: id)
            }
            fix["regionId"] = "manual"
        }
        if hasListeners("fenceEnter") {
            notifyListeners("fenceEnter", data: fix)
        } else {
            appendPendingFix(fix)
        }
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
        // No one-shot request is running, so this delivery came
        // from Significant Location Change monitoring.
        if slcActive { handleSLCLocation(location) }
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
            // An upgrade to Always also unlocks SLC + CLMonitor wake-ups.
            if status == .authorizedAlways {
                startSLCIfAppropriate()
                startMonitorIfAppropriate()
            }
        } else if status == .denied || status == .restricted {
            // SLC cannot work without permission; stop it cleanly.
            if slcActive {
                manager.stopMonitoringSignificantLocationChanges()
                slcActive = false
            }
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
/// Round-56-style isolation (mirrors Sophia round 56/57/58, whose
/// build passes CI and is stable on device): the whole surface is
/// one @available class — the monitor is a stored property (no Any
/// boxing of the monitor itself, no casts), async work runs in the
/// helper's own internal Tasks, and the plugin only ever sees plain
/// values (condition geometry in; kind + regionId + event-time ms,
/// and record state + time out; always delivered on the main
/// queue).
///
/// master52: Sophia's plain shapes are kept verbatim in structure —
/// no locks, no single-flight, no generation guards, no failure
/// counters (the master51 hardening inventions were removed on the
/// hub's instruction). Komazawa differences, flagged: the helper
/// manages MULTIPLE conditions (Sophia monitors one campus-center
/// condition), so `start`/`fetchRecords` take the condition set,
/// events carry the condition identifier, and `fetchRecords`
/// returns every condition's lastEvent (Sophia: `fetchLastState`
/// for the single condition).
///
/// master53 (Aoyama master62 shape, multi-condition adaptation):
/// creation is single-flight via `creationTask`; `fetchRecords`
/// never creates a monitor (it awaits an in-flight creation, like
/// Aoyama's fetchLastState); and the first record ever read per
/// condition from the fresh v2 monitor only establishes the
/// reconcile baseline and is withheld from the report.
@available(iOS 17.0, *)
final class CampusMonitorHelper {
    /// Called on the main queue for each monitor event: kind is
    /// "entry" (condition satisfied) or "exit" (unsatisfied),
    /// timeMs is the EVENT's own date (the actual transition time).
    var onEvent: ((String, String, Int) -> Void)?

    private let name: String
    private var monitor: CLMonitor?
    /// The single in-flight monitor creation (master53). Every
    /// caller that needs the monitor awaits this one Task, so
    /// concurrent start() / fetchRecords() calls can never create
    /// two CLMonitor instances racing on the `monitor` property.
    private var creationTask: Task<CLMonitor, Never>?
    private var eventsTask: Task<Void, Never>?
    /// CLServiceSession (iOS 18+), boxed as Any so this iOS 17 class
    /// needs no iOS 18-annotated stored property.
    private var sessionHolder: Any?

    init(name: String) {
        self.name = name
    }

    /// Creates the monitor (once), registers any missing conditions,
    /// and starts consuming the events stream. Safe to call repeatedly.
    func start(conditions: [(id: String, latitude: Double, longitude: Double, radius: Double)]) {
        if eventsTask != nil { return }
        eventsTask = Task { [weak self] in
            guard let self = self else { return }
            let monitor = await self.ensureMonitor(conditions: conditions)
            // CLMonitor.Events is a THROWING async sequence: iterating
            // it requires `try`, and the thrown error must be handled
            // (round 57 CI: "call can throw, but the error is not
            // handled"). On error the stream is dead; clear
            // eventsTask so a later start() can subscribe again.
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
            } catch {
                self.eventsTask = nil
            }
        }
    }

    /// Stops consuming events and removes the given conditions.
    func stop(ids: [String]) {
        eventsTask?.cancel()
        eventsTask = nil
        creationTask = nil
        if let monitor = monitor {
            Task {
                for id in ids {
                    await monitor.remove(id)
                }
            }
        }
        monitor = nil
        sessionHolder = nil
    }

    /// UserDefaults key for the reconcile baseline of the fresh
    /// master53 monitor: per condition id, the first
    /// (name|id|state|timeMs) record ever read from it. That first
    /// record is the monitor's initial state evaluation produced
    /// by the name switch itself, not a transition, so it is never
    /// reported (see fetchRecords).
    private static let baselineDefaultsKey = "campusFence.clmonitorBaseline.v2"

    /// Reads every registered condition's record and reports each
    /// lastEvent as (id, state, timeMs) on the main queue.
    /// (Komazawa multi-condition counterpart of Sophia's
    /// fetchLastState.)
    ///
    /// master53 (Aoyama master62 shape): this NEVER creates a
    /// monitor — start() is the only creator. When a creation is
    /// already in flight it awaits that one Task and reads its
    /// monitor; when no monitor exists and none is being created,
    /// it reports nothing. And the first record ever read for a
    /// condition from the fresh v2 monitor only establishes the
    /// reconcile baseline (see baselineDefaultsKey): it is
    /// withheld, and the same record read again on a later launch
    /// is still withheld — only a record that CHANGES afterwards
    /// is reported as a transition. master57: reporting a change
    /// also moves the baseline to that change, so every
    /// transition is reported exactly once.
    func fetchRecords(conditions: [(id: String, latitude: Double, longitude: Double, radius: Double)],
                      completion: @escaping ([(id: String, state: String, timeMs: Int)]) -> Void) {
        Task { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let monitor: CLMonitor
            if let existing = self.monitor {
                monitor = existing
            } else if let inFlight = self.creationTask {
                monitor = await inFlight.value
                if self.monitor == nil { self.monitor = monitor }
            } else {
                DispatchQueue.main.async { completion([]) }
                return
            }
            let ids = await monitor.identifiers
            var out: [(id: String, state: String, timeMs: Int)] = []
            let defaults = UserDefaults.standard
            var baseline = defaults.dictionary(forKey: Self.baselineDefaultsKey) as? [String: String] ?? [:]
            var baselineChanged = false
            for id in ids {
                if let record = await monitor.record(for: id) {
                    let ev = record.lastEvent
                    let state: String
                    switch ev.state {
                    case .satisfied: state = "satisfied"
                    case .unsatisfied: state = "unsatisfied"
                    default: state = "unknown"
                    }
                    let timeMs = Int(ev.date.timeIntervalSince1970 * 1000)
                    if state != "unknown" {
                        // Baseline guard (master53): the first
                        // record read for this condition is stored
                        // and withheld; only a later CHANGE is a
                        // real transition worth reporting.
                        // master57: a changed record now UPDATES
                        // the baseline before being reported, so
                        // each transition is reported exactly once
                        // (was: the baseline stayed at the first
                        // record forever, so the same changed
                        // record was re-reported on every fetch).
                        let pair = "\(self.name)|\(id)|\(state)|\(timeMs)"
                        if let known = baseline[id] {
                            if known == pair { continue }
                            baseline[id] = pair
                            baselineChanged = true
                        } else {
                            baseline[id] = pair
                            baselineChanged = true
                            continue
                        }
                    }
                    out.append((id: id, state: state, timeMs: timeMs))
                }
            }
            if baselineChanged {
                defaults.set(baseline, forKey: Self.baselineDefaultsKey)
            }
            DispatchQueue.main.async {
                completion(out)
            }
        }
    }

    /// Returns the process's single monitor. Creation is
    /// single-flight (master53, Aoyama master62 shape): the first
    /// caller stores ONE creation Task — synchronously, before any
    /// await — and every concurrent caller awaits that same Task,
    /// so exactly one CLMonitor instance is ever created per
    /// process. The creator registers every fence condition (and,
    /// on iOS 18+, an Always service session) before the Task
    /// completes.
    private func ensureMonitor(conditions: [(id: String, latitude: Double, longitude: Double, radius: Double)]) async -> CLMonitor {
        if let existing = monitor { return existing }
        if let inFlight = creationTask {
            let created = await inFlight.value
            if monitor == nil { monitor = created }
            return created
        }
        if #available(iOS 18.0, *) {
            // Background event delivery on iOS 18+ expects the app to
            // hold a service session for Always access.
            if sessionHolder == nil {
                sessionHolder = CLServiceSession(authorization: .always)
            }
        }
        let name = self.name
        let task = Task { () -> CLMonitor in
            let created = await CLMonitor(name)
            let ids = await created.identifiers
            for c in conditions where !ids.contains(c.id) {
                await created.add(Self.condition(c), identifier: c.id)
            }
            return created
        }
        creationTask = task
        let created = await task.value
        monitor = created
        creationTask = nil
        return created
    }

    private static func condition(_ c: (id: String, latitude: Double, longitude: Double, radius: Double)) -> CLMonitor.CircularGeographicCondition {
        return CLMonitor.CircularGeographicCondition(
            center: CLLocationCoordinate2D(latitude: c.latitude, longitude: c.longitude),
            radius: max(c.radius, 100))
    }
}
