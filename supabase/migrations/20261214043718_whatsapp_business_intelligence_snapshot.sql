create or replace function public.whatsapp_business_intelligence_snapshot(p_shop_id uuid)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
with shop_guard as (
  select s.id, s.currency
  from public.shops s
  where s.id = p_shop_id
),
sales as (
  select
    oi.product_id,
    oi.product_name_snapshot,
    sum(oi.quantity) filter (where o.created_at >= now() - interval '7 days')::bigint as units_7d,
    sum(oi.quantity) filter (where o.created_at >= now() - interval '30 days')::bigint as units_30d,
    sum(oi.line_total) filter (where o.created_at >= now() - interval '30 days')::numeric as revenue_30d,
    count(distinct o.id) filter (where o.created_at >= now() - interval '30 days')::integer as orders_30d
  from public.order_items oi
  join public.orders o on o.id=oi.order_id
  where o.shop_id=p_shop_id
    and o.status='completed'
    and o.created_at >= now() - interval '30 days'
  group by oi.product_id,oi.product_name_snapshot
),
stock as (
  select
    b.product_id,
    sum(b.on_hand)::bigint as on_hand,
    sum(b.reserved)::bigint as reserved,
    sum(b.blocked)::bigint as blocked,
    sum(b.available)::bigint as available
  from private.inventory_balances b
  where b.shop_id=p_shop_id
  group by b.product_id
),
catalog as (
  select
    pr.id as product_id,
    pr.name as product_name,
    pr.is_available,
    coalesce(st.units_7d,0)::bigint as units_7d,
    coalesce(st.units_30d,0)::bigint as units_30d,
    coalesce(st.revenue_30d,0)::numeric as revenue_30d,
    coalesce(st.orders_30d,0)::integer as orders_30d,
    coalesce(ps.tracking_enabled,false) as tracking_enabled,
    coalesce(ps.low_stock_threshold,5)::integer as low_stock_threshold,
    sk.on_hand,
    sk.reserved,
    sk.blocked,
    sk.available,
    case when coalesce(st.units_30d,0)>0 then round(st.units_30d::numeric/30,2) else 0 end as daily_demand
  from public.products pr
  left join sales st on st.product_id=pr.id
  left join private.inventory_product_settings ps on ps.shop_id=pr.shop_id and ps.product_id=pr.id
  left join stock sk on sk.product_id=pr.id
  where pr.shop_id=p_shop_id
),
ranked as (
  select *,
    case
      when not tracking_enabled then 'stock_tracking_off'
      when coalesce(available,0)<=0 then 'out_of_stock'
      when coalesce(available,0)<=low_stock_threshold then 'low_stock'
      when daily_demand>0 and available/daily_demand <= 7 then 'reorder_soon'
      else 'healthy'
    end as stock_signal,
    case
      when tracking_enabled and daily_demand>0 and available is not null
        then round(available::numeric/daily_demand,1)
      else null
    end as estimated_days_remaining
  from catalog
)
select jsonb_build_object(
  'generated_at',now(),
  'shop_id',p_shop_id,
  'currency',(select currency from shop_guard),
  'completed_sales_basis_days',30,
  'products_count',(select count(*) from ranked),
  'tracked_products_count',(select count(*) from ranked where tracking_enabled),
  'units_sold_7d',(select coalesce(sum(units_7d),0) from ranked),
  'units_sold_30d',(select coalesce(sum(units_30d),0) from ranked),
  'revenue_30d',(select coalesce(sum(revenue_30d),0) from ranked),
  'stock_alerts',coalesce((
    select jsonb_agg(jsonb_build_object(
      'product',product_name,
      'signal',stock_signal,
      'available',available,
      'low_stock_threshold',low_stock_threshold,
      'units_sold_30d',units_30d,
      'estimated_days_remaining',estimated_days_remaining
    ) order by
      case stock_signal when 'out_of_stock' then 1 when 'low_stock' then 2 when 'reorder_soon' then 3 else 4 end,
      estimated_days_remaining nulls last
    )
    from ranked
    where stock_signal in ('out_of_stock','low_stock','reorder_soon')
  ),'[]'::jsonb),
  'top_selling_products',coalesce((
    select jsonb_agg(jsonb_build_object(
      'product',product_name,
      'units_sold_7d',units_7d,
      'units_sold_30d',units_30d,
      'revenue_30d',revenue_30d,
      'orders_30d',orders_30d
    ) order by units_30d desc,revenue_30d desc)
    from (select * from ranked where units_30d>0 order by units_30d desc,revenue_30d desc limit 10) t
  ),'[]'::jsonb),
  'data_quality',jsonb_build_object(
    'forecast_method','completed order item quantity / 30 calendar days',
    'minimum_history_days',30,
    'forecast_is_estimate',true,
    'warning','Products without tracked stock or completed sales history are not assigned a depletion forecast.'
  )
);
$$;
revoke all on function public.whatsapp_business_intelligence_snapshot(uuid) from public, anon, authenticated;
grant execute on function public.whatsapp_business_intelligence_snapshot(uuid) to service_role;
