-- Ensure WhatsApp stock adjustments respect both reserved and blocked units.
-- Blocked units (for example damaged goods) remain on-hand but are not available.
CREATE OR REPLACE FUNCTION public.whatsapp_inventory_adjust_stock(
  p_sender_hash text,
  p_product_name text,
  p_delta bigint,
  p_request_id uuid,
  p_note text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_user_id uuid;
  v_role text;
  v_product_id uuid;
  v_product_name text;
  v_matches integer;
  v_location_id uuid;
  v_on_hand bigint;
  v_reserved bigint;
  v_blocked bigint;
  v_new_on_hand bigint;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$'
    OR p_product_name IS NULL OR char_length(btrim(p_product_name)) NOT BETWEEN 1 AND 150
    OR p_delta IS NULL OR p_delta=0 OR abs(p_delta)>1000000000
    OR p_request_id IS NULL OR (p_note IS NOT NULL AND char_length(p_note)>500) THEN
    RAISE EXCEPTION 'Invalid stock adjustment';
  END IF;

  SELECT c.shop_id,c.user_id,c.operator_role
  INTO v_shop_id,v_user_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c;

  IF NOT FOUND OR v_role NOT IN ('owner','manager') THEN
    RAISE EXCEPTION 'Permission denied';
  END IF;

  IF EXISTS (
    SELECT 1 FROM private.inventory_movements
    WHERE request_id=p_request_id
  ) THEN
    RETURN jsonb_build_object('success',true,'duplicate',true);
  END IF;

  SELECT count(*)::integer INTO v_matches
  FROM public.products p
  WHERE p.shop_id=v_shop_id
    AND lower(btrim(p.name))=lower(btrim(p_product_name));

  IF v_matches=0 THEN RAISE EXCEPTION 'Product not found'; END IF;
  IF v_matches>1 THEN RAISE EXCEPTION 'Product name is ambiguous'; END IF;

  SELECT p.id,p.name INTO v_product_id,v_product_name
  FROM public.products p
  WHERE p.shop_id=v_shop_id
    AND lower(btrim(p.name))=lower(btrim(p_product_name))
  FOR UPDATE;

  SELECT l.id INTO v_location_id
  FROM private.inventory_locations l
  WHERE l.shop_id=v_shop_id AND l.is_active=true
  ORDER BY l.priority,l.created_at
  LIMIT 1;

  IF v_location_id IS NULL THEN RAISE EXCEPTION 'No active inventory location'; END IF;

  INSERT INTO private.inventory_product_settings(shop_id,product_id,tracking_enabled)
  VALUES(v_shop_id,v_product_id,true)
  ON CONFLICT(shop_id,product_id)
  DO UPDATE SET tracking_enabled=true,updated_at=now();

  INSERT INTO private.inventory_balances(shop_id,location_id,product_id,on_hand)
  VALUES(v_shop_id,v_location_id,v_product_id,0)
  ON CONFLICT(location_id,product_id) DO NOTHING;

  SELECT b.on_hand,b.reserved,b.blocked
  INTO v_on_hand,v_reserved,v_blocked
  FROM private.inventory_balances b
  WHERE b.location_id=v_location_id AND b.product_id=v_product_id
  FOR UPDATE;

  v_new_on_hand:=v_on_hand+p_delta;

  IF v_new_on_hand < v_reserved+v_blocked OR v_new_on_hand < 0 THEN
    RAISE EXCEPTION 'Adjustment would reduce stock below reserved and blocked quantity';
  END IF;

  UPDATE private.inventory_balances
  SET on_hand=v_new_on_hand,updated_at=now()
  WHERE location_id=v_location_id AND product_id=v_product_id;

  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,
    request_id,actor_user_id,note
  ) VALUES (
    v_shop_id,v_location_id,v_product_id,
    CASE WHEN p_delta>0 THEN 'adjustment_in' ELSE 'adjustment_out' END,
    abs(p_delta),p_delta,p_request_id,v_user_id,p_note
  );

  RETURN jsonb_build_object(
    'success',true,
    'product_id',v_product_id,
    'product_name',v_product_name,
    'on_hand',v_new_on_hand,
    'reserved',v_reserved,
    'blocked',v_blocked,
    'available',v_new_on_hand-v_reserved-v_blocked
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_inventory_adjust_stock(text,text,bigint,uuid,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_inventory_adjust_stock(text,text,bigint,uuid,text)
  TO service_role;
