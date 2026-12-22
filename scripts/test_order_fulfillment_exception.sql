-- Atomic damaged/lost fulfillment exception regression tests.
-- Runs only against the isolated schema-only CI clone; all fixtures roll back.
BEGIN;
CREATE FUNCTION private.ci_test_fail_writeoff_journal()
  RETURNS trigger LANGUAGE plpgsql AS $trigger$
  BEGIN
    IF NEW.source_type='inventory_writeoff' THEN
      RAISE EXCEPTION 'CI forced inventory writeoff journal failure';
    END IF;
    RETURN NEW;
  END;
  $trigger$;


GRANT USAGE ON SCHEMA public, private TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.seller_prepare_order_fulfillment_exception(uuid,uuid,jsonb,text,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.seller_confirm_order_fulfillment_exception(uuid,text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_prepare_delivery_exception(text,text,jsonb,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_confirm_delivery_exception(text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_context(text) TO service_role;

CREATE FUNCTION pg_temp.seed_product(p_shop_id uuid,p_name text)
RETURNS uuid
LANGUAGE plpgsql
AS $function$
DECLARE v_id uuid;
BEGIN
  INSERT INTO public.products(id,shop_id,name,price,is_available)
  VALUES(gen_random_uuid(),p_shop_id,p_name,100,true)
  RETURNING id INTO v_id;
  INSERT INTO private.inventory_product_settings(shop_id,product_id,tracking_enabled)
  VALUES(p_shop_id,v_id,true);
  RETURN v_id;
END;
$function$;

CREATE FUNCTION pg_temp.seed_order_item(
  p_shop_id uuid,p_product_id uuid,p_variant_id uuid,p_quantity bigint,p_reference text
)
RETURNS TABLE(order_id uuid,order_item_id uuid)
LANGUAGE plpgsql
AS $function$
DECLARE
  v_order_id uuid := gen_random_uuid();
  v_item_id uuid := gen_random_uuid();
  v_product_name text;
  v_variant_name text;
BEGIN
  SELECT p.name INTO v_product_name FROM public.products p WHERE p.id=p_product_id;
  IF p_variant_id IS NOT NULL THEN
    SELECT v.name INTO v_variant_name FROM private.product_variants v WHERE v.id=p_variant_id;
  END IF;
  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_order_id,p_shop_id,p_reference,'CI Exception Customer','255700000011',
    p_quantity*100,'TZS','confirmed'
  );
  INSERT INTO public.order_items(
    id,order_id,product_id,variant_id,product_name_snapshot,variant_name_snapshot,
    quantity,unit_price_snapshot,line_total,inventory_tracking_enabled_at_creation
  ) VALUES(
    v_item_id,v_order_id,p_product_id,p_variant_id,v_product_name,v_variant_name,
    p_quantity,100,p_quantity*100,true
  );
  RETURN QUERY SELECT v_order_id,v_item_id;
END;
$function$;

CREATE FUNCTION pg_temp.seed_cost_layer(
  p_shop_id uuid,p_location_id uuid,p_product_id uuid,p_variant_id uuid,
  p_quantity bigint,p_unit_cost numeric,p_currency text,p_created_at timestamptz DEFAULT now()
)
RETURNS uuid
LANGUAGE plpgsql
AS $function$
DECLARE
  v_movement_id uuid;
  v_layer_id uuid;
BEGIN
  -- A nonstandard reference_type prevents the normal receive trigger from creating a duplicate layer.
  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,variant_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
    request_id,note
  ) VALUES(
    p_shop_id,p_location_id,p_product_id,p_variant_id,'receive',p_quantity,
    p_quantity,0,0,'ci_cost_seed',gen_random_uuid(),gen_random_uuid(),'CI cost-layer seed'
  ) RETURNING id INTO v_movement_id;

  INSERT INTO private.inventory_cost_source_layers(
    shop_id,source_type,source_movement_id,source_id,location_id,product_id,variant_id,
    currency,quantity_total,quantity_good,quantity_damaged,created_at
  ) VALUES(
    p_shop_id,'opening_stock',v_movement_id,v_movement_id,p_location_id,p_product_id,p_variant_id,
    p_currency,p_quantity,p_quantity,0,p_created_at
  ) RETURNING id INTO v_layer_id;

  INSERT INTO private.inventory_cost_source_valuation_events(
    shop_id,cost_source_layer_id,event_type,quantity_affected,unit_cost_delta,total_cost_delta,
    currency,source_table,source_id,request_id,note
  ) VALUES(
    p_shop_id,v_layer_id,'initial_valuation',p_quantity,p_unit_cost,
    round(p_quantity*p_unit_cost,6),p_currency,'ci_test_initial_valuation',
    v_layer_id,gen_random_uuid(),'CI confirmed initial valuation'
  );
  RETURN v_layer_id;
END;
$function$;

CREATE FUNCTION pg_temp.seed_reservation(
  p_shop_id uuid,p_order_id uuid,p_order_item_id uuid,p_location_id uuid,
  p_product_id uuid,p_variant_id uuid,p_quantity bigint
)
RETURNS void
LANGUAGE plpgsql
AS $function$
DECLARE v_rows integer;
BEGIN
  IF p_variant_id IS NULL THEN
    UPDATE private.inventory_balances
    SET on_hand=on_hand+p_quantity,reserved=reserved+p_quantity,updated_at=now()
    WHERE shop_id=p_shop_id AND location_id=p_location_id AND product_id=p_product_id;
    GET DIAGNOSTICS v_rows=ROW_COUNT;
    IF v_rows=0 THEN
      INSERT INTO private.inventory_balances(shop_id,location_id,product_id,on_hand,reserved,blocked)
      VALUES(p_shop_id,p_location_id,p_product_id,p_quantity,p_quantity,0);
    END IF;
  ELSE
    UPDATE private.inventory_variant_balances
    SET on_hand=on_hand+p_quantity,reserved=reserved+p_quantity,updated_at=now()
    WHERE shop_id=p_shop_id AND location_id=p_location_id
      AND product_id=p_product_id AND variant_id=p_variant_id;
    GET DIAGNOSTICS v_rows=ROW_COUNT;
    IF v_rows=0 THEN
      INSERT INTO private.inventory_variant_balances(
        shop_id,location_id,product_id,variant_id,on_hand,reserved,blocked
      ) VALUES(p_shop_id,p_location_id,p_product_id,p_variant_id,p_quantity,p_quantity,0);
    END IF;
  END IF;

  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,variant_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
    order_item_id,request_id,note
  ) VALUES(
    p_shop_id,p_location_id,p_product_id,p_variant_id,'reserve',p_quantity,
    0,p_quantity,0,'order',p_order_id,p_order_item_id,gen_random_uuid(),'CI reservation seed'
  );
END;
$function$;

CREATE FUNCTION pg_temp.seed_good_dispatch(
  p_shop_id uuid,p_order_id uuid,p_order_item_id uuid,p_location_id uuid,
  p_product_id uuid,p_variant_id uuid,p_quantity bigint,p_actor_user_id uuid
)
RETURNS void
LANGUAGE plpgsql
AS $function$
BEGIN
  IF p_variant_id IS NULL THEN
    UPDATE private.inventory_balances
    SET on_hand=on_hand-p_quantity,reserved=reserved-p_quantity,updated_at=now()
    WHERE shop_id=p_shop_id AND location_id=p_location_id AND product_id=p_product_id
      AND on_hand>=p_quantity AND reserved>=p_quantity;
  ELSE
    UPDATE private.inventory_variant_balances
    SET on_hand=on_hand-p_quantity,reserved=reserved-p_quantity,updated_at=now()
    WHERE shop_id=p_shop_id AND location_id=p_location_id
      AND product_id=p_product_id AND variant_id=p_variant_id
      AND on_hand>=p_quantity AND reserved>=p_quantity;
  END IF;
  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,variant_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
    order_item_id,request_id,actor_user_id,note
  ) VALUES(
    p_shop_id,p_location_id,p_product_id,p_variant_id,'sale_commit',p_quantity,
    -p_quantity,-p_quantity,0,'order',p_order_id,p_order_item_id,gen_random_uuid(),
    p_actor_user_id,'CI good-unit dispatch seed'
  );
  INSERT INTO private.order_fulfillment_item_events(
    shop_id,order_id,order_item_id,request_id,event_type,
    quantity_dispatched,quantity_damaged,quantity_lost,note,actor_user_id
  ) VALUES(
    p_shop_id,p_order_id,p_order_item_id,gen_random_uuid(),'dispatch',
    p_quantity,0,0,'CI good-unit dispatch seed',p_actor_user_id
  );
