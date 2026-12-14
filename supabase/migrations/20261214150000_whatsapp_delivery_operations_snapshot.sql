CREATE OR REPLACE FUNCTION public.whatsapp_manager_delivery_snapshot(p_sender_hash text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=''
AS $function$
DECLARE
 v_shop_id uuid;
 v_role text;
 v_result jsonb;
BEGIN
 SELECT c.shop_id,c.operator_role INTO v_shop_id,v_role
 FROM public.whatsapp_manager_context(p_sender_hash) c;
 IF NOT FOUND OR v_role NOT IN ('owner','manager') THEN
  RAISE EXCEPTION 'Permission denied';
 END IF;

 SELECT jsonb_build_object(
  'total',count(*)::integer,
  'preparing',count(*) FILTER(WHERE f.delivery_status='preparing')::integer,
  'ready_for_pickup',count(*) FILTER(WHERE f.delivery_status='ready_for_pickup')::integer,
  'assigned',count(*) FILTER(WHERE f.delivery_status='assigned')::integer,
  'awaiting_acceptance',count(*) FILTER(WHERE f.delivery_status='assigned' AND f.courier_accepted_at IS NULL)::integer,
  'picked_up',count(*) FILTER(WHERE f.delivery_status='picked_up')::integer,
  'in_transit',count(*) FILTER(WHERE f.delivery_status='in_transit')::integer,
  'delivered',count(*) FILTER(WHERE f.delivery_status='delivered')::integer,
  'failed',count(*) FILTER(WHERE f.delivery_status='failed')::integer,
  'returned',count(*) FILTER(WHERE f.delivery_status='returned')::integer,
  'overdue',count(*) FILTER(WHERE f.delivery_status IN ('assigned','picked_up','in_transit') AND f.updated_at < now()-interval '24 hours')::integer,
  'recent_exceptions',COALESCE((
   SELECT jsonb_agg(jsonb_build_object(
    'reference',o.order_reference,'status',fx.delivery_status,'updated_at',fx.updated_at,
    'courier',fx.courier_name
   ) ORDER BY fx.updated_at DESC)
   FROM (
    SELECT f2.order_id,f2.delivery_status,f2.updated_at,f2.courier_name
    FROM private.whatsapp_order_fulfillments f2
    WHERE f2.shop_id=v_shop_id AND f2.delivery_status IN ('failed','returned')
    ORDER BY f2.updated_at DESC LIMIT 5
   ) fx
   JOIN public.orders o ON o.id=fx.order_id AND o.shop_id=v_shop_id
  ),'[]'::jsonb)
 ) INTO v_result
 FROM private.whatsapp_order_fulfillments f
 WHERE f.shop_id=v_shop_id;

 RETURN COALESCE(v_result,'{}'::jsonb);
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_manager_delivery_snapshot(text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_delivery_snapshot(text) TO service_role;
