// 駒澤生のみかた — service worker (same-origin only)
// Adapted from the Sophia app's sw.js (~/workspace/sophia-no-mikata/sw.js).
//
// Differences from the Sophia version:
// - Cache name is komazawa-* instead of sophia-prototype-*.
// - No "./splash.jpg" in the precache list: the Komazawa build has no splash.jpg
//   (Sophia's precache tolerated per-file failures, but there is no point
//   requesting a file that does not exist here).
// - VERSION is stamped at build time by build_master33.py: the script writes
//   a placeholder and replaces it with the first 10 hex chars of the built
//   index.html MD5 (as Sophia's deploy_prototype.py does), so every index
//   change yields a byte-different sw.js and the old cache is dropped.
const VERSION = "c8a90dfdd4";
const CACHE_NAME = "komazawa-" + VERSION;

const PRECACHE_URLS = [
  "./",
  "./index.html",
  "./courses-light.js",
  "./deferred-regplan.js",
  "./deferred-i18n.js",
  "./manifest.webmanifest",
  "./icons/icon-192.png",
  "./icons/icon-512.png",
  "./icons/icon-180.png",
];

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches
      .open(CACHE_NAME)
      .then((cache) =>
        // Add one by one so a single failure cannot break SW installation.
        Promise.allSettled(
          PRECACHE_URLS.map((url) =>
            cache.add(url).catch((err) => {
              console.warn("[sw] precache failed:", url, err);
            })
          )
        )
      )
      .then(() => self.skipWaiting())
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches
      .keys()
      .then((keys) =>
        Promise.all(
          keys
            .filter((key) => key !== CACHE_NAME)
            .map((key) => caches.delete(key))
        )
      )
      .then(() => self.clients.claim())
  );
});

function isNavigationRequest(request, url) {
  return (
    request.mode === "navigate" ||
    url.pathname === "/" ||
    url.pathname.endsWith("/") ||
    url.pathname.endsWith("/index.html")
  );
}

self.addEventListener("fetch", (event) => {
  const { request } = event;
  if (request.method !== "GET") return;
  const url = new URL(request.url);
  // Same-origin only: Firebase / Google / CDN traffic goes straight to network.
  if (url.origin !== self.location.origin) return;

  if (isNavigationRequest(request, url)) {
    // NETWORK-FIRST for the app shell: always serve the freshest index.html
    // the server has; the cache is only an offline fallback. The fresh copy
    // replaces the cached one so the fallback stays current too.
    event.respondWith(
      fetch(request)
        .then((response) => {
          if (response && response.ok) {
            const clone = response.clone();
            event.waitUntil(
              caches
                .open(CACHE_NAME)
                .then((cache) => cache.put(request, clone))
                .catch(() => {})
            );
          }
          return response;
        })
        .catch(() =>
          caches
            .match(request, { ignoreSearch: true })
            .then(
              (cached) =>
                cached ||
                caches.match("./index.html", { ignoreSearch: true })
            )
        )
    );
    return;
  }

  // STALE-WHILE-REVALIDATE for everything else (courses data, icons,
  // manifest): instant from cache when present, but always refetch
  // in the background so the cache converges to the deployed version.
  event.respondWith(
    caches.match(request, { ignoreSearch: true }).then((cached) => {
      const network = fetch(request)
        .then((response) => {
          if (response && response.ok) {
            const clone = response.clone();
            caches
              .open(CACHE_NAME)
              .then((cache) => cache.put(request, clone))
              .catch(() => {});
          }
          return response;
        })
        .catch(() => cached);
      if (cached) {
        // Keep the SW alive until the background refresh lands.
        event.waitUntil(network.catch(() => {}));
        return cached;
      }
      return network;
    })
  );
});