END;
$function$;

CREATE FUNCTION pg_temp.seed_legacy_dispatch_damage(
  p_shop_id uuid,p_order_id uuid,p_order_item_id uuid,p_location_id uuid,
  p_product_id uuid,p_good_quantity bigint,p_damaged bigint,p_lost bigint,p_actor_user_id uuid
)
RETURNS void
LANGUAGE plpgsql
AS $function$
BEGIN
  UPDATE private.inventory_balances
  SET on_hand=on_hand-p_good_quantity,reserved=reserved-p_good_quantity,updated_at=now()
  WHERE shop_id=p_shop_id AND location_id=p_location_id AND product_id=p_product_id
    AND on_hand>=p_good_quantity AND reserved>=p_good_quantity;
  IF NOT FOUND THEN RAISE EXCEPTION 'CI legacy dispatch fixture lacks reserved stock'; END IF;

  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,variant_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
    order_item_id,request_id,actor_user_id,note
  ) VALUES(
    p_shop_id,p_location_id,p_product_id,NULL,'sale_commit',p_good_quantity,
    -p_good_quantity,-p_good_quantity,0,'order',p_order_id,p_order_item_id,
    gen_random_uuid(),p_actor_user_id,'CI legacy dispatch good units'
  );
  INSERT INTO private.order_fulfillment_item_events(
    shop_id,order_id,order_item_id,request_id,event_type,
    quantity_dispatched,quantity_damaged,quantity_lost,note,actor_user_id
  ) VALUES(
    p_shop_id,p_order_id,p_order_item_id,gen_random_uuid(),'dispatch',
    p_good_quantity+p_damaged+p_lost,p_damaged,p_lost,
    'CI legacy dispatch with damaged/lost fields',p_actor_user_id
  );
