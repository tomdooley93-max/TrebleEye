// Service worker för Svanen Hockey Games (scope /svanen/). Dartappens sw.js i roten rör inte den här mappen.
// Sidan hämtas alltid från nätet först, så nya versioner når alla direkt. Utan nät används den sparade kopian.
const CACHE = "svanen-1";
const PAGE = "./";
const CORE = [PAGE, "./manifest.webmanifest", "./emblem.webp", "./apple-touch-icon.png", "./favicon-32.png", "./icon-192.png"];
const WAIT = 5000; // ms innan den sparade kopian visas när täckningen är för dålig

self.addEventListener("install", e => {
  self.skipWaiting();
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(CORE.map(u => new Request(u, { cache: "no-cache" })))));
});
self.addEventListener("activate", e => {
  e.waitUntil(caches.keys()
    .then(keys => Promise.all(keys.filter(k => k.startsWith("svanen-") && k !== CACHE).map(k => caches.delete(k))))
    .then(() => self.clients.claim()));
});

const root = new URL("./", self.location).pathname;

function page(e) {
  const saved = () => caches.open(CACHE).then(c => c.match(PAGE));
  const net = fetch(e.request.url, { cache: "no-cache" }).then(async r => {
    if (r.ok) { const copy = r.clone(); await caches.open(CACHE).then(c => c.put(PAGE, copy)).catch(() => {}); }
    return r;
  });
  e.waitUntil(net.catch(() => {}));
  const slow = new Promise(res => setTimeout(res, WAIT)).then(saved).then(hit => hit || net);
  return Promise.race([net.then(async r => r.ok ? r : (await saved()) || r), slow])
    .catch(async err => { const hit = await saved(); if (hit) return hit; throw err; });
}

// Visa sparad kopia direkt och hämta ny i bakgrunden till nästa gång
async function asset(e) {
  const c = await caches.open(CACHE), hit = await c.match(e.request);
  const net = fetch(e.request).then(async r => {
    if (r.ok || r.type === "opaque") await c.put(e.request, r.clone()).catch(() => {});
    return r;
  });
  if (!hit) return net;
  e.waitUntil(net.catch(() => {}));
  return hit;
}

self.addEventListener("fetch", e => {
  if (e.request.method !== "GET") return;
  const url = new URL(e.request.url);
  if (url.origin === self.location.origin) {
    if (url.pathname === root || url.pathname === root + "index.html") { e.respondWith(page(e)); return; }
    // Instruktionen sparas första gången den öppnas, men inte PDF:en
    if (url.pathname.startsWith(root + "instruktion/") && !url.pathname.endsWith(".pdf")) { e.respondWith(asset(e)); return; }
    if (CORE.some(u => u !== PAGE && url.pathname === root + u.slice(2))) e.respondWith(asset(e));
    return;
  }
  // Typsnitten. Resultat och inmatning (Supabase) går alltid direkt till nätet.
  if (/^fonts\.(googleapis|gstatic)\.com$/.test(url.hostname)) e.respondWith(asset(e));
});

// Valbara notiser: texten kommer färdig från supabase/functions/svanen-push
self.addEventListener("push", e => {
  let d = {};
  try { d = e.data.json(); } catch (x) {}
  e.waitUntil(self.registration.showNotification(d.title || "Svanen Hockey Games", {
    body: d.body || "", tag: d.tag, icon: "icon-192.png", badge: "icon-192.png", lang: "sv"
  }));
});
self.addEventListener("notificationclick", e => {
  e.notification.close();
  e.waitUntil(self.clients.matchAll({ type: "window", includeUncontrolled: true }).then(cs => {
    const c = cs.find(c => c.url.startsWith(self.registration.scope));
    return c ? c.focus() : self.clients.openWindow(self.registration.scope);
  }));
});
