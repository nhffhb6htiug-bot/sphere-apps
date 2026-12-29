// Sphere PWA service worker v25 — launches Sphere Runner when the app is opened offline.
// Only static public assets may enter Cache Storage. In particular, Supabase
// responses and account data are never cached, even if proxied by this origin.
const CACHE = 'sphere-pastel-startup-v26';
const PRECACHE = ['/', '/manifest.json', '/icon-192.png', '/icon-512.png', '/favicon.png', '/offline-game.html', '/offline-game-pc.html',
  '/vendor/supabase-2.117.2.js', '/sphere-dark-theme.css', '/sphere-desktop.css'];
const STATIC_INFLIGHT = new Map();
const STATIC_ASSETS = /^\/(?:offline-game(?:-pc)?\.html|img\/[^?#]+|vendor\/supabase-2\.117\.2\.js|(?:icon|apple-touch-icon|notif-icon|notif-badge|favicon)[^/]*\.(?:png|webp|svg|ico)|sphere-(?:dark-theme|desktop)\.css|manifest\.json)$/i;
const CACHE_FIRST = /^\/(?:img\/[^?#]+\.(?:webp|png|jpe?g|svg)|vendor\/supabase-2\.117\.2\.js)$/i;
const PRIVATE_PREFIX = /^\/(?:sb(?:\/|$)|api(?:\/|$)|rest\/v1(?:\/|$)|auth\/v1(?:\/|$)|functions\/v1(?:\/|$)|storage\/v1(?:\/|$))/i;

self.addEventListener('install', (event) => {
  event.waitUntil(caches.open(CACHE).then((c) => c.addAll(PRECACHE)).then(() => self.skipWaiting()));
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
  if (url.origin !== self.location.origin || PRIVATE_PREFIX.test(url.pathname)) return;

  // Navigations: fresh-first. If the app shell cannot load because the device is offline,
  // launch the precached Sphere Runner instead. Never cache account-specific query parameters.
  if (req.mode === 'navigate') {
    const isAppPage = url.pathname === '/' || url.pathname === '/index.html';
    // Fetch fresh, and save a good copy of the app page (even if it arrives late).
    const network = fetch(req).then(async (res) => {
      if (res && res.ok && (isAppPage || url.pathname === '/offline-game.html')) {
        const copy = res.clone();
        const cachePath = isAppPage ? '/' : '/offline-game.html';
        event.waitUntil(caches.open(CACHE).then((c) => c.put(cachePath, copy)).catch(() => {}));
      }
      return res;
    });
    event.waitUntil(network.then(() => {}, () => {}));

    // Weak network: after 6 seconds open the saved app page instead of staying blank.
    // With no saved page, keep waiting for the network.
    let timer;
    const slow = new Promise((resolve) => {
      if (!isAppPage) return;
      timer = setTimeout(() => {
        caches.match('/').then((shell) => { if (shell) resolve(shell); }).catch(() => {});
      }, 6000);
    });

    event.respondWith(
      Promise.race([network, slow]).catch(() => {
        const fallback = url.pathname === '/offline-game-pc.html' ? '/offline-game-pc.html' : '/offline-game.html';
        return caches.match(fallback).then((game) => game || caches.match('/').then((shell) => shell || Response.error()));
      }).finally(() => clearTimeout(timer))
    );
    return;
  }

  // Skip ALL dynamic responses: user/financial data, admin endpoints, etc.
  // Unknown paths go directly to the network, without any Cache Storage write.
  if (!STATIC_ASSETS.test(url.pathname)) return;

  if (CACHE_FIRST.test(url.pathname)) {
    // Deduplicate simultaneous requests for the same public hashed asset.
    // All callers get a fresh Response clone; no authenticated data enters this map.
    event.respondWith((async () => {
      const cached = await caches.match(req);
      if (cached) return cached;
      const key = url.href;
      let pending = STATIC_INFLIGHT.get(key);
      if (!pending) {
        pending = (async () => {
          const res = await fetch(req);
          if (res && res.ok) {
            // Keep the in-flight promise until cache write is complete to close
            // the gap between the network response and a visible cache entry.
            await caches.open(CACHE).then((c) => c.put(req, res.clone())).catch(() => {});
          }
          return res;
        })();
        STATIC_INFLIGHT.set(key, pending);
        const current = pending;
        current.finally(() => {
          if (STATIC_INFLIGHT.get(key) === current) STATIC_INFLIGHT.delete(key);
        }).catch(() => {}); // avoid an unhandled rejection during an offline fetch
      }
      const res = await pending;
      return res && typeof res.clone === 'function' ? res.clone() : res;
    })());
    return;
  }

  // Unversioned CSS/manifest/icons: network first; cached fallback offline.
  event.respondWith(fetch(req).then((res) => {
    if (res && res.ok) {
      event.waitUntil(caches.open(CACHE).then((c) => c.put(req, res.clone())).catch(() => {}));
    }
    return res;
  }).catch(() => caches.match(req, { ignoreSearch: /\.css$/i.test(url.pathname) })
    .then((r) => r || Response.error())));
});

// Tapping a message notification opens (or focuses) Sphere
// Phone push (sent by the sphere-push function). If Sphere is on screen it shows the message itself.
const SPHERE_API = 'https://mljifvndqzmpwzpdsisb.supabase.co';
function sphereAck(d) {          // tells the sender's chat "delivered" (✓✓) — only with the receipt token from the server
  if (!d || !d.ack || !d.id) return Promise.resolve();
  return fetch(SPHERE_API + '/functions/v1/sphere-push', { method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ action: 'delivered', id: d.id, token: d.ack }) }).catch(() => {});
}
self.addEventListener('push', (event) => {
  let d = {};
  try { d = event.data ? event.data.json() : {}; } catch (e) { d = {}; }
  event.waitUntil((async () => {
    const ack = sphereAck(d);
    const wins = await self.clients.matchAll({ type: 'window', includeUncontrolled: true });
    const isTest = d.title === '🔔 Sphere test';
    if (!isTest && wins.some((c) => c.visibilityState === 'visible')) {
      wins.forEach((c) => c.postMessage({ type: 'sphere-push', data: { id: d.id, category: d.category } }));
      await ack; return;
    }
    const chatWith = d.category === 'messages' && /^[0-9a-f-]{36}$/i.test(String(d.sender_id || '')) ? String(d.sender_id) : '';
    await self.registration.showNotification(String(d.title || 'Sphere').slice(0, 80), {
      body: String(d.body || '').slice(0, 300), icon: '/notif-icon.png', badge: '/notif-badge.png',
      tag: String(d.tag || ('n-' + (d.id || Date.now()))), renotify: true, vibrate: [120, 60, 120],
      data: { chatWith, open: chatWith ? '' : 'notifications', id: d.id || null }
    });
    await ack;
  })());
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  const d = event.notification.data || {};
  const chatWith = /^[0-9a-f-]{36}$/i.test(String(d.chatWith || '')) ? String(d.chatWith) : '';
  const openList = !chatWith && d.open === 'notifications';
  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((list) => {
      for (const c of list) {
        if ('focus' in c) {
          if (chatWith) c.postMessage({ type: 'sphere-open-chat', chatWith });   // the open app jumps to that chat
          else if (openList) c.postMessage({ type: 'sphere-open-notifications' });
          return c.focus();
        }
      }
      return self.clients.openWindow(chatWith ? '/?chat=' + chatWith : openList ? '/?open=notifications' : '/');    // a new window opens it after login
    })
  );
});
