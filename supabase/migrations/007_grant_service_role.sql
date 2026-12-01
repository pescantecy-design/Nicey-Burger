-- 007: let the server side (Edge Functions with the secret key) read and write the
-- account tables. The app itself never uses this role, so clients stay as locked down as before.
-- Run once in Supabase -> SQL Editor.

grant select, insert, update, delete on public.profiles   to service_role;
grant select, insert, update, delete on public.user_roles to service_role;

-- Quick check after running (should list the grants above):
select grantee, table_name, privilege_type
from information_schema.role_table_grants
where table_schema = 'public'
  and table_name in ('profiles', 'user_roles')
  and grantee = 'service_role'
order by table_name, privilege_type;
