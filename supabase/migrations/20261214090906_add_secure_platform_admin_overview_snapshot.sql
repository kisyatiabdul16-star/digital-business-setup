
create or replace function public.platform_admin_overview_snapshot()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'shops_total', (select count(*) from public.shops),
    'shops_active', (select count(*) from public.shops where status = 'active'),
    'products_total', (select count(*) from public.products),
    'orders_total', (select count(*) from public.orders),
    'orders_last_30_days', (
      select count(*) from public.orders
      where created_at >= now() - interval '30 days'
    ),
    'orders_marked_paid', (
      select count(*) from public.orders where payment_status = 'paid'
    ),
    'generated_at', now(),
    'window_days', 30
  );
$$;

revoke all on function public.platform_admin_overview_snapshot() from public, anon, authenticated;
grant execute on function public.platform_admin_overview_snapshot() to service_role;

