-- Fix role variable clobbering in new stock transfer requests.
-- A no-row SELECT INTO resets only its target variables; keep the operator role
-- separate from the existing transfer status used for idempotent retries.
CREATE OR REPLACE FUNCTION public.whatsapp_create_stock_transfer(
  p_shop_id uuid,
  p_source_location text,
  p_destination_location text,
  p_product_name text,
  p_quantity bigint,
  p_sender_hash text,
  p_request_id uuid,
  p_note text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_operator_role text;
  v_existing_status text;
  v_product_id uuid;
  v_product_name text;
  v_source uuid;
  v_dest uuid;
  v_ref text;
  v_id uuid;
  v_available bigint;
BEGIN
  IF p_shop_id IS NULL
     OR p_sender_hash !~ '^[0-9a-f]{64}$'
     OR p_request_id IS NULL
     OR p_quantity NOT BETWEEN 1 AND 1000000000
     OR pg_catalog.length(pg_catalog.btrim(p_product_name)) NOT BETWEEN 1 AND 150
     OR pg_catalog.length(pg_catalog.btrim(p_source_location)) NOT BETWEEN 1 AND 120
     OR pg_catalog.length(pg_catalog.btrim(p_destination_location)) NOT BETWEEN 1 AND 120
     OR (p_note IS NOT NULL AND pg_catalog.length(p_note) > 500) THEN
    RAISE EXCEPTION 'Invalid stock transfer request';
  END IF;

  SELECT o.operator_role
  INTO v_operator_role
  FROM private.whatsapp_merchant_operators o
  WHERE o.shop_id = p_shop_id
    AND o.sender_hash = p_sender_hash
    AND o.status = 'active'
    AND o.revoked_at IS NULL
    AND o.operator_role IN ('owner', 'manager')
  LIMIT 1;

  IF v_operator_role IS NULL THEN
    RAISE EXCEPTION 'Active owner or manager required';
  END IF;

  SELECT t.id, t.transfer_reference, t.status
  INTO v_id, v_ref, v_existing_status
  FROM private.whatsapp_stock_transfers t
  WHERE t.shop_id = p_shop_id
    AND t.request_id = p_request_id;

  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'success', true,
      'duplicate', true,
      'transfer_id', v_id,
      'reference', v_ref,
      'status', v_existing_status
    );
  END IF;

  SELECT l.id
  INTO v_source
  FROM private.inventory_locations l
  WHERE l.shop_id = p_shop_id
    AND l.is_active
    AND pg_catalog.lower(pg_catalog.btrim(l.name)) = pg_catalog.lower(pg_catalog.btrim(p_source_location));

  SELECT l.id
  INTO v_dest
  FROM private.inventory_locations l
  WHERE l.shop_id = p_shop_id
    AND l.is_active
    AND pg_catalog.lower(pg_catalog.btrim(l.name)) = pg_catalog.lower(pg_catalog.btrim(p_destination_location));

  IF v_source IS NULL OR v_dest IS NULL THEN
    RAISE EXCEPTION 'Active source and destination locations required';
  END IF;

  IF v_source = v_dest THEN
    RAISE EXCEPTION 'Source and destination must differ';
  END IF;

  SELECT p.id, p.name
  INTO v_product_id, v_product_name
  FROM public.products p
  WHERE p.shop_id = p_shop_id
    AND p.is_available
    AND pg_catalog.lower(pg_catalog.btrim(p.name)) = pg_catalog.lower(pg_catalog.btrim(p_product_name))
  LIMIT 1;

  IF v_product_id IS NULL THEN
    RAISE EXCEPTION 'Available product not found';
  END IF;

  SELECT pg_catalog.greatest(
    COALESCE(b.available, b.on_hand - b.reserved - b.blocked, 0),
    0
  )
  INTO v_available
  FROM private.inventory_balances b
  WHERE b.shop_id = p_shop_id
    AND b.location_id = v_source
    AND b.product_id = v_product_id;

  IF COALESCE(v_available, 0) < p_quantity THEN
    RAISE EXCEPTION 'Insufficient available source stock';
  END IF;

  v_ref := 'TR-' || pg_catalog.upper(
    pg_catalog.substr(pg_catalog.replace(gen_random_uuid()::text, '-', ''), 1, 10)
  );

  INSERT INTO private.whatsapp_stock_transfers(
    shop_id, transfer_reference, request_id, product_id, product_name_snapshot,
    source_location_id, destination_location_id, quantity, requested_by_sender_hash, note
  )
  VALUES (
    p_shop_id, v_ref, p_request_id, v_product_id, v_product_name,
    v_source, v_dest, p_quantity, p_sender_hash, NULLIF(pg_catalog.btrim(p_note), '')
  )
  RETURNING id INTO v_id;

  INSERT INTO private.whatsapp_stock_transfer_events(
    shop_id, transfer_id, event_type, actor_sender_hash, actor_role, note
  )
  VALUES (
    p_shop_id, v_id, 'requested', p_sender_hash, v_operator_role,
    NULLIF(pg_catalog.btrim(p_note), '')
  );

  RETURN pg_catalog.jsonb_build_object(
    'success', true, 'transfer_id', v_id, 'reference', v_ref,
    'status', 'requested', 'quantity', p_quantity, 'product', v_product_name
  );
END;
$function$;
