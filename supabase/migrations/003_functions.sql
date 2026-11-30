-- Server-side business operations. All SECURITY DEFINER with empty search_path and
-- explicit role checks inside. Money is validated in cents, like the existing JS.

-- Shape a sale exactly like the existing IndexedDB 'transactions' record (camelCase),
-- so receipts, reports and history code keeps working unchanged.
create or replace function public.sale_json(p_id text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', s.id, 'number', s.number, 'cashierId', s.cashier_id, 'cashierName', s.cashier_name,
    'createdAt', s.created_at, 'subtotal', s.subtotal, 'discount', s.discount, 'total', s.total,
    'paymentMethod', s.payment_method, 'paymentMethodId', s.payment_method_id,
    'received', s.received, 'change', s.change_amount, 'reference', s.reference, 'status', s.status,
    'voidedAt', s.voided_at, 'voidedBy', s.voided_by, 'voidedByName', s.voided_by_name,
    'voidReason', s.void_reason, 'voidNote', s.void_note,
    'items', coalesce((select jsonb_agg(jsonb_build_object('productId', i.product_id, 'name', i.name,
                'qty', i.qty, 'price', i.price, 'cost', i.cost) order by i.id)
               from public.sale_items i where i.sale_id = s.id), '[]'::jsonb))
  from public.sales s where s.id = p_id $$;
revoke execute on function public.sale_json(text) from public, anon, authenticated;

create or replace function public.log_audit(p_action text, p_description text default '') returns void
language plpgsql security definer set search_path = '' as $$
declare v_p record; v_role text;
begin
  if not public.is_staff() then raise exception 'Not allowed' using errcode = '42501'; end if;
  select p.username, r.role::text into v_p from public.profiles p join public.user_roles r on r.user_id = p.id where p.id = auth.uid();
  insert into public.audit_logs(user_id, username, role, action, description)
  values (auth.uid(), v_p.username, v_p.role, left(coalesce(p_action, ''), 40), left(coalesce(p_description, ''), 300));
end $$;

-- ---------- commit_sale ----------
create or replace function public.commit_sale(
  p_sale_id text, p_lines jsonb, p_discount numeric, p_method_id text, p_received numeric, p_reference text)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := auth.uid(); v_is_admin boolean := public.is_admin();
  v_prof record; v_method record; v_existing record; v_line record; v_p record;
  v_qty int; v_cost numeric; v_sub bigint := 0; v_disc bigint; v_total bigint; v_recv bigint;
  v_day date; v_n int; v_number text; v_now timestamptz := now(); v_items jsonb := '[]'::jsonb;
  v_ids text[]; v_d numeric := coalesce(p_discount, 0);
