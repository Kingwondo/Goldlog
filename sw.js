const C='goldnote-v8',F=['./','./index.html','./manifest.webmanifest','./supabase.js','./config.js','./cloud.js','./icons/icon-192.png','./icons/icon-512.png','./img/ring.webp','./img/necklace.webp','./img/earring.webp','./img/bracelet.webp','./img/pendant.webp','./img/couple.webp','./img/scrap.webp','./img/bar.webp'];
self.addEventListener('install',e=>{e.waitUntil(caches.open(C).then(c=>c.addAll(F)).then(()=>self.skipWaiting()))});
self.addEventListener('activate',e=>{e.waitUntil(caches.keys().then(k=>Promise.all(k.filter(x=>x.startsWith('goldnote-')&&x!==C).map(x=>caches.delete(x)))).then(()=>self.clients.claim()))});
self.addEventListener('fetch',e=>{if(e.request.method!=='GET')return;const u=new URL(e.request.url);if(u.origin!==location.origin)return;
 e.respondWith(fetch(e.request).then(r=>{const cp=r.clone();caches.open(C).then(c=>c.put(e.request,cp));return r}).catch(()=>caches.match(e.request).then(r=>r||caches.match('./index.html'))))});
