// NICEY BURGER POS: cashier accounts (add, edit, activate or deactivate, reset PIN).
// Runs on Supabase, where the secret key is available. The app never holds that key.
// Only an active admin can call it. The caller is identified from the signed token, never from the body.
import { createClient } from 'jsr:@supabase/supabase-js@2';

const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });

// Newer projects expose keys as JSON in SUPABASE_*_KEYS; older ones use a single string.
function pickKey(raw: string | undefined, fallback: string | undefined): string {
  if (raw) {
    try {
      const parsed = JSON.parse(raw);
      if (typeof parsed === 'string') return parsed;
      const first = Object.values(parsed).find((v) => typeof v === 'string' && v.length > 0);
      if (first) return String(first);
    } catch {
      return raw; // not JSON, so it is a plain key
    }
  }
  return fallback ?? '';
}

const EMAIL_DOMAIN = 'cashier.niceyburger.ph';
const USER_RE = /^[a-z0-9][a-z0-9._]{2,19}$/;
const NAME_OK = (n: string) => n.length >= 2 && n.length <= 60;
const PIN_OK = (p: string) => p.length >= 8 && p.length <= 72;
const BLOCKED = '876000h';   // about 100 years: a banned account cannot sign in

// deno-lint-ignore no-explicit-any
type Admin = any;

async function isCashier(admin: Admin, userId: string) {
  const { data } = await admin.from('user_roles').select('role').eq('user_id', userId).maybeSingle();
  return !!data && data.role === 'cashier';
}

async function usernameTaken(admin: Admin, username: string, exceptId?: string) {
  let q = admin.from('profiles').select('id').eq('username', username);
  if (exceptId) q = q.neq('id', exceptId);
  const { data } = await q.limit(1);
  return !!data && data.length > 0;
}

function cleanNameAndUser(b: Record<string, unknown>) {
  const fullName = String(b.fullName || '').trim().replace(/\s+/g, ' ');
  const username = String(b.username || '').trim().toLowerCase();
  if (!NAME_OK(fullName)) return { error: 'Enter a name of 2 to 60 characters.' };
  if (!USER_RE.test(username)) return { error: 'Use 3 to 20 letters, numbers, dots or underscores.' };
  return { fullName, username };
}

async function createCashier(admin: Admin, b: Record<string, unknown>) {
  const v = cleanNameAndUser(b);
  if (v.error) return { ok: false, error: v.error };
  const pin = String(b.pin || '');
  if (!PIN_OK(pin)) return { ok: false, error: 'Use 8 to 72 characters for the PIN.' };
  if (await usernameTaken(admin, v.username!)) return { ok: false, error: 'That username is already in use.' };

  const email = `${v.username}@${EMAIL_DOMAIN}`;
  const { data: created, error: aErr } = await admin.auth.admin.createUser({ email, password: pin, email_confirm: true });
  if (aErr || !created || !created.user) {
    if (aErr && (aErr.code === 'weak_password' || /weak|at least/i.test(String(aErr.message)))) {
      return { ok: false, error: 'Use at least 8 characters for the PIN.' };
    }
    const taken = aErr && /already|registered|exists/i.test(String(aErr.message));
    return { ok: false, error: taken ? 'That username is already in use.' : 'Could not create the account. Try again.' };
  }
  const id = created.user.id;

  // Next cashier ID: CSH-001, CSH-002 and so on.
  const { data: rows } = await admin.from('profiles').select('cashier_code').not('cashier_code', 'is', null);
  const nums = (rows || []).map((r: { cashier_code: string }) => /^CSH-(\d+)$/.exec(r.cashier_code)).filter(Boolean).map((m: RegExpExecArray) => Number(m[1]));
  const code = 'CSH-' + String((nums.length ? Math.max(...nums) : 0) + 1).padStart(3, '0');

  const { error: pErr } = await admin.from('profiles').insert({
    id, full_name: v.fullName, username: v.username, email, cashier_code: code, status: 'active',
  });
  const rErr = pErr ? null : (await admin.from('user_roles').insert({ user_id: id, role: 'cashier' })).error;
  if (pErr || rErr) {
    await admin.auth.admin.deleteUser(id);   // roll back so no half-made account is left behind
    return { ok: false, error: 'Could not create the cashier. Nothing was saved.' };
  }
  return { ok: true, id, cashierId: code };
}

