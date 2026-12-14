CREATE OR REPLACE FUNCTION public.whatsapp_purchase_order_snapshot(p_shop_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
 SELECT jsonb_build_object(
  'supplier_count',(SELECT count(*) FROM private.whatsapp_suppliers WHERE shop_id=p_shop_id AND is_active),
  'suppliers',COALESCE((SELECT jsonb_agg(jsonb_build_object('name',supplier_name,'phone',contact_phone) ORDER BY supplier_name) FROM private.whatsapp_suppliers WHERE shop_id=p_shop_id AND is_active),'[]'::jsonb),
  'locations',COALESCE((SELECT jsonb_agg(name ORDER BY priority,created_at) FROM private.inventory_locations WHERE shop_id=p_shop_id AND is_active),'[]'::jsonb),
  'open_purchase_orders',(SELECT count(*) FROM private.whatsapp_purchase_orders WHERE shop_id=p_shop_id AND status IN ('draft','submitted','partially_received')),
  'orders',COALESCE((SELECT jsonb_agg(jsonb_build_object('reference',po.order_reference,'supplier',s.supplier_name,'status',po.status,
   'approval_status',po.approval_status,'approval_requested_at',po.approval_requested_at,'approval_approved_at',po.approval_approved_at,
   'product',i.product_name_snapshot,'quantity_ordered',i.quantity_ordered,'quantity_received',i.quantity_received,
   'unit_cost',i.unit_cost,'total_cost',i.quantity_ordered*i.unit_cost,'currency',po.currency,'created_at',po.created_at)
   ORDER BY po.created_at DESC)
   FROM private.whatsapp_purchase_orders po JOIN private.whatsapp_suppliers s ON s.id=po.supplier_id AND s.shop_id=po.shop_id
   JOIN private.whatsapp_purchase_order_items i ON i.purchase_order_id=po.id AND i.shop_id=po.shop_id
   WHERE po.shop_id=p_shop_id AND po.status<>'cancelled'),'[]'::jsonb)
 );
$function$;
REVOKE ALL ON FUNCTION public.whatsapp_purchase_order_snapshot(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_purchase_order_snapshot(uuid) TO service_role;