-- 006 — Copy a NICEY BURGER backup file into the cloud (Phase 7).
--
-- Additive and all-or-nothing: the whole copy runs in one transaction. If any row fails or any
-- verification check does not match, nothing is written. Running it again with the same backup is
-- safe: rows that already exist (same id) are left alone and verified, never duplicated.
-- Users/accounts are NEVER copied (their password hashes stay on the phone; cashiers are re-created
-- through Auth, see README).

-- Maps an old id (usr_xxx) or a Supabase uid to a profile, or null if there is no match.
create or replace function public.resolve_profile(p_ref text) returns uuid
language sql stable security definer set search_path = '' as $$
  select p.id from public.profiles p
  where p.id::text = p_ref or p.legacy_id = p_ref
  limit 1 $$;
revoke execute on function public.resolve_profile(text) from public, anon, authenticated;

create or replace function public.import_backup(p_backup jsonb)
returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  v_uid       uuid := auth.uid();
  s           jsonb := coalesce(p_backup -> 'stores', '{}'::jsonb);
  cats        jsonb := coalesce(s -> 'categories', '[]'::jsonb);
  prods       jsonb := coalesce(s -> 'products', '[]'::jsonb);
  pms         jsonb := coalesce(s -> 'payment_methods', '[]'::jsonb);
  txs         jsonb := coalesce(s -> 'transactions', '[]'::jsonb);
  movs        jsonb := coalesce(s -> 'inventory_movements', '[]'::jsonb);
  auds        jsonb := coalesce(s -> 'audit_logs', '[]'::jsonb);
  setts       jsonb := coalesce(s -> 'business_settings', '[]'::jsonb);
  n_cats int := 0; n_prods int := 0; n_pms int := 0; n_tx int := 0; n_items int := 0;
  n_movs int := 0; n_audit int := 0; n_settings int := 0;
  v_got_n bigint; v_got_total numeric; v_exp_total numeric;
