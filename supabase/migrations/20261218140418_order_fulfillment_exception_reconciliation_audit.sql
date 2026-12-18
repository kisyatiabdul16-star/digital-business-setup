create or replace view private.order_fulfillment_reconciliation
with (security_invoker = true)
as
with event_totals as (
  select e.shop_id, e.order_id, e.order_item_id,
         sum(e.quantity_dispatched)::bigint as dispatched_qty,
         sum(e.quantity_damaged)::bigint as damaged_qty,
         sum(e.quantity_lost)::bigint as lost_qty
  from private.order_fulfillment_item_events e
  group by e.shop_id, e.order_id, e.order_item_id
),
movement_totals as (
  select m.shop_id, m.reference_id as order_id, m.order_item_id,
         sum(m.quantity) filter (where m.movement_type='sale_commit')::bigint as sale_commit_qty,
         sum(m.quantity) filter (
           where m.movement_type='adjustment_out'
             and m.reference_type='order_fulfillment_exception'
         )::bigint as exception_writeoff_qty,
         sum(m.delta_reserved) filter (
           where m.movement_type in ('reserve','release','sale_commit')
         )::bigint as current_reserved_ledger_qty
  from private.inventory_movements m
  where m.reference_type='order' or m.reference_type='order_fulfillment_exception'
  group by m.shop_id, m.reference_id, m.order_item_id
),
cost_totals as (
  select a.shop_id,a.order_id,a.order_item_id,
         sum(a.quantity_allocated)::bigint as cogs_allocated_qty,
         sum(a.total_cost)::numeric(24,6) as cogs_allocated_cost
  from private.inventory_cost_source_sale_allocations a
  group by a.shop_id,a.order_id,a.order_item_id
)
select o.shop_id,o.id as order_id,o.order_reference,o.status as order_status,
       oi.id as order_item_id,oi.product_name_snapshot,oi.variant_name_snapshot,
       oi.quantity as quantity_ordered,
       coalesce(e.dispatched_qty,0)::bigint as quantity_dispatched,
       coalesce(e.damaged_qty,0)::bigint as quantity_damaged,
       coalesce(e.lost_qty,0)::bigint as quantity_lost,
       greatest(0,coalesce(e.dispatched_qty,0)-coalesce(e.damaged_qty,0)-coalesce(e.lost_qty,0))::bigint as quantity_good_dispatched,
       coalesce(m.sale_commit_qty,0)::bigint as sale_commit_qty,
       coalesce(m.exception_writeoff_qty,0)::bigint as exception_writeoff_qty,
       coalesce(m.current_reserved_ledger_qty,0)::bigint as reservation_ledger_balance,
       coalesce(c.cogs_allocated_qty,0)::bigint as cogs_allocated_qty,
       coalesce(c.cogs_allocated_cost,0)::numeric(24,6) as cogs_allocated_cost,
       case
         when not oi.inventory_tracking_enabled_at_creation then 'not_tracked'
         when coalesce(e.dispatched_qty,0) > oi.quantity then 'dispatch_over_ordered'
         when coalesce(e.damaged_qty,0)+coalesce(e.lost_qty,0)>coalesce(e.dispatched_qty,0) then 'exception_over_dispatch'
         when coalesce(m.sale_commit_qty,0) <> greatest(0,coalesce(e.dispatched_qty,0)-coalesce(e.damaged_qty,0)-coalesce(e.lost_qty,0)) then 'sale_commit_mismatch'
         when coalesce(m.exception_writeoff_qty,0) <> coalesce(e.damaged_qty,0)+coalesce(e.lost_qty,0) then 'exception_writeoff_mismatch'
         when coalesce(m.current_reserved_ledger_qty,0)<0 then 'negative_reservation_ledger'
         when o.status='completed' and coalesce(m.current_reserved_ledger_qty,0)<>0 then 'completed_with_reserved_balance'
         when coalesce(c.cogs_allocated_qty,0) not in (0,coalesce(m.sale_commit_qty,0)) then 'cogs_allocation_mismatch'
         else 'reconciled'
       end as reconciliation_status
from public.orders o
join public.order_items oi on oi.order_id=o.id
left join event_totals e on e.shop_id=o.shop_id and e.order_id=o.id and e.order_item_id=oi.id
left join movement_totals m on m.shop_id=o.shop_id and m.order_id=o.id and m.order_item_id=oi.id
left join cost_totals c on c.shop_id=o.shop_id and c.order_id=o.id and c.order_item_id=oi.id;

revoke all on private.order_fulfillment_reconciliation from public, anon, authenticated;
grant select on private.order_fulfillment_reconciliation to service_role;
