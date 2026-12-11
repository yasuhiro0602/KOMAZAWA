import type { CapacitorConfig } from '@capacitor/cli';

// ---------------------------------------------------------------------------
// 駒澤生のみかた — Capacitor native wrapper (iOS / Android)
// Adapted from sophia-no-mikata/native/capacitor.config.ts (2026-12-06).
//
// appId `com.komazawa.mikata` — decided 2026-12-07 (user order).
// The Sign in with Apple Services ID com.komazawa.mikata.service already
// exists in that shape (created 2026-12-06; same shape as Aoyama's
// com.aoyama.mikata and Sophia's com.yotuya.mikata).
// App ID creation in Hyuhyu's Apple Developer account uses this ID.
// A bundle ID cannot be changed after store submission.
// ---------------------------------------------------------------------------
const config: CapacitorConfig = {
  appId: 'com.komazawa.mikata',
  appName: '駒澤生のみかた',
  webDir: 'www',
  // White-flash fix (2026-12-09): the WKWebView underlay is white by
  // default, so launch screen (purple) -> web paint showed a white flash.
  // Paints the web view + scroll view the splash purple #462B73 until the
  // web content paints. Verified against Capacitor 8 source:
  // CAPInstanceDescriptor reads backgroundColor, CAPBridgeViewController
  // applies it to webView + scrollView. Picked up by `npx cap sync ios`
  // in ios-release.yml — no Xcode project edit needed.
  backgroundColor: '#462B73',
  plugins: {
    // Native sign-in (same pattern as Sophia 2026-12-04): the plugin only
    // fetches the provider credential natively; the app finishes sign-in
    // with the Firebase JS SDK (signInWithCredential) so web and native
    // share one auth state. master10 already contains the native login stack
    // (initializeAuth + browserLocalPersistence + native Google/Apple path,
    // ported in master2).
    // Splash hold (master38, 2026-12-11): keep the native launch
    // illustration up until the web timetable has painted, then the web
    // releases it (SplashScreen.hide, fadeOutDuration 0). Without the
    // plugin iOS dropped the illustration before first web paint and
    // the purple WebView underlay showed as a solid frame
    // (illustration -> solid purple -> timetable, real-device report).
    SplashScreen: {
      launchAutoHide: false,
      backgroundColor: '#462B73',
      showSpinner: false,
    },
    FirebaseAuthentication: {
      skipNativeAuth: true,
      providers: ['google.com', 'apple.com'],
    },
    // iCal feed import (master21): the task tab fetches the user's LMS
    // calendar-export URL (.ics) via the CapacitorHttp PLUGIN API
    // (Plugins.CapacitorHttp.get), which is available without the global
    // patch. The patch itself (enabled: true) rewrites window.fetch and
    // XMLHttpRequest for ALL app traffic and breaks Firebase Auth's
    // signInWithCredential calls (login broke in build 11) — it must stay
    // OFF. Changed 2026-12-09.
    CapacitorHttp: {
      enabled: false,
    },
  },
};

export default config;
