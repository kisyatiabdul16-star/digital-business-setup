-- Restrict WhatsApp staff inventory reads to their assigned active branches/warehouses.
-- Owners and managers retain shop-wide visibility. Staff with no active assignment fail closed.

CREATE OR REPLACE FUNCTION public.whatsapp_inventory_products(p_sender_hash text)
RETURNS TABLE(product_name text, on_hand bigint, reserved bigint, available bigint, low_stock boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_role text;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid manager identity';
  END IF;

  SELECT c.shop_id, c.operator_role
  INTO v_shop_id, v_role
  FROM public.whatsapp_manager_context(p_sender_hash) AS c;

  IF NOT FOUND OR v_role NOT IN ('owner','manager','staff') THEN
    RAISE EXCEPTION 'Permission denied';
  END IF;

  IF v_role = 'staff' AND NOT EXISTS (
    SELECT 1
    FROM private.whatsapp_operator_location_access AS a
    JOIN private.inventory_locations AS l
      ON l.shop_id = a.shop_id
     AND l.id = a.location_id
     AND l.is_active = true
    WHERE a.shop_id = v_shop_id
      AND a.sender_hash = p_sender_hash
  ) THEN
    RAISE EXCEPTION 'Staff location access not assigned';
  END IF;

  RETURN QUERY
  SELECT
    p.name,
    COALESCE(sum(b.on_hand), 0)::bigint,
    COALESCE(sum(b.reserved), 0)::bigint,
    COALESCE(sum(b.available), 0)::bigint,
    COALESCE(sum(b.available), 0) <= s.low_stock_threshold
  FROM private.inventory_product_settings AS s
  JOIN public.products AS p
    ON p.id = s.product_id
   AND p.shop_id = s.shop_id
  LEFT JOIN private.inventory_locations AS l
    ON l.shop_id = s.shop_id
   AND l.is_active = true
  LEFT JOIN private.inventory_balances AS b
    ON b.shop_id = s.shop_id
   AND b.location_id = l.id
   AND b.product_id = s.product_id
  WHERE s.shop_id = v_shop_id
    AND s.tracking_enabled = true
    AND (
      v_role IN ('owner','manager')
      OR EXISTS (
        SELECT 1
        FROM private.whatsapp_operator_location_access AS a
        WHERE a.shop_id = v_shop_id
          AND a.sender_hash = p_sender_hash
          AND a.location_id = l.id
      )
    )
  GROUP BY p.id, p.name, s.low_stock_threshold
  ORDER BY p.name
  LIMIT 30;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_inventory_summary(p_sender_hash text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_role text;
  v_result jsonb;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid manager identity';
  END IF;

  SELECT c.shop_id, c.operator_role
  INTO v_shop_id, v_role
  FROM public.whatsapp_manager_context(p_sender_hash) AS c;

  IF NOT FOUND OR v_role NOT IN ('owner','manager','staff') THEN
    RAISE EXCEPTION 'Permission denied';
  END IF;

  IF v_role = 'staff' AND NOT EXISTS (
    SELECT 1
    FROM private.whatsapp_operator_location_access AS a
    JOIN private.inventory_locations AS l
      ON l.shop_id = a.shop_id
     AND l.id = a.location_id
     AND l.is_active = true
    WHERE a.shop_id = v_shop_id
      AND a.sender_hash = p_sender_hash
  ) THEN
    RAISE EXCEPTION 'Staff location access not assigned';
  END IF;

  WITH scoped_products AS (
    SELECT
      s.product_id,
      s.low_stock_threshold,
      COALESCE(sum(b.on_hand), 0)::bigint AS on_hand,
      COALESCE(sum(b.reserved), 0)::bigint AS reserved,
      COALESCE(sum(b.available), 0)::bigint AS available
    FROM private.inventory_product_settings AS s
    LEFT JOIN private.inventory_locations AS l
      ON l.shop_id = s.shop_id
     AND l.is_active = true
    LEFT JOIN private.inventory_balances AS b
      ON b.shop_id = s.shop_id
     AND b.location_id = l.id
     AND b.product_id = s.product_id
    WHERE s.shop_id = v_shop_id
      AND s.tracking_enabled = true
      AND (
        v_role IN ('owner','manager')
        OR EXISTS (
          SELECT 1
          FROM private.whatsapp_operator_location_access AS a
          WHERE a.shop_id = v_shop_id
            AND a.sender_hash = p_sender_hash
            AND a.location_id = l.id
        )
      )
    GROUP BY s.product_id, s.low_stock_threshold
  )
  SELECT jsonb_build_object(
    'tracked_products', count(*),
    'on_hand', COALESCE(sum(on_hand), 0),
    'reserved', COALESCE(sum(reserved), 0),
    'available', COALESCE(sum(available), 0),
    'low_stock', count(*) FILTER (WHERE available <= low_stock_threshold),
    'out_of_stock', count(*) FILTER (WHERE available = 0)
  )
  INTO v_result
  FROM scoped_products;

  RETURN COALESCE(v_result, '{}'::jsonb);
END;
$function$;
