-- Run ONCE after creating your admin in Dashboard -> Authentication -> Users -> Add user
-- (tick "Auto Confirm User"). Replace the email below with the one you used.
with u as (select id, email from auth.users where email = 'admin@niceyburger.ph')
insert into public.profiles (id, full_name, username, email, status)
select id, 'Nicey Admin', 'admin', email, 'active' from u
on conflict (id) do nothing;
insert into public.user_roles (user_id, role)
select id, 'admin' from auth.users where email = 'admin@niceyburger.ph'
on conflict (user_id) do nothing;