END;
$function$;

DO $tests$
DECLARE
  v_user uuid := gen_random_uuid();
  v_shop uuid;
  v_loc_a uuid := gen_random_uuid();
  v_loc_b uuid := gen_random_uuid();
  v_product uuid;
  v_variant_product uuid;
  v_variant uuid;
  v_order uuid;
  v_item uuid;
  v_request uuid;
  v_result jsonb;
  v_balance record;
  v_reconciliation record;
  v_remaining_units bigint;
  v_remaining_cost numeric(24,6);
  v_count bigint;
  v_rejected boolean;
  v_error text;
  v_before_count bigint;
  v_fail_product uuid;
  v_fail_order uuid;
  v_fail_item uuid;
  v_fail_request uuid;
  v_seller_product uuid;
  v_seller_order uuid;
  v_seller_item uuid;
  v_seller_request uuid;
  v_whatsapp_product uuid;
  v_whatsapp_order uuid;
  v_whatsapp_item uuid;
BEGIN
  INSERT INTO auth.users(id) VALUES(v_user);
  INSERT INTO public.shops(owner_id,shop_name,slug,phone_whatsapp,currency)
  VALUES(v_user,'CI Fulfillment Exception Shop','ci-fulfillment-exception-shop','255700000011','TZS')
  RETURNING id INTO v_shop;

  INSERT INTO private.inventory_locations(id,shop_id,name,location_type,is_active)
  VALUES
    (v_loc_a,v_shop,'CI Exception Location A','store',true),
    (v_loc_b,v_shop,'CI Exception Location B','store',true);

  INSERT INTO private.whatsapp_merchant_operators(
    shop_id,user_id,sender_hash,operator_role,status
  ) VALUES
    (v_shop,v_user,repeat('a',64),'owner','active'),
    (v_shop,NULL,repeat('b',64),'manager','active'),
    (v_shop,NULL,repeat('d',64),'staff','active');

  -- Damaged-only, exact cost, reservation release, and idempotent replay.
  v_product := pg_temp.seed_product(v_shop,'CI Damaged Only');
  SELECT order_id,order_item_id INTO v_order,v_item
  FROM pg_temp.seed_order_item(v_shop,v_product,NULL,2,'CI-EXC-DAMAGED');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product,NULL,2,100,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item,v_loc_a,v_product,NULL,2);
  v_request := gen_random_uuid();
  v_result := private.apply_order_fulfillment_exception(
    v_shop,v_order,v_request,
    jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',1,'quantity_lost',0)),
    'damaged only',v_user,NULL,'owner'
  );
  IF (v_result->>'success')::boolean IS DISTINCT FROM true
     OR (v_result->>'writeoff_cost')::numeric <> 100
     OR (v_result->>'quantity_written_off')::bigint <> 1 THEN
    RAISE EXCEPTION 'Damaged-only exception failed: %',v_result;
  END IF;
  SELECT on_hand,reserved INTO v_balance
  FROM private.inventory_balances
  WHERE shop_id=v_shop AND location_id=v_loc_a AND product_id=v_product;
  IF v_balance.on_hand<>1 OR v_balance.reserved<>1 THEN
    RAISE EXCEPTION 'Damaged-only exception did not decrement stock/reservation once';
  END IF;
  v_result := private.apply_order_fulfillment_exception(
    v_shop,v_order,v_request,
    jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',1,'quantity_lost',0)),
    'damaged only',v_user,NULL,'owner'
  );
  IF (v_result->>'already_applied')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Identical exception retry was not idempotent: %',v_result;
  END IF;
  v_rejected:=false;
  BEGIN
    PERFORM private.apply_order_fulfillment_exception(
      v_shop,v_order,v_request,
      jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',0,'quantity_lost',1)),
      'different payload',v_user,NULL,'owner'
    );
  EXCEPTION WHEN OTHERS THEN v_rejected:=true;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Reused idempotency key with a different payload was accepted'; END IF;

  -- Lost-only.
  v_product := pg_temp.seed_product(v_shop,'CI Lost Only');
  SELECT order_id,order_item_id INTO v_order,v_item
  FROM pg_temp.seed_order_item(v_shop,v_product,NULL,1,'CI-EXC-LOST');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product,NULL,1,200,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item,v_loc_a,v_product,NULL,1);
  v_result := private.apply_order_fulfillment_exception(
    v_shop,v_order,gen_random_uuid(),
    jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',0,'quantity_lost',1)),
    'lost only',v_user,NULL,'owner'
  );
  IF (v_result->>'writeoff_cost')::numeric <> 200 THEN
    RAISE EXCEPTION 'Lost-only FIFO cost mismatch: %',v_result;
  END IF;

  -- Damaged and lost in the same exception.
  v_product := pg_temp.seed_product(v_shop,'CI Damaged And Lost');
  SELECT order_id,order_item_id INTO v_order,v_item
  FROM pg_temp.seed_order_item(v_shop,v_product,NULL,2,'CI-EXC-BOTH');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product,NULL,2,300,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item,v_loc_a,v_product,NULL,2);
  v_result := private.apply_order_fulfillment_exception(
    v_shop,v_order,gen_random_uuid(),
    jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',1,'quantity_lost',1)),
    'both damaged and lost',v_user,NULL,'owner'
  );
  IF (v_result->>'writeoff_cost')::numeric <> 600
     OR (v_result->>'quantity_damaged')::bigint <> 1
     OR (v_result->>'quantity_lost')::bigint <> 1 THEN
    RAISE EXCEPTION 'Combined damaged/lost exception failed: %',v_result;
  END IF;

  -- Historical dispatch rows may carry damaged/lost fields; they must not require a new exception journal.
  v_product := pg_temp.seed_product(v_shop,'CI Legacy Dispatch Damage');
  SELECT order_id,order_item_id INTO v_order,v_item
  FROM pg_temp.seed_order_item(v_shop,v_product,NULL,2,'CI-EXC-LEGACY-DISPATCH');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product,NULL,2,100,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item,v_loc_a,v_product,NULL,2);
  PERFORM pg_temp.seed_legacy_dispatch_damage(v_shop,v_order,v_item,v_loc_a,v_product,1,1,0,v_user);
  SELECT * INTO v_reconciliation
  FROM private.order_fulfillment_reconciliation r
  WHERE r.shop_id=v_shop AND r.order_id=v_order AND r.order_item_id=v_item;
  IF v_reconciliation.quantity_dispatched<>2
     OR v_reconciliation.quantity_good_dispatched<>1
     OR v_reconciliation.sale_commit_qty<>1
     OR v_reconciliation.exception_writeoff_qty<>0
     OR v_reconciliation.reconciliation_status<>'reconciled' THEN
    RAISE EXCEPTION 'Legacy dispatch damage was incorrectly treated as a new writeoff: %',row_to_json(v_reconciliation);
  END IF;

  -- Partial good dispatch plus later delivery exception must reconcile without a second sale_commit.
  v_product := pg_temp.seed_product(v_shop,'CI Partial Good Plus Exception');
  SELECT order_id,order_item_id INTO v_order,v_item
  FROM pg_temp.seed_order_item(v_shop,v_product,NULL,3,'CI-EXC-PARTIAL');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product,NULL,3,100,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item,v_loc_a,v_product,NULL,3);
  PERFORM pg_temp.seed_good_dispatch(v_shop,v_order,v_item,v_loc_a,v_product,NULL,1,v_user);
  v_result := private.apply_order_fulfillment_exception(
    v_shop,v_order,gen_random_uuid(),
    jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',1,'quantity_lost',1)),
    'partial dispatch exception',v_user,NULL,'owner'
  );
  SELECT * INTO v_reconciliation
  FROM private.order_fulfillment_reconciliation r
  WHERE r.shop_id=v_shop AND r.order_id=v_order AND r.order_item_id=v_item;
  IF v_reconciliation.quantity_dispatched<>1
     OR v_reconciliation.quantity_good_dispatched<>1
     OR v_reconciliation.sale_commit_qty<>1
     OR v_reconciliation.exception_writeoff_qty<>2
     OR v_reconciliation.reservation_ledger_balance<>0
     OR v_reconciliation.reconciliation_status<>'reconciled' THEN
    RAISE EXCEPTION 'Partial good + exception reconciliation failed: %',row_to_json(v_reconciliation);
  END IF;

  -- Multi-location allocation consumes and writes off both location reservations exactly once.
  v_product := pg_temp.seed_product(v_shop,'CI Multi Location');
  SELECT order_id,order_item_id INTO v_order,v_item
  FROM pg_temp.seed_order_item(v_shop,v_product,NULL,3,'CI-EXC-MULTI');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product,NULL,2,50,'TZS');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_b,v_product,NULL,1,70,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item,v_loc_a,v_product,NULL,2);
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item,v_loc_b,v_product,NULL,1);
  v_result := private.apply_order_fulfillment_exception(
    v_shop,v_order,gen_random_uuid(),
    jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',2,'quantity_lost',1)),
    'multi location',v_user,NULL,'owner'
  );
  IF (v_result->>'writeoff_cost')::numeric <> 170 THEN
    RAISE EXCEPTION 'Multi-location FIFO cost mismatch: %',v_result;
  END IF;
  SELECT count(*) INTO v_count
  FROM private.inventory_movements m
  WHERE m.shop_id=v_shop AND m.reference_type='order_fulfillment_exception'
    AND m.reference_id=v_order AND m.order_item_id=v_item AND m.movement_type='adjustment_out';
  IF v_count<>2 THEN RAISE EXCEPTION 'Multi-location exception did not create one adjustment_out per location'; END IF;
  SELECT count(*) INTO v_count
  FROM private.inventory_movements m
  WHERE m.shop_id=v_shop AND m.reference_type='order'
    AND m.reference_id=v_order AND m.order_item_id=v_item AND m.movement_type='release';
  IF v_count<>2 THEN RAISE EXCEPTION 'Multi-location exception did not release reservations at both locations'; END IF;

  -- Variant inventory path.
  v_variant_product := pg_temp.seed_product(v_shop,'CI Variant Product');
  INSERT INTO private.product_variants(id,shop_id,product_id,name,attributes)
  VALUES(gen_random_uuid(),v_shop,v_variant_product,'CI Blue Variant','{}')
  RETURNING id INTO v_variant;
  SELECT order_id,order_item_id INTO v_order,v_item
  FROM pg_temp.seed_order_item(v_shop,v_variant_product,v_variant,2,'CI-EXC-VARIANT');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_variant_product,v_variant,2,40,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item,v_loc_a,v_variant_product,v_variant,2);
  v_result := private.apply_order_fulfillment_exception(
    v_shop,v_order,gen_random_uuid(),
    jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',0,'quantity_lost',2)),
    'variant exception',v_user,NULL,'owner'
  );
  IF (v_result->>'writeoff_cost')::numeric <> 80 THEN
    RAISE EXCEPTION 'Variant FIFO cost mismatch: %',v_result;
  END IF;
  SELECT on_hand,reserved INTO v_balance
  FROM private.inventory_variant_balances
  WHERE shop_id=v_shop AND location_id=v_loc_a
    AND product_id=v_variant_product AND variant_id=v_variant;
  IF v_balance.on_hand<>0 OR v_balance.reserved<>0 THEN
    RAISE EXCEPTION 'Variant stock/reservation was not decremented exactly once';
  END IF;

  -- FIFO split and sequential writeoffs: 2 @ 100 then 2 @ 200.
  v_product := pg_temp.seed_product(v_shop,'CI FIFO Split Sequential');
  SELECT order_id,order_item_id INTO v_order,v_item
  FROM pg_temp.seed_order_item(v_shop,v_product,NULL,4,'CI-EXC-FIFO');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product,NULL,2,100,'TZS',now()-interval '2 days');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product,NULL,2,200,'TZS',now()-interval '1 day');
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item,v_loc_a,v_product,NULL,4);
  v_request := gen_random_uuid();
  v_result := private.apply_order_fulfillment_exception(
    v_shop,v_order,v_request,
    jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',2,'quantity_lost',1)),
    'first FIFO writeoff',v_user,NULL,'owner'
  );
  IF (v_result->>'writeoff_cost')::numeric <> 400 THEN
    RAISE EXCEPTION 'First FIFO split writeoff should cost 400, got %',v_result;
  END IF;
  SELECT coalesce(sum(p.good_units_remaining),0)::bigint,
         coalesce(sum(p.good_cost_remaining),0)::numeric(24,6)
  INTO v_remaining_units,v_remaining_cost
  FROM private.inventory_cost_source_layer_positions p
  WHERE p.shop_id=v_shop AND p.location_id=v_loc_a AND p.product_id=v_product
    AND p.variant_id IS NULL;
  IF v_remaining_units<>1 OR v_remaining_cost<>200 THEN
    RAISE EXCEPTION 'Prior cost_writeoff was double-subtracted from remaining FIFO cost: units %, cost %',
      v_remaining_units,v_remaining_cost;
  END IF;
  v_result := private.apply_order_fulfillment_exception(
    v_shop,v_order,gen_random_uuid(),
    jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',0,'quantity_lost',1)),
    'second FIFO writeoff',v_user,NULL,'owner'
  );
  IF (v_result->>'writeoff_cost')::numeric <> 200 THEN
    RAISE EXCEPTION 'Second sequential FIFO writeoff should cost 200, got %',v_result;
  END IF;
  SELECT coalesce(sum(p.good_units_remaining),0)::bigint,
         coalesce(sum(p.good_cost_remaining),0)::numeric(24,6)
  INTO v_remaining_units,v_remaining_cost
  FROM private.inventory_cost_source_layer_positions p
  WHERE p.shop_id=v_shop AND p.location_id=v_loc_a AND p.product_id=v_product
    AND p.variant_id IS NULL;
  IF v_remaining_units<>0 OR v_remaining_cost<>0 THEN
    RAISE EXCEPTION 'FIFO layers were not fully depleted after sequential writeoffs';
  END IF;

  -- Insufficient cost coverage must fail before committing any stock or event rows.
  v_product := pg_temp.seed_product(v_shop,'CI Insufficient Cost');
  SELECT order_id,order_item_id INTO v_order,v_item
  FROM pg_temp.seed_order_item(v_shop,v_product,NULL,2,'CI-EXC-INSUFFICIENT');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product,NULL,1,50,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item,v_loc_a,v_product,NULL,2);
  v_request := gen_random_uuid();
  v_rejected:=false; v_error:=NULL;
  BEGIN
    PERFORM private.apply_order_fulfillment_exception(
      v_shop,v_order,v_request,
      jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',2,'quantity_lost',0)),
      'insufficient cost',v_user,NULL,'owner'
    );
  EXCEPTION WHEN OTHERS THEN
    v_rejected:=true;
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
  END;
  IF NOT v_rejected OR v_error NOT LIKE '%FIFO cost coverage%' THEN
    RAISE EXCEPTION 'Insufficient FIFO coverage did not fail at cost preflight: %',v_error;
  END IF;
  SELECT on_hand,reserved INTO v_balance
  FROM private.inventory_balances WHERE shop_id=v_shop AND location_id=v_loc_a AND product_id=v_product;
  IF v_balance.on_hand<>2 OR v_balance.reserved<>2
     OR EXISTS(SELECT 1 FROM private.order_fulfillment_item_events e WHERE e.shop_id=v_shop AND e.request_id=v_request)
     OR EXISTS(SELECT 1 FROM private.inventory_movements m WHERE m.reference_type='order_fulfillment_exception' AND m.reference_id=v_order AND m.order_item_id=v_item) THEN
    RAISE EXCEPTION 'Insufficient cost failure left partial stock/event/movement changes';
  END IF;

  -- Mixed currencies must fail; the journal trigger cannot convert FX implicitly.
  v_product := pg_temp.seed_product(v_shop,'CI Mixed Currency');
  SELECT order_id,order_item_id INTO v_order,v_item
  FROM pg_temp.seed_order_item(v_shop,v_product,NULL,2,'CI-EXC-MIXED-CURRENCY');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product,NULL,1,50,'TZS');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product,NULL,1,60,'USD');
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item,v_loc_a,v_product,NULL,2);
  v_request := gen_random_uuid();
  v_rejected:=false; v_error:=NULL;
  BEGIN
    PERFORM private.apply_order_fulfillment_exception(
      v_shop,v_order,v_request,
      jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',0,'quantity_lost',2)),
      'mixed currency',v_user,NULL,'owner'
    );
  EXCEPTION WHEN OTHERS THEN
    v_rejected:=true;
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
  END;
  IF NOT v_rejected OR v_error NOT LIKE '%FIFO cost coverage%' THEN
    RAISE EXCEPTION 'Mixed-currency FIFO did not fail at cost preflight: %',v_error;
  END IF;
  SELECT on_hand,reserved INTO v_balance
  FROM private.inventory_balances WHERE shop_id=v_shop AND location_id=v_loc_a AND product_id=v_product;
  IF v_balance.on_hand<>2 OR v_balance.reserved<>2
     OR EXISTS(SELECT 1 FROM private.order_fulfillment_item_events e WHERE e.shop_id=v_shop AND e.request_id=v_request) THEN
    RAISE EXCEPTION 'Mixed-currency failure left partial changes';
  END IF;

  -- Zero-value FIFO layers cannot produce the required posted writeoff journal.
  v_product := pg_temp.seed_product(v_shop,'CI Zero Cost');
  SELECT order_id,order_item_id INTO v_order,v_item
  FROM pg_temp.seed_order_item(v_shop,v_product,NULL,1,'CI-EXC-ZERO-COST');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product,NULL,1,0,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item,v_loc_a,v_product,NULL,1);
  v_request := gen_random_uuid();
  v_rejected:=false; v_error:=NULL;
  BEGIN
    PERFORM private.apply_order_fulfillment_exception(
      v_shop,v_order,v_request,
      jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',0,'quantity_lost',1)),
      'zero cost',v_user,NULL,'owner'
    );
  EXCEPTION WHEN OTHERS THEN
    v_rejected:=true;
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
  END;
  IF NOT v_rejected OR v_error NOT LIKE '%fully valued and positive%' THEN
    RAISE EXCEPTION 'Zero-cost layer did not fail positive valuation preflight: %',v_error;
  END IF;

  -- Force a journal insert failure; the entire exception must roll back.
  v_fail_product := pg_temp.seed_product(v_shop,'CI Journal Rollback');
  SELECT order_id,order_item_id INTO v_fail_order,v_fail_item
  FROM pg_temp.seed_order_item(v_shop,v_fail_product,NULL,1,'CI-EXC-JOURNAL-FAIL');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_fail_product,NULL,1,70,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_fail_order,v_fail_item,v_loc_a,v_fail_product,NULL,1);
  v_fail_request := gen_random_uuid();

  EXECUTE 'CREATE TRIGGER ci_fail_inventory_writeoff_journal
    BEFORE INSERT ON private.finance_journal_entries
    FOR EACH ROW EXECUTE FUNCTION private.ci_test_fail_writeoff_journal()';

  v_rejected:=false; v_error:=NULL;
  BEGIN
    PERFORM private.apply_order_fulfillment_exception(
      v_shop,v_fail_order,v_fail_request,
      jsonb_build_array(jsonb_build_object('order_item_id',v_fail_item,'quantity_damaged',0,'quantity_lost',1)),
      'journal failure rollback',v_user,NULL,'owner'
    );
  EXCEPTION WHEN OTHERS THEN
    v_rejected:=true;
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
  END;
  EXECUTE 'DROP TRIGGER ci_fail_inventory_writeoff_journal ON private.finance_journal_entries';
  DROP FUNCTION private.ci_test_fail_writeoff_journal();
  IF NOT v_rejected OR v_error NOT LIKE '%CI forced inventory writeoff journal failure%' THEN
    RAISE EXCEPTION 'Forced journal insert failure did not abort exception: %',v_error;
  END IF;
  SELECT on_hand,reserved INTO v_balance
  FROM private.inventory_balances
  WHERE shop_id=v_shop AND location_id=v_loc_a AND product_id=v_fail_product;
  IF v_balance.on_hand<>1 OR v_balance.reserved<>1
     OR EXISTS(SELECT 1 FROM private.order_fulfillment_item_events e WHERE e.shop_id=v_shop AND e.request_id=v_fail_request)
     OR EXISTS(SELECT 1 FROM private.inventory_movements m WHERE m.reference_type='order_fulfillment_exception' AND m.reference_id=v_fail_order AND m.order_item_id=v_fail_item)
     OR EXISTS(SELECT 1 FROM private.inventory_cost_source_valuation_events e WHERE e.event_type='cost_writeoff' AND e.source_table='inventory_movements' AND e.source_id IN (SELECT m.id FROM private.inventory_movements m WHERE m.reference_id=v_fail_order))
     OR EXISTS(SELECT 1 FROM private.finance_journal_entries j WHERE j.source_type='inventory_writeoff' AND j.source_id IN (SELECT m.id FROM private.inventory_movements m WHERE m.reference_id=v_fail_order)) THEN
    RAISE EXCEPTION 'Journal failure did not roll back all exception side effects';
  END IF;

  -- Prepare seller and WhatsApp owner/manager wrapper fixtures for the role-specific tests below.
  v_seller_product := pg_temp.seed_product(v_shop,'CI Seller Wrapper');
  SELECT order_id,order_item_id INTO v_order,v_seller_item
  FROM pg_temp.seed_order_item(v_shop,v_seller_product,NULL,1,'CI-EXC-SELLER');
  v_seller_order := v_order;
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_seller_product,NULL,1,80,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_seller_order,v_seller_item,v_loc_a,v_seller_product,NULL,1);
  v_seller_request := gen_random_uuid();

  v_whatsapp_product := pg_temp.seed_product(v_shop,'CI WhatsApp Wrapper');
  SELECT order_id,order_item_id INTO v_order,v_whatsapp_item
  FROM pg_temp.seed_order_item(v_shop,v_whatsapp_product,NULL,1,'CI-EXC-WHATSAPP');
  v_whatsapp_order := v_order;
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_whatsapp_product,NULL,1,90,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_whatsapp_order,v_whatsapp_item,v_loc_a,v_whatsapp_product,NULL,1);

  PERFORM set_config('khan_ci.owner_id',v_user::text,true);
  PERFORM set_config('khan_ci.seller_order_id',v_seller_order::text,true);
  PERFORM set_config('khan_ci.seller_item_id',v_seller_item::text,true);
  PERFORM set_config('khan_ci.seller_request_id',v_seller_request::text,true);
  PERFORM set_config('khan_ci.whatsapp_order_reference','CI-EXC-WHATSAPP',true);
  PERFORM set_config('khan_ci.whatsapp_item_id',v_whatsapp_item::text,true);
  PERFORM set_config('khan_ci.shop_id',v_shop::text,true);
