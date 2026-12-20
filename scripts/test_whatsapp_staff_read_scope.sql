-- Runtime role-matrix test for WhatsApp staff read scoping.
-- Runs only against the isolated schema-only CI clone. All fixtures are rolled back.
BEGIN;

DO $fixture$
DECLARE
  v_user uuid := gen_random_uuid();
  v_shop uuid;
  v_main_location uuid;
  v_a uuid := gen_random_uuid();
  v_b uuid := gen_random_uuid();
  v_inactive uuid := gen_random_uuid();
  v_product_a uuid := gen_random_uuid();
  v_product_b uuid := gen_random_uuid();
  v_variant_b uuid := gen_random_uuid();
  v_order_a uuid := gen_random_uuid();
  v_order_b uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id) VALUES (v_user);

  INSERT INTO public.shops (owner_id, shop_name, slug, phone_whatsapp)
  VALUES (v_user, 'CI Staff Scope Test', 'ci-staff-scope-test', '255700000001')
  RETURNING id INTO v_shop;

  SELECT id INTO v_main_location
  FROM private.inventory_locations
  WHERE shop_id = v_shop AND name = 'Main Store';

  IF v_main_location IS NULL THEN
    RAISE EXCEPTION 'Shop creation did not create its default inventory location';
  END IF;

  INSERT INTO private.inventory_locations (id, shop_id, name, location_type, is_active)
  VALUES
    (v_a, v_shop, 'CI Branch A', 'store', true),
    (v_b, v_shop, 'CI Branch B', 'store', true),
    (v_inactive, v_shop, 'CI Inactive Branch', 'store', false);

  INSERT INTO private.whatsapp_merchant_operators
    (shop_id, user_id, sender_hash, operator_role, status)
  VALUES
    (v_shop, v_user, repeat('a',64), 'owner', 'active'),
    (v_shop, NULL,   repeat('b',64), 'manager', 'active'),
    (v_shop, NULL,   repeat('c',64), 'staff', 'active'),
    (v_shop, NULL,   repeat('d',64), 'staff', 'active'),
    (v_shop, NULL,   repeat('e',64), 'staff', 'active'),
    (v_shop, NULL,   repeat('f',64), 'staff', 'active');

  INSERT INTO private.whatsapp_operator_location_access
    (shop_id, sender_hash, location_id, granted_by_sender_hash)
  VALUES
    (v_shop, repeat('c',64), v_a, repeat('a',64)),
    (v_shop, repeat('d',64), v_b, repeat('a',64)),
    (v_shop, repeat('f',64), v_inactive, repeat('a',64));

  INSERT INTO public.products (id, shop_id, name, price, is_available)
  VALUES
    (v_product_a, v_shop, 'CI Branch A Product', 100, true),
    (v_product_b, v_shop, 'CI Branch B Variant Product', 200, true);

  INSERT INTO private.product_variants (id, shop_id, product_id, name, is_active)
  VALUES (v_variant_b, v_shop, v_product_b, 'CI Branch B Variant', true);

  INSERT INTO private.inventory_balances (shop_id, location_id, product_id, on_hand)
  VALUES (v_shop, v_a, v_product_a, 7);

  INSERT INTO private.inventory_variant_balances
    (shop_id, location_id, product_id, variant_id, on_hand)
  VALUES (v_shop, v_b, v_product_b, v_variant_b, 9);

  INSERT INTO public.orders
    (id, shop_id, order_reference, customer_name, customer_phone, total_amount, currency, status)
  VALUES
    (v_order_a, v_shop, 'CI-SCOPE-ORDER-A', 'CI Customer A', '+255700000002', 100, 'TZS', 'pending'),
    (v_order_b, v_shop, 'CI-SCOPE-ORDER-B', 'CI Customer B', '+255700000003', 200, 'TZS', 'pending');

  INSERT INTO private.inventory_movements
    (shop_id, location_id, product_id, movement_type, quantity,
     reference_type, reference_id, request_id, note)
  VALUES
    (v_shop, v_a, v_product_a, 'reserve', 1, 'order', v_order_a, gen_random_uuid(), 'CI branch A scope fixture'),
    (v_shop, v_b, v_product_b, 'reserve', 1, 'order', v_order_b, gen_random_uuid(), 'CI branch B scope fixture');

  -- Keep fixture identifiers available to the assertion block without persistent rows.
  PERFORM set_config('khan_ci.shop_id', v_shop::text, true);
