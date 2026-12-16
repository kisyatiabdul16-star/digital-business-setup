CREATE OR REPLACE FUNCTION public.create_public_order(p_shop_id uuid, p_customer_name text, p_customer_phone text, p_delivery_note text, p_items jsonb, p_request_id uuid)
 RETURNS TABLE(order_id uuid, order_reference text, total_amount numeric, currency text, whatsapp_phone text, replayed boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_shop_status text;
    v_currency text;
    v_whatsapp text;

    v_order_id uuid;
    v_order_reference text;
    v_total numeric;

    v_item_count integer;
    v_distinct_count integer;

    v_request_payload jsonb;
    v_existing_payload jsonb;
BEGIN
    -- Basic request validation.
    IF p_shop_id IS NULL OR p_request_id IS NULL THEN
        RAISE EXCEPTION 'Shop and request identifiers are required';
    END IF;

    IF p_customer_name IS NULL
       OR pg_catalog.char_length(pg_catalog.btrim(p_customer_name)) < 2
       OR pg_catalog.char_length(pg_catalog.btrim(p_customer_name)) > 100
    THEN
        RAISE EXCEPTION 'Invalid customer name';
    END IF;

    IF p_customer_phone IS NULL
       OR pg_catalog.char_length(pg_catalog.btrim(p_customer_phone)) < 9
       OR pg_catalog.char_length(pg_catalog.btrim(p_customer_phone)) > 20
       OR pg_catalog.btrim(p_customer_phone) !~ '^[+0-9() .-]{9,20}$'
       OR NOT (
            pg_catalog.char_length(
                pg_catalog.regexp_replace(p_customer_phone, '[^0-9]', '', 'g')
            ) BETWEEN 8 AND 15
       )
    THEN
        RAISE EXCEPTION 'Invalid customer phone';
    END IF;

    IF p_delivery_note IS NOT NULL
       AND pg_catalog.char_length(p_delivery_note) > 500
    THEN
        RAISE EXCEPTION 'Delivery note is too long';
    END IF;

    IF p_items IS NULL
       OR pg_catalog.jsonb_typeof(p_items) <> 'array'
       OR pg_catalog.jsonb_array_length(p_items) < 1
       OR pg_catalog.jsonb_array_length(p_items) > 100
    THEN
        RAISE EXCEPTION 'Order must contain between 1 and 100 items';
    END IF;

    -- Validate item structure and quantities before replay.
    SELECT
        count(*)::integer,
        count(DISTINCT (x.product_id, x.variant_id))::integer
    INTO v_item_count, v_distinct_count
    FROM pg_catalog.jsonb_to_recordset(p_items)
        AS x(product_id uuid, quantity integer, variant_id uuid);

    IF v_item_count < 1 OR v_item_count > 100 THEN
        RAISE EXCEPTION 'Invalid order items';
    END IF;

    IF v_item_count <> v_distinct_count THEN
        RAISE EXCEPTION 'Duplicate products are not allowed';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM pg_catalog.jsonb_to_recordset(p_items)
            AS x(product_id uuid, quantity integer, variant_id uuid)
        WHERE x.product_id IS NULL
           OR x.quantity IS NULL
           OR x.quantity < 1
           OR x.quantity > 10000
    ) THEN
        RAISE EXCEPTION 'Invalid product or quantity';
    END IF;

    -- Construct the same canonical payload used by store.html.
    v_request_payload := pg_catalog.jsonb_build_object(
        'shop_id', p_shop_id::text,
        'customer_name', pg_catalog.btrim(p_customer_name),
        'customer_phone', pg_catalog.btrim(p_customer_phone),
        'delivery_note',
            NULLIF(pg_catalog.btrim(COALESCE(p_delivery_note, '')), ''),
        'items', (
            SELECT pg_catalog.jsonb_agg(
                (
                    pg_catalog.jsonb_build_object(
                        'product_id', x.product_id::text,
                        'quantity', x.quantity
                    )
                    || CASE
                         WHEN x.variant_id IS NULL THEN '{}'::jsonb
                         ELSE pg_catalog.jsonb_build_object('variant_id', x.variant_id::text)
                       END
                )
                ORDER BY x.product_id::text COLLATE "C",
                         COALESCE(x.variant_id::text, '') COLLATE "C"
            )
            FROM pg_catalog.jsonb_to_recordset(p_items)
                AS x(product_id uuid, quantity integer, variant_id uuid)
        )
    );

    -- 6. Check for an existing request BEFORE checking product availability.
    SELECT
        o.id,
        o.order_reference,
        o.total_amount,
        o.currency,
        s.phone_whatsapp,
        o.client_request_payload
    INTO
        v_order_id,
        v_order_reference,
        v_total,
        v_currency,
        v_whatsapp,
        v_existing_payload
    FROM public.orders o
    JOIN public.shops s ON s.id = o.shop_id
    WHERE o.shop_id = p_shop_id
      AND o.client_request_id = p_request_id;

    IF FOUND THEN
        IF v_existing_payload IS DISTINCT FROM v_request_payload THEN
            RAISE EXCEPTION
                'Request ID has already been used with different order details';
        END IF;

        RETURN QUERY
        SELECT
            v_order_id,
            v_order_reference,
            v_total,
            v_currency,
            v_whatsapp,
            true;
        RETURN;
    END IF;

    -- 7. Only new orders need an active shop and available products.
    SELECT s.status, s.currency, s.phone_whatsapp
    INTO v_shop_status, v_currency, v_whatsapp
    FROM public.shops s
    WHERE s.id = p_shop_id;

    IF NOT FOUND OR v_shop_status <> 'active' THEN
        RAISE EXCEPTION 'Shop is unavailable';
    END IF;

    -- Lock products against concurrent price/availability changes.
    PERFORM p.id
    FROM public.products p
    JOIN pg_catalog.jsonb_to_recordset(p_items)
        AS x(product_id uuid, quantity integer, variant_id uuid)
        ON x.product_id = p.id
    WHERE p.shop_id = p_shop_id
      AND p.is_available = true
    ORDER BY p.id
    FOR SHARE OF p;

    -- Variants must belong to the selected product and shop and remain active.
    IF EXISTS (
        SELECT 1
        FROM pg_catalog.jsonb_to_recordset(p_items)
            AS x(product_id uuid, quantity integer, variant_id uuid)
        WHERE x.variant_id IS NOT NULL
          AND NOT EXISTS (
              SELECT 1
              FROM private.product_variants v
              WHERE v.id = x.variant_id
                AND v.product_id = x.product_id
                AND v.shop_id = p_shop_id
                AND v.is_active = true
          )
    ) THEN
        RAISE EXCEPTION 'One or more product variants are unavailable';
    END IF;

    -- A product with active options must be ordered through one exact variant.
    IF EXISTS (
        SELECT 1
        FROM pg_catalog.jsonb_to_recordset(p_items)
            AS x(product_id uuid, quantity integer, variant_id uuid)
        WHERE x.variant_id IS NULL
          AND EXISTS (
              SELECT 1
              FROM private.product_variants v
              WHERE v.shop_id = p_shop_id
                AND v.product_id = x.product_id
                AND v.is_active = true
          )
    ) THEN
        RAISE EXCEPTION 'A product variant must be selected';
    END IF;

    -- Lock selected variants so they cannot be deactivated during checkout.
    PERFORM v.id
    FROM private.product_variants v
    JOIN pg_catalog.jsonb_to_recordset(p_items)
        AS x(product_id uuid, quantity integer, variant_id uuid)
        ON x.variant_id = v.id
    WHERE v.shop_id = p_shop_id
      AND v.is_active = true
    ORDER BY v.id
    FOR SHARE OF v;

    SELECT count(*)::integer
    INTO v_item_count
    FROM public.products p
    JOIN pg_catalog.jsonb_to_recordset(p_items)
        AS x(product_id uuid, quantity integer, variant_id uuid)
        ON x.product_id = p.id
    WHERE p.shop_id = p_shop_id
      AND p.is_available = true;

    IF v_item_count <> pg_catalog.jsonb_array_length(p_items) THEN
        RAISE EXCEPTION 'One or more products are unavailable';
    END IF;

    SELECT pg_catalog.round(
        pg_catalog.sum(COALESCE(v.price_override, p.price) * x.quantity), 2
    )
    INTO v_total
    FROM public.products p
    JOIN pg_catalog.jsonb_to_recordset(p_items)
        AS x(product_id uuid, quantity integer, variant_id uuid)
        ON x.product_id = p.id
    LEFT JOIN private.product_variants v
        ON v.id = x.variant_id
       AND v.product_id = p.id
       AND v.shop_id = p_shop_id
       AND v.is_active = true
    WHERE p.shop_id = p_shop_id
      AND p.is_available = true;

    IF v_total IS NULL OR v_total <= 0 THEN
        RAISE EXCEPTION 'Invalid order total';
    END IF;

    IF v_total > 999999999999.99 THEN
        RAISE EXCEPTION 'Order total exceeds the supported maximum';
    END IF;

    -- Generate a server-side order reference.
    v_order_reference :=
        'DBS-' ||
        pg_catalog.to_char(pg_catalog.now(), 'YYYYMMDD') ||
        '-' ||
        pg_catalog.upper(
            pg_catalog.substr(
                pg_catalog.replace(gen_random_uuid()::text, '-', ''),
                1, 16
            )
        );

    -- 8. Insert with the canonical payload.
    INSERT INTO public.orders (
        shop_id,
        client_request_id,
        client_request_payload,
        order_reference,
        customer_name,
        customer_phone,
        delivery_note,
        total_amount,
        currency
    )
    VALUES (
        p_shop_id,
        p_request_id,
        v_request_payload,
        v_order_reference,
        pg_catalog.btrim(p_customer_name),
        pg_catalog.btrim(p_customer_phone),
        NULLIF(pg_catalog.btrim(COALESCE(p_delivery_note, '')), ''),
        v_total,
        v_currency
    )
    ON CONFLICT (shop_id, client_request_id) DO NOTHING
    RETURNING id, public.orders.order_reference
    INTO v_order_id, v_order_reference;

    -- 9. Resolve a concurrent request safely.
    IF v_order_id IS NULL THEN
        SELECT
            o.id,
            o.order_reference,
            o.total_amount,
            o.currency,
            s.phone_whatsapp,
            o.client_request_payload
        INTO
            v_order_id,
            v_order_reference,
            v_total,
            v_currency,
            v_whatsapp,
            v_existing_payload
        FROM public.orders o
        JOIN public.shops s ON s.id = o.shop_id
        WHERE o.shop_id = p_shop_id
          AND o.client_request_id = p_request_id;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Unable to resolve concurrent order request';
        END IF;

        IF v_existing_payload IS DISTINCT FROM v_request_payload THEN
            RAISE EXCEPTION
                'Request ID has already been used with different order details';
        END IF;

        RETURN QUERY
        SELECT
            v_order_id,
            v_order_reference,
            v_total,
            v_currency,
            v_whatsapp,
            true;
        RETURN;
    END IF;

    -- 10. Store trusted product snapshots.
    INSERT INTO public.order_items (
        order_id,
        product_id,
        product_name_snapshot,
        unit_price_snapshot,
        quantity,
        line_total,
        variant_id,
        variant_name_snapshot,
        variant_attributes_snapshot
    )
    SELECT
        v_order_id,
        p.id,
        p.name,
        COALESCE(v.price_override, p.price),
        x.quantity,
        COALESCE(v.price_override, p.price) * x.quantity,
        v.id,
        v.name,
        COALESCE(v.attributes, '{}'::jsonb)
    FROM public.products p
    JOIN pg_catalog.jsonb_to_recordset(p_items)
        AS x(product_id uuid, quantity integer, variant_id uuid)
        ON x.product_id = p.id
    LEFT JOIN private.product_variants v
        ON v.id = x.variant_id
       AND v.product_id = p.id
       AND v.shop_id = p_shop_id
       AND v.is_active = true
    WHERE p.shop_id = p_shop_id
      AND p.is_available = true;

    RETURN QUERY
    SELECT
        v_order_id,
        v_order_reference,
        v_total,
        v_currency,
        v_whatsapp,
        false;
END;
$function$
;

CREATE OR REPLACE FUNCTION public.whatsapp_product_variant_set_active(p_product_id uuid, p_variant_id uuid, p_is_active boolean)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_shop_id uuid;
  v_updated integer;
begin
  if auth.uid() is null then
    raise exception 'authentication_required' using errcode = '42501';
  end if;
  select p.shop_id into v_shop_id
  from public.products p
  join public.shops s on s.id = p.shop_id
  where p.id = p_product_id and s.owner_id = auth.uid() and s.status = 'active'
  for update of p;

  if v_shop_id is null then
    raise exception 'product_not_found_or_access_denied' using errcode = '42501';
  end if;

  update private.product_variants
  set is_active = p_is_active, updated_at = now()
  where id = p_variant_id and product_id = p_product_id and shop_id = v_shop_id;
  get diagnostics v_updated = row_count;
  return v_updated = 1;
end;
$function$
;
