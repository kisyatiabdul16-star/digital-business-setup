create or replace function public.whatsapp_branch_stock_rebalance_snapshot(
  p_shop_id uuid,
  p_sender_hash text
) returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $function$
declare
  v_role text;
  v_result jsonb;
begin
  if p_shop_id is null or p_sender_hash is null or length(p_sender_hash) < 32 then
    raise exception 'Valid shop and sender identity are required';
  end if;

  select operator_role into v_role
  from private.whatsapp_merchant_operators
  where shop_id = p_shop_id and sender_hash = p_sender_hash
    and status = 'active' and revoked_at is null
    and operator_role in ('owner','manager')
  limit 1;
  if v_role is null then
    raise exception 'Active owner or manager required for cross-branch stock view';
  end if;

  with demand as (
    select i.product_id, min(i.product_name_snapshot) product_name, r.location_id,
      sum(i.quantity_requested)::bigint requested_units
    from private.whatsapp_branch_purchase_requests r
    join private.whatsapp_branch_purchase_request_items i
      on i.shop_id = r.shop_id and i.request_id = r.id
    where r.shop_id = p_shop_id and r.status in ('submitted','approved')
      and r.converted_purchase_order_id is null
    group by i.product_id, r.location_id
  ),
  products as (select distinct product_id, product_name from demand),
  positions as (
    select p.product_id, p.product_name, l.id location_id, l.name location_name, l.priority,
      coalesce(d.requested_units,0)::bigint requested_units,
      greatest(coalesce(b.available,b.on_hand-b.reserved-b.blocked,0),0)::bigint available_units,
      greatest(coalesce(d.requested_units,0)-greatest(coalesce(b.available,b.on_hand-b.reserved-b.blocked,0),0),0)::bigint shortage_units,
      greatest(greatest(coalesce(b.available,b.on_hand-b.reserved-b.blocked,0),0)-coalesce(d.requested_units,0),0)::bigint surplus_units
    from products p
    cross join private.inventory_locations l
    left join demand d on d.product_id=p.product_id and d.location_id=l.id
    left join private.inventory_balances b on b.shop_id=p_shop_id and b.location_id=l.id and b.product_id=p.product_id
    where l.shop_id=p_shop_id and l.is_active=true
  ),
  sources as (
    select *, coalesce(sum(surplus_units) over (
      partition by product_id order by priority,location_name,location_id
      rows between unbounded preceding and 1 preceding
    ),0)::bigint range_start
    from positions where surplus_units>0
  ),
  targets as (
    select *, coalesce(sum(shortage_units) over (
      partition by product_id order by priority,location_name,location_id
      rows between unbounded preceding and 1 preceding
    ),0)::bigint range_start
    from positions where shortage_units>0
  ),
  transfers as (
    select s.product_id,s.product_name,s.location_id source_location_id,s.location_name source_location,
      t.location_id destination_location_id,t.location_name destination_location,
      greatest(least(s.range_start+s.surplus_units,t.range_start+t.shortage_units)
        - greatest(s.range_start,t.range_start),0)::bigint suggested_units
    from sources s join targets t on t.product_id=s.product_id
    where least(s.range_start+s.surplus_units,t.range_start+t.shortage_units)>greatest(s.range_start,t.range_start)
  ),
  totals as (
    select product_id,min(product_name) product_name,sum(shortage_units)::bigint total_shortage,
      sum(surplus_units)::bigint total_surplus
    from positions group by product_id
  )
  select jsonb_build_object(
    'generated_at',now(),
    'transfer_recommendations',coalesce((select jsonb_agg(jsonb_build_object(
      'product_id',x.product_id,'product',x.product_name,'from_location',x.source_location,
      'to_location',x.destination_location,'quantity',x.suggested_units
    ) order by x.product_name,x.source_location,x.destination_location)
      from transfers x where x.suggested_units>0),'[]'::jsonb),
    'product_summary',coalesce((select jsonb_agg(jsonb_build_object(
      'product_id',t.product_id,'product',t.product_name,'requested_shortage_units',t.total_shortage,
      'available_surplus_units',t.total_surplus,'transferable_units',least(t.total_shortage,t.total_surplus),
      'remaining_purchase_gap',greatest(t.total_shortage-t.total_surplus,0)
    ) order by t.product_name) from totals t),'[]'::jsonb),
    'transfer_line_count',(select count(*) from transfers where suggested_units>0),
    'total_transfer_units',(select coalesce(sum(suggested_units),0) from transfers),
    'remaining_purchase_gap_units',(select coalesce(sum(greatest(total_shortage-total_surplus,0)),0) from totals),
    'note','Recommendations only. No transfer, reservation, stock update or purchase order is created.'
  ) into v_result;
  return v_result;
end;
$function$;

revoke all on function public.whatsapp_branch_stock_rebalance_snapshot(uuid,text) from public;
revoke all on function public.whatsapp_branch_stock_rebalance_snapshot(uuid,text) from anon,authenticated;
grant execute on function public.whatsapp_branch_stock_rebalance_snapshot(uuid,text) to service_role;
