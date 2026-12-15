CREATE OR REPLACE FUNCTION private.whatsapp_inventory_update_stock_at_location(p_sender_hash text, p_product_name text, p_location_name text, p_action text, p_quantity bigint, p_request_id uuid, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_shop_id uuid; v_user_id uuid; v_role text; v_product_id uuid; v_product_name text;
  v_product_matches integer; v_location_id uuid; v_location_name text; v_location_matches integer;
  v_old_on_hand bigint; v_reserved bigint; v_blocked bigint; v_delta bigint;
  v_new_on_hand bigint; v_movement_type text;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$'
    OR p_product_name IS NULL OR char_length(btrim(p_product_name)) NOT BETWEEN 1 AND 150
    OR p_location_name IS NULL OR char_length(btrim(p_location_name)) NOT BETWEEN 2 AND 100
    OR p_action NOT IN ('set','add','subtract')
    OR p_quantity IS NULL OR p_quantity < 0 OR p_quantity > 1000000000
    OR (p_action <> 'set' AND p_quantity < 1)
    OR p_request_id IS NULL OR (p_note IS NOT NULL AND char_length(p_note)>500) THEN
    RAISE EXCEPTION 'Invalid stock request';
  END IF;

  SELECT c.shop_id,c.user_id,c.operator_role INTO v_shop_id,v_user_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c;
  IF NOT FOUND OR v_role NOT IN ('owner','manager','staff') THEN RAISE EXCEPTION 'Permission denied'; END IF;

  SELECT count(*)::integer INTO v_location_matches
  FROM private.inventory_locations l
  WHERE l.shop_id=v_shop_id AND l.is_active=true
    AND lower(btrim(l.name))=lower(btrim(p_location_name));
  IF v_location_matches=0 THEN RAISE EXCEPTION 'Active inventory location not found'; END IF;
  IF v_location_matches>1 THEN RAISE EXCEPTION 'Inventory location name is ambiguous'; END IF;

  SELECT l.id,l.name INTO v_location_id,v_location_name
  FROM private.inventory_locations l
  WHERE l.shop_id=v_shop_id AND l.is_active=true
    AND lower(btrim(l.name))=lower(btrim(p_location_name))
  FOR SHARE;

  IF v_role='staff' AND NOT EXISTS (
    SELECT 1 FROM private.whatsapp_operator_location_access a
    WHERE a.shop_id=v_shop_id AND a.sender_hash=p_sender_hash AND a.location_id=v_location_id
  ) THEN RAISE EXCEPTION 'Staff operator is not assigned to this location'; END IF;

  IF EXISTS (SELECT 1 FROM private.inventory_movements m WHERE m.shop_id=v_shop_id AND m.request_id=p_request_id) THEN
    RETURN jsonb_build_object('success',true,'duplicate',true);
  END IF;

  SELECT count(*)::integer INTO v_product_matches FROM public.products p
  WHERE p.shop_id=v_shop_id AND lower(btrim(p.name))=lower(btrim(p_product_name));
  IF v_product_matches=0 THEN RAISE EXCEPTION 'Product not found'; END IF;
  IF v_product_matches>1 THEN RAISE EXCEPTION 'Product name is ambiguous'; END IF;

  SELECT p.id,p.name INTO v_product_id,v_product_name FROM public.products p
  WHERE p.shop_id=v_shop_id AND lower(btrim(p.name))=lower(btrim(p_product_name)) FOR UPDATE;

  INSERT INTO private.inventory_product_settings(shop_id,product_id,tracking_enabled)
  VALUES(v_shop_id,v_product_id,true)
  ON CONFLICT(shop_id,product_id) DO UPDATE SET tracking_enabled=true,updated_at=now();

  INSERT INTO private.inventory_balances(shop_id,location_id,product_id,on_hand)
  VALUES(v_shop_id,v_location_id,v_product_id,0)
  ON CONFLICT(location_id,product_id) DO NOTHING;

  SELECT b.on_hand,b.reserved,b.blocked INTO v_old_on_hand,v_reserved,v_blocked
  FROM private.inventory_balances b
  WHERE b.shop_id=v_shop_id AND b.location_id=v_location_id AND b.product_id=v_product_id FOR UPDATE;

  IF p_action='set' THEN v_new_on_hand:=p_quantity; v_delta:=v_new_on_hand-v_old_on_hand;
  ELSIF p_action='add' THEN v_delta:=p_quantity; v_new_on_hand:=v_old_on_hand+v_delta;
  ELSE v_delta:=-p_quantity; v_new_on_hand:=v_old_on_hand+v_delta;
  END IF;

  IF v_new_on_hand < v_reserved+v_blocked OR v_new_on_hand < 0 THEN
    RAISE EXCEPTION 'Stock cannot be reduced below reserved and blocked quantity';
  END IF;

  IF v_delta=0 THEN
    RETURN jsonb_build_object('success',true,'unchanged',true,'product_id',v_product_id,
      'product_name',v_product_name,'location',v_location_name,'on_hand',v_new_on_hand,
      'reserved',v_reserved,'blocked',v_blocked,'available',v_new_on_hand-v_reserved-v_blocked);
  END IF;

  UPDATE private.inventory_balances SET on_hand=v_new_on_hand,updated_at=now()
  WHERE shop_id=v_shop_id AND location_id=v_location_id AND product_id=v_product_id;

  v_movement_type:=CASE
    WHEN p_action='set' AND v_old_on_hand=0 AND v_delta>0 THEN 'opening'
    WHEN p_action='set' AND v_delta>0 THEN 'receive'
    WHEN p_action='set' AND v_delta<0 THEN 'adjustment_out'
    WHEN v_delta>0 THEN 'adjustment_in'
    ELSE 'adjustment_out' END;

  INSERT INTO private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,
    delta_on_hand,request_id,actor_user_id,note)
  VALUES(v_shop_id,v_location_id,v_product_id,v_movement_type,abs(v_delta),v_delta,
    p_request_id,v_user_id,COALESCE(NULLIF(btrim(p_note),''),'WhatsApp stock update at '||v_location_name));

  RETURN jsonb_build_object('success',true,'product_id',v_product_id,'product_name',v_product_name,
    'location_id',v_location_id,'location',v_location_name,'on_hand',v_new_on_hand,
    'reserved',v_reserved,'blocked',v_blocked,'available',v_new_on_hand-v_reserved-v_blocked);
