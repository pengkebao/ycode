// ycode service worker — offline shell + static cache.
//
// The backend serves every asset with `Cache-Control: no-store` (freshness is
// the server's job), so ALL caching lives here. Three rules:
//   1. /api/*   → never intercepted (SSE + RPC must always hit the live server).
//   2. navigations → network-first, fall back to the cached index.html so the
//      app shell loads offline.
//   3. app modules (JS/CSS) → network-first as well: an OLD worker controls the
//      first reload after a binary upgrade (the new one installs in the
//      background), and cache-first served the previous build's modules then.
//      Icons / manifest stay cache-first (immutable in practice).
//
// The cache is versioned. When this file's bytes change (a new build embeds a
// different SW), the browser installs the new worker and `activate` deletes the
// old cache — so an upgrade always shows the new UI.

const VERSION = 'ycode-0.2.0';
const CACHE = 'ycode-static-' + VERSION;

// Everything the shell needs to paint offline. Must match the server's static
// asset table (src/gui/server.zig).
const PRECACHE = [
  '/',
  '/app.css',
  '/app.js',
  '/state.js',
  '/render.js',
  '/settings.js',
  '/dialog.js',
  '/markdown.js',
  '/manifest.webmanifest',
  '/icons/192.png',
  '/icons/512.png',
];

// Boot id of the binary that shipped this worker (stamped by the server into
// VERSION as "<version>-<boot_ms>"). The page compares it with /api/health's
// "boot" to detect a restarted/upgraded server behind a still-controlling
// OLD worker (Chrome's own update check is lazy: several reloads in a row
// kept serving the previous build's JS/CSS).
self.addEventListener('install', (event) => {
  event.waitUntil(
    caches.open(CACHE).then((cache) => cache.addAll(PRECACHE)).then(() =>
      // Claim clients immediately so the first load uses this worker.
      self.skipWaiting(),
    ),
  );
});

// The page asks the CONTROLLING worker which boot it belongs to.

self.addEventListener('activate', (event) => {
  event.waitUntil(
    // Delete every cache that isn't the current version (upgrade cleanup).
    caches.keys().then((keys) =>
      Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))),
    ).then(() => self.clients.claim()),
  );
});

self.addEventListener('fetch', (event) => {
  const req = event.request;
  if (req.method !== 'GET') return; // leave POSTs (RPC) and non-GETs alone.

  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return; // cross-origin: passthrough.

  // 1. API: never cache, never intercept. SSE streams + RPC must stay live.
  if (url.pathname.startsWith('/api/')) return;

  // 2. Navigation (top-level document): NETWORK-ONLY. A cached-shell
  //    fallback is how a pre-v0.4.8 index.html (no ⚙ button, no stale-worker
  //    guard) kept coming back after upgrades: dead/old server → fetch
  //    rejected → the OLD cached shell was served, and that old HTML has no
  //    guard to detect it. Failing fast (ERR) is honest; the cached shell is
  //    still refreshed from the network on every successful load.
  if (req.mode === 'navigate') {
    event.respondWith(
      fetch(req)
        .then((res) => {
          const copy = res.clone();
          caches.open(CACHE).then((c) => c.put('/', copy)).catch(() => {});
          return res;
        }),
    );
    return;
  }

  // 3. Static assets. JS/CSS (the app modules) are NETWORK-FIRST: a
  //    binary upgrade ships new bytes, but the OLD worker still controls the
  //    first reload after the upgrade (the new one installs in the
  //    background and only takes over on the NEXT navigation) — with
  //    cache-first that first reload served the previous build's modules.
  //    Chrome showed this as stale CSS/JS ("spinner looks wrong in Chrome,
  //    fine in Safari"). Offline → fall back to the cached copy.
  //    Icons / manifest are immutable in practice: keep them cache-first.
  const immutable = /^\/icons\//.test(url.pathname) || url.pathname === '/manifest.webmanifest';
  if (immutable) {
    event.respondWith(
      caches.match(req).then(
        (hit) =>
          hit ||
            fetch(req).then((res) => {
              if (res.ok) {
                const copy = res.clone();
                caches.open(CACHE).then((c) => c.put(req, copy)).catch(() => {});
              }
              return res;
            }),
      ),
    );
    return;
  }
  event.respondWith(
    fetch(req)
      .then((res) => {
        if (res.ok) {
          const copy = res.clone();
          caches.open(CACHE).then((c) => c.put(req, copy)).catch(() => {});
        }
        return res;
      })
      .catch(() => caches.match(req).then((hit) => hit || Response.error())),
  );
});
