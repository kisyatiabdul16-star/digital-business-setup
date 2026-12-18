-- Until the dedicated damaged/lost write-off ledger is implemented, do not book exceptions as sale_commit.
CREATE OR REPLACE FUNCTION public.seller_record_order_fulfillment_dispatch(p_order_id uuid, p_request_id uuid, p_items jsonb, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
 v_shop_id uuid; v_item jsonb; v_order_item_id uuid; v_qty bigint; v_damaged bigint; v_lost bigint;
 v_already_dispatched bigint; v_reserved bigint; v_remaining bigint; v_take bigint;
 v_balance record; v_applied bigint:=0; v_result jsonb:='[]'::jsonb; v_existing jsonb; v_item_qty bigint;
BEGIN
 IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required'; END IF;
 IF p_order_id IS NULL OR p_request_id IS NULL OR p_items IS NULL OR jsonb_typeof(p_items)<>'array' OR jsonb_array_length(p_items)=0 THEN RAISE EXCEPTION 'Order, request id and non-empty item array are required'; END IF;
 SELECT o.shop_id INTO v_shop_id FROM public.orders o JOIN public.shops s ON s.id=o.shop_id WHERE o.id=p_order_id AND s.owner_id=auth.uid() FOR UPDATE OF o;
 IF NOT FOUND THEN RAISE EXCEPTION 'Order not found or access denied'; END IF;
 IF (SELECT count(*) FROM jsonb_array_elements(p_items)) <> (SELECT count(DISTINCT value->>'order_item_id') FROM jsonb_array_elements(p_items)) THEN RAISE EXCEPTION 'Duplicate order_item_id in one dispatch request'; END IF;
 IF EXISTS(SELECT 1 FROM private.order_fulfillment_item_events e WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id AND e.request_id=p_request_id) THEN
  SELECT jsonb_agg(jsonb_build_object('order_item_id',e.order_item_id,'quantity_dispatched',e.quantity_dispatched,'quantity_damaged',e.quantity_damaged,'quantity_lost',e.quantity_lost)) INTO v_existing
  FROM private.order_fulfillment_item_events e WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id AND e.request_id=p_request_id;
  RETURN jsonb_build_object('status','already_applied','items',coalesce(v_existing,'[]'::jsonb));
 END IF;
 IF (SELECT status FROM public.orders WHERE id=p_order_id)<>'confirmed' THEN RAISE EXCEPTION 'Only confirmed orders can be dispatched in parts'; END IF;
 FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
  v_order_item_id:=(v_item->>'order_item_id')::uuid; v_qty:=(v_item->>'quantity_dispatched')::bigint;
  v_damaged:=coalesce((v_item->>'quantity_damaged')::bigint,0); v_lost:=coalesce((v_item->>'quantity_lost')::bigint,0);
  IF v_order_item_id IS NULL OR v_qty IS NULL OR v_qty<=0 OR v_damaged<0 OR v_lost<0 OR v_damaged+v_lost>v_qty THEN RAISE EXCEPTION 'Invalid fulfillment quantities'; END IF;
  IF v_damaged<>0 OR v_lost<>0 THEN RAISE EXCEPTION 'Partial dispatch currently accepts good units only; damaged/lost stock requires a separate exception workflow'; END IF;
  SELECT oi.quantity INTO v_item_qty FROM public.order_items oi WHERE oi.id=v_order_item_id AND oi.order_id=p_order_id AND oi.inventory_tracking_enabled_at_creation=true FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Tracked order item not found'; END IF;
  SELECT coalesce(sum(e.quantity_dispatched),0)::bigint INTO v_already_dispatched FROM private.order_fulfillment_item_events e WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id AND e.order_item_id=v_order_item_id;
  IF v_already_dispatched+v_qty>v_item_qty THEN RAISE EXCEPTION 'Dispatch exceeds ordered quantity'; END IF;
  SELECT coalesce(sum(m.delta_reserved),0)::bigint INTO v_reserved FROM private.inventory_movements m
   WHERE m.shop_id=v_shop_id AND m.reference_type='order' AND m.reference_id=p_order_id AND m.order_item_id=v_order_item_id AND m.movement_type IN ('reserve','release','sale_commit');
  IF v_qty>v_reserved THEN RAISE EXCEPTION 'Dispatch quantity exceeds outstanding reservation'; END IF;
  v_remaining:=v_qty;
  FOR v_balance IN
   SELECT m.location_id,m.product_id,m.variant_id,sum(m.delta_reserved)::bigint outstanding
   FROM private.inventory_movements m WHERE m.shop_id=v_shop_id AND m.reference_type='order' AND m.reference_id=p_order_id AND m.order_item_id=v_order_item_id
    AND m.movement_type IN ('reserve','release','sale_commit')
   GROUP BY m.location_id,m.product_id,m.variant_id HAVING sum(m.delta_reserved)>0
   ORDER BY m.location_id,m.product_id,m.variant_id NULLS FIRST
  LOOP
   EXIT WHEN v_remaining=0; v_take:=least(v_remaining,v_balance.outstanding);
   IF v_balance.variant_id IS NOT NULL THEN
    UPDATE private.inventory_variant_balances SET on_hand=on_hand-v_take,reserved=reserved-v_take,updated_at=now()
    WHERE shop_id=v_shop_id AND location_id=v_balance.location_id AND product_id=v_balance.product_id AND variant_id=v_balance.variant_id AND on_hand>=v_take AND reserved>=v_take;
   ELSE
    UPDATE private.inventory_balances SET on_hand=on_hand-v_take,reserved=reserved-v_take,updated_at=now()
    WHERE shop_id=v_shop_id AND location_id=v_balance.location_id AND product_id=v_balance.product_id AND on_hand>=v_take AND reserved>=v_take;
   END IF;
   IF NOT FOUND THEN RAISE EXCEPTION 'Inventory balance does not cover reserved dispatch quantity'; END IF;
   INSERT INTO private.inventory_movements(shop_id,location_id,product_id,variant_id,movement_type,quantity,delta_on_hand,delta_reserved,reference_type,reference_id,request_id,note,order_item_id)
   VALUES(v_shop_id,v_balance.location_id,v_balance.product_id,v_balance.variant_id,'sale_commit',v_take,-v_take,-v_take,'order',p_order_id,gen_random_uuid(),'Partial fulfillment dispatch commit',v_order_item_id);
   v_remaining:=v_remaining-v_take;
  END LOOP;
  IF v_remaining<>0 THEN RAISE EXCEPTION 'Reservation allocation is incomplete'; END IF;
  INSERT INTO private.order_fulfillment_item_events(shop_id,order_id,order_item_id,request_id,event_type,quantity_dispatched,quantity_damaged,quantity_lost,note,actor_user_id)
  VALUES(v_shop_id,p_order_id,v_order_item_id,p_request_id,'dispatch',v_qty,v_damaged,v_lost,nullif(btrim(p_note),''),auth.uid());
  v_applied:=v_applied+v_qty;
  v_result:=v_result||jsonb_build_array(jsonb_build_object('order_item_id',v_order_item_id,'quantity_dispatched',v_qty,'quantity_damaged',v_damaged,'quantity_lost',v_lost,'remaining_to_dispatch',v_item_qty-v_already_dispatched-v_qty));
 END LOOP;
 RETURN jsonb_build_object('status','applied','order_id',p_order_id,'quantity_committed',v_applied,'items',v_result,'note','Stock committed for dispatched quantities only; no customer sale payment handled.');
END;
$function$

