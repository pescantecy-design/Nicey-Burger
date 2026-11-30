/* Single Supabase client + auth service for NICEY BURGER POS.
   Everything that talks to Supabase goes through window.NBSupabase. */
(function () {
  'use strict';
  if (window.NBSupabase) return;                      // never initialise twice
  const cfg = window.NB_CONFIG || {};
  const NB = { ready: false, client: null, error: null };
  window.NBSupabase = NB;

  if (!cfg.SUPABASE_URL || !cfg.SUPABASE_PUBLISHABLE_KEY) { NB.error = 'Supabase is not configured.'; return; }
  if (!window.supabase || !window.supabase.createClient) { NB.error = 'Could not load the Supabase library. Check your internet connection.'; return; }

  const client = window.supabase.createClient(cfg.SUPABASE_URL, cfg.SUPABASE_PUBLISHABLE_KEY, {
    auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true, storageKey: 'nbpos.auth' }
  });
  NB.client = client;
  NB.ready = true;

  /* ---------- Errors ---------- */
  const isNetwork = (e) => !!e && (e.name === 'AuthRetryableFetchError' || e.status === 0 ||
    /failed to fetch|network|load failed|fetch/i.test(String(e.message || '')));
  const isExpired = (e) => !!e && (e.status === 401 || e.code === 'PGRST301' || /jwt expired/i.test(String(e.message || '')));
  function friendly(e) {
    if (isNetwork(e)) return 'No internet connection. Check your network and try again.';
    if (e && (e.code === 'invalid_credentials' || /invalid login/i.test(String(e.message || '')))) return 'Incorrect username or password.';
    if (e && (e.status === 429 || e.code === 'over_request_rate_limit')) return 'Too many attempts. Wait a minute and try again.';
    if (e && e.code === 'same_password') return 'Choose a password you have not used before.';
    if (e && e.code === 'weak_password') return 'That password is too weak. Use at least 8 characters.';
    return 'Something went wrong. Please try again.';
  }
  NB.isNetworkError = isNetwork;
  NB.friendlyError = friendly;

  /* ---------- Account (profile + trusted role) ---------- */
  let cache = null;                                    // { uid, acc, at }
  const TTL = 30000;

  async function getAccount(force) {
    const { data, error } = await client.auth.getSession();
    const session = data && data.session;
    if (error || !session) { cache = null; return { acc: null, reason: error ? 'expired' : 'none' }; }
    const uid = session.user.id;
    if (!force && cache && cache.uid === uid && Date.now() - cache.at < TTL) return { acc: cache.acc, reason: 'ok' };
    try {
      const [p, r] = await Promise.all([
        client.from('profiles').select('id,full_name,username,status').eq('id', uid).maybeSingle(),
        client.from('user_roles').select('role').eq('user_id', uid).maybeSingle()
      ]);
      const err = p.error || r.error;
      if (err) throw err;
      if (!p.data || !r.data || p.data.status !== 'active') { cache = null; return { acc: null, reason: 'invalid' }; }
      const acc = { id: p.data.id, role: r.data.role, fullName: p.data.full_name, username: p.data.username, status: p.data.status };
      cache = { uid: uid, acc: acc, at: Date.now() };
      return { acc: acc, reason: 'ok' };
    } catch (err) {
      if (isNetwork(err) && cache && cache.uid === uid) return { acc: cache.acc, reason: 'ok', offline: true };
      if (isExpired(err)) { cache = null; return { acc: null, reason: 'expired' }; }
      throw err;
    }
  }

  /* ---------- Auth ---------- */
  async function resolveEmail(identifier) {
    const { data, error } = await client.rpc('resolve_login', { p_identifier: String(identifier || '') });
    if (error) throw error;
    return data;
  }

  const auth = {
    getAccount: getAccount,

    // kind = 'admin' | 'cashier' (which login screen the person used)
    async signIn(kind, identifier, secret) {
      try {
        const email = await resolveEmail(identifier);
        const { error } = await client.auth.signInWithPassword({ email: email, password: secret });
        if (error) return { ok: false, message: friendly(error) };
        const r = await getAccount(true);
        if (!r.acc) { await client.auth.signOut(); return { ok: false, message: 'This account is inactive or not set up. Ask an admin.' }; }
        if (r.acc.role !== kind) {
          await client.auth.signOut();
          return { ok: false, message: kind === 'admin' ? 'This is a cashier account. Please use Cashier Login.' : 'This is an admin account. Please use Admin Login.' };
        }
        return { ok: true, acc: r.acc };
      } catch (err) { console.error(err); return { ok: false, message: friendly(err) }; }
    },

    async signOut() { cache = null; try { await client.auth.signOut(); } catch (e) { /* signing out must always work */ } },

    // Always answers the same way, so it cannot be used to find out which usernames exist.
    async requestPasswordReset(identifier) {
      try {
        const email = await resolveEmail(identifier);
        if (email && email.indexOf('@invalid.example') === -1) {
          const opts = cfg.RESET_REDIRECT_URL ? { redirectTo: cfg.RESET_REDIRECT_URL } : undefined;
          const { error } = await client.auth.resetPasswordForEmail(email, opts);
          if (error && isNetwork(error)) return { ok: false, message: friendly(error) };
        }
        return { ok: true };
      } catch (err) { return { ok: false, message: friendly(err) }; }
    },

    // Used on the password-recovery screen (after the person opened the emailed link).
    async setNewPassword(pw) {
      const { error } = await client.auth.updateUser({ password: pw });
      return error ? { ok: false, message: friendly(error) } : { ok: true };
    },

    // Verifies the current password, changes it, then signs this account out on every device.
    async changePassword(current, next) {
      try {
        const { data } = await client.auth.getSession();
        const email = data && data.session && data.session.user.email;
        if (!email) return { ok: false, message: 'Please sign in again.' };
        const chk = await client.auth.signInWithPassword({ email: email, password: current });
        if (chk.error) return { ok: false, field: 'cur', message: isNetwork(chk.error) ? friendly(chk.error) : 'Current password is incorrect.' };
        const { error } = await client.auth.updateUser({ password: next });
        if (error) return { ok: false, message: friendly(error) };
        cache = null;
        await client.auth.signOut({ scope: 'global' });
        return { ok: true };
      } catch (err) { return { ok: false, message: friendly(err) }; }
    },

    onChange(cb) {
      const { data } = client.auth.onAuthStateChange((event) => {
        if (event === 'SIGNED_OUT' || event === 'USER_UPDATED') cache = null;
        cb(event);
      });
      return () => data.subscription.unsubscribe();
    }
  };
  NB.auth = auth;

  // Server-side audit entry. The database records WHO from the session, so it cannot be spoofed.
  NB.logAudit = (action, description) => client.rpc('log_audit', { p_action: action, p_description: description || '' });
})();