begin
  if not public.is_admin() then raise exception 'Not allowed' using errcode = '42501'; end if;
  if (p_backup ->> 'format') is distinct from 'nicey-burger-pos-backup' or (p_backup ->> 'version') is distinct from '1' then
    raise exception 'This file is not a backup this version of the app can copy.';
  end if;

  -- Stock rows come from the backup's own history. Skip the automatic 'initial' row the trigger would add.
  perform set_config('app.skip_move_log', 'on', true);

  -- 1. Categories
  insert into public.categories (id, name, icon, sort_order, created_at)
  select r->>'id', left(trim(r->>'name'), 40), nullif(r->>'icon', ''), coalesce((r->>'sortOrder')::int, 0),
         coalesce((r->>'createdAt')::timestamptz, now())
  from jsonb_array_elements(cats) r
  on conflict do nothing;
  get diagnostics n_cats = row_count;

  -- 2. Products (+ admin-only cost)
  insert into public.products (id, category_id, name, sku, price, stock, low_stock, description, image, active, created_at, updated_at)
  select r->>'id', r->>'categoryId', left(trim(r->>'name'), 60), nullif(trim(r->>'sku'), ''),
         round((r->>'price')::numeric, 2), (r->>'stock')::int, coalesce((r->>'lowStock')::int, 0),
         nullif(r->>'description', ''), nullif(r->>'image', ''), coalesce((r->>'active')::boolean, true),
         coalesce((r->>'createdAt')::timestamptz, now()), coalesce((r->>'updatedAt')::timestamptz, now())
  from jsonb_array_elements(prods) r
  on conflict do nothing;
  get diagnostics n_prods = row_count;

  insert into public.product_costs (product_id, cost)
  select r->>'id', round(coalesce((r->>'cost')::numeric, 0), 2)
  from jsonb_array_elements(prods) r
  where exists (select 1 from public.products p where p.id = r->>'id')
  on conflict (product_id) do nothing;

  -- 3. Payment methods
  insert into public.payment_methods (id, name, type, enabled, sort_order)
  select r->>'id', left(trim(r->>'name'), 20), r->>'type', coalesce((r->>'enabled')::boolean, true),
         coalesce((r->>'sortOrder')::int, 0)
  from jsonb_array_elements(pms) r
  on conflict do nothing;
  get diagnostics n_pms = row_count;

  -- 4. Shop settings (the only setting that moves; receipt numbering is derived from sales below)
  insert into public.business_settings (key, value)
  select 'shop', r - 'id' - 'updatedAt'
  from jsonb_array_elements(setts) r
  where r->>'id' = 'shop'
  on conflict (key) do update set value = excluded.value;
  get diagnostics n_settings = row_count;

  -- 5. Sales and their lines. Lines are written only for sales that were newly inserted,
  --    so a retry can never double them.
  with new_sales as (
    insert into public.sales (id, number, cashier_id, cashier_name, subtotal, discount, total,
                              payment_method_id, payment_method, received, change_amount, reference,
                              status, voided_at, voided_by, voided_by_name, void_reason, void_note,
                              created_at, updated_at)
    select r->>'id', r->>'number', public.resolve_profile(r->>'cashierId'), coalesce(r->>'cashierName', ''),
           round((r->>'subtotal')::numeric, 2), round(coalesce((r->>'discount')::numeric, 0), 2),
           round((r->>'total')::numeric, 2),
           (select m.id from public.payment_methods m where m.id = r->>'paymentMethodId'),
           coalesce(r->>'paymentMethod', ''), round(coalesce((r->>'received')::numeric, 0), 2),
           round(coalesce((r->>'change')::numeric, 0), 2), coalesce(r->>'reference', ''),
           coalesce(r->>'status', 'completed'), (r->>'voidedAt')::timestamptz, public.resolve_profile(r->>'voidedBy'),
           r->>'voidedByName', r->>'voidReason', r->>'voidNote',
           coalesce((r->>'createdAt')::timestamptz, now()), coalesce((r->>'createdAt')::timestamptz, now())
    from jsonb_array_elements(txs) r
    on conflict do nothing
    returning id
  ), new_items as (
    insert into public.sale_items (sale_id, product_id, name, qty, price, cost)
    select t->>'id',
           (select p.id from public.products p where p.id = i->>'productId'),
           coalesce(i->>'name', ''), (i->>'qty')::int, round((i->>'price')::numeric, 2),
           round(coalesce((i->>'cost')::numeric, 0), 2)
    from jsonb_array_elements(txs) t
    cross join lateral jsonb_array_elements(coalesce(t -> 'items', '[]'::jsonb)) i
    where t->>'id' in (select id from new_sales)
    returning 1
  )
  select (select count(*) from new_sales), (select count(*) from new_items) into n_tx, n_items;

  -- 6. Receipt numbering continues after the highest imported number per day, so the next sale
  --    can never reuse an imported receipt number.
  insert into public.receipt_counters (day, n)
  select to_date(substr(r->>'number', 4, 8), 'YYYYMMDD'), max(substr(r->>'number', 13, 4)::int)
  from jsonb_array_elements(txs) r
  where r->>'number' ~ '^NB-[0-9]{8}-[0-9]{4}$'
  group by 1
  on conflict (day) do update set n = greatest(public.receipt_counters.n, excluded.n);

  -- 7. Stock history
  insert into public.inventory_movements (id, product_id, product_name, type, change, qty_before, qty_after,
                                          reason, note, user_id, username, created_at)
  select r->>'id', (select p.id from public.products p where p.id = r->>'productId'),
         coalesce(r->>'productName', ''), r->>'type', (r->>'change')::int, (r->>'before')::int, (r->>'after')::int,
         left(coalesce(r->>'reason', ''), 60), left(coalesce(r->>'note', ''), 80),
         public.resolve_profile(r->>'userId'), coalesce(r->>'username', ''),
         coalesce((r->>'createdAt')::timestamptz, now())
  from jsonb_array_elements(movs) r
  on conflict (id) do nothing;
  get diagnostics n_movs = row_count;

  -- 8. Older audit history. Skip entries the server already has (same action, user, text, within 5 seconds).
  with src as (
    select coalesce((r->>'createdAt')::timestamptz, now()) as created_at, public.resolve_profile(r->>'userId') as uid,
           coalesce(r->>'username', '') as username, coalesce(r->>'role', '') as role,
           left(coalesce(r->>'action', 'import'), 40) as action, left(coalesce(r->>'description', ''), 300) as description
    from jsonb_array_elements(auds) r
  )
  insert into public.audit_logs (created_at, user_id, username, role, action, description)
  select src.created_at, src.uid, src.username, src.role, src.action, src.description
  from src
  where not exists (select 1 from public.audit_logs a
                    where a.action = src.action and a.username = src.username and a.description = src.description
                      and abs(extract(epoch from (a.created_at - src.created_at))) < 5);
  get diagnostics n_audit = row_count;

  -- 9. Verify before committing. Every backup record must exist, and the sales money must match.
  if (select count(*) from public.categories where id in (select r->>'id' from jsonb_array_elements(cats) r))
       <> jsonb_array_length(cats) then
    raise exception 'Verification failed: some categories did not copy. A category with the same name may already exist under another id.';
  end if;
  if (select count(*) from public.products where id in (select r->>'id' from jsonb_array_elements(prods) r))
       <> jsonb_array_length(prods) then
    raise exception 'Verification failed: some products did not copy. A product with the same name or SKU may already exist.';
  end if;
  if (select count(*) from public.payment_methods where id in (select r->>'id' from jsonb_array_elements(pms) r))
       <> jsonb_array_length(pms) then
    raise exception 'Verification failed: some payment methods did not copy.';
  end if;
  if (select count(*) from public.inventory_movements where id in (select r->>'id' from jsonb_array_elements(movs) r))
       <> jsonb_array_length(movs) then
    raise exception 'Verification failed: some stock movements did not copy.';
  end if;
  select count(*), coalesce(sum(total), 0) into v_got_n, v_got_total
    from public.sales where id in (select r->>'id' from jsonb_array_elements(txs) r);
  select coalesce(sum(round((r->>'total')::numeric, 2)), 0) into v_exp_total from jsonb_array_elements(txs) r;
  if v_got_n <> jsonb_array_length(txs) or v_got_total <> v_exp_total then
    raise exception 'Verification failed: sales did not all copy (% of % found; totals % vs %).',
      v_got_n, jsonb_array_length(txs), v_got_total, v_exp_total;
  end if;

  insert into public.audit_logs (user_id, username, role, action, description)
  select v_uid, p.username, r.role::text, 'backup_import',
         'Copied backup from ' || left(coalesce(p_backup ->> 'exportedAt', ''), 10) || ': '
           || jsonb_array_length(prods) || ' products, ' || jsonb_array_length(txs) || ' sales'
  from public.profiles p join public.user_roles r on r.user_id = p.id
  where p.id = v_uid;

  return jsonb_build_object(
    'received', jsonb_build_object('categories', jsonb_array_length(cats), 'products', jsonb_array_length(prods),
      'paymentMethods', jsonb_array_length(pms), 'sales', jsonb_array_length(txs),
      'movements', jsonb_array_length(movs), 'auditEntries', jsonb_array_length(auds)),
    'copied', jsonb_build_object('categories', n_cats, 'products', n_prods, 'paymentMethods', n_pms,
      'sales', n_tx, 'saleItems', n_items, 'movements', n_movs, 'auditEntries', n_audit, 'shopSettings', n_settings));
end $$;

revoke execute on function public.import_backup(jsonb) from public, anon;
grant  execute on function public.import_backup(jsonb) to authenticated;
