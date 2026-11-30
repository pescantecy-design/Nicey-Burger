-- NICEY BURGER POS — Supabase schema (one business). Run files 001 -> 002 -> 003 in order.
-- IDs are TEXT so existing IndexedDB ids (prd_xxx, cat_x, mov_xxx, sale ids) migrate unchanged.

create type public.app_role as enum ('admin', 'cashier');

create or replace function public.set_updated_at() returns trigger
language plpgsql set search_path = '' as $$
begin new.updated_at = now(); return new; end $$;

create or replace function public.new_id(prefix text) returns text
language sql volatile set search_path = '' as $$
  select prefix || substr(replace(gen_random_uuid()::text, '-', ''), 1, 12) $$;

-- ---------- Accounts ----------
create table public.profiles (
  id           uuid primary key references auth.users(id) on delete cascade,
  legacy_id    text unique,                         -- old 'usr_xxx' id
  full_name    text not null check (char_length(full_name) between 2 and 60),
  username     text not null unique check (username = lower(username) and username ~ '^[a-z0-9._-]{3,30}$'),
  email        text,
  cashier_code text unique,                         -- CSH-001 (cashiers only)
  status       text not null default 'active' check (status in ('active','inactive')),
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

-- Roles live ONLY here. No client write policy exists, so nobody can promote themselves.
create table public.user_roles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  role    public.app_role not null
);

create or replace function public.is_staff() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.user_roles r join public.profiles p on p.id = r.user_id
                 where r.user_id = auth.uid() and p.status = 'active') $$;

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.user_roles r join public.profiles p on p.id = r.user_id
                 where r.user_id = auth.uid() and r.role = 'admin' and p.status = 'active') $$;

-- ---------- Catalog ----------
create table public.categories (
  id         text primary key default public.new_id('cat_'),
  name       text not null check (char_length(name) between 1 and 40),
  icon       text,
  sort_order int  not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index categories_name_ci on public.categories (lower(name));

create table public.products (
  id          text primary key default public.new_id('prd_'),
  category_id text not null references public.categories(id) on delete restrict,
  name        text not null check (char_length(name) between 2 and 60),
  sku         text check (char_length(sku) <= 40),
  price       numeric(12,2) not null check (price > 0 and price <= 1000000),
  stock       integer not null default 0 check (stock >= 0 and stock <= 1000000),
  low_stock   integer not null default 0 check (low_stock >= 0),
  description text check (char_length(description) <= 300),
  image       text,                                  -- data URL today; move to Storage later
  active      boolean not null default true,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create unique index products_name_ci on public.products (lower(name));
create unique index products_sku_ci  on public.products (lower(sku)) where sku is not null and sku <> '';
create index products_category_idx on public.products (category_id);

-- Cost is admin-only, so cashiers can read products but never see margins.
create table public.product_costs (
  product_id text primary key references public.products(id) on delete cascade,
  cost       numeric(12,2) not null default 0 check (cost >= 0 and cost <= 1000000),
  updated_at timestamptz not null default now()
);

create table public.payment_methods (
  id         text primary key default public.new_id('pm_'),
  name       text not null check (char_length(name) between 2 and 20),
  type       text not null check (type in ('cash','digital')),
  enabled    boolean not null default true,
  sort_order int not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create unique index payment_methods_name_ci on public.payment_methods (lower(name));

-- key/value: 'shop' (name, tagline, address, contact, footer, logo), 'meta'
create table public.business_settings (
  key        text primary key,
  value      jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);

-- ---------- Sales ----------
create table public.receipt_counters (
  day date primary key,
  n   integer not null
);

create table public.sales (
  id                  text primary key,                 -- client-generated; makes retries idempotent
  number              text not null unique,             -- NB-YYYYMMDD-0001
  cashier_id          uuid references public.profiles(id) on delete restrict,
  cashier_name        text not null,
  subtotal            numeric(12,2) not null check (subtotal >= 0),
  discount            numeric(12,2) not null default 0 check (discount >= 0),
  total               numeric(12,2) not null check (total >= 0),
  payment_method_id   text references public.payment_methods(id) on delete set null,
  payment_method      text not null,
  received            numeric(12,2) not null check (received >= 0),
  change_amount       numeric(12,2) not null default 0 check (change_amount >= 0),
  reference           text not null default '',
  status              text not null default 'completed' check (status in ('completed','voided')),
  voided_at           timestamptz,
  voided_by           uuid references public.profiles(id) on delete set null,
  voided_by_name      text,
  void_reason         text,
  void_note           text,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  check (discount <= subtotal and total = subtotal - discount)
);
create index sales_created_idx on public.sales (created_at desc);
create index sales_cashier_idx on public.sales (cashier_id, created_at desc);

create table public.sale_items (
  id         bigint generated always as identity primary key,
  sale_id    text not null references public.sales(id) on delete cascade,
  product_id text references public.products(id) on delete set null,   -- survives product deletion
  name       text not null,
  qty        integer not null check (qty > 0),
  price      numeric(12,2) not null check (price >= 0),
  cost       numeric(12,2) not null default 0 check (cost >= 0)
);
create index sale_items_sale_idx on public.sale_items (sale_id);

create table public.inventory_movements (
  id           text primary key default public.new_id('mov_'),
  product_id   text references public.products(id) on delete set null,
  product_name text not null,
  type         text not null check (type in ('initial','adjustment','add','reduce','set','sale','void')),
  change       integer not null,
  qty_before   integer not null,
  qty_after    integer not null,
  reason       text not null default '',
  note         text not null default '',
  user_id      uuid references public.profiles(id) on delete set null,
  username     text not null default '',
  created_at   timestamptz not null default now()
);
create index inv_mov_product_idx on public.inventory_movements (product_id, created_at desc);
create index inv_mov_created_idx on public.inventory_movements (created_at desc);

create table public.audit_logs (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  user_id     uuid references public.profiles(id) on delete set null,
  username    text not null default '',
  role        text not null default '',
  action      text not null,
  description text not null default ''
);
create index audit_created_idx on public.audit_logs (created_at desc);

-- ---------- updated_at triggers ----------
do $$ declare t text; begin
  foreach t in array array['profiles','categories','products','product_costs','payment_methods','business_settings','sales'] loop
    execute format('create trigger %I before update on public.%I for each row execute function public.set_updated_at()', t||'_updated_at', t);
  end loop; end $$;

-- ---------- Every direct stock change gets a movement row ----------
-- RPCs below set app.skip_move_log = 'on' because they write their own (richer) movement.
create or replace function public.log_stock_change() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_user text;
begin
  if coalesce(current_setting('app.skip_move_log', true), '') = 'on' then return new; end if;
  select username into v_user from public.profiles where id = auth.uid();
  if tg_op = 'INSERT' then
    if new.stock <> 0 then
      insert into public.inventory_movements(product_id, product_name, type, change, qty_before, qty_after, reason, user_id, username)
      values (new.id, new.name, 'initial', new.stock, 0, new.stock, 'Initial stock', auth.uid(), coalesce(v_user, ''));
    end if;
  elsif new.stock is distinct from old.stock then
    insert into public.inventory_movements(product_id, product_name, type, change, qty_before, qty_after, reason, user_id, username)
    values (new.id, new.name, 'adjustment', new.stock - old.stock, old.stock, new.stock, 'Edited in product form', auth.uid(), coalesce(v_user, ''));
  end if;
  return new;
end $$;
create trigger products_stock_log after insert or update of stock on public.products
  for each row execute function public.log_stock_change();
