/* NICEY BURGER POS: copies a backup file into Supabase (Phase 7).
   Additive only. It never deletes or edits anything stored on this phone.
   The server does the copy in one transaction (import_backup, migration 006), so it is all or nothing.
   Accounts (users) are never sent: their password hashes stay on the device. */
(function () {
  'use strict';
  if (window.NBMigrate) return;                       // never initialise twice
  const NBM = { busy: false };
  window.NBMigrate = NBM;

  const FLAG_KEY = 'nbpos.cloud-copy';                // set only after the server copy is verified
  const COPIED = ['categories', 'products', 'payment_methods', 'transactions', 'inventory_movements', 'audit_logs', 'business_settings'];
  const CHUNK = 200;                                   // keep .in() URLs short

  const isEmptyId = (r) => !r || typeof r !== 'object' || r.id === undefined || r.id === null || r.id === '';
  const num = (v) => typeof v === 'number' && isFinite(v);

  /* Checks the file on this device before anything is sent. Returns { error } or { plan }. */
  function inspect(text) {
    let obj;
    try { obj = JSON.parse(String(text).replace(/^\uFEFF/, '')); }
    catch (e) { return { error: 'That file is not valid JSON.' }; }
    if (!obj || obj.format !== 'nicey-burger-pos-backup') return { error: 'This file is not a NICEY BURGER POS backup.' };
    if (obj.version !== 1) return { error: 'This backup version cannot be copied by this app.' };
    const s = obj.stores;
    if (!s || typeof s !== 'object') return { error: 'This backup has no data.' };
    const list = (n) => (Array.isArray(s[n]) ? s[n] : []);
    for (const n of COPIED) {
      if (s[n] !== undefined && !Array.isArray(s[n])) return { error: 'This backup is damaged in "' + n + '".' };
      if (list(n).some(isEmptyId)) return { error: 'This backup is damaged in "' + n + '" (a record has no id).' };
    }
    const bad = list('products').find((p) => !num(p.price) || p.price <= 0 || !Number.isInteger(p.stock) || p.stock < 0);
    if (bad) return { error: 'Product "' + (bad.name || bad.id) + '" has a price or stock value the database will not accept.' };
    const badSale = list('transactions').find((t) => !num(t.total) || !num(t.subtotal) || typeof t.number !== 'string');
    if (badSale) return { error: 'Sale ' + (badSale.number || badSale.id) + ' is missing its total or receipt number.' };

    const stores = {};
    COPIED.forEach((n) => { stores[n] = list(n); });    // deliberately no 'users'
    const sales = stores.transactions;
    const plan = {
      payload: { format: obj.format, version: 1, exportedAt: obj.exportedAt || '', stores: stores },
      exportedAt: obj.exportedAt || '',
      counts: {
        categories: stores.categories.length, products: stores.products.length,
        paymentMethods: stores.payment_methods.length, sales: sales.length,
        movements: stores.inventory_movements.length, auditEntries: stores.audit_logs.length
      },
      totals: {
        productStock: stores.products.reduce((n, p) => n + p.stock, 0),
        salesTotal: Math.round(sales.reduce((n, t) => n + Math.round(t.total * 100), 0)) / 100
      },
      accountsSkipped: list('users').length
    };
    return { plan: plan };
  }

  /* Counts how many of these ids the server can now read as this admin. Chunked. */
  async function countOnServer(client, table, ids) {
    let total = 0;
    for (let i = 0; i < ids.length; i += CHUNK) {
      const part = ids.slice(i, i + CHUNK);
      const { count, error } = await client.from(table).select('id', { count: 'exact', head: true }).in('id', part);
      if (error) throw error;
      total += count || 0;
    }
    return total;
  }

  function status() {
    try { return JSON.parse(localStorage.getItem(FLAG_KEY)) || null; } catch (e) { return null; }
  }

  /* Main entry. confirmFn(title, message, okText) must resolve to true or false. */
  async function run(file, confirmFn) {
    if (NBM.busy) return { ok: false, message: 'A copy is already running.' };
    const NB = window.NBSupabase;
    if (!NB || !NB.ready) return { ok: false, message: 'Supabase is not connected. Check your internet connection and try again.' };
    NBM.busy = true;
    try {
      const r = await NB.auth.getAccount(true);
      if (!r.acc || r.acc.role !== 'admin') return { ok: false, message: 'Only an admin can copy data to the cloud.' };

      const text = await new Promise((res, rej) => {
        const fr = new FileReader();
        fr.onerror = () => rej(fr.error);
        fr.onload = () => res(String(fr.result));
        fr.readAsText(file);
      });
      const parsed = inspect(text);
      if (parsed.error) return { ok: false, message: parsed.error };
      const plan = parsed.plan;

      const ok = await confirmFn(
        'Copy to the cloud?',
        'Copies ' + plan.counts.products + ' products, ' + plan.counts.sales + ' sales and their stock history into Supabase. ' +
        'Nothing on this phone is changed or deleted. Accounts are not copied.' +
        (plan.accountsSkipped ? ' (' + plan.accountsSkipped + ' account(s) in the file were skipped.)' : ''),
        'Copy'
      );
      if (!ok) return { ok: false, message: 'Copy cancelled. Nothing was sent.' };

      // 1. The server copies everything in one transaction and verifies it before committing.
      const { data, error } = await NB.client.rpc('import_backup', { p_backup: plan.payload });
      if (error) {
        const msg = NB.isNetworkError && NB.isNetworkError(error) ? NB.friendlyError(error)
          : (error.message && error.message.indexOf('Verification failed') === 0 ? error.message : error.message || 'The copy failed.');
        return { ok: false, message: 'Nothing was copied. ' + msg };
      }

      // 2. Check again from this device, through the same read path the app will use.
      const ids = (n) => plan.payload.stores[n].map((r) => String(r.id));
      const seen = {
        products: await countOnServer(NB.client, 'products', ids('products')),
        sales: await countOnServer(NB.client, 'sales', ids('transactions'))
      };
      if (seen.products !== plan.counts.products || seen.sales !== plan.counts.sales) {
        return { ok: false, message: 'The copy finished but the cloud shows fewer records than the file (' +
          seen.products + '/' + plan.counts.products + ' products, ' + seen.sales + '/' + plan.counts.sales + ' sales). Do not switch over yet.' };
      }

      // 3. Only now is the copy recorded as complete. Local data is untouched either way.
      const record = { at: new Date().toISOString(), exportedAt: plan.exportedAt, copied: data.copied, received: data.received, totals: plan.totals };
      try { localStorage.setItem(FLAG_KEY, JSON.stringify(Object.assign({}, record, { copied: data.copied }))); } catch (e) { /* storage blocked: status just won't show */ }
      return { ok: true, report: record };
    } catch (err) {
      console.error(err);
      const NB2 = window.NBSupabase;
      return { ok: false, message: 'Nothing was copied. ' + (NB2 && NB2.friendlyError ? NB2.friendlyError(err) : 'Please try again.') };
    } finally {
      NBM.busy = false;
    }
  }

  NBM.inspect = inspect;
  NBM.run = run;
  NBM.status = status;
})();
