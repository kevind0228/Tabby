// Tabby service worker — makes the site installable and lets it open offline.
// Bump CACHE when you want every phone to drop its old copy.
const CACHE = 'tabby-v3';
const CORE = [
  '/',
  '/manifest.webmanifest',
  '/icons/icon-192.png',
  '/icons/icon-512.png',
  '/icons/apple-touch-icon.png'
];

self.addEventListener('install', (event) => {
  event.waitUntil(caches.open(CACHE).then((c) => c.addAll(CORE)));
  self.skipWaiting();
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', (event) => {
  const req = event.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);

  // The app page itself: always try the network first so updates show up
  // right away, and fall back to the saved copy when there's no signal.
  // Other pages (the Clowder Party board and its mini-games, which open inside the app) are
  // saved under their own address, so they never replace the saved app page.
  if (req.mode === 'navigate') {
    const isApp = url.origin === self.location.origin && (url.pathname === '/' || url.pathname === '/index.html');
    event.respondWith(
      fetch(req)
        .then((res) => {
          if (res.ok) {
            const copy = res.clone();
            caches.open(CACHE).then((c) => c.put(isApp ? '/' : req, copy));
          }
          return res;
        })
        .catch(() => (isApp ? caches.match('/') : caches.match(req)))
    );
    return;
  }

  // Icons, manifest and Google Fonts: serve the saved copy, refresh in the background.
  const sameOrigin = url.origin === self.location.origin;
  const isFont = url.hostname === 'fonts.googleapis.com' || url.hostname === 'fonts.gstatic.com';
  if (!sameOrigin && !isFont) return; // leave Supabase and everything else alone

  event.respondWith(
    caches.match(req).then((cached) => {
      const network = fetch(req)
        .then((res) => {
          if (res.ok || res.type === 'opaque') {
            const copy = res.clone();
            caches.open(CACHE).then((c) => c.put(req, copy));
          }
          return res;
        })
        .catch(() => cached);
      return cached || network;
    })
  );
});