async function updateCashier(admin: Admin, b: Record<string, unknown>) {
  const userId = String(b.userId || '');
  if (!(await isCashier(admin, userId))) return { ok: false, error: 'Cashier no longer exists.' };
  const v = cleanNameAndUser(b);
  if (v.error) return { ok: false, error: v.error };
  if (await usernameTaken(admin, v.username!, userId)) return { ok: false, error: 'That username is already in use.' };

  const { data: old } = await admin.from('profiles').select('email').eq('id', userId).maybeSingle();
  const email = `${v.username}@${EMAIL_DOMAIN}`;
  const { error: aErr } = await admin.auth.admin.updateUserById(userId, { email, email_confirm: true });
  if (aErr) return { ok: false, error: 'Could not update the account. Try a different username.' };

  const { error } = await admin.from('profiles').update({ full_name: v.fullName, username: v.username, email }).eq('id', userId);
  if (error) {
    if (old && old.email) await admin.auth.admin.updateUserById(userId, { email: old.email, email_confirm: true });
    return { ok: false, error: 'Could not save the changes. Nothing was saved.' };
  }
  return { ok: true };
}

async function setStatus(admin: Admin, callerId: string, b: Record<string, unknown>) {
  const userId = String(b.userId || '');
  const active = b.active === true;
  if (userId === callerId) return { ok: false, error: 'You cannot deactivate your own account.' };
  if (!(await isCashier(admin, userId))) return { ok: false, error: 'Cashier no longer exists.' };

  const { error } = await admin.from('profiles').update({ status: active ? 'active' : 'inactive' }).eq('id', userId);
  if (error) return { ok: false, error: 'Could not update this account. Try again.' };
  const { error: bErr } = await admin.auth.admin.updateUserById(userId, { ban_duration: active ? 'none' : BLOCKED });
  if (bErr) return { ok: false, error: 'Status saved, but the sign-in block did not update. Try again.' };
  return { ok: true };
}

async function resetPin(admin: Admin, b: Record<string, unknown>) {
  const userId = String(b.userId || '');
  const pin = String(b.pin || '');
  if (!(await isCashier(admin, userId))) return { ok: false, error: 'Cashier no longer exists.' };
  if (!PIN_OK(pin)) return { ok: false, error: 'Use 8 to 72 characters for the PIN.' };
  const { error } = await admin.auth.admin.updateUserById(userId, { password: pin });
  if (error && (error.code === 'weak_password' || /weak|at least/i.test(String(error.message)))) {
    return { ok: false, error: 'Use at least 8 characters for the PIN.' };
  }
  if (error) return { ok: false, error: 'Could not reset the PIN. Try again.' };
  return { ok: true };
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: CORS });
  if (req.method !== 'POST') return json({ ok: false, error: 'Use POST.' }, 405);
  try {
    const url = Deno.env.get('SUPABASE_URL')!;
    const anonKey = pickKey(Deno.env.get('SUPABASE_PUBLISHABLE_KEYS'), Deno.env.get('SUPABASE_ANON_KEY'));
    const serviceKey = pickKey(Deno.env.get('SUPABASE_SECRET_KEYS'), Deno.env.get('SUPABASE_SERVICE_ROLE_KEY'));
    if (!serviceKey) return json({ ok: false, error: 'The cashier service is not set up. Contact the developer.' }, 500);

    // 1. Who is calling? Taken from the signed token.
    const caller = createClient(url, anonKey, {
      global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } },
      auth: { persistSession: false },
    });
    const { data: me, error: meErr } = await caller.auth.getUser();
    if (meErr || !me || !me.user) return json({ ok: false, error: 'Please sign in again.' });
    const callerId = me.user.id;

    // 2. Admin check on the server, against user_roles and profiles.
    const admin = createClient(url, serviceKey, { auth: { persistSession: false, autoRefreshToken: false } });
    const { data: role } = await admin.from('user_roles').select('role').eq('user_id', callerId).maybeSingle();
    const { data: prof } = await admin.from('profiles').select('status').eq('id', callerId).maybeSingle();
    if (!role || role.role !== 'admin' || !prof || prof.status !== 'active') {
      return json({ ok: false, error: 'Only an active admin can do this.' });
    }

    const body = (await req.json().catch(() => ({}))) as Record<string, unknown>;
    switch (String(body.action || '')) {
      case 'create':   return json(await createCashier(admin, body));
      case 'update':   return json(await updateCashier(admin, body));
      case 'status':   return json(await setStatus(admin, callerId, body));
      case 'resetPin': return json(await resetPin(admin, body));
      default:         return json({ ok: false, error: 'Unknown action.' });
    }
  } catch (err) {
    console.error(err);
    return json({ ok: false, error: 'Something went wrong. Please try again.' }, 500);
  }
});
