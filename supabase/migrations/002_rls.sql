-- Row Level Security. Single business, two roles. Role comes from public.user_roles only.

-- Lock down table privileges first (defence in depth; RLS still applies on top).
revoke all on all tables in schema public from anon;
revoke all on all tables in schema public from authenticated;
revoke execute on function public.is_staff(), public.is_admin() from public, anon;
grant  execute on function public.is_staff(), public.is_admin() to authenticated;

grant select on public.profiles, public.user_roles, public.categories, public.products,
                public.payment_methods, public.business_settings, public.sales, public.sale_items,
                public.inventory_movements, public.audit_logs, public.product_costs to authenticated;
-- Admin-managed tables (RLS limits writes to admins):
grant insert, update, delete on public.categories, public.products, public.product_costs,
                                 public.payment_methods to authenticated;
grant insert, update on public.business_settings to authenticated;
grant update on public.profiles to authenticated;
-- NOT granted to clients at all: writes to user_roles, sales, sale_items, inventory_movements,
-- audit_logs, receipt_counters. Those change only through the SECURITY DEFINER functions in 003.

alter table public.profiles            enable row level security;
alter table public.user_roles          enable row level security;
alter table public.categories          enable row level security;
alter table public.products            enable row level security;
alter table public.product_costs       enable row level security;
alter table public.payment_methods     enable row level security;
alter table public.business_settings   enable row level security;
alter table public.receipt_counters    enable row level security;   -- no policies = no client access
alter table public.sales               enable row level security;
alter table public.sale_items          enable row level security;
alter table public.inventory_movements enable row level security;
alter table public.audit_logs          enable row level security;

-- profiles: see your own; admins see and edit all. Cashiers cannot edit anything.
create policy profiles_select on public.profiles for select to authenticated
  using (id = (select auth.uid()) or (select public.is_admin()));
create policy profiles_admin_update on public.profiles for update to authenticated
  using ((select public.is_admin())) with check ((select public.is_admin()));
-- (inserts/deletes: Edge Function with service role only)

-- user_roles: read-only for clients
create policy roles_select on public.user_roles for select to authenticated
  using (user_id = (select auth.uid()) or (select public.is_admin()));

-- catalog: any active staff read, admin write
create policy categories_read  on public.categories for select to authenticated using ((select public.is_staff()));
create policy categories_ins   on public.categories for insert to authenticated with check ((select public.is_admin()));
create policy categories_upd   on public.categories for update to authenticated using ((select public.is_admin())) with check ((select public.is_admin()));
create policy categories_del   on public.categories for delete to authenticated using ((select public.is_admin()));

create policy products_read    on public.products for select to authenticated using ((select public.is_staff()));
create policy products_ins     on public.products for insert to authenticated with check ((select public.is_admin()));
create policy products_upd     on public.products for update to authenticated using ((select public.is_admin())) with check ((select public.is_admin()));
create policy products_del     on public.products for delete to authenticated using ((select public.is_admin()));

create policy costs_all_select on public.product_costs for select to authenticated using ((select public.is_admin()));
create policy costs_ins        on public.product_costs for insert to authenticated with check ((select public.is_admin()));
create policy costs_upd        on public.product_costs for update to authenticated using ((select public.is_admin())) with check ((select public.is_admin()));
create policy costs_del        on public.product_costs for delete to authenticated using ((select public.is_admin()));

create policy pm_read          on public.payment_methods for select to authenticated using ((select public.is_staff()));
create policy pm_ins           on public.payment_methods for insert to authenticated with check ((select public.is_admin()));
create policy pm_upd           on public.payment_methods for update to authenticated using ((select public.is_admin())) with check ((select public.is_admin()));
create policy pm_del           on public.payment_methods for delete to authenticated using ((select public.is_admin()));

create policy settings_read    on public.business_settings for select to authenticated using ((select public.is_staff()));
create policy settings_ins     on public.business_settings for insert to authenticated with check ((select public.is_admin()));
create policy settings_upd     on public.business_settings for update to authenticated using ((select public.is_admin())) with check ((select public.is_admin()));

-- sales: admin sees all, cashier sees only their own. No client writes (use commit_sale / void_sale).
create policy sales_select on public.sales for select to authenticated
  using ((select public.is_admin()) or (cashier_id = (select auth.uid()) and (select public.is_staff())));
create policy sale_items_select on public.sale_items for select to authenticated
  using (exists (select 1 from public.sales s where s.id = sale_id
         and ((select public.is_admin()) or (s.cashier_id = (select auth.uid()) and (select public.is_staff())))));

-- movement history and audit log: admin read only
create policy movements_select on public.inventory_movements for select to authenticated using ((select public.is_admin()));
create policy audit_select     on public.audit_logs          for select to authenticated using ((select public.is_admin()));

-- Realtime (RLS is enforced on the change feed too)
alter publication supabase_realtime add table public.products, public.categories,
  public.payment_methods, public.business_settings, public.sales;
