-- Restrict WhatsApp staff read summaries to their explicitly assigned branches.
-- Owners and managers retain shop-wide visibility. This migration changes no data.

CREATE OR REPLACE FUNCTION public.whatsapp_manager_orders(p_sender_hash text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_role text;
BEGIN
  SELECT c.shop_id, c.operator_role
    INTO v_shop_id, v_role
  FROM public.whatsapp_manager_context(p_sender_hash) AS c;

  IF NOT FOUND OR v_role NOT IN ('owner','manager','staff') THEN
    RAISE EXCEPTION 'Active WhatsApp operator required';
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

  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'reference', q.order_reference,
        'status', q.status,
        'total', q.total_amount,
        'currency', q.currency,
        'created_at', q.created_at
      )
      ORDER BY q.created_at DESC
    )
    FROM (
      SELECT o.order_reference,o.status,
             CASE
               WHEN v_role IN ('owner','manager') THEN o.total_amount
               ELSE (
                 SELECT COALESCE(pg_catalog.sum(oi.line_total),0)
                 FROM public.order_items AS oi
                 WHERE oi.order_id = o.id
                   AND EXISTS (
                     SELECT 1
                     FROM private.inventory_movements AS scoped_m
                     JOIN private.whatsapp_operator_location_access AS scoped_a
                       ON scoped_a.shop_id = scoped_m.shop_id
                      AND scoped_a.location_id = scoped_m.location_id
                      AND scoped_a.sender_hash = p_sender_hash
                     JOIN private.inventory_locations AS scoped_l
                       ON scoped_l.shop_id = scoped_a.shop_id
                      AND scoped_l.id = scoped_a.location_id
                      AND scoped_l.is_active = true
                     WHERE scoped_m.shop_id = o.shop_id
                       AND scoped_m.reference_type = 'order'
                       AND scoped_m.reference_id = o.id
                       AND scoped_m.order_item_id = oi.id
                   )
               )
             END AS total_amount,
             o.currency,o.created_at
      FROM public.orders AS o
      WHERE o.shop_id = v_shop_id
        AND (
          v_role IN ('owner','manager')
          OR EXISTS (
            SELECT 1
            FROM private.inventory_movements AS m
            JOIN private.whatsapp_operator_location_access AS a
              ON a.shop_id = m.shop_id
             AND a.location_id = m.location_id
             AND a.sender_hash = p_sender_hash
            JOIN private.inventory_locations AS l
              ON l.shop_id = a.shop_id
             AND l.id = a.location_id
             AND l.is_active = true
            WHERE m.shop_id = o.shop_id
              AND m.reference_type = 'order'
              AND m.reference_id = o.id
          )
        )
      ORDER BY o.created_at DESC
      LIMIT 5
    ) AS q
  ), '[]'::jsonb);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_products(p_sender_hash text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_role text;
BEGIN
  SELECT c.shop_id, c.operator_role
    INTO v_shop_id, v_role
  FROM public.whatsapp_manager_context(p_sender_hash) AS c;

  IF NOT FOUND OR v_role NOT IN ('owner','manager','staff') THEN
    RAISE EXCEPTION 'Active WhatsApp operator required';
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

  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(
      pg_catalog.jsonb_build_object(
        'name', q.name,
        'price', q.price,
        'available', q.is_available
      )
      ORDER BY q.created_at DESC
    )
    FROM (
      SELECT p.name,p.price,p.is_available,p.created_at
      FROM public.products AS p
      WHERE p.shop_id = v_shop_id
        AND (
          v_role IN ('owner','manager')
          OR EXISTS (
            SELECT 1
            FROM private.inventory_balances AS b
            JOIN private.whatsapp_operator_location_access AS a
              ON a.shop_id = b.shop_id
             AND a.location_id = b.location_id
             AND a.sender_hash = p_sender_hash
            JOIN private.inventory_locations AS l
              ON l.shop_id = a.shop_id
             AND l.id = a.location_id
             AND l.is_active = true
            WHERE b.shop_id = p.shop_id
              AND b.product_id = p.id
          )
          OR EXISTS (
            SELECT 1
            FROM private.inventory_variant_balances AS vb
            JOIN private.whatsapp_operator_location_access AS a
              ON a.shop_id = vb.shop_id
             AND a.location_id = vb.location_id
             AND a.sender_hash = p_sender_hash
            JOIN private.inventory_locations AS l
              ON l.shop_id = a.shop_id
             AND l.id = a.location_id
             AND l.is_active = true
            WHERE vb.shop_id = p.shop_id
              AND vb.product_id = p.id
          )
        )
      ORDER BY p.created_at DESC
      LIMIT 10
    ) AS q
  ), '[]'::jsonb);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_summary(p_sender_hash text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_shop_name text;
  v_role text;
BEGIN
  SELECT c.shop_id,c.shop_name,c.operator_role
    INTO v_shop_id,v_shop_name,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) AS c;

  IF NOT FOUND OR v_role NOT IN ('owner','manager','staff') THEN
    RAISE EXCEPTION 'Active WhatsApp operator required';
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

  RETURN pg_catalog.jsonb_build_object(
    'shop_name', v_shop_name,
    'products_total', (
      SELECT pg_catalog.count(*)
      FROM public.products AS p
      WHERE p.shop_id = v_shop_id
        AND (
          v_role IN ('owner','manager')
          OR EXISTS (
            SELECT 1
            FROM private.inventory_balances AS b
            JOIN private.whatsapp_operator_location_access AS a
              ON a.shop_id = b.shop_id
             AND a.location_id = b.location_id
             AND a.sender_hash = p_sender_hash
            JOIN private.inventory_locations AS l
              ON l.shop_id = a.shop_id
             AND l.id = a.location_id
             AND l.is_active = true
            WHERE b.shop_id = p.shop_id
              AND b.product_id = p.id
          )
          OR EXISTS (
            SELECT 1
            FROM private.inventory_variant_balances AS vb
            JOIN private.whatsapp_operator_location_access AS a
              ON a.shop_id = vb.shop_id
             AND a.location_id = vb.location_id
             AND a.sender_hash = p_sender_hash
            JOIN private.inventory_locations AS l
              ON l.shop_id = a.shop_id
             AND l.id = a.location_id
             AND l.is_active = true
            WHERE vb.shop_id = p.shop_id
              AND vb.product_id = p.id
          )
        )
    ),
    'products_available', (
      SELECT pg_catalog.count(*)
      FROM public.products AS p
      WHERE p.shop_id = v_shop_id
        AND p.is_available = true
        AND (
          v_role IN ('owner','manager')
          OR EXISTS (
            SELECT 1
            FROM private.inventory_balances AS b
            JOIN private.whatsapp_operator_location_access AS a
              ON a.shop_id = b.shop_id
             AND a.location_id = b.location_id
             AND a.sender_hash = p_sender_hash
            JOIN private.inventory_locations AS l
              ON l.shop_id = a.shop_id
             AND l.id = a.location_id
             AND l.is_active = true
            WHERE b.shop_id = p.shop_id
              AND b.product_id = p.id
          )
          OR EXISTS (
            SELECT 1
            FROM private.inventory_variant_balances AS vb
            JOIN private.whatsapp_operator_location_access AS a
              ON a.shop_id = vb.shop_id
             AND a.location_id = vb.location_id
             AND a.sender_hash = p_sender_hash
            JOIN private.inventory_locations AS l
              ON l.shop_id = a.shop_id
             AND l.id = a.location_id
             AND l.is_active = true
            WHERE vb.shop_id = p.shop_id
              AND vb.product_id = p.id
          )
        )
    ),
    'orders_total', (
      SELECT pg_catalog.count(*)
      FROM public.orders AS o
      WHERE o.shop_id = v_shop_id
        AND (
          v_role IN ('owner','manager')
          OR EXISTS (
            SELECT 1
            FROM private.inventory_movements AS m
            JOIN private.whatsapp_operator_location_access AS a
              ON a.shop_id = m.shop_id
             AND a.location_id = m.location_id
             AND a.sender_hash = p_sender_hash
            JOIN private.inventory_locations AS l
              ON l.shop_id = a.shop_id
             AND l.id = a.location_id
             AND l.is_active = true
            WHERE m.shop_id = o.shop_id
              AND m.reference_type = 'order'
              AND m.reference_id = o.id
          )
        )
    ),
    'orders_pending', (
      SELECT pg_catalog.count(*)
      FROM public.orders AS o
      WHERE o.shop_id = v_shop_id
        AND o.status = 'pending'
        AND (
          v_role IN ('owner','manager')
          OR EXISTS (
            SELECT 1
            FROM private.inventory_movements AS m
            JOIN private.whatsapp_operator_location_access AS a
              ON a.shop_id = m.shop_id
             AND a.location_id = m.location_id
             AND a.sender_hash = p_sender_hash
            JOIN private.inventory_locations AS l
              ON l.shop_id = a.shop_id
             AND l.id = a.location_id
             AND l.is_active = true
            WHERE m.shop_id = o.shop_id
              AND m.reference_type = 'order'
              AND m.reference_id = o.id
          )
        )
    ),
    'orders_today', (
      SELECT pg_catalog.count(*)
      FROM public.orders AS o
      WHERE o.shop_id = v_shop_id
        AND o.created_at >= pg_catalog.date_trunc('day',pg_catalog.now())
        AND (
          v_role IN ('owner','manager')
          OR EXISTS (
            SELECT 1
            FROM private.inventory_movements AS m
            JOIN private.whatsapp_operator_location_access AS a
              ON a.shop_id = m.shop_id
             AND a.location_id = m.location_id
             AND a.sender_hash = p_sender_hash
            JOIN private.inventory_locations AS l
              ON l.shop_id = a.shop_id
             AND l.id = a.location_id
             AND l.is_active = true
            WHERE m.shop_id = o.shop_id
              AND m.reference_type = 'order'
              AND m.reference_id = o.id
          )
        )
    )
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_manager_orders(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_orders(text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_manager_products(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_products(text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_manager_summary(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_summary(text) TO service_role;