END;
$tests$;

-- Exercise the authenticated seller two-step confirmation path.
SELECT set_config('request.jwt.claim.sub',current_setting('khan_ci.owner_id'),true);
SET LOCAL ROLE authenticated;
DO $seller_wrapper$
DECLARE
  v_result jsonb;
  v_request uuid := current_setting('khan_ci.seller_request_id')::uuid;
  v_order uuid := current_setting('khan_ci.seller_order_id')::uuid;
  v_item uuid := current_setting('khan_ci.seller_item_id')::uuid;
BEGIN
  v_result := public.seller_prepare_order_fulfillment_exception(
    v_order,v_request,
    jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',1,'quantity_lost',0)),
    'seller confirmed damaged unit',repeat('a',64)
  );
  IF coalesce((v_result->>'requires_confirmation')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Seller prepare did not require confirmation: %',v_result;
  END IF;
  v_result := public.seller_confirm_order_fulfillment_exception(v_request,repeat('a',64));
  IF coalesce((v_result->>'success')::boolean,false) IS NOT TRUE
     OR (v_result->>'writeoff_cost')::numeric <> 80 THEN
    RAISE EXCEPTION 'Authenticated seller exception path failed: %',v_result;
  END IF;
END;
$seller_wrapper$;
RESET ROLE;

-- Exercise the service-role WhatsApp manager two-step confirmation path.
SET LOCAL ROLE service_role;
DO $whatsapp_wrapper$
DECLARE
  v_result jsonb;
  v_item uuid := current_setting('khan_ci.whatsapp_item_id')::uuid;
BEGIN
  v_result := public.whatsapp_manager_prepare_delivery_exception(
    repeat('b',64),current_setting('khan_ci.whatsapp_order_reference'),
    jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',0,'quantity_lost',1)),
    'manager confirmed lost unit',repeat('c',64)
  );
  IF coalesce((v_result->>'requires_confirmation')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'WhatsApp manager prepare did not require confirmation: %',v_result;
  END IF;
  v_result := public.whatsapp_manager_confirm_delivery_exception(repeat('b',64),repeat('c',64));
  IF coalesce((v_result->>'success')::boolean,false) IS NOT TRUE
     OR (v_result->'exception'->>'writeoff_cost')::numeric <> 90 THEN
    RAISE EXCEPTION 'WhatsApp manager exception path failed: %',v_result;
  END IF;

  -- An active staff operator must not be allowed to prepare an exception.
  BEGIN
    PERFORM public.whatsapp_manager_prepare_delivery_exception(
      repeat('d',64),current_setting('khan_ci.whatsapp_order_reference'),
      jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_damaged',0,'quantity_lost',1)),
      'staff should be denied',repeat('e',64)
    );
    RAISE EXCEPTION 'Staff operator unexpectedly prepared a delivery exception';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END;
$whatsapp_wrapper$;
RESET ROLE;

DO $acl$
DECLARE
  v_seller_prepare_authenticated boolean := has_function_privilege('authenticated',
    'public.seller_prepare_order_fulfillment_exception(uuid,uuid,jsonb,text,text)','EXECUTE');
  v_seller_confirm_authenticated boolean := has_function_privilege('authenticated',
    'public.seller_confirm_order_fulfillment_exception(uuid,text)','EXECUTE');
  v_seller_prepare_anon boolean := has_function_privilege('anon',
    'public.seller_prepare_order_fulfillment_exception(uuid,uuid,jsonb,text,text)','EXECUTE');
  v_seller_confirm_service_role boolean := has_function_privilege('service_role',
    'public.seller_confirm_order_fulfillment_exception(uuid,text)','EXECUTE');
  v_anon_inherits_authenticated boolean := pg_has_role('anon','authenticated','MEMBER');
  v_service_inherits_authenticated boolean := pg_has_role('service_role','authenticated','MEMBER');
  v_prepare_acl text := (SELECT coalesce(proacl::text,'<default>') FROM pg_proc
    WHERE oid='public.seller_prepare_order_fulfillment_exception(uuid,uuid,jsonb,text,text)'::regprocedure);
  v_confirm_acl text := (SELECT coalesce(proacl::text,'<default>') FROM pg_proc
    WHERE oid='public.seller_confirm_order_fulfillment_exception(uuid,text)'::regprocedure);
BEGIN
  IF NOT v_seller_prepare_authenticated
     OR NOT v_seller_confirm_authenticated
     OR v_seller_prepare_anon
     OR v_seller_confirm_service_role THEN
    RAISE EXCEPTION
      'Seller exception RPC grants mismatch: authenticated_prepare=%, authenticated_confirm=%, anon_prepare=%, service_role_confirm=%, anon_inherits_authenticated=%, service_role_inherits_authenticated=%, prepare_acl=%, confirm_acl=%',
      v_seller_prepare_authenticated,v_seller_confirm_authenticated,
      v_seller_prepare_anon,v_seller_confirm_service_role,
      v_anon_inherits_authenticated,v_service_inherits_authenticated,
      v_prepare_acl,v_confirm_acl;
  END IF;

  IF NOT has_function_privilege('service_role',
       'public.whatsapp_manager_prepare_delivery_exception(text,text,jsonb,text,text)','EXECUTE')
     OR NOT has_function_privilege('service_role',
       'public.whatsapp_manager_confirm_delivery_exception(text,text)','EXECUTE')
     OR has_function_privilege('anon',
       'public.whatsapp_manager_prepare_delivery_exception(text,text,jsonb,text,text)','EXECUTE')
     OR has_function_privilege('authenticated',
       'public.whatsapp_manager_confirm_delivery_exception(text,text)','EXECUTE')
     OR has_function_privilege('authenticated',
       'private.apply_order_fulfillment_exception(uuid,uuid,uuid,jsonb,text,uuid,text,text)','EXECUTE') THEN
    RAISE EXCEPTION
      'WhatsApp/core RPC ACL mismatch: service_prepare=%, service_confirm=%, anon_prepare=%, authenticated_confirm=%, authenticated_core=%, prepare_acl=%, confirm_acl=%, core_acl=%',
      has_function_privilege('service_role','public.whatsapp_manager_prepare_delivery_exception(text,text,jsonb,text,text)','EXECUTE'),
      has_function_privilege('service_role','public.whatsapp_manager_confirm_delivery_exception(text,text)','EXECUTE'),
      has_function_privilege('anon','public.whatsapp_manager_prepare_delivery_exception(text,text,jsonb,text,text)','EXECUTE'),
      has_function_privilege('authenticated','public.whatsapp_manager_confirm_delivery_exception(text,text)','EXECUTE'),
      has_function_privilege('authenticated','private.apply_order_fulfillment_exception(uuid,uuid,uuid,jsonb,text,uuid,text,text)','EXECUTE'),
      (SELECT coalesce(proacl::text,'<default>') FROM pg_proc WHERE oid='public.whatsapp_manager_prepare_delivery_exception(text,text,jsonb,text,text)'::regprocedure),
      (SELECT coalesce(proacl::text,'<default>') FROM pg_proc WHERE oid='public.whatsapp_manager_confirm_delivery_exception(text,text)'::regprocedure),
      (SELECT coalesce(proacl::text,'<default>') FROM pg_proc WHERE oid='private.apply_order_fulfillment_exception(uuid,uuid,uuid,jsonb,text,uuid,text,text)'::regprocedure);
  END IF;

  IF has_table_privilege('authenticated','private.order_fulfillment_reconciliation','SELECT')
     OR has_table_privilege('anon','private.order_fulfillment_reconciliation','SELECT')
     OR NOT has_table_privilege('service_role','private.order_fulfillment_reconciliation','SELECT') THEN
    RAISE EXCEPTION 'Fulfillment reconciliation view must be service-role-only';
  END IF;
END;
$acl$;

ROLLBACK;