begin
  if not public.is_staff() then raise exception 'Not allowed' using errcode = '42501'; end if;
  if p_sale_id is null or char_length(p_sale_id) not between 8 and 64 then raise exception 'Invalid sale id.'; end if;

  -- Retry of a sale that already saved: return it, never create a second one.
  select cashier_id into v_existing from public.sales where id = p_sale_id;
  if found then
    if v_existing.cashier_id is distinct from v_uid and not v_is_admin then raise exception 'Not allowed' using errcode = '42501'; end if;
    return public.sale_json(p_sale_id) || jsonb_build_object('duplicate', true);
  end if;

  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then raise exception 'The cart is empty.'; end if;
  select array_agg(l->>'productId') into v_ids from jsonb_array_elements(p_lines) l;
  if (select count(distinct x) from unnest(v_ids) x) <> array_length(v_ids, 1) then raise exception 'Duplicate product in cart.'; end if;

  select full_name into v_prof from public.profiles where id = v_uid;

  -- Lock products in id order (no deadlocks between two cashiers), validate, price from STORED data.
  for v_line in select l as j from jsonb_array_elements(p_lines) l order by l->>'productId' loop
    if jsonb_typeof(v_line.j->'qty') <> 'number' or (v_line.j->>'qty')::numeric <> trunc((v_line.j->>'qty')::numeric)
       or (v_line.j->>'qty')::numeric < 1 or (v_line.j->>'qty')::numeric > 1000000 then
      raise exception 'Invalid quantity.'; end if;
    v_qty := (v_line.j->>'qty')::int;
    select * into v_p from public.products where id = v_line.j->>'productId' for update;
    if not found then raise exception 'An item is no longer available.'; end if;
    if not v_p.active then raise exception '% is no longer available.', v_p.name; end if;
    if v_qty > v_p.stock then
      raise exception '%', case when v_p.stock > 0 then 'Only ' || v_p.stock || ' of ' || v_p.name || ' left.' else v_p.name || ' is sold out.' end;
    end if;
    select coalesce(cost, 0) into v_cost from public.product_costs where product_id = v_p.id;
    v_sub := v_sub + round(v_p.price * 100)::bigint * v_qty;
    v_items := v_items || jsonb_build_object('id', v_p.id, 'name', v_p.name, 'qty', v_qty, 'price', v_p.price, 'cost', coalesce(v_cost, 0), 'before', v_p.stock);
  end loop;

  v_disc := round(v_d * 100)::bigint;
  if v_d < 0 or abs(v_d * 100 - v_disc) > 0.000001 or v_disc > v_sub then raise exception 'Discount must be between 0 and the subtotal.'; end if;
  if v_disc > 0 and not v_is_admin then raise exception 'Only an admin can apply a discount.'; end if;
  v_total := v_sub - v_disc;

  select * into v_method from public.payment_methods where id = p_method_id and enabled;
  if not found then raise exception 'Choose a payment method.'; end if;
  if v_method.type = 'cash' then
    if p_received is null or p_received < 0 or p_received > 10000000 or abs(p_received * 100 - round(p_received * 100)) > 0.000001 then
      raise exception 'Enter the amount received.'; end if;
    v_recv := round(p_received * 100)::bigint;
    if v_recv < v_total then raise exception 'Short by %.', to_char((v_total - v_recv) / 100.0, 'FM999999990.00'); end if;
  else v_recv := v_total; end if;

  v_day := (v_now at time zone 'Asia/Manila')::date;
  insert into public.receipt_counters(day, n) values (v_day, 1)
    on conflict (day) do update set n = public.receipt_counters.n + 1 returning n into v_n;
  v_number := 'NB-' || to_char(v_day, 'YYYYMMDD') || '-' || lpad(v_n::text, 4, '0');

  perform set_config('app.skip_move_log', 'on', true);   -- we write richer movements below

  insert into public.sales(id, number, cashier_id, cashier_name, subtotal, discount, total, payment_method_id, payment_method,
                           received, change_amount, reference, status, created_at)
  values (p_sale_id, v_number, v_uid, v_prof.full_name, v_sub / 100.0, v_disc / 100.0, v_total / 100.0, v_method.id, v_method.name,
          v_recv / 100.0, (v_recv - v_total) / 100.0, left(coalesce(p_reference, ''), 60), 'completed', v_now);

  for v_line in select i as j from jsonb_array_elements(v_items) i loop
    insert into public.sale_items(sale_id, product_id, name, qty, price, cost)
    values (p_sale_id, v_line.j->>'id', v_line.j->>'name', (v_line.j->>'qty')::int, (v_line.j->>'price')::numeric, (v_line.j->>'cost')::numeric);
    update public.products set stock = stock - (v_line.j->>'qty')::int where id = v_line.j->>'id';
    insert into public.inventory_movements(product_id, product_name, type, change, qty_before, qty_after, reason, user_id, username)
    values (v_line.j->>'id', v_line.j->>'name', 'sale', -(v_line.j->>'qty')::int, (v_line.j->>'before')::int,
            (v_line.j->>'before')::int - (v_line.j->>'qty')::int, v_number, v_uid, (select username from public.profiles where id = v_uid));
  end loop;

  insert into public.audit_logs(user_id, username, role, action, description)
  select v_uid, p.username, r.role::text, 'sale_complete',
         v_number || ' · ₱' || to_char(v_total / 100.0, 'FM999,999,990.00') || ' · ' || v_method.name
  from public.profiles p join public.user_roles r on r.user_id = p.id where p.id = v_uid;

  return public.sale_json(p_sale_id);
end $$;

-- ---------- void_sale (admin only) ----------
create or replace function public.void_sale(p_sale_id text, p_reason text, p_note text default '')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_s record; v_i record; v_p record; v_restored int := 0; v_user text; v_name text;
begin
  if not public.is_admin() then raise exception 'Not allowed' using errcode = '42501'; end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'Choose a reason.'; end if;
  select * into v_s from public.sales where id = p_sale_id for update;
  if not found then raise exception 'This sale no longer exists.'; end if;
  if v_s.status <> 'completed' then raise exception 'This sale is already voided.'; end if;
  select username, full_name into v_user, v_name from public.profiles where id = auth.uid();

  perform set_config('app.skip_move_log', 'on', true);
  for v_i in select * from public.sale_items where sale_id = p_sale_id and product_id is not null order by product_id loop
    select * into v_p from public.products where id = v_i.product_id for update;
    if found then
      update public.products set stock = stock + v_i.qty where id = v_p.id;
      insert into public.inventory_movements(product_id, product_name, type, change, qty_before, qty_after, reason, note, user_id, username)
      values (v_p.id, v_p.name, 'void', v_i.qty, v_p.stock, v_p.stock + v_i.qty, v_s.number,
              left(p_reason || case when coalesce(p_note, '') <> '' then ' · ' || p_note else '' end, 120), auth.uid(), v_user);
      v_restored := v_restored + 1;
    end if;
  end loop;
  update public.sales set status = 'voided', voided_at = now(), voided_by = auth.uid(), voided_by_name = v_name,
         void_reason = left(p_reason, 60), void_note = left(coalesce(p_note, ''), 80) where id = p_sale_id;
  insert into public.audit_logs(user_id, username, role, action, description)
  values (auth.uid(), v_user, 'admin', 'transaction_void', v_s.number || ' · ' || p_reason);
  return jsonb_build_object('number', v_s.number, 'restored', v_restored);
