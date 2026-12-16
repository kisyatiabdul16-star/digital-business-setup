create or replace function public.whatsapp_purchase_order_snapshot(p_shop_id uuid)
returns jsonb language sql stable security definer set search_path=''
as $function$
select jsonb_build_object(
 'supplier_count',(select count(*) from private.whatsapp_suppliers where shop_id=p_shop_id and is_active),
 'suppliers',coalesce((select jsonb_agg(jsonb_build_object('name',supplier_name,'phone',contact_phone) order by supplier_name) from private.whatsapp_suppliers where shop_id=p_shop_id and is_active),'[]'::jsonb),
 'locations',coalesce((select jsonb_agg(name order by priority,created_at) from private.inventory_locations where shop_id=p_shop_id and is_active),'[]'::jsonb),
 'open_purchase_orders',(select count(*) from private.whatsapp_purchase_orders where shop_id=p_shop_id and status in ('draft','submitted','partially_received')),
 'orders',coalesce((select jsonb_agg(jsonb_build_object(
   'reference',po.order_reference,'supplier',s.supplier_name,'status',po.status,
   'approval_status',po.approval_status,'approval_requested_at',po.approval_requested_at,
   'approval_approved_at',po.approval_approved_at,'product',i.product_name_snapshot,
   'variant',i.variant_name_snapshot,'quantity_ordered',i.quantity_ordered,
   'quantity_received',i.quantity_received,'unit_cost',i.unit_cost,
   'total_cost',i.quantity_ordered*i.unit_cost,'currency',po.currency,'created_at',po.created_at)
   order by po.created_at desc)
   from private.whatsapp_purchase_orders po
   join private.whatsapp_suppliers s on s.id=po.supplier_id and s.shop_id=po.shop_id
   join private.whatsapp_purchase_order_items i on i.purchase_order_id=po.id and i.shop_id=po.shop_id
   where po.shop_id=p_shop_id and po.status<>'cancelled'),'[]'::jsonb)
);
$function$;