END;
$function$


CREATE OR REPLACE FUNCTION public.whatsapp_inventory_set_stock_at_location(p_sender_hash text, p_product_name text, p_location_name text, p_quantity bigint, p_request_id uuid, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT private.whatsapp_inventory_update_stock_at_location(
    p_sender_hash,p_product_name,p_location_name,'set',p_quantity,p_request_id,p_note
  );
$function$


CREATE OR REPLACE FUNCTION public.whatsapp_inventory_adjust_stock_at_location(p_sender_hash text, p_product_name text, p_location_name text, p_delta bigint, p_request_id uuid, p_note text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT private.whatsapp_inventory_update_stock_at_location(
    p_sender_hash,p_product_name,p_location_name,
    CASE WHEN p_delta>0 THEN 'add' ELSE 'subtract' END,
    abs(p_delta),p_request_id,p_note
  );
$function$


CREATE OR REPLACE FUNCTION public.whatsapp_inventory_locations(p_sender_hash text)
 RETURNS TABLE(location_name text, location_type text, tracked_products bigint, on_hand bigint, reserved bigint, blocked bigint, available bigint)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_shop_id uuid; v_role text;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid manager identity';
  END IF;
  SELECT c.shop_id,c.operator_role INTO v_shop_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c;
  IF NOT FOUND OR v_role NOT IN ('owner','manager','staff') THEN
    RAISE EXCEPTION 'Permission denied';
  END IF;

  RETURN QUERY
  SELECT l.name,l.location_type,
    count(DISTINCT b.product_id)::bigint,
    COALESCE(sum(b.on_hand),0)::bigint,
    COALESCE(sum(b.reserved),0)::bigint,
    COALESCE(sum(b.blocked),0)::bigint,
    COALESCE(sum(b.available),0)::bigint
  FROM private.inventory_locations l
  LEFT JOIN private.inventory_balances b
    ON b.shop_id=l.shop_id AND b.location_id=l.id
  WHERE l.shop_id=v_shop_id AND l.is_active=true
    AND (
      v_role IN ('owner','manager')
      OR EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access a
        WHERE a.shop_id=v_shop_id AND a.sender_hash=p_sender_hash
          AND a.location_id=l.id)
    )
  GROUP BY l.id,l.name,l.location_type,l.priority
  ORDER BY l.priority,l.name;
END;
$function$


CREATE OR REPLACE FUNCTION public.whatsapp_inventory_products_at_location(p_sender_hash text, p_location_name text)
 RETURNS TABLE(product_name text, on_hand bigint, reserved bigint, blocked bigint, available bigint, low_stock boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_shop_id uuid; v_role text; v_location_id uuid; v_location_matches integer;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$'
    OR p_location_name IS NULL OR char_length(btrim(p_location_name)) NOT BETWEEN 2 AND 100 THEN
    RAISE EXCEPTION 'Invalid location request';
  END IF;
  SELECT c.shop_id,c.operator_role INTO v_shop_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c;
  IF NOT FOUND OR v_role NOT IN ('owner','manager','staff') THEN
    RAISE EXCEPTION 'Permission denied';
  END IF;

  SELECT count(*)::integer INTO v_location_matches
  FROM private.inventory_locations l
  WHERE l.shop_id=v_shop_id AND l.is_active=true
    AND lower(btrim(l.name))=lower(btrim(p_location_name))
    AND (
      v_role IN ('owner','manager')
      OR EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access a
        WHERE a.shop_id=v_shop_id AND a.sender_hash=p_sender_hash
          AND a.location_id=l.id)
    );
  IF v_location_matches=0 THEN
    RAISE EXCEPTION 'Active or assigned inventory location not found';
  END IF;
  IF v_location_matches>1 THEN RAISE EXCEPTION 'Inventory location name is ambiguous'; END IF;

  SELECT l.id INTO v_location_id
  FROM private.inventory_locations l
  WHERE l.shop_id=v_shop_id AND l.is_active=true
    AND lower(btrim(l.name))=lower(btrim(p_location_name))
    AND (
      v_role IN ('owner','manager')
      OR EXISTS(SELECT 1 FROM private.whatsapp_operator_location_access a
        WHERE a.shop_id=v_shop_id AND a.sender_hash=p_sender_hash
          AND a.location_id=l.id)
    );

  RETURN QUERY
  SELECT p.name,
    COALESCE(b.on_hand,0)::bigint,
    COALESCE(b.reserved,0)::bigint,
    COALESCE(b.blocked,0)::bigint,
    COALESCE(b.available,0)::bigint,
    COALESCE(b.available,0)<=s.low_stock_threshold
  FROM private.inventory_product_settings s
  JOIN public.products p ON p.id=s.product_id AND p.shop_id=s.shop_id
  LEFT JOIN private.inventory_balances b
    ON b.shop_id=s.shop_id AND b.location_id=v_location_id
    AND b.product_id=s.product_id
  WHERE s.shop_id=v_shop_id AND s.tracking_enabled=true
  ORDER BY p.name
  LIMIT 50;
END;
$function$


REVOKE ALL ON FUNCTION private.whatsapp_inventory_update_stock_at_location(text,text,text,text,bigint,uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION private.whatsapp_inventory_update_stock_at_location(text,text,text,text,bigint,uuid,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_inventory_set_stock_at_location(text,text,text,bigint,uuid,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_inventory_adjust_stock_at_location(text,text,text,bigint,uuid,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_inventory_locations(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_inventory_products_at_location(text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_inventory_set_stock_at_location(text,text,text,bigint,uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_inventory_adjust_stock_at_location(text,text,text,bigint,uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_inventory_locations(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_inventory_products_at_location(text,text) TO service_role;