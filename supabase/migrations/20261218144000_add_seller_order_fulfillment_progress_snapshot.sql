CREATE OR REPLACE FUNCTION public.seller_order_fulfillment_progress(p_order_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE v_shop_id uuid; v_items jsonb;
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
 SELECT o.shop_id INTO v_shop_id
 FROM public.orders o JOIN public.shops s ON s.id=o.shop_id
 WHERE o.id=p_order_id AND s.owner_id=auth.uid();
 IF NOT FOUND THEN RAISE EXCEPTION 'Order not found or access denied'; END IF;
 SELECT coalesce(jsonb_agg(jsonb_build_object(
   'order_item_id',oi.id,'product_name',oi.product_name_snapshot,
   'variant_name',oi.variant_name_snapshot,'quantity_ordered',oi.quantity,
   'quantity_dispatched',coalesce(e.quantity_dispatched,0),
   'quantity_damaged',coalesce(e.quantity_damaged,0),'quantity_lost',coalesce(e.quantity_lost,0),
   'quantity_remaining',greatest(0,oi.quantity-coalesce(e.quantity_dispatched,0)),
   'inventory_tracked',oi.inventory_tracking_enabled_at_creation
 ) ORDER BY oi.created_at,oi.id),'[]'::jsonb) INTO v_items
 FROM public.order_items oi
 LEFT JOIN (
   SELECT order_item_id,sum(quantity_dispatched)::bigint quantity_dispatched,
          sum(quantity_damaged)::bigint quantity_damaged,sum(quantity_lost)::bigint quantity_lost
   FROM private.order_fulfillment_item_events
   WHERE shop_id=v_shop_id AND order_id=p_order_id GROUP BY order_item_id
 ) e ON e.order_item_id=oi.id
 WHERE oi.order_id=p_order_id;
 RETURN jsonb_build_object(
   'order_id',p_order_id,'items',v_items,
   'quantity_ordered',(SELECT coalesce(sum(quantity),0) FROM public.order_items WHERE order_id=p_order_id),
   'quantity_dispatched',(SELECT coalesce(sum(quantity_dispatched),0) FROM private.order_fulfillment_item_events WHERE shop_id=v_shop_id AND order_id=p_order_id),
   'quantity_damaged',(SELECT coalesce(sum(quantity_damaged),0) FROM private.order_fulfillment_item_events WHERE shop_id=v_shop_id AND order_id=p_order_id),
   'quantity_lost',(SELECT coalesce(sum(quantity_lost),0) FROM private.order_fulfillment_item_events WHERE shop_id=v_shop_id AND order_id=p_order_id)
 );
END;
$function$;
REVOKE ALL ON FUNCTION public.seller_order_fulfillment_progress(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.seller_order_fulfillment_progress(uuid) TO authenticated,service_role;
