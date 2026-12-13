-- DBS read-only schema/security inventory
-- Run in Supabase SQL Editor using a role allowed to inspect catalog metadata.
-- This script reads PostgreSQL metadata only. It does not modify application data,
-- schema objects, permissions, Storage objects, or user records.

-- 1. Public application table columns
select
  table_schema,
  table_name,
  ordinal_position,
  column_name,
  data_type,
  udt_name,
  is_nullable,
  column_default
from information_schema.columns
where table_schema = 'public'
  and table_name in ('shops', 'shop_categories', 'products', 'orders', 'order_items')
order by table_name, ordinal_position;

-- 2. Row Level Security status for application and Storage tables
select
  n.nspname as schema_name,
  c.relname as table_name,
  c.relrowsecurity as rls_enabled,
  c.relforcerowsecurity as rls_forced
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where c.relkind in ('r', 'p')
  and (
    (n.nspname = 'public' and c.relname in ('shops', 'shop_categories', 'products', 'orders', 'order_items'))
    or (n.nspname = 'storage' and c.relname = 'objects')
  )
order by n.nspname, c.relname;

-- 3. Policies for application and Storage tables
select
  schemaname,
  tablename,
  policyname,
  permissive,
  roles,
  cmd,
  qual,
  with_check
from pg_policies
where (schemaname = 'public' and tablename in ('shops', 'shop_categories', 'products', 'orders', 'order_items'))
   or (schemaname = 'storage' and tablename = 'objects')
order by schemaname, tablename, policyname;

-- 4. Constraints: primary keys, foreign keys, unique and check constraints
select
  ns.nspname as schema_name,
  tbl.relname as table_name,
  con.conname as constraint_name,
  case con.contype
    when 'p' then 'PRIMARY KEY'
    when 'f' then 'FOREIGN KEY'
    when 'u' then 'UNIQUE'
    when 'c' then 'CHECK'
    when 'x' then 'EXCLUSION'
    else con.contype::text
  end as constraint_type,
  pg_get_constraintdef(con.oid, true) as definition
from pg_constraint con
join pg_class tbl on tbl.oid = con.conrelid
join pg_namespace ns on ns.oid = tbl.relnamespace
where ns.nspname = 'public'
  and tbl.relname in ('shops', 'shop_categories', 'products', 'orders', 'order_items')
order by tbl.relname, con.conname;

-- 5. Indexes for application tables
select
  schemaname,
  tablename,
  indexname,
  indexdef
from pg_indexes
where schemaname = 'public'
  and tablename in ('shops', 'shop_categories', 'products', 'orders', 'order_items')
order by tablename, indexname;

-- 6. Public views and their security-related options
select
  n.nspname as schema_name,
  c.relname as view_name,
  c.reloptions as view_options,
  pg_get_viewdef(c.oid, true) as view_definition
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where c.relkind = 'v'
  and n.nspname = 'public'
  and c.relname = 'public_shop_catalog'
order by c.relname;

-- 7. Relevant RPC definitions, execution settings and role permissions
select
  n.nspname as schema_name,
  p.proname as function_name,
  pg_get_function_identity_arguments(p.oid) as arguments,
  pg_get_function_result(p.oid) as return_type,
  p.prosecdef as security_definer,
  p.proconfig as function_settings,
  p.proacl as function_acl,
  has_function_privilege('anon', p.oid, 'EXECUTE') as anon_can_execute,
  has_function_privilege('authenticated', p.oid, 'EXECUTE') as authenticated_can_execute,
  has_function_privilege('service_role', p.oid, 'EXECUTE') as service_role_can_execute,
  pg_get_functiondef(p.oid) as function_definition
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public'
  and p.proname in ('create_public_order', 'seller_update_order_status')
order by p.proname, arguments;

-- 8. Product image bucket configuration (no object/file contents)
select
  id,
  name,
  public,
  file_size_limit,
  allowed_mime_types
from storage.buckets
where id = 'product-images';

-- 9. Table-level grants for the application tables
select
  grantee,
  table_schema,
  table_name,
  privilege_type,
  is_grantable
from information_schema.role_table_grants
where table_schema = 'public'
  and table_name in ('shops', 'shop_categories', 'products', 'orders', 'order_items')
  and grantee in ('anon', 'authenticated', 'service_role')
order by table_name, grantee, privilege_type;
-- 10. Public shop catalog privilege boundaries
-- The anonymous storefront may read the public profile columns and status,
-- but must not read owner_id or internal timestamps directly.
select
  has_table_privilege('anon', 'public.shops', 'SELECT') as anon_has_table_select,
  has_column_privilege('anon', 'public.shops', 'id', 'SELECT') as anon_can_read_shop_id,
  has_column_privilege('anon', 'public.shops', 'status', 'SELECT') as anon_can_read_shop_status,
  has_column_privilege('anon', 'public.shops', 'owner_id', 'SELECT') as anon_can_read_owner_id,
  has_column_privilege('anon', 'public.shops', 'created_at', 'SELECT') as anon_can_read_created_at,
  has_table_privilege('anon', 'public.public_shop_catalog', 'SELECT') as anon_can_read_public_catalog,
  (
    select coalesce('security_invoker=true' = any(c.reloptions), false)
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relname = 'public_shop_catalog'
  ) as public_catalog_uses_security_invoker;
-- 11. Ensure API roles do not retain unnecessary table-level powers.
-- RLS does not protect TRUNCATE, so this should be false for anon/authenticated.
select
  table_name,
  has_table_privilege('anon', format('public.%I', table_name), 'TRUNCATE') as anon_can_truncate,
  has_table_privilege('authenticated', format('public.%I', table_name), 'TRUNCATE') as authenticated_can_truncate,
  has_table_privilege('anon', format('public.%I', table_name), 'TRIGGER') as anon_can_create_trigger,
  has_table_privilege('authenticated', format('public.%I', table_name), 'TRIGGER') as authenticated_can_create_trigger
from (values ('shops'), ('shop_categories'), ('products'), ('orders'), ('order_items')) as app_tables(table_name)
order by table_name;
-- 12. Column-level write grants for owner-controlled application fields.
select
  table_name,
  column_name,
  privilege_type,
  grantee
from information_schema.column_privileges
where table_schema = 'public'
  and table_name in ('shops', 'shop_categories', 'products')
  and grantee in ('anon', 'authenticated')
order by table_name, grantee, column_name, privilege_type;
