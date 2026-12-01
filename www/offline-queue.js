/* NICEY BURGER POS: offline sales queue (Phase 9).
   A sale made with no internet is saved on the phone (IndexedDB) and sent with sync_offline_sale
   when the connection comes back. An item is removed only after the server confirms it.
   Load after supabase-data.js. */
(function () {
  'use strict';
  if (window.NBOffline) return;
  const NB = {};
  window.NBOffline = NB;

  const DB_NAME = 'nb-offline', STORE = 'queue';
  let dbp = null;

  function db() {
    if (!dbp) dbp = new Promise((res, rej) => {
      const req = indexedDB.open(DB_NAME, 1);
      req.onupgradeneeded = () => req.result.createObjectStore(STORE, { keyPath: 'saleId' });
      req.onsuccess = () => res(req.result);
      req.onerror = () => rej(req.error);
    });
    return dbp;
  }

  const all = () => db().then((d) => new Promise((res, rej) => {
    const r = d.transaction(STORE).objectStore(STORE).getAll();
    r.onsuccess = () => res(r.result);
    r.onerror = () => rej(r.error);
  }));

  function write(fn) {
    return db().then((d) => new Promise((res, rej) => {
      const t = d.transaction(STORE, 'readwrite');
      fn(t.objectStore(STORE));
      t.oncomplete = () => res();
      t.onerror = () => rej(t.error);
      t.onabort = () => rej(t.error);
    }));
  }
  const put = (item) => write((s) => s.put(item));
  const del = (saleId) => write((s) => s.delete(saleId));

  /* Save a sale made offline. saleId is the same ID the POS already uses, so a later sync
     can never create the sale twice. */
  NB.enqueue = async (sale) => {
    const item = Object.assign({}, sale, { queuedAt: Date.now(), lastError: '' });
    await put(item);
    NB.notify();
    return item;
  };

  NB.list = async () => (await all()).sort((a, b) => (a.soldAt < b.soldAt ? -1 : 1));
  NB.count = async () => (await all()).length;

  // Shown on the receipt until the server gives the real number.
  NB.tempNumber = (saleId) => 'OFF-' + String(saleId).slice(-6).toUpperCase();

  let busy = false;
  NB.flush = async () => {
    const D = window.NBData;
    if (busy || !navigator.onLine || !D || !D.syncOfflineSale) return NB.status();
    busy = true;
    try {
      const items = await NB.list();
      for (const it of items) {
        try {
          await D.syncOfflineSale({
            saleId: it.saleId, lines: it.lines, discount: it.discount, methodId: it.methodId,
            received: it.received, reference: it.reference, soldAt: it.soldAt
          });
          await del(it.saleId);                      // removed only after the server confirms
        } catch (err) {
          if (err && err.code) {
            // The server refused this sale (for example, the cashier was deactivated).
            // Keep it in the queue and show the reason. Do not drop it.
            await put(Object.assign({}, it, { lastError: err.message || 'Could not sync.' }));
          } else {
            break;                                   // no connection again: try later
          }
        }
      }
    } catch (err) {
      console.error('Offline sync stopped:', err);
    } finally {
      busy = false;
      NB.notify();
    }
    return NB.status();
  };

  NB.status = async () => {
    const items = await NB.list().catch(() => []);
    return { pending: items.length, needsAdmin: items.filter((i) => i.lastError).length };
  };

  NB.notify = () => {
    NB.status().then((s) => { if (typeof NB.onChange === 'function') NB.onChange(s); });
  };

  window.addEventListener('online', () => NB.flush());
  setInterval(() => { NB.flush(); }, 30000);
  setTimeout(() => { NB.flush(); }, 5000);   // one try shortly after the app opens
})();