END;
$fixture$;

-- The production schema is restored with --no-privileges in CI. Recreate only
-- the schema-level access needed for the intended webhook execution role.
GRANT USAGE ON SCHEMA public TO service_role;

SET LOCAL ROLE service_role;

DO $assertions$
DECLARE
  v_shop uuid := current_setting('khan_ci.shop_id')::uuid;
  v_owner_orders jsonb;
  v_manager_orders jsonb;
  v_staff_a_orders jsonb;
  v_staff_b_orders jsonb;
  v_products jsonb;
  v_summary jsonb;
  v_sender text;
  v_message text;
  v_rejected boolean;
  v_no_access text[] := ARRAY[repeat('e',64), repeat('f',64)];
  v_fn text;
BEGIN
  IF current_user <> 'service_role' THEN
    RAISE EXCEPTION 'RPC runtime tests must execute as service_role';
  END IF;

  -- The intended webhook role is the only role allowed to execute these RPCs.
  FOREACH v_fn IN ARRAY ARRAY[
    'public.whatsapp_manager_orders(text)',
    'public.whatsapp_manager_products(text)',
    'public.whatsapp_manager_summary(text)'
  ] LOOP
    IF NOT has_function_privilege('service_role', v_fn, 'EXECUTE')
       OR has_function_privilege('anon', v_fn, 'EXECUTE')
       OR has_function_privilege('authenticated', v_fn, 'EXECUTE') THEN
      RAISE EXCEPTION 'Unexpected EXECUTE grants for %', v_fn;
    END IF;
  END LOOP;

  -- Owner and manager retain shop-wide reads.
  v_owner_orders := public.whatsapp_manager_orders(repeat('a',64));
  v_manager_orders := public.whatsapp_manager_orders(repeat('b',64));
  IF jsonb_array_length(v_owner_orders) <> 2 OR jsonb_array_length(v_manager_orders) <> 2 THEN
    RAISE EXCEPTION 'Owner/manager must see both branch orders';
  END IF;

  v_products := public.whatsapp_manager_products(repeat('a',64));
  IF jsonb_array_length(v_products) <> 2 THEN
    RAISE EXCEPTION 'Owner must see both standard and variant-backed products';
  END IF;

  v_products := public.whatsapp_manager_products(repeat('b',64));
  IF jsonb_array_length(v_products) <> 2 THEN
    RAISE EXCEPTION 'Manager must see both standard and variant-backed products';
  END IF;

  v_summary := public.whatsapp_manager_summary(repeat('b',64));
  IF (v_summary->>'products_total')::integer <> 2
     OR (v_summary->>'orders_total')::integer <> 2
     OR (v_summary->>'orders_pending')::integer <> 2
     OR (v_summary->>'orders_today')::integer <> 2 THEN
    RAISE EXCEPTION 'Manager summary must include both branches: %', v_summary;
  END IF;

  v_summary := public.whatsapp_manager_summary(repeat('a',64));
  IF (v_summary->>'products_total')::integer <> 2
     OR (v_summary->>'orders_total')::integer <> 2
     OR (v_summary->>'orders_pending')::integer <> 2
     OR (v_summary->>'orders_today')::integer <> 2 THEN
    RAISE EXCEPTION 'Owner summary must include both branches: %', v_summary;
  END IF;

  -- Staff A sees only standard-product stock and orders associated with branch A.
  v_staff_a_orders := public.whatsapp_manager_orders(repeat('c',64));
  IF jsonb_array_length(v_staff_a_orders) <> 1
     OR NOT (v_staff_a_orders @> '[{"reference":"CI-SCOPE-ORDER-A","total":null}]'::jsonb)
     OR (v_staff_a_orders @> '[{"reference":"CI-SCOPE-ORDER-B"}]'::jsonb) THEN
    RAISE EXCEPTION 'Branch A staff order scope or hidden total failed: %', v_staff_a_orders;
  END IF;

  v_products := public.whatsapp_manager_products(repeat('c',64));
  IF jsonb_array_length(v_products) <> 1
     OR NOT (v_products @> '[{"name":"CI Branch A Product"}]'::jsonb) THEN
    RAISE EXCEPTION 'Branch A staff product scope failed: %', v_products;
  END IF;

  v_summary := public.whatsapp_manager_summary(repeat('c',64));
  IF (v_summary->>'products_total')::integer <> 1
     OR (v_summary->>'orders_total')::integer <> 1
     OR (v_summary->>'orders_pending')::integer <> 1
     OR (v_summary->>'orders_today')::integer <> 1 THEN
    RAISE EXCEPTION 'Branch A staff summary leaked or lost branch data: %', v_summary;
  END IF;

  -- Staff B sees only the variant-backed product and branch B order.
  v_staff_b_orders := public.whatsapp_manager_orders(repeat('d',64));
  IF jsonb_array_length(v_staff_b_orders) <> 1
     OR NOT (v_staff_b_orders @> '[{"reference":"CI-SCOPE-ORDER-B","total":null}]'::jsonb)
     OR (v_staff_b_orders @> '[{"reference":"CI-SCOPE-ORDER-A"}]'::jsonb) THEN
    RAISE EXCEPTION 'Branch B staff order scope or hidden total failed: %', v_staff_b_orders;
  END IF;

  v_products := public.whatsapp_manager_products(repeat('d',64));
  IF jsonb_array_length(v_products) <> 1
     OR NOT (v_products @> '[{"name":"CI Branch B Variant Product"}]'::jsonb) THEN
    RAISE EXCEPTION 'Branch B staff variant-product scope failed: %', v_products;
  END IF;

  v_summary := public.whatsapp_manager_summary(repeat('d',64));
  IF (v_summary->>'products_total')::integer <> 1
     OR (v_summary->>'orders_total')::integer <> 1
     OR (v_summary->>'orders_pending')::integer <> 1
     OR (v_summary->>'orders_today')::integer <> 1 THEN
    RAISE EXCEPTION 'Branch B staff summary leaked or lost branch data: %', v_summary;
  END IF;

  -- Staff with no assignment, or only an inactive-location assignment, must fail closed.
  FOREACH v_sender IN ARRAY v_no_access LOOP
    FOREACH v_fn IN ARRAY ARRAY['orders','products','summary'] LOOP
      v_rejected := false;
      BEGIN
        IF v_fn = 'orders' THEN
          PERFORM public.whatsapp_manager_orders(v_sender);
        ELSIF v_fn = 'products' THEN
          PERFORM public.whatsapp_manager_products(v_sender);
        ELSE
          PERFORM public.whatsapp_manager_summary(v_sender);
        END IF;
      EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
        IF v_message = 'Staff location access not assigned' THEN
          v_rejected := true;
        ELSE
          RAISE;
        END IF;
      END;
      IF NOT v_rejected THEN
        RAISE EXCEPTION 'Staff with no active assignment was not rejected by %', v_fn;
      END IF;
    END LOOP;
  END LOOP;

  RAISE NOTICE 'WhatsApp staff read runtime role matrix passed: owner, manager, branch A, branch B, unassigned staff, inactive-only staff, standard and variant stock, hidden staff totals, and RPC grants.';
END;
$assertions$;

ROLLBACK;
