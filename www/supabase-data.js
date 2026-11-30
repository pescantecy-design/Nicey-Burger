/* NICEY BURGER POS: catalog data access (Phase 6a: categories and products).
   The app keeps its camelCase shape; this module maps to and from the snake_case tables.
   All database access goes through this file. The database (RLS) is the real permission check. */
(function () {
  'use strict';
  if (window.NBData) return;                          // never initialise twice
  const D = {};
  window.NBData = D;

  /* ---------- Mapping (pure, unit-tested) ---------- */
  const toNum = (v) => (v === null || v === undefined || v === '' ? 0 : Number(v));

  D.fromCategory = (r) => ({
    id: r.id, name: r.name, icon: r.icon || '', sortOrder: r.sort_order || 0, createdAt: r.created_at
  });

  D.toCategoryRow = (c) => ({
    id: c.id, name: String(c.name || '').trim(), icon: c.icon || null, sort_order: c.sortOrder || 0
  });

  // The product's cost lives in product_costs, so it is passed in separately.
  D.fromProduct = (r, cost) => ({
    id: r.id, createdAt: r.created_at, name: r.name, sku: r.sku || '', categoryId: r.category_id,
    description: r.description || '', cost: toNum(cost), price: toNum(r.price), stock: r.stock || 0,
    lowStock: r.low_stock || 0, active: r.active !== false, image: r.image || '', updatedAt: r.updated_at
  });

  D.toProductRow = (p) => ({
    id: p.id, category_id: p.categoryId, name: String(p.name || '').trim(), sku: (p.sku || '').trim() || null,
    price: Math.round(Number(p.price) * 100) / 100, stock: Math.trunc(Number(p.stock) || 0),
    low_stock: Math.trunc(Number(p.lowStock) || 0), description: p.description || null,
    image: p.image || null, active: p.active !== false
  });

  // Turns a database error into a message a cashier can read. Never shows raw SQL text.
  D.friendlyError = (e) => {
    const NB = window.NBSupabase;
    if (NB && NB.isNetworkError && NB.isNetworkError(e)) return NB.friendlyError(e);
    const code = e && e.code;
    const msg = String((e && e.message) || '');
    if (code === '23505') {
      if (/categories_name_ci/.test(msg)) return 'A category with that name already exists.';
      if (/products_sku_ci/.test(msg)) return 'Another product already uses that SKU.';
      if (/products_name_ci/.test(msg)) return 'A product with that name already exists.';
      return 'That name or SKU is already in use.';
    }
    if (code === '23503') return 'This category still has products. Move or delete them first.';
    if (code === '23514') return 'One of the values is outside the allowed range. Check the form.';
    if (code === '42501') return 'You are not allowed to do that. Sign in again as an admin.';
    if (code === 'PGRST301' || (e && e.status === 401)) return 'Your session has expired. Please sign in again.';
    return msg && msg.length < 140 && !/[{};]/.test(msg) ? msg : 'Something went wrong. Please try again.';
  };

  /* ---------- Reads ---------- */
  function client() {
    const NB = window.NBSupabase;
    if (!NB || !NB.ready) throw new Error('Supabase is not connected. Check your internet connection.');
    return NB.client;
  }

  D.listCategories = async () => {
    const { data, error } = await client().from('categories').select('*').order('sort_order').order('name');
    if (error) throw error;
    return data.map(D.fromCategory);
  };

  D.listProducts = async () => {
    const { data, error } = await client().from('products')
      .select('*, product_costs(cost)').order('name');
    if (error) throw error;
    return data.map((r) => {
      const c = Array.isArray(r.product_costs) ? r.product_costs[0] : r.product_costs;
      return D.fromProduct(r, c ? c.cost : 0);
    });
  };

  /* ---------- Writes (each one is a single row change; RLS allows admins only) ---------- */
  D.saveCategory = async (c) => {
    const row = D.toCategoryRow(c);
    const { error } = await client().from('categories').upsert(row, { onConflict: 'id' });
    if (error) throw error;
    return row.id;
  };

  D.deleteCategory = async (id) => {
    const { error } = await client().from('categories').delete().eq('id', id);
    if (error) throw error;
  };

  D.saveProduct = async (p) => {
    const row = D.toProductRow(p);
    const { error } = await client().from('products').upsert(row, { onConflict: 'id' });
    if (error) throw error;
    const { error: cErr } = await client().from('product_costs')
      .upsert({ product_id: row.id, cost: Math.round(Math.max(0, Number(p.cost) || 0) * 100) / 100 }, { onConflict: 'product_id' });
    if (cErr) throw cErr;
    return row.id;
  };

  D.deleteProduct = async (id) => {
    const { error } = await client().from('products').delete().eq('id', id);
    if (error) throw error;
  };

  // Used only when the cloud has no categories at all (first run on a fresh project).
  D.seedCategoriesIfEmpty = async (defaults) => {
    const { count, error } = await client().from('categories').select('id', { count: 'exact', head: true });
    if (error) throw error;
    if (count > 0) return false;
    const { error: insErr } = await client().from('categories').insert(defaults.map(D.toCategoryRow));
    if (insErr) throw insErr;
    return true;
  };
})();
