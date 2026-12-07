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
  plugins: {
    // Native sign-in (same pattern as Sophia 2026-12-04): the plugin only
    // fetches the provider credential natively; the app finishes sign-in
    // with the Firebase JS SDK (signInWithCredential) so web and native
    // share one auth state. master10 already contains the native login stack
    // (initializeAuth + browserLocalPersistence + native Google/Apple path,
    // ported in master2).
    FirebaseAuthentication: {
      skipNativeAuth: true,
      providers: ['google.com', 'apple.com'],
    },
  },
};

export default config;
