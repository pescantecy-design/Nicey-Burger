-- 008: offline sync (Phase 9).
-- Sales made while the phone had no internet are saved here when it reconnects.
-- Unlike commit_sale, this never rejects a sale for stock or price. It saves the sale and flags it
-- for admin review. Stock cannot go below zero (products.stock check), so the part that could not
-- be covered is recorded in the flag reason and the admin adjusts stock afterwards.
-- Run once in Supabase -> SQL Editor.

alter table public.sales add column if not exists flagged     boolean not null default false;
alter table public.sales add column if not exists flag_reason text    not null default '';

-- sale_json now also returns the flag, so the app and the admin list can show it.
create or replace function public.sale_json(p_id text) returns jsonb
language sql stable security definer set search_path = '' as $$
  select jsonb_build_object(
    'id', s.id, 'number', s.number, 'cashierId', s.cashier_id, 'cashierName', s.cashier_name,
    'createdAt', s.created_at, 'subtotal', s.subtotal, 'discount', s.discount, 'total', s.total,
    'paymentMethod', s.payment_method, 'paymentMethodId', s.payment_method_id,
    'received', s.received, 'change', s.change_amount, 'reference', s.reference, 'status', s.status,
    'voidedAt', s.voided_at, 'voidedBy', s.voided_by, 'voidedByName', s.voided_by_name,
    'voidReason', s.void_reason, 'voidNote', s.void_note,
    'flagged', s.flagged, 'flagReason', s.flag_reason,
    'items', coalesce((select jsonb_agg(jsonb_build_object('productId', i.product_id, 'name', i.name,
                'qty', i.qty, 'price', i.price, 'cost', i.cost) order by i.id)
               from public.sale_items i where i.sale_id = s.id), '[]'::jsonb))
  from public.sales s where s.id = p_id $$;

create or replace function public.sync_offline_sale(
  p_sale_id text, p_lines jsonb, p_discount numeric, p_method_id text,
  p_received numeric, p_reference text, p_sold_at timestamptz)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := auth.uid(); v_is_admin boolean := public.is_admin();
  v_prof record; v_method record; v_existing record; v_line record; v_p record;
  v_qty int; v_cost numeric; v_price bigint; v_taken int; v_short int;
  v_sub bigint := 0; v_disc bigint; v_total bigint; v_recv bigint; v_d numeric := coalesce(p_discount, 0);
  v_now timestamptz := now(); v_when timestamptz; v_day date; v_n int; v_number text;
  v_items jsonb := '[]'::jsonb; v_flags text[] := '{}';
