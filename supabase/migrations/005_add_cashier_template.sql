-- TEMPORARY way to add a cashier until the in-app "Add cashier" uses an Edge Function.
-- 1) Dashboard -> Authentication -> Users -> Add user -> Create new user
--      Email:    <username>@cashier.niceyburger.ph     (e.g. maria@cashier.niceyburger.ph)
--      Password: 8-digit PIN                           (Supabase minimum is 8)
--      Tick "Auto Confirm User".
-- 2) Edit the 4 values below, then run this file.
with u as (select id from auth.users where email = 'maria@cashier.niceyburger.ph')
insert into public.profiles (id, full_name, username, email, cashier_code, status)
select id, 'Maria Santos', 'maria', 'maria@cashier.niceyburger.ph', 'CSH-001', 'active' from u
on conflict (id) do nothing;
insert into public.user_roles (user_id, role)
select id, 'cashier' from auth.users where email = 'maria@cashier.niceyburger.ph'
on conflict (user_id) do nothing;
