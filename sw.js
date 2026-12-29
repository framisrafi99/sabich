// Membuat aplikasi bisa dipasang di HP dan tetap terbuka saat sinyal hilang.
// Hanya menyimpan tampilan. Data order, uang, dan pelanggan TIDAK pernah disimpan di sini.
const N='sabich-1',DASAR=['./','logo.png','qr.js','baca-qr.js','manifest.webmanifest','favicon.png','ikon-192.png'];
const LUAR=['cdn.jsdelivr.net','fonts.googleapis.com','fonts.gstatic.com'];
self.addEventListener('install',e=>e.waitUntil(caches.open(N).then(c=>c.addAll(DASAR.map(u=>new Request(u,{cache:'reload'})))).then(()=>self.skipWaiting())));
self.addEventListener('activate',e=>e.waitUntil(caches.keys().then(k=>Promise.all(k.filter(x=>x!==N).map(x=>caches.delete(x)))).then(()=>self.clients.claim())));
self.addEventListener('fetch',e=>{const r=e.request,u=new URL(r.url);if(r.method!=='GET')return;
 if(r.mode==='navigate'&&u.origin===location.origin){e.respondWith(fetch(new Request(u.origin+u.pathname,{cache:'no-store',credentials:'same-origin'})).then(x=>{if(x.ok){const s=x.clone();e.waitUntil(caches.open(N).then(c=>c.put('./',s)))}return x}).catch(()=>caches.match('./')));return}
 if(u.origin===location.origin&&!u.search){e.respondWith(fetch(r).then(x=>{if(x.ok){const s=x.clone();e.waitUntil(caches.open(N).then(c=>c.put(r,s)))}return x}).catch(()=>caches.match(r).then(x=>x||Response.error())));return}
 if(LUAR.includes(u.hostname))e.respondWith(caches.match(r).then(s=>s||fetch(r).then(x=>{if(x.ok||x.type==='opaque'){const y=x.clone();e.waitUntil(caches.open(N).then(c=>c.put(r,y)))}return x})));
});
