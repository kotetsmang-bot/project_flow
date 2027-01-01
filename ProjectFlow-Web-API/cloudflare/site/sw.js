/* ProjectFlow Service Worker — PWA installability, smart caching & Web Push */
const CACHE_NAME = 'projectflow-pwa-v1';
const STATIC_ASSETS = [
  '/manifest.webmanifest',
  '/icons/icon-192.png',
  '/icons/icon-512.png',
  '/icons/icon-maskable-512.png',
  '/icons/apple-touch-icon.png',
  '/projectflow-logo.png'
];
const NETWORK_FIRST_PATHS = new Set([
  '/',
  '/index.html',
  '/config.js',
  '/google-script-bridge.js',
  '/field-form-logos.js'
]);

self.addEventListener('install', (event) => {
  event.waitUntil(
    caches.open(CACHE_NAME).then((cache) =>
      Promise.allSettled(STATIC_ASSETS.map((url) => cache.add(url)))
    ).then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys().then((keys) =>
      Promise.all(
        keys
          .filter((key) => key.startsWith('projectflow-pwa-') && key !== CACHE_NAME)
          .map((key) => caches.delete(key))
      )
    ).then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', (event) => {
  const req = event.request;
  if (!req || req.method !== 'GET') return;

  let url;
  try {
    url = new URL(req.url);
  } catch (_err) {
    return;
  }

  // Only handle same-origin GET requests; never intercept APIs or cross-origin CDNs.
  if (url.origin !== self.location.origin) return;
  if (url.pathname.startsWith('/functions/v1/') || url.pathname.startsWith('/downloads/')) return;

  const isStaticIcon =
    url.pathname.startsWith('/icons/') ||
    url.pathname === '/manifest.webmanifest' ||
    url.pathname === '/projectflow-logo.png';

  if (isStaticIcon) {
    event.respondWith(
      caches.match(req).then((cached) => {
        if (cached) return cached;
        return fetch(req).then((res) => {
          if (res && res.ok) {
            const copy = res.clone();
            caches.open(CACHE_NAME).then((cache) => cache.put(req, copy)).catch(() => {});
          }
          return res;
        });
      })
    );
    return;
  }

  if (req.mode === 'navigate' || NETWORK_FIRST_PATHS.has(url.pathname)) {
    event.respondWith(
      fetch(req).then((res) => {
        if (res && res.ok) {
          const copy = res.clone();
          caches.open(CACHE_NAME).then((cache) => cache.put(req, copy)).catch(() => {});
        }
        return res;
      }).catch(() =>
        caches.match(req).then((cached) => cached || caches.match('/index.html'))
      )
    );
  }
});

self.addEventListener('push', (event) => {
  let payload = {};
  if (event.data) {
    try {
      payload = event.data.json() || {};
    } catch (_err) {
      payload = { body: event.data.text() };
    }
  }
  const title = String(payload.title || 'ProjectFlow');
  const body = String(payload.body || 'Ada pembaruan baru di ProjectFlow.');
  const route = String(payload.route || 'dashboard');
  const targetId = String(payload.targetId || '');
  const tag = String(payload.tag || ('pf-' + route + '-' + (targetId || Date.now())));

  event.waitUntil(
    self.registration.showNotification(title, {
      body,
      icon: '/icons/icon-192.png',
      badge: '/icons/icon-192.png',
      tag,
      renotify: true,
      vibrate: [200, 100, 200],
      data: { route, targetId }
    })
  );
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  const data = (event.notification && event.notification.data) || {};
  const route = String(data.route || 'dashboard');
  const targetId = String(data.targetId || '');
  const targetUrl = '/?pf_route=' + encodeURIComponent(route) + '&pf_target=' + encodeURIComponent(targetId);

  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((clients) => {
      for (const client of clients) {
        if (client.url && client.url.startsWith(self.location.origin) && 'focus' in client) {
          return client.focus().then(() => {
            client.postMessage({ type: 'pf-push-open', route, targetId });
          }).catch(() => {});
        }
      }
      if (self.clients.openWindow) {
        return self.clients.openWindow(targetUrl);
      }
      return undefined;
    })
  );
});