end $$;

-- ---------- adjust_stock (admin only) — mirrors computeAdjustment() ----------
create or replace function public.adjust_stock(p_product_id text, p_mode text, p_qty integer, p_reason text, p_note text default '')
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_p record; v_after int; v_user text;
begin
  if not public.is_admin() then raise exception 'Not allowed' using errcode = '42501'; end if;
  if p_mode not in ('add', 'reduce', 'set') then raise exception 'Choose what to do with the stock.'; end if;
  if p_qty is null or p_qty < 0 or p_qty > 1000000 then raise exception 'Enter a whole number, 0 or more.'; end if;
  if p_mode <> 'set' and p_qty = 0 then raise exception 'Enter a quantity above 0.'; end if;
  if coalesce(trim(p_reason), '') = '' then raise exception 'Choose a reason.'; end if;
  select * into v_p from public.products where id = p_product_id for update;
  if not found then raise exception 'This product no longer exists.'; end if;
  v_after := case p_mode when 'add' then v_p.stock + p_qty when 'reduce' then v_p.stock - p_qty else p_qty end;
  if v_after < 0 then raise exception 'Only % in stock. You cannot reduce below 0.', v_p.stock; end if;
  if v_after > 1000000 then raise exception 'That is too many units.'; end if;
  if v_after = v_p.stock then raise exception 'This does not change the stock.'; end if;
  select username into v_user from public.profiles where id = auth.uid();
  perform set_config('app.skip_move_log', 'on', true);
  update public.products set stock = v_after where id = v_p.id;
  insert into public.inventory_movements(product_id, product_name, type, change, qty_before, qty_after, reason, note, user_id, username)
  values (v_p.id, v_p.name, p_mode, v_after - v_p.stock, v_p.stock, v_after, left(p_reason, 60), left(coalesce(p_note, ''), 80), auth.uid(), v_user);
  insert into public.audit_logs(user_id, username, role, action, description)
  values (auth.uid(), v_user, 'admin', 'inventory_adjust', v_p.name || ': stock ' || v_p.stock || ' to ' || v_after || ' (' || p_mode || ', ' || p_reason || ')');
  return jsonb_build_object('before', v_p.stock, 'after', v_after, 'change', v_after - v_p.stock);
end $$;

-- ---------- login helper (callable before sign-in) ----------
-- Turns "maria" / "CSH-001" / "admin@niceyburger.ph" into the Auth email. Unknown input returns a decoy
-- address, so the response shape never reveals whether an account exists.
create or replace function public.resolve_login(p_identifier text) returns text
language plpgsql stable security definer set search_path = '' as $$
declare v_id text := lower(trim(coalesce(p_identifier, ''))); v_email text;
begin
  select u.email into v_email from public.profiles p join auth.users u on u.id = p.id
  where p.username = v_id or lower(p.email) = v_id or lower(p.cashier_code) = v_id limit 1;
  return coalesce(v_email, 'no-such-user@invalid.example');
end $$;

revoke execute on function public.log_audit(text, text), public.commit_sale(text, jsonb, numeric, text, numeric, text),
  public.void_sale(text, text, text), public.adjust_stock(text, text, integer, text, text), public.resolve_login(text) from public;
grant execute on function public.log_audit(text, text), public.commit_sale(text, jsonb, numeric, text, numeric, text),
  public.void_sale(text, text, text), public.adjust_stock(text, text, integer, text, text) to authenticated;
grant execute on function public.resolve_login(text) to anon, authenticated;

-- ---------- starter data ----------
insert into public.payment_methods(id, name, type, enabled, sort_order) values
  ('cash', 'Cash', 'cash', true, 0), ('gcash', 'GCash', 'digital', true, 1) on conflict do nothing;
insert into public.business_settings(key, value) values
  ('shop', '{"name":"NICEY BURGER","tagline":"","address":"","contact":"","footer":"Thank you!"}') on conflict do nothing;
