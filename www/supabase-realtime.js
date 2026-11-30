/* NICEY BURGER POS: live updates between devices (Phase 8).
   Listens for changes on the tables the app shows and reports which tables changed.
   Row Level Security also applies to these events: each user only receives rows they may read. */
(function () {
  'use strict';
  if (window.NBRealtime) return;                       // never initialise twice
  const R = {};
  window.NBRealtime = R;

  const TABLES = ['products', 'categories', 'payment_methods', 'business_settings', 'sales'];
  const DEBOUNCE_MS = 400;                              // a burst of changes becomes one refresh
  const SEEN_MAX = 200;

  let client = null, channel = null, handler = null, timer = null;
  let pending = new Set(), seen = [], seenSet = new Set();

  function flush() {
    timer = null;
    const tables = Array.from(pending);
    pending.clear();
    if (tables.length && handler) {
      try { handler(tables); } catch (e) { console.warn('Live update failed:', e); }
    }
  }

  // Returns false for an event that was already handled (the same change delivered twice).
  R.onRow = (table, payload) => {
    if (payload && payload.commit_timestamp) {
      const n = payload.new || {}, o = payload.old || {};
      const key = [table, payload.eventType, payload.commit_timestamp, n.id || o.id || ''].join('|');
      if (seenSet.has(key)) return false;
      seenSet.add(key);
      seen.push(key);
      if (seen.length > SEEN_MAX) seenSet.delete(seen.shift());
    }
    pending.add(table);
    clearTimeout(timer);
    timer = setTimeout(flush, DEBOUNCE_MS);
    return true;
  };

  // fn(tablesThatChanged) runs once per quiet moment, not once per row.
  R.start = (fn) => {
    R.stop();
    const NB = window.NBSupabase;
    if (!NB || !NB.ready || !NB.client) return false;
    client = NB.client;
    handler = fn;
    channel = client.channel('nb-live');
    TABLES.forEach((t) => {
      channel.on('postgres_changes', { event: '*', schema: 'public', table: t }, (p) => R.onRow(t, p));
    });
    channel.subscribe((status) => {
      if (status === 'CHANNEL_ERROR' || status === 'TIMED_OUT') console.warn('Live updates unavailable:', status);
    });
    return true;
  };

  R.stop = () => {
    clearTimeout(timer);
    timer = null;
    pending.clear();
    if (channel && client) { try { client.removeChannel(channel); } catch (e) { /* already gone */ } }
    channel = null;
    handler = null;
    seen = [];
    seenSet = new Set();
  };

  R.TABLES = TABLES;
})();
