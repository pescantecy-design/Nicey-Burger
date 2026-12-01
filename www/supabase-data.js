/* NICEY BURGER POS: all database access for the app (Phase 6).
   Maps between the app's camelCase shapes and the snake_case tables.
   Money-changing actions call the database functions (commit_sale, void_sale, adjust_stock),
   which check permissions and stock on the server. RLS is the real permission check. */
(function () {
  'use strict';
  if (window.NBData) return;
  const D = {};
  window.NBData = D;

  /* ---------- Mapping (pure) ---------- */
  const toNum = (v) => (v === null || v === undefined || v === '' ? 0 : Number(v));
  const money = (v) => Math.round(Number(v || 0) * 100) / 100;

  D.fromCategory = (r) => ({ id: r.id, name: r.name, icon: r.icon || '', sortOrder: r.sort_order || 0, createdAt: r.created_at });
  D.toCategoryRow = (c) => ({ id: c.id, name: String(c.name || '').trim(), icon: c.icon || null, sort_order: c.sortOrder || 0 });

  D.fromProduct = (r, cost) => ({
    id: r.id, createdAt: r.created_at, name: r.name, sku: r.sku || '', categoryId: r.category_id,
    description: r.description || '', cost: toNum(cost), price: toNum(r.price), stock: r.stock || 0,
    lowStock: r.low_stock || 0, active: r.active !== false, image: r.image || '', updatedAt: r.updated_at
  });
  D.toProductRow = (p) => ({
    id: p.id, category_id: p.categoryId, name: String(p.name || '').trim(), sku: (p.sku || '').trim() || null,
    price: money(p.price), stock: Math.trunc(Number(p.stock) || 0), low_stock: Math.trunc(Number(p.lowStock) || 0),
    description: p.description || null, image: p.image || null, active: p.active !== false
  });

  D.fromSale = (r) => ({
    id: r.id, number: r.number, cashierId: r.cashier_id, cashierName: r.cashier_name, createdAt: r.created_at,
    items: (r.sale_items || []).slice().sort((a, b) => a.id - b.id).map((i) => ({
      productId: i.product_id, name: i.name, qty: i.qty, price: toNum(i.price), cost: toNum(i.cost)
    })),
    subtotal: toNum(r.subtotal), discount: toNum(r.discount), total: toNum(r.total),
    paymentMethod: r.payment_method, paymentMethodId: r.payment_method_id, received: toNum(r.received),
    change: toNum(r.change_amount), reference: r.reference || '', status: r.status,
    voidedAt: r.voided_at || null, voidedBy: r.voided_by || null, voidedByName: r.voided_by_name || null,
    voidReason: r.void_reason || null, voidNote: r.void_note || null
  });

  D.fromMovement = (r) => ({
    id: r.id, productId: r.product_id, productName: r.product_name, type: r.type, change: r.change,
    before: r.qty_before, after: r.qty_after, reason: r.reason || '', note: r.note || '',
    userId: r.user_id, username: r.username || '', createdAt: r.created_at
  });

  D.fromAudit = (r) => ({
    id: r.id, createdAt: r.created_at, userId: r.user_id, username: r.username || '', role: r.role || '',
    action: r.action, description: r.description || ''
  });

  D.fromPaymentMethod = (r) => ({ id: r.id, name: r.name, type: r.type, enabled: r.enabled !== false, sortOrder: r.sort_order || 0 });
  D.toPaymentMethodRow = (m) => ({ id: m.id, name: String(m.name || '').trim(), type: m.type, enabled: m.enabled !== false, sort_order: m.sortOrder || 0 });

  // A cashier's ID (CSH-001) is stored as cashier_code; the app calls it cashierId.
  D.fromUser = (r) => {
    const role = Array.isArray(r.user_roles) ? (r.user_roles[0] || {}).role : (r.user_roles || {}).role;
    return { id: r.id, role: role || 'cashier', fullName: r.full_name, username: r.username, status: r.status, cashierId: r.cashier_code || '' };
  };

  // Turns a database error into a message a person can read. Raw SQL text is never shown.
  D.friendlyError = (e) => {
    const NB = window.NBSupabase;
    if (NB && NB.isNetworkError && NB.isNetworkError(e)) return NB.friendlyError(e);
    const code = e && e.code;
    const msg = String((e && e.message) || '');
    if (code === '23505') {
      if (/categories_name_ci/.test(msg)) return 'A category with that name already exists.';
      if (/products_sku_ci/.test(msg)) return 'Another product already uses that SKU.';
      if (/products_name_ci/.test(msg)) return 'A product with that name already exists.';
      if (/payment_methods_name_ci/.test(msg)) return 'A payment method with that name already exists.';
      return 'That name or SKU is already in use.';
    }
    if (code === '23503') return 'This category still has products. Move or delete them first.';
    if (code === '23514') return 'One of the values is outside the allowed range. Check the form.';
    if (code === '42501') return 'You are not allowed to do that. Sign in again as an admin.';
    if (code === 'PGRST301' || (e && e.status === 401)) return 'Your session has expired. Please sign in again.';
    return msg && msg.length < 160 && !/[{};]/.test(msg) ? msg : 'Something went wrong. Please try again.';
  };

  function client() {
    const NB = window.NBSupabase;
    if (!NB || !NB.ready) throw new Error('Supabase is not connected. Check your internet connection.');
    return NB.client;
  }
  // Every call returns data or throws a friendly Error.
  const ok = (p) => p.then((res) => {
    if (res.error) throw Object.assign(new Error(D.friendlyError(res.error)), { code: res.error.code });
    return res.data;
  }, (e) => { throw new Error(D.friendlyError(e)); });

  /* ---------- Reads ---------- */
  D.listCategories = async () => (await ok(client().from('categories').select('*').order('sort_order').order('name'))).map(D.fromCategory);

  D.listProducts = async () => {
    const rows = await ok(client().from('products').select('*, product_costs(cost)').order('name'));
    return rows.map((r) => {
      const c = Array.isArray(r.product_costs) ? r.product_costs[0] : r.product_costs;
      return D.fromProduct(r, c ? c.cost : 0);
    });
  };

  D.getProduct = async (id) => {
    const r = await ok(client().from('products').select('*, product_costs(cost)').eq('id', id).maybeSingle());
    if (!r) return null;
    const c = Array.isArray(r.product_costs) ? r.product_costs[0] : r.product_costs;
    return D.fromProduct(r, c ? c.cost : 0);
  };

  D.listSales = async () => (await ok(client().from('sales')
    .select('*, sale_items(id, product_id, name, qty, price, cost)')
    .order('created_at', { ascending: false }).limit(5000))).map(D.fromSale);

  D.listMovements = async () => (await ok(client().from('inventory_movements').select('*')
    .order('created_at', { ascending: false }).limit(2000))).map(D.fromMovement);

  D.listAudit = async () => (await ok(client().from('audit_logs').select('*')
    .order('created_at', { ascending: false }).limit(1000))).map(D.fromAudit);

  D.listPaymentMethods = async () => (await ok(client().from('payment_methods').select('*')
    .order('sort_order').order('name'))).map(D.fromPaymentMethod);

  // Two plain queries, merged here. profiles and user_roles have no direct foreign key between them
  // (both point at auth.users), so an embedded join would be rejected by the database.
  D.listUsers = async () => {
    const profiles = await ok(client().from('profiles')
      .select('id, full_name, username, status, cashier_code').order('full_name'));
    const roles = await ok(client().from('user_roles').select('user_id, role'));
    const roleOf = {};
    roles.forEach((r) => { roleOf[r.user_id] = r.role; });
    return profiles.map((p) => D.fromUser(Object.assign({}, p, { user_roles: { role: roleOf[p.id] } })));
  };

  D.getShopRaw = async () => {
    const r = await ok(client().from('business_settings').select('value').eq('key', 'shop').maybeSingle());
    return r ? Object.assign({ id: 'shop' }, r.value || {}) : null;
  };

  /* ---------- Catalog writes (admin; RLS enforces it) ---------- */
  D.saveCategory = async (c) => {
    const row = D.toCategoryRow(c);
    await ok(client().from('categories').upsert(row, { onConflict: 'id' }).select());
    return row.id;
  };
  D.deleteCategory = async (id) => { await ok(client().from('categories').delete().eq('id', id)); };

  D.saveProduct = async (p) => {
    const row = D.toProductRow(p);
    await ok(client().from('products').upsert(row, { onConflict: 'id' }).select());
    await ok(client().from('product_costs').upsert(
      { product_id: row.id, cost: money(Math.max(0, Number(p.cost) || 0)) }, { onConflict: 'product_id' }).select());
    return row.id;
  };
  D.deleteProduct = async (id) => { await ok(client().from('products').delete().eq('id', id)); };

  D.seedCategoriesIfEmpty = async (defaults) => {
    const res = await client().from('categories').select('id', { count: 'exact', head: true });
    if (res.error) throw res.error;
    if (res.count > 0) return false;
    await ok(client().from('categories').insert(defaults.map(D.toCategoryRow)).select());
    return true;
  };

  /* ---------- Payment methods and shop settings (admin) ---------- */
  D.savePaymentMethod = async (m) => { await ok(client().from('payment_methods').upsert(D.toPaymentMethodRow(m), { onConflict: 'id' }).select()); };
  D.deletePaymentMethod = async (id) => { await ok(client().from('payment_methods').delete().eq('id', id)); };

  D.saveShop = async (r) => {
    const value = Object.assign({}, r);
    delete value.id; delete value.updatedAt;
    await ok(client().from('business_settings').upsert({ key: 'shop', value: value }, { onConflict: 'key' }).select());
  };

  /* ---------- Money and stock (server functions do the checks) ---------- */
  D.commitSale = async (o) => ok(client().rpc('commit_sale', {
    p_sale_id: o.saleId,
    p_lines: o.lines.map((l) => ({ productId: l.productId, qty: l.qty })),
    p_discount: o.discount || 0,
    p_method_id: o.methodId,
    p_received: o.received == null ? null : o.received,
    p_reference: o.reference || ''
  }));

  D.syncOfflineSale = async (o) => ok(client().rpc('sync_offline_sale', {
    p_sale_id: o.saleId,
    p_lines: o.lines.map((l) => ({ productId: l.productId, qty: l.qty, price: l.price })),
    p_discount: o.discount || 0,
    p_method_id: o.methodId,
    p_received: o.received == null ? null : o.received,
    p_reference: o.reference || '',
    p_sold_at: o.soldAt
  }));

  D.voidSale = async (o) => ok(client().rpc('void_sale', { p_sale_id: o.saleId, p_reason: o.reason, p_note: o.note || '' }));

  D.adjustStock = async (o) => ok(client().rpc('adjust_stock', {
    p_product_id: o.productId, p_mode: o.mode, p_qty: o.qty, p_reason: o.reason, p_note: o.note || ''
  }));

  /* ---------- Cashier accounts (Edge Function: service role runs on the server, never in the app) ---------- */
  // action: 'create' | 'update' | 'status' | 'resetPin'. The server checks that the caller is an active admin.
  D.manageCashier = async (body) => {
    let res;
    try {
      res = await client().functions.invoke('manage-cashier', { body: body });
    } catch (e) {
      throw new Error('Could not reach the cashier service. Check your internet connection and try again.');
    }
    if (res.error) throw new Error('Could not reach the cashier service. Check your internet connection and try again.');
    const data = res.data || {};
    if (data.ok !== true) throw new Error(data.error || 'Could not save this change. Try again.');
    return data;
  };
})();
