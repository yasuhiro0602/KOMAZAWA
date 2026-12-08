# mikata-campus-fence (local Capacitor plugin, iOS only)

Komazawa port (2026-12-08) of the Sophia CampusFence plugin — the Swift
code is byte-identical to Sophia's; only this README and the JS-side
`CAMPUS_FENCES` values differ per university.

Purpose: wake the app when the device enters the campus area so the
auto-attendance check can run in the background — **without** continuous
location tracking (the previous `@capacitor-community/background-geolocation`
watcher kept iOS's location arrow permanently lit in the Dynamic Island).

How it works:

- JS calls `CampusFence.registerFences({ regions: [{id, latitude, longitude, radiusM}] })`
  with the fence circle(s) defined as `CAMPUS_FENCES` in `index.html`.
  Komazawa uses ONE fence: the Komazawa campus is compact — a single
  610 m circle centred on `GEO_CAMPUS` (35.6289, 139.6581) covers the
  whole judgement area (centre 350 m circle + all 13 `GEO_BLDGS`
  building circles). Derivation + coverage verification:
  `~/workspace/komazawa-no-mikata/geofence-staging-20261208/derive-fences.py`
  and `harness-fence-komazawa.js` (re-verify if GEO_BLDGS changes).
  Fukasawa / Tamagawa campuses have no geo reference data and are NOT
  fenced (same as the judgement itself).
- The plugin registers them as `CLCircularRegion`s (iOS region monitoring).
  iOS itself watches the fences; no location updates run in the background.
- On entry, iOS wakes the app (or relaunches it if terminated — the region
  definitions and the enabled flag are persisted in UserDefaults and
  monitoring is restored in the plugin's `load()`). The plugin then takes
  ONE one-shot fix (`requestLocation()`) and emits a `fenceEnter` event:
  `{ regionId, latitude, longitude, accuracy, time }`.
- If no JS listener was attached yet (terminated relaunch), the fix is
  buffered in memory (max 5) and the JS side drains it with
  `getPendingFixes()` right after its boot-time registration.
- `unregisterFences()` stops monitoring and clears the persisted state;
  it is called when the user turns the in-app location setting OFF.
- Authorization changes are reported as `fenceAuth` events
  (`{ status: "always" | "whenInUse" | "denied" | "restricted" | "notDetermined" }`).
  Region delivery in the background requires "Always"; with "While Using"
  the fences stay inactive in the background and the settings UI says so.

The fence is only a wake-up trigger. Attendance is decided by the existing
precise JS judgement (`geoOnCampusAt`: centre circle ∪ per-building
circles) applied to the one-shot fix — never by the fence itself.

Android is not implemented by this plugin: on Android the app keeps using
`@capacitor-community/background-geolocation` exactly as before (the JS
bridge picks the implementation per platform).