begin
  if not public.is_staff() then raise exception 'Not allowed' using errcode = '42501'; end if;
  if p_sale_id is null or char_length(p_sale_id) not between 8 and 64 then raise exception 'Invalid sale id.'; end if;

  -- The phone clock can be wrong; never record a sale in the future.
  v_when := least(coalesce(p_sold_at, v_now), v_now);

  -- Retry of a sale that already synced: return it, never create a second one.
  select cashier_id into v_existing from public.sales where id = p_sale_id;
  if found then
    if v_existing.cashier_id is distinct from v_uid and not v_is_admin then raise exception 'Not allowed' using errcode = '42501'; end if;
    return public.sale_json(p_sale_id) || jsonb_build_object('duplicate', true);
  end if;

  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then raise exception 'The cart is empty.'; end if;
  select full_name into v_prof from public.profiles where id = v_uid;

  for v_line in select l as j from jsonb_array_elements(p_lines) l order by l->>'productId' loop
    if jsonb_typeof(v_line.j->'qty') <> 'number' or (v_line.j->>'qty')::numeric <> trunc((v_line.j->>'qty')::numeric)
       or (v_line.j->>'qty')::numeric < 1 or (v_line.j->>'qty')::numeric > 1000000 then
      raise exception 'Invalid quantity.'; end if;
    v_qty := (v_line.j->>'qty')::int;
    if jsonb_typeof(v_line.j->'price') <> 'number' or (v_line.j->>'price')::numeric < 0 or (v_line.j->>'price')::numeric > 1000000 then
      raise exception 'Invalid price.'; end if;
    -- The price the customer was charged on the phone. Never the price in the table now.
    v_price := round((v_line.j->>'price')::numeric * 100)::bigint;

    select * into v_p from public.products where id = v_line.j->>'productId' for update;
    if not found then raise exception 'An item in this sale no longer exists.'; end if;

    if not v_p.active then v_flags := v_flags || ('inactive: ' || v_p.name); end if;
    if round(v_p.price * 100)::bigint <> v_price then v_flags := v_flags || ('price changed: ' || v_p.name); end if;

    -- Stock covers what it can. The rest is recorded in the flag, not as negative stock.
    v_taken := least(v_qty, greatest(v_p.stock, 0));
    v_short := v_qty - v_taken;
    if v_short > 0 then v_flags := v_flags || ('short by ' || v_short || ': ' || v_p.name); end if;

    select coalesce(cost, 0) into v_cost from public.product_costs where product_id = v_p.id;
    v_sub := v_sub + v_price * v_qty;
    v_items := v_items || jsonb_build_object('id', v_p.id, 'name', v_p.name, 'qty', v_qty,
                 'price', v_price::numeric / 100, 'cost', coalesce(v_cost, 0), 'before', v_p.stock, 'taken', v_taken);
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

  -- Receipt number from the day the sale was made, numbered at sync time.
  v_day := (v_when at time zone 'Asia/Manila')::date;
  insert into public.receipt_counters(day, n) values (v_day, 1)
    on conflict (day) do update set n = public.receipt_counters.n + 1 returning n into v_n;
  v_number := 'NB-' || to_char(v_day, 'YYYYMMDD') || '-' || lpad(v_n::text, 4, '0');

  perform set_config('app.skip_move_log', 'on', true);

  insert into public.sales(id, number, cashier_id, cashier_name, subtotal, discount, total, payment_method_id, payment_method,
                           received, change_amount, reference, status, created_at, flagged, flag_reason)
  values (p_sale_id, v_number, v_uid, v_prof.full_name, v_sub / 100.0, v_disc / 100.0, v_total / 100.0, v_method.id, v_method.name,
          v_recv / 100.0, (v_recv - v_total) / 100.0, left(coalesce(p_reference, ''), 60), 'completed', v_when,
          cardinality(v_flags) > 0, left(array_to_string(v_flags, '; '), 300));

  for v_line in select i as j from jsonb_array_elements(v_items) i loop
    insert into public.sale_items(sale_id, product_id, name, qty, price, cost)
    values (p_sale_id, v_line.j->>'id', v_line.j->>'name', (v_line.j->>'qty')::int, (v_line.j->>'price')::numeric, (v_line.j->>'cost')::numeric);
    update public.products set stock = stock - (v_line.j->>'taken')::int where id = v_line.j->>'id';
    if (v_line.j->>'taken')::int > 0 then
      insert into public.inventory_movements(product_id, product_name, type, change, qty_before, qty_after, reason, user_id, username)
      values (v_line.j->>'id', v_line.j->>'name', 'sale', -(v_line.j->>'taken')::int, (v_line.j->>'before')::int,
              (v_line.j->>'before')::int - (v_line.j->>'taken')::int, v_number, v_uid, (select username from public.profiles where id = v_uid));
    end if;
  end loop;

  insert into public.audit_logs(user_id, username, role, action, description)
  select v_uid, p.username, r.role::text, 'sale_complete',
         v_number || ' · ₱' || to_char(v_total / 100.0, 'FM999,999,990.00') || ' · ' || v_method.name
         || case when cardinality(v_flags) > 0 then ' · FLAGGED: ' || array_to_string(v_flags, '; ') else '' end
  from public.profiles p join public.user_roles r on r.user_id = p.id where p.id = v_uid;

  return public.sale_json(p_sale_id);
end $$;

revoke execute on function public.sync_offline_sale(text, jsonb, numeric, text, numeric, text, timestamptz) from public;
grant execute on function public.sync_offline_sale(text, jsonb, numeric, text, numeric, text, timestamptz) to authenticated;
