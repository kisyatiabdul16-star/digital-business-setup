-- Per-dispatch FIFO COGS integration tests.
-- Runs only against the disposable schema-only CI clone. All fixtures roll back.
BEGIN;

GRANT USAGE ON SCHEMA public, private TO authenticated;
GRANT EXECUTE ON FUNCTION public.seller_record_order_fulfillment_dispatch(uuid,uuid,jsonb,text)
  TO authenticated;

CREATE FUNCTION private.ci_fail_dispatch_cogs_journal()
RETURNS trigger
LANGUAGE plpgsql
AS $function$
BEGIN
  IF NEW.source_type='sale_cogs' THEN
    RAISE EXCEPTION 'CI forced dispatch COGS journal failure';
  END IF;
  RETURN NEW;
END;
$function$;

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
  p_order_id uuid,p_product_id uuid,p_quantity bigint,p_name text,
  p_variant_id uuid DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
AS $function$
DECLARE v_id uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.order_items(
    id,order_id,product_id,variant_id,product_name_snapshot,variant_name_snapshot,
    variant_attributes_snapshot,quantity,unit_price_snapshot,line_total,
    inventory_tracking_enabled_at_creation
  ) VALUES(
    v_id,p_order_id,p_product_id,p_variant_id,p_name,
    (SELECT pv.name FROM private.product_variants pv WHERE pv.id=p_variant_id),
    '{}'::jsonb,p_quantity,100,p_quantity*100,true
  );
  RETURN v_id;
END;
$function$;

CREATE FUNCTION pg_temp.seed_cost_layer(
  p_shop_id uuid,p_location_id uuid,p_product_id uuid,
  p_quantity bigint,p_unit_cost numeric,p_currency text,
  p_created_at timestamptz DEFAULT now(),
  p_variant_id uuid DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
AS $function$
DECLARE
  v_movement_id uuid;
  v_layer_id uuid;
BEGIN
  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,variant_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
    request_id,note
  ) VALUES(
    p_shop_id,p_location_id,p_product_id,p_variant_id,'receive',p_quantity,
    p_quantity,0,0,'ci_cogs_seed',gen_random_uuid(),gen_random_uuid(),'CI COGS cost-layer seed'
  ) RETURNING id INTO v_movement_id;

  INSERT INTO private.inventory_cost_source_layers(
    shop_id,source_type,source_movement_id,source_id,location_id,product_id,variant_id,
    currency,quantity_total,quantity_good,quantity_damaged,created_at
  ) VALUES(
    p_shop_id,'opening_stock',v_movement_id,v_movement_id,p_location_id,p_product_id,p_variant_id,
    p_currency,p_quantity,p_quantity,0,p_created_at
  ) RETURNING id INTO v_layer_id;

  INSERT INTO private.inventory_cost_source_valuation_events(
    shop_id,cost_source_layer_id,event_type,quantity_affected,unit_cost_delta,
    total_cost_delta,currency,source_table,source_id,request_id,note
  ) VALUES(
    p_shop_id,v_layer_id,'initial_valuation',p_quantity,p_unit_cost,
    round(p_quantity*p_unit_cost,6),p_currency,'ci_test_initial_valuation',
    v_layer_id,gen_random_uuid(),'CI confirmed COGS valuation'
  );

  RETURN v_layer_id;
END;
$function$;

CREATE FUNCTION pg_temp.seed_reservation(
  p_shop_id uuid,p_order_id uuid,p_item_id uuid,p_location_id uuid,
  p_product_id uuid,p_quantity bigint,p_variant_id uuid DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
AS $function$
DECLARE v_rows integer;
BEGIN
  IF p_variant_id IS NOT NULL THEN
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
  ELSE
    UPDATE private.inventory_balances
    SET on_hand=on_hand+p_quantity,reserved=reserved+p_quantity,updated_at=now()
    WHERE shop_id=p_shop_id AND location_id=p_location_id AND product_id=p_product_id;
    GET DIAGNOSTICS v_rows=ROW_COUNT;
    IF v_rows=0 THEN
      INSERT INTO private.inventory_balances(
        shop_id,location_id,product_id,on_hand,reserved,blocked
      ) VALUES(p_shop_id,p_location_id,p_product_id,p_quantity,p_quantity,0);
    END IF;
  END IF;

  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,variant_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
    order_item_id,request_id,note
  ) VALUES(
    p_shop_id,p_location_id,p_product_id,p_variant_id,'reserve',p_quantity,
    0,p_quantity,0,'order',p_order_id,p_item_id,gen_random_uuid(),'CI COGS reservation'
  );
END;
$function$;

DO $seed$
DECLARE
  v_user uuid := gen_random_uuid();
  v_shop uuid;
  -- Stable UUID ordering makes the dispatch reservation walk deterministic:
  -- Location A must sort before Location B for the FIFO expectation below.
  v_loc_a uuid := '00000000-0000-4000-8000-00000000000a';
  v_loc_b uuid := '00000000-0000-4000-8000-00000000000b';
  v_order uuid := gen_random_uuid();
  v_product_a uuid;
  v_product_b uuid;
  v_item_a uuid;
  v_item_b uuid;
  v_fail_product uuid;
  v_fail_order uuid := gen_random_uuid();
  v_fail_item uuid;
  v_fail_journal_product uuid;
  v_fail_journal_order uuid := gen_random_uuid();
  v_fail_journal_item uuid;
  v_mixed_product uuid;
  v_mixed_order uuid := gen_random_uuid();
  v_mixed_item uuid;
  v_unvalued_product uuid;
  v_unvalued_order uuid := gen_random_uuid();
  v_unvalued_item uuid;
  v_unvalued_movement uuid;
  v_fraction_product uuid;
  v_fraction_order uuid := gen_random_uuid();
  v_fraction_item uuid;
  v_fraction_layer uuid;
  v_variant_product uuid;
  v_variant_id uuid := gen_random_uuid();
  v_variant_order uuid := gen_random_uuid();
  v_variant_item uuid := gen_random_uuid();
  v_variant_layer uuid := gen_random_uuid();
  v_variant_receive_movement uuid := gen_random_uuid();
  v_other_user uuid := gen_random_uuid();
  v_other_shop uuid;
  v_other_location uuid := gen_random_uuid();
  v_other_product uuid;
  v_other_order uuid := gen_random_uuid();
  v_other_item uuid;
  v_other_layer uuid := gen_random_uuid();
  v_other_receive_movement uuid := gen_random_uuid();
  v_complete_product uuid;
  v_complete_order uuid := gen_random_uuid();
  v_complete_item uuid;
  v_cancel_product uuid;
  v_cancel_order uuid := gen_random_uuid();
  v_cancel_item uuid;
BEGIN
  INSERT INTO auth.users(id) VALUES(v_user);
  INSERT INTO public.shops(owner_id,shop_name,slug,phone_whatsapp,currency)
  VALUES(v_user,'CI Dispatch COGS Shop','ci-dispatch-cogs-shop','255700000013','TZS')
  RETURNING id INTO v_shop;

  INSERT INTO private.inventory_locations(id,shop_id,name,location_type,is_active)
  VALUES
    (v_loc_a,v_shop,'CI COGS Location A','store',true),
    (v_loc_b,v_shop,'CI COGS Location B','store',true);

  v_product_a := pg_temp.seed_product(v_shop,'CI COGS Product A');
  v_product_b := pg_temp.seed_product(v_shop,'CI COGS Product B');

  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_order,v_shop,'CI-DISPATCH-COGS','CI COGS Customer','255700000013',600,'TZS','confirmed'
  );

  v_item_a := pg_temp.seed_order_item(v_order,v_product_a,4,'CI COGS Product A');
  v_item_b := pg_temp.seed_order_item(v_order,v_product_b,1,'CI COGS Product B');

  -- Item A spans two locations and two FIFO layers; item B has its own stream.
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product_a,1,80,'TZS',now()-interval '3 days');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product_a,2,100,'TZS',now()-interval '2 days');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_b,v_product_a,2,200,'TZS',now()-interval '1 day');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_product_b,1,50,'TZS');

  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item_a,v_loc_a,v_product_a,2);
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item_a,v_loc_b,v_product_a,2);
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item_b,v_loc_a,v_product_b,1);

  -- Insufficient valuation coverage fixture.
  v_fail_product := pg_temp.seed_product(v_shop,'CI COGS Insufficient Coverage');
  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_fail_order,v_shop,'CI-DISPATCH-COGS-INSUFFICIENT','CI COGS Customer',
    '255700000013',200,'TZS','confirmed'
  );
  v_fail_item := pg_temp.seed_order_item(v_fail_order,v_fail_product,2,'CI COGS Insufficient Coverage');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_fail_product,1,30,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_fail_order,v_fail_item,v_loc_a,v_fail_product,2);

  -- Mixed-currency FIFO coverage must fail closed.
  v_mixed_product := pg_temp.seed_product(v_shop,'CI COGS Mixed Currency');
  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_mixed_order,v_shop,'CI-DISPATCH-COGS-MIXED','CI COGS Customer',
    '255700000013',200,'TZS','confirmed'
  );
  v_mixed_item := pg_temp.seed_order_item(v_mixed_order,v_mixed_product,2,'CI COGS Mixed Currency');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_mixed_product,1,40,'TZS');
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_mixed_product,1,50,'USD');
  PERFORM pg_temp.seed_reservation(v_shop,v_mixed_order,v_mixed_item,v_loc_a,v_mixed_product,2);

  -- An unvalued position must fail closed even if its quantity is sufficient.
  v_unvalued_product := pg_temp.seed_product(v_shop,'CI COGS Unvalued Layer');
  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_unvalued_order,v_shop,'CI-DISPATCH-COGS-UNVALUED','CI COGS Customer',
    '255700000013',100,'TZS','confirmed'
  );
  v_unvalued_item := pg_temp.seed_order_item(v_unvalued_order,v_unvalued_product,1,'CI COGS Unvalued Layer');
  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
    request_id,note
  ) VALUES(
    v_shop,v_loc_a,v_unvalued_product,'receive',1,1,0,0,
    'ci_cogs_unvalued_seed',gen_random_uuid(),gen_random_uuid(),'CI unvalued COGS seed'
  ) RETURNING id INTO v_unvalued_movement;
  INSERT INTO private.inventory_cost_source_layers(
    shop_id,source_type,source_movement_id,source_id,location_id,product_id,
    currency,quantity_total,quantity_good,quantity_damaged
  ) VALUES(
    v_shop,'opening_stock',v_unvalued_movement,v_unvalued_movement,
    v_loc_a,v_unvalued_product,'TZS',1,1,0
  );
  PERFORM pg_temp.seed_reservation(v_shop,v_unvalued_order,v_unvalued_item,v_loc_a,v_unvalued_product,1);

  -- Journal-failure rollback fixture.
  v_fail_journal_product := pg_temp.seed_product(v_shop,'CI COGS Journal Failure');
  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_fail_journal_order,v_shop,'CI-DISPATCH-COGS-JOURNAL-FAIL','CI COGS Customer',
    '255700000013',100,'TZS','confirmed'
  );
  v_fail_journal_item := pg_temp.seed_order_item(
    v_fail_journal_order,v_fail_journal_product,1,'CI COGS Journal Failure'
  );
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_fail_journal_product,1,70,'TZS');
  PERFORM pg_temp.seed_reservation(v_shop,v_fail_journal_order,v_fail_journal_item,
    v_loc_a,v_fail_journal_product,1);

  -- Fractional per-unit valuation: 3 units at 0.3333333 rounds to 1.000000 total.
  v_fraction_product := pg_temp.seed_product(v_shop,'CI COGS Fractional Rounding');
  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_fraction_order,v_shop,'CI-DISPATCH-COGS-FRACTIONAL','CI COGS Customer',
    '255700000013',300,'TZS','confirmed'
  );
  v_fraction_item := pg_temp.seed_order_item(
    v_fraction_order,v_fraction_product,3,'CI COGS Fractional Rounding'
  );
  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
    request_id,note
  ) VALUES(
    v_shop,v_loc_a,v_fraction_product,'receive',3,3,0,0,
    'ci_cogs_fractional_seed',gen_random_uuid(),gen_random_uuid(),
    'CI fractional FIFO seed'
  ) RETURNING id INTO v_fraction_layer;

  INSERT INTO private.inventory_cost_source_layers(
    shop_id,source_type,source_movement_id,source_id,location_id,product_id,
    currency,quantity_total,quantity_good,quantity_damaged
  ) VALUES(
    v_shop,'opening_stock',v_fraction_layer,v_fraction_layer,
    v_loc_a,v_fraction_product,'TZS',3,3,0
  ) RETURNING id INTO v_fraction_layer;

  -- Two valid six-decimal valuation entries produce 3 units / TSh 1 total,
  -- whose effective average (1/3) is repeating and exercises proportional rounding.
  INSERT INTO private.inventory_cost_source_valuation_events(
    shop_id,cost_source_layer_id,event_type,quantity_affected,unit_cost_delta,
    total_cost_delta,currency,source_table,source_id,request_id,note
  ) VALUES
    (v_shop,v_fraction_layer,'initial_valuation',1,0.500000,0.500000,
     'TZS','ci_test_fractional_valuation_a',v_fraction_layer,gen_random_uuid(),
     'CI fractional valuation part A'),
    (v_shop,v_fraction_layer,'initial_valuation',2,0.250000,0.500000,
     'TZS','ci_test_fractional_valuation_b',v_fraction_layer,gen_random_uuid(),
     'CI fractional valuation part B');

  PERFORM pg_temp.seed_reservation(
    v_shop,v_fraction_order,v_fraction_item,v_loc_a,v_fraction_product,3
  );

  PERFORM set_config('khan_ci.cogs_fraction_order',v_fraction_order::text,true);
  PERFORM set_config('khan_ci.cogs_fraction_item',v_fraction_item::text,true);
  PERFORM set_config('khan_ci.cogs_fraction_layer',v_fraction_layer::text,true);

  -- Variant stream fixture: use the exact variant FIFO layer and variant balance.
  v_variant_product := pg_temp.seed_product(v_shop,'CI COGS Variant Product');
  INSERT INTO private.product_variants(
    id,shop_id,product_id,name,attributes,is_active
  ) VALUES(
    v_variant_id,v_shop,v_variant_product,'Blue / M','{"color":"blue","size":"M"}'::jsonb,true
  );
  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_variant_order,v_shop,'CI-DISPATCH-COGS-VARIANT','CI COGS Customer',
    '255700000013',100,'TZS','confirmed'
  );
  INSERT INTO public.order_items(
    id,order_id,product_id,variant_id,product_name_snapshot,variant_name_snapshot,
    quantity,unit_price_snapshot,line_total,inventory_tracking_enabled_at_creation
  ) VALUES(
    v_variant_item,v_variant_order,v_variant_product,v_variant_id,
    'CI COGS Variant Product','Blue / M',1,100,100,true
  );

  INSERT INTO private.inventory_movements(
    id,shop_id,location_id,product_id,variant_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,request_id,note
  ) VALUES(
    v_variant_receive_movement,v_shop,v_loc_a,v_variant_product,v_variant_id,
    'receive',1,1,0,0,'ci_cogs_variant_seed',gen_random_uuid(),gen_random_uuid(),
    'CI variant cost seed'
  );
  INSERT INTO private.inventory_cost_source_layers(
    id,shop_id,source_type,source_movement_id,source_id,location_id,product_id,variant_id,
    currency,quantity_total,quantity_good,quantity_damaged
  ) VALUES(
    v_variant_layer,v_shop,'opening_stock',v_variant_receive_movement,
    v_variant_receive_movement,v_loc_a,v_variant_product,v_variant_id,
    'TZS',1,1,0
  );
  INSERT INTO private.inventory_cost_source_valuation_events(
    shop_id,cost_source_layer_id,event_type,quantity_affected,unit_cost_delta,
    total_cost_delta,currency,source_table,source_id,request_id,note
  ) VALUES(
    v_shop,v_variant_layer,'initial_valuation',1,75,75,'TZS',
    'ci_test_variant_valuation',v_variant_layer,gen_random_uuid(),'CI variant valuation'
  );
  INSERT INTO private.inventory_variant_balances(
    id,shop_id,location_id,product_id,variant_id,on_hand,reserved,blocked
  ) VALUES(
    gen_random_uuid(),v_shop,v_loc_a,v_variant_product,v_variant_id,1,1,0
  );
  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,variant_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
    order_item_id,request_id,note
  ) VALUES(
    v_shop,v_loc_a,v_variant_product,v_variant_id,'reserve',1,0,1,0,
    'order',v_variant_order,v_variant_item,gen_random_uuid(),'CI variant reservation'
  );

  PERFORM set_config('khan_ci.cogs_variant_order',v_variant_order::text,true);
  PERFORM set_config('khan_ci.cogs_variant_item',v_variant_item::text,true);
  PERFORM set_config('khan_ci.cogs_variant_id',v_variant_id::text,true);
  PERFORM set_config('khan_ci.cogs_variant_layer',v_variant_layer::text,true);

  -- A second tenant has its own order and FIFO stream. The first owner must
  -- not be able to dispatch it, and its stock/cost layer must remain untouched.
  INSERT INTO auth.users(id) VALUES(v_other_user);
  INSERT INTO public.shops(owner_id,shop_name,slug,phone_whatsapp,currency)
  VALUES(v_other_user,'CI Dispatch COGS Other Shop','ci-dispatch-cogs-other-shop',
         '255700000014','TZS')
  RETURNING id INTO v_other_shop;
  INSERT INTO private.inventory_locations(id,shop_id,name,location_type,is_active)
  VALUES(v_other_location,v_other_shop,'CI Other Tenant Location','store',true);
  v_other_product := pg_temp.seed_product(v_other_shop,'CI Other Tenant Product');
  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_other_order,v_other_shop,'CI-DISPATCH-COGS-OTHER','CI Other Customer',
    '255700000014',100,'TZS','confirmed'
  );
  v_other_item := pg_temp.seed_order_item(
    v_other_order,v_other_product,1,'CI Other Tenant Product'
  );
  INSERT INTO private.inventory_movements(
    id,shop_id,location_id,product_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,request_id,note
  ) VALUES(
    v_other_receive_movement,v_other_shop,v_other_location,v_other_product,
    'receive',1,1,0,0,'ci_cogs_other_tenant_seed',gen_random_uuid(),gen_random_uuid(),
    'CI other tenant cost seed'
  );
  INSERT INTO private.inventory_cost_source_layers(
    id,shop_id,source_type,source_movement_id,source_id,location_id,product_id,
    currency,quantity_total,quantity_good,quantity_damaged
  ) VALUES(
    v_other_layer,v_other_shop,'opening_stock',v_other_receive_movement,
    v_other_receive_movement,v_other_location,v_other_product,'TZS',1,1,0
  );
  INSERT INTO private.inventory_cost_source_valuation_events(
    shop_id,cost_source_layer_id,event_type,quantity_affected,unit_cost_delta,
    total_cost_delta,currency,source_table,source_id,request_id,note
  ) VALUES(
    v_other_shop,v_other_layer,'initial_valuation',1,500,500,'TZS',
    'ci_test_other_tenant_valuation',v_other_layer,gen_random_uuid(),'CI other tenant valuation'
  );
  INSERT INTO private.inventory_balances(
    shop_id,location_id,product_id,on_hand,reserved,blocked
  ) VALUES(v_other_shop,v_other_location,v_other_product,1,1,0);
  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
    order_item_id,request_id,note
  ) VALUES(
    v_other_shop,v_other_location,v_other_product,'reserve',1,0,1,0,
    'order',v_other_order,v_other_item,gen_random_uuid(),'CI other tenant reservation'
  );

  PERFORM set_config('khan_ci.cogs_other_user',v_other_user::text,true);
  PERFORM set_config('khan_ci.cogs_other_shop',v_other_shop::text,true);
  PERFORM set_config('khan_ci.cogs_other_order',v_other_order::text,true);
  PERFORM set_config('khan_ci.cogs_other_item',v_other_item::text,true);
  PERFORM set_config('khan_ci.cogs_other_layer',v_other_layer::text,true);
  PERFORM set_config('khan_ci.cogs_other_location',v_other_location::text,true);

  -- Completion and cancellation after partial dispatch release only the
  -- remaining reservation; the dispatched unit retains its event COGS.
  v_complete_product := pg_temp.seed_product(v_shop,'CI COGS Partial Complete');
  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_complete_order,v_shop,'CI-DISPATCH-COGS-COMPLETE','CI COGS Customer',
    '255700000015',300,'TZS','confirmed'
  );
  v_complete_item := pg_temp.seed_order_item(
    v_complete_order,v_complete_product,3,'CI COGS Partial Complete'
  );
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_complete_product,3,20,'TZS');
  PERFORM pg_temp.seed_reservation(
    v_shop,v_complete_order,v_complete_item,v_loc_a,v_complete_product,3
  );

  v_cancel_product := pg_temp.seed_product(v_shop,'CI COGS Partial Cancel');
  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_cancel_order,v_shop,'CI-DISPATCH-COGS-CANCEL','CI COGS Customer',
    '255700000016',300,'TZS','confirmed'
  );
  v_cancel_item := pg_temp.seed_order_item(
    v_cancel_order,v_cancel_product,3,'CI COGS Partial Cancel'
  );
  PERFORM pg_temp.seed_cost_layer(v_shop,v_loc_a,v_cancel_product,3,30,'TZS');
  PERFORM pg_temp.seed_reservation(
    v_shop,v_cancel_order,v_cancel_item,v_loc_a,v_cancel_product,3
  );

  PERFORM set_config('khan_ci.cogs_complete_order',v_complete_order::text,true);
  PERFORM set_config('khan_ci.cogs_complete_item',v_complete_item::text,true);
  PERFORM set_config('khan_ci.cogs_complete_product',v_complete_product::text,true);
  PERFORM set_config('khan_ci.cogs_cancel_order',v_cancel_order::text,true);
  PERFORM set_config('khan_ci.cogs_cancel_item',v_cancel_item::text,true);
  PERFORM set_config('khan_ci.cogs_cancel_product',v_cancel_product::text,true);
  PERFORM set_config('khan_ci.cogs_user',v_user::text,true);
  PERFORM set_config('khan_ci.cogs_shop',v_shop::text,true);
  PERFORM set_config('khan_ci.cogs_order',v_order::text,true);
  PERFORM set_config('khan_ci.cogs_item_a',v_item_a::text,true);
  PERFORM set_config('khan_ci.cogs_item_b',v_item_b::text,true);
  PERFORM set_config('khan_ci.cogs_fail_order',v_fail_order::text,true);
  PERFORM set_config('khan_ci.cogs_fail_item',v_fail_item::text,true);
  PERFORM set_config('khan_ci.cogs_mixed_order',v_mixed_order::text,true);
  PERFORM set_config('khan_ci.cogs_mixed_item',v_mixed_item::text,true);
  PERFORM set_config('khan_ci.cogs_unvalued_order',v_unvalued_order::text,true);
  PERFORM set_config('khan_ci.cogs_unvalued_item',v_unvalued_item::text,true);
  PERFORM set_config('khan_ci.cogs_fail_journal_order',v_fail_journal_order::text,true);
  PERFORM set_config('khan_ci.cogs_fail_journal_item',v_fail_journal_item::text,true);
END;
$seed$;

SELECT set_config('request.jwt.claim.sub',current_setting('khan_ci.cogs_user'),true);

DO $dispatch_cogs_trigger_acl$
DECLARE
  v_trigger record;
BEGIN
  IF has_function_privilege('anon','private.process_dispatch_event_cogs()','EXECUTE')
     OR has_function_privilege('authenticated','private.process_dispatch_event_cogs()','EXECUTE')
     OR has_function_privilege('anon','private.post_order_item_cogs_journal()','EXECUTE')
     OR has_function_privilege('authenticated','private.post_order_item_cogs_journal()','EXECUTE') THEN
    RAISE EXCEPTION 'COGS trigger functions must not be directly executable by anon/authenticated';
  END IF;

  IF NOT has_function_privilege(
    'authenticated',
    'public.seller_record_order_fulfillment_dispatch(uuid,uuid,jsonb,text)',
    'EXECUTE'
  ) THEN
    RAISE EXCEPTION 'Authenticated seller lost dispatch RPC execute permission';
  END IF;

  SELECT tgdeferrable,tginitdeferred INTO v_trigger
  FROM pg_trigger
  WHERE tgname='order_fulfillment_dispatch_post_cogs'
    AND tgrelid='private.order_fulfillment_item_events'::regclass
    AND NOT tgisinternal;

  IF NOT FOUND OR NOT v_trigger.tgdeferrable OR NOT v_trigger.tginitdeferred THEN
    RAISE EXCEPTION 'Dispatch COGS trigger must be deferred until linked movements exist';
  END IF;
END;
$dispatch_cogs_trigger_acl$;

SET LOCAL ROLE authenticated;

DO $dispatch$
DECLARE
  v_result jsonb;
  v_order uuid := current_setting('khan_ci.cogs_order')::uuid;
  v_item_a uuid := current_setting('khan_ci.cogs_item_a')::uuid;
  v_item_b uuid := current_setting('khan_ci.cogs_item_b')::uuid;
  v_request uuid := gen_random_uuid();
BEGIN
  v_result := public.seller_record_order_fulfillment_dispatch(
    v_order,v_request,
    jsonb_build_array(
      jsonb_build_object('order_item_id',v_item_a,'quantity_dispatched',3),
      jsonb_build_object('order_item_id',v_item_b,'quantity_dispatched',1)
    ),
    'CI dispatch COGS'
  );

  IF v_result->>'status'<>'applied'
     OR (v_result->>'quantity_committed')::bigint<>4 THEN
    RAISE EXCEPTION 'Partial dispatch with COGS did not apply: %',v_result;
  END IF;

  -- Force the deferred event processor and journal-balance constraints now.
  SET CONSTRAINTS ALL IMMEDIATE;

  -- Exact replay must not create another event, allocation, or journal.
  v_result := public.seller_record_order_fulfillment_dispatch(
    v_order,v_request,
    jsonb_build_array(
      jsonb_build_object('order_item_id',v_item_b,'quantity_dispatched',1),
      jsonb_build_object('order_item_id',v_item_a,'quantity_dispatched',3)
    ),
    'CI dispatch COGS'
  );
  IF v_result->>'status'<>'already_applied' THEN
    RAISE EXCEPTION 'Dispatch retry was not idempotent: %',v_result;
  END IF;
END;
$dispatch$;

RESET ROLE;

DO $assert$
DECLARE
  v_shop uuid := current_setting('khan_ci.cogs_shop')::uuid;
  v_order uuid := current_setting('khan_ci.cogs_order')::uuid;
  v_item_a uuid := current_setting('khan_ci.cogs_item_a')::uuid;
  v_item_b uuid := current_setting('khan_ci.cogs_item_b')::uuid;
  v_event record;
  v_journal record;
  v_count bigint;
  v_cost numeric(24,6);
  v_status text;
BEGIN
  SELECT count(*) INTO v_count
  FROM private.finance_journal_entries j
  WHERE j.shop_id=v_shop AND j.source_type='sale_cogs'
    AND j.source_id IN (
      SELECT e.id FROM private.order_fulfillment_item_events e
      WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.event_type='dispatch'
    );
  IF v_count<>2 THEN
    RAISE EXCEPTION 'Expected exactly one sale_cogs journal per item dispatch event, got %',v_count;
  END IF;

  FOR v_event IN
    SELECT e.id,e.order_item_id,e.quantity_dispatched
    FROM private.order_fulfillment_item_events e
    WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.event_type='dispatch'
  LOOP
    SELECT count(*)::bigint AS allocation_rows,
           coalesce(sum(a.quantity_allocated),0)::bigint AS allocated_qty,
           coalesce(sum(a.total_cost),0)::numeric(24,6) AS allocated_cost
    INTO v_journal
    FROM private.inventory_cost_source_sale_allocations a
    JOIN private.inventory_movements m ON m.id=a.inventory_movement_id
    WHERE m.fulfillment_event_id=v_event.id;

    IF v_journal.allocation_rows=0
       OR v_journal.allocated_qty<>v_event.quantity_dispatched THEN
      RAISE EXCEPTION 'Dispatch event FIFO allocation quantity mismatch for %',v_event.id;
    END IF;

    SELECT j.status,
           coalesce(sum(l.debit),0)::numeric(24,6) debit,
           coalesce(sum(l.credit),0)::numeric(24,6) credit
    INTO v_journal
    FROM private.finance_journal_entries j
    JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id
    WHERE j.shop_id=v_shop AND j.source_type='sale_cogs' AND j.source_id=v_event.id
    GROUP BY j.status;

    IF v_journal.status<>'posted'
       OR round(v_journal.debit,6)<>round(v_journal.credit,6)
       OR round(v_journal.debit,6)<>(
         SELECT round(sum(a.total_cost),6)
         FROM private.inventory_cost_source_sale_allocations a
         JOIN private.inventory_movements m ON m.id=a.inventory_movement_id
         WHERE m.fulfillment_event_id=v_event.id
       ) THEN
      RAISE EXCEPTION 'Dispatch COGS journal does not balance to FIFO allocations for %',v_event.id;
    END IF;
  END LOOP;

  -- Event A: two units from the oldest 80/100 FIFO positions, then one at 200.
  SELECT coalesce(sum(l.debit),0)::numeric(24,6)
  INTO v_cost
  FROM private.finance_journal_entries j
  JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id
  WHERE j.shop_id=v_shop AND j.source_type='sale_cogs'
    AND j.source_id IN (
      SELECT e.id FROM private.order_fulfillment_item_events e
      WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.order_item_id=v_item_a
    );

  IF v_cost<>380 THEN
    RAISE EXCEPTION 'FIFO dispatch COGS expected 380, got %',v_cost;
  END IF;

  -- Item B: one unit at 50.
  SELECT coalesce(sum(l.debit),0)::numeric(24,6)
  INTO v_cost
  FROM private.finance_journal_entries j
  JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id
  WHERE j.shop_id=v_shop AND j.source_type='sale_cogs'
    AND j.source_id IN (
      SELECT e.id FROM private.order_fulfillment_item_events e
      WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.order_item_id=v_item_b
    );

  IF v_cost<>50 THEN
    RAISE EXCEPTION 'Second item dispatch COGS expected 50, got %',v_cost;
  END IF;

  SELECT status INTO v_status FROM public.orders WHERE id=v_order;
  IF v_status<>'confirmed' THEN
    RAISE EXCEPTION 'Partial dispatch unexpectedly changed order status to %',v_status;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.order_items oi
    WHERE oi.id IN (v_item_a,v_item_b) AND oi.unit_cost_snapshot IS NOT NULL
  ) THEN
    RAISE EXCEPTION 'Per-dispatch COGS unexpectedly mutated the legacy item cost snapshot';
  END IF;

  IF has_function_privilege('anon','private.process_dispatch_event_cogs()','EXECUTE')
     OR has_function_privilege('authenticated','private.process_dispatch_event_cogs()','EXECUTE') THEN
    RAISE EXCEPTION 'Dispatch COGS trigger function is directly executable by client roles';
  END IF;
END;
$assert$;

-- A second partial dispatch of the same item is a new event and a new COGS journal.
SET LOCAL ROLE authenticated;
DO $second_partial$
DECLARE
  v_result jsonb;
BEGIN
  SET CONSTRAINTS ALL DEFERRED;
  v_result := public.seller_record_order_fulfillment_dispatch(
    current_setting('khan_ci.cogs_order')::uuid,gen_random_uuid(),
    jsonb_build_array(jsonb_build_object(
      'order_item_id',current_setting('khan_ci.cogs_item_a')::uuid,
      'quantity_dispatched',1
    )),
    'CI second partial dispatch'
  );
  IF v_result->>'status'<>'applied' THEN
    RAISE EXCEPTION 'Second partial dispatch did not apply: %',v_result;
  END IF;
  SET CONSTRAINTS ALL IMMEDIATE;
END;
$second_partial$;
RESET ROLE;

DO $second_assert$
DECLARE
  v_shop uuid := current_setting('khan_ci.cogs_shop')::uuid;
  v_order uuid := current_setting('khan_ci.cogs_order')::uuid;
  v_item uuid := current_setting('khan_ci.cogs_item_a')::uuid;
  v_count bigint;
  v_cost numeric(24,6);
BEGIN
  SELECT count(*),coalesce(sum(l.debit),0)::numeric(24,6)
  INTO v_count,v_cost
  FROM private.order_fulfillment_item_events e
  JOIN private.finance_journal_entries j
    ON j.shop_id=e.shop_id AND j.source_type='sale_cogs' AND j.source_id=e.id
  JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id AND l.debit>0
  WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.order_item_id=v_item
    AND e.event_type='dispatch';

  IF v_count<>2 OR v_cost<>580 THEN
    RAISE EXCEPTION 'Second partial dispatch did not create its own 200 COGS journal: count %, total %',v_count,v_cost;
  END IF;
END;
$second_assert$;

-- Completing an order and filling aggregate item snapshots must not let the
-- legacy order-item trigger post a second COGS journal for event-linked sales.
DO $legacy_snapshot_suppression$
DECLARE
  v_shop uuid := current_setting('khan_ci.cogs_shop')::uuid;
  v_order uuid := current_setting('khan_ci.cogs_order')::uuid;
  v_item uuid;
  v_item_a uuid := current_setting('khan_ci.cogs_item_a')::uuid;
  v_item_b uuid := current_setting('khan_ci.cogs_item_b')::uuid;
  v_total_cost numeric(24,6);
  v_event_journals bigint;
BEGIN
  UPDATE public.orders SET status='completed' WHERE id=v_order;

  FOREACH v_item IN ARRAY ARRAY[v_item_a,v_item_b] LOOP
    SELECT coalesce(sum(a.total_cost),0)::numeric(24,6)
    INTO v_total_cost
    FROM private.inventory_cost_source_sale_allocations a
    WHERE a.shop_id=v_shop AND a.order_id=v_order AND a.order_item_id=v_item;

    UPDATE public.order_items oi
    SET unit_cost_snapshot=v_total_cost/oi.quantity,
        total_cost_snapshot=v_total_cost,
        cost_currency_snapshot='TZS',
        cost_valuation_status='valued'
    WHERE oi.id=v_item;
  END LOOP;

  IF EXISTS (
    SELECT 1 FROM private.finance_journal_entries j
    WHERE j.shop_id=v_shop AND j.source_type='sale_cogs'
      AND j.source_id IN (v_item_a,v_item_b)
  ) THEN
    RAISE EXCEPTION 'Legacy order-item snapshot trigger posted duplicate COGS for event-linked dispatch';
  END IF;

  SELECT count(*) INTO v_event_journals
  FROM private.finance_journal_entries j
  JOIN private.order_fulfillment_item_events e
    ON e.shop_id=j.shop_id AND j.source_type='sale_cogs' AND j.source_id=e.id
  WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.event_type='dispatch';

  IF v_event_journals<>3 THEN
    RAISE EXCEPTION 'Completing the order changed per-dispatch journal count: %',v_event_journals;
  END IF;
END;
$legacy_snapshot_suppression$;

-- Complete/cancel partially dispatched orders. The finalizer must release
-- only the outstanding reservation, while dispatched COGS remains exactly once.
SET LOCAL ROLE authenticated;
DO $partial_completion_and_cancellation$
DECLARE
  v_complete_order uuid := current_setting('khan_ci.cogs_complete_order')::uuid;
  v_complete_item uuid := current_setting('khan_ci.cogs_complete_item')::uuid;
  v_cancel_order uuid := current_setting('khan_ci.cogs_cancel_order')::uuid;
  v_cancel_item uuid := current_setting('khan_ci.cogs_cancel_item')::uuid;
  v_result jsonb;
BEGIN
  SET CONSTRAINTS ALL DEFERRED;
  v_result := public.seller_record_order_fulfillment_dispatch(
    v_complete_order,gen_random_uuid(),
    jsonb_build_array(jsonb_build_object('order_item_id',v_complete_item,'quantity_dispatched',1)),
    'CI partial dispatch before completion'
  );
  IF v_result->>'status'<>'applied' THEN
    RAISE EXCEPTION 'Partial completion fixture dispatch failed: %',v_result;
  END IF;
  SET CONSTRAINTS ALL IMMEDIATE;

  SET CONSTRAINTS ALL DEFERRED;
  v_result := public.seller_record_order_fulfillment_dispatch(
    v_cancel_order,gen_random_uuid(),
    jsonb_build_array(jsonb_build_object('order_item_id',v_cancel_item,'quantity_dispatched',1)),
    'CI partial dispatch before cancellation'
  );
  IF v_result->>'status'<>'applied' THEN
    RAISE EXCEPTION 'Partial cancellation fixture dispatch failed: %',v_result;
  END IF;
  SET CONSTRAINTS ALL IMMEDIATE;
END;
$partial_completion_and_cancellation$;
RESET ROLE;

UPDATE public.orders
SET status='completed'
WHERE id=current_setting('khan_ci.cogs_complete_order')::uuid;
UPDATE public.orders
SET status='cancelled'
WHERE id=current_setting('khan_ci.cogs_cancel_order')::uuid;

DO $partial_completion_and_cancellation_assert$
DECLARE
  v_shop uuid := current_setting('khan_ci.cogs_shop')::uuid;
  v_complete_order uuid := current_setting('khan_ci.cogs_complete_order')::uuid;
  v_complete_item uuid := current_setting('khan_ci.cogs_complete_item')::uuid;
  v_complete_product uuid := current_setting('khan_ci.cogs_complete_product')::uuid;
  v_cancel_order uuid := current_setting('khan_ci.cogs_cancel_order')::uuid;
  v_cancel_item uuid := current_setting('khan_ci.cogs_cancel_item')::uuid;
  v_cancel_product uuid := current_setting('khan_ci.cogs_cancel_product')::uuid;
  v_product uuid;
  v_order uuid;
  v_expected_cost numeric(24,6);
  v_on_hand bigint;
  v_reserved bigint;
  v_sale_qty bigint;
  v_release_qty bigint;
  v_journal_count bigint;
  v_journal_cost numeric(24,6);
BEGIN
  IF (SELECT status FROM public.orders WHERE id=v_complete_order)<>'completed'
     OR (SELECT status FROM public.orders WHERE id=v_cancel_order)<>'cancelled' THEN
    RAISE EXCEPTION 'Order lifecycle statuses did not transition';
  END IF;

  FOREACH v_product IN ARRAY ARRAY[v_complete_product,v_cancel_product] LOOP
    SELECT b.on_hand,b.reserved INTO v_on_hand,v_reserved
    FROM private.inventory_balances b
    WHERE b.shop_id=v_shop AND b.product_id=v_product;
    IF v_on_hand<>2 OR v_reserved<>0 THEN
      RAISE EXCEPTION 'Lifecycle remainder was not released for product %: on_hand %, reserved %',
        v_product,v_on_hand,v_reserved;
    END IF;
  END LOOP;

  FOREACH v_order IN ARRAY ARRAY[v_complete_order,v_cancel_order] LOOP
    v_expected_cost:=CASE WHEN v_order=v_complete_order THEN 20 ELSE 30 END;
    SELECT coalesce(sum(m.quantity) FILTER (WHERE m.movement_type='sale_commit'),0)::bigint,
           coalesce(sum(m.quantity) FILTER (WHERE m.movement_type='release'),0)::bigint
    INTO v_sale_qty,v_release_qty
    FROM private.inventory_movements m
    WHERE m.shop_id=v_shop AND m.reference_type='order' AND m.reference_id=v_order;
    IF v_sale_qty<>1 OR v_release_qty<>2 THEN
      RAISE EXCEPTION 'Lifecycle movement reconciliation failed for order %: sale %, release %',
        v_order,v_sale_qty,v_release_qty;
    END IF;

    IF EXISTS (
      SELECT 1 FROM private.inventory_movements m
      WHERE m.shop_id=v_shop AND m.reference_type='order' AND m.reference_id=v_order
        AND m.movement_type='release' AND m.fulfillment_event_id IS NOT NULL
    ) THEN
      RAISE EXCEPTION 'Reservation release must not be linked as a sale dispatch movement';
    END IF;

    SELECT count(DISTINCT j.id),coalesce(sum(l.debit),0)::numeric(24,6)
    INTO v_journal_count,v_journal_cost
    FROM private.order_fulfillment_item_events e
    JOIN private.finance_journal_entries j
      ON j.shop_id=e.shop_id AND j.source_type='sale_cogs' AND j.source_id=e.id
    JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id AND l.debit>0
    WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.event_type='dispatch';
    IF v_journal_count<>1 OR v_journal_cost<>v_expected_cost THEN
      RAISE EXCEPTION 'Lifecycle COGS changed for order %: journal count %, cost %',
        v_order,v_journal_count,v_journal_cost;
    END IF;
  END LOOP;

  IF EXISTS (
    SELECT 1 FROM private.finance_journal_entries j
    WHERE j.shop_id=v_shop AND j.source_type='sale_cogs'
      AND j.source_id IN (v_complete_item,v_cancel_item)
  ) THEN
    RAISE EXCEPTION 'Lifecycle created a duplicate order-item COGS journal';
  END IF;
END;
$partial_completion_and_cancellation_assert$;

-- Three partial events must consume fractional FIFO cost without rounding residue.
SET LOCAL ROLE authenticated;
DO $fractional_dispatch$
DECLARE
  v_order uuid := current_setting('khan_ci.cogs_fraction_order')::uuid;
  v_item uuid := current_setting('khan_ci.cogs_fraction_item')::uuid;
  v_result jsonb;
  i integer;
BEGIN
  FOR i IN 1..3 LOOP
    SET CONSTRAINTS ALL DEFERRED;
    v_result := public.seller_record_order_fulfillment_dispatch(
      v_order,gen_random_uuid(),
      jsonb_build_array(jsonb_build_object(
        'order_item_id',v_item,'quantity_dispatched',1
      )),
      'CI fractional partial dispatch '||i
    );
    IF v_result->>'status'<>'applied' THEN
      RAISE EXCEPTION 'Fractional partial dispatch % failed: %',i,v_result;
    END IF;
    SET CONSTRAINTS ALL IMMEDIATE;
  END LOOP;
END;
$fractional_dispatch$;
RESET ROLE;

DO $fractional_assert$
DECLARE
  v_shop uuid := current_setting('khan_ci.cogs_shop')::uuid;
  v_order uuid := current_setting('khan_ci.cogs_fraction_order')::uuid;
  v_item uuid := current_setting('khan_ci.cogs_fraction_item')::uuid;
  v_layer uuid := current_setting('khan_ci.cogs_fraction_layer')::uuid;
  v_events bigint;
  v_journals bigint;
  v_allocated_qty bigint;
  v_allocated_cost numeric(24,6);
  v_journal_cost numeric(24,6);
  v_remaining_qty bigint;
  v_remaining_cost numeric(24,6);
  v_event_journal_costs numeric[];
BEGIN
  SELECT count(*) INTO v_events
  FROM private.order_fulfillment_item_events
  WHERE shop_id=v_shop AND order_id=v_order AND order_item_id=v_item
    AND event_type='dispatch';

  SELECT count(*),coalesce(sum(a.quantity_allocated),0)::bigint,
         coalesce(sum(a.total_cost),0)::numeric(24,6)
  INTO v_journals,v_allocated_qty,v_allocated_cost
  FROM private.order_fulfillment_item_events e
  JOIN private.finance_journal_entries j
    ON j.shop_id=e.shop_id AND j.source_type='sale_cogs' AND j.source_id=e.id
  JOIN private.inventory_movements m
    ON m.fulfillment_event_id=e.id
  JOIN private.inventory_cost_source_sale_allocations a
    ON a.inventory_movement_id=m.id
  WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.order_item_id=v_item
    AND e.event_type='dispatch';

  SELECT coalesce(sum(l.debit),0)::numeric(24,6)
  INTO v_journal_cost
  FROM private.order_fulfillment_item_events e
  JOIN private.finance_journal_entries j
    ON j.shop_id=e.shop_id AND j.source_type='sale_cogs' AND j.source_id=e.id
  JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id AND l.debit>0
  WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.order_item_id=v_item
    AND e.event_type='dispatch';

  SELECT array_agg(event_debit ORDER BY created_at,event_id)
  INTO v_event_journal_costs
  FROM (
    SELECT e.created_at,e.id event_id,sum(l.debit)::numeric(24,4) event_debit
    FROM private.order_fulfillment_item_events e
    JOIN private.finance_journal_entries j
      ON j.shop_id=e.shop_id AND j.source_type='sale_cogs' AND j.source_id=e.id
    JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id AND l.debit>0
    WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.order_item_id=v_item
      AND e.event_type='dispatch'
    GROUP BY e.created_at,e.id
  ) event_journals;

  SELECT p.good_units_remaining,p.good_cost_remaining
  INTO v_remaining_qty,v_remaining_cost
  FROM private.inventory_cost_source_layer_positions p
  WHERE p.cost_source_layer_id=v_layer;

  IF v_events<>3 OR v_journals<>3 OR v_allocated_qty<>3
     OR v_allocated_cost<>0.999999
     OR v_journal_cost<>round(v_allocated_cost,4)
     OR v_journal_cost<>1.000000
     OR cardinality(v_event_journal_costs)<>3
     OR (SELECT count(*) FROM unnest(v_event_journal_costs) AS x(cost) WHERE cost=0.3333)<>2
     OR (SELECT count(*) FROM unnest(v_event_journal_costs) AS x(cost) WHERE cost=0.3334)<>1
     OR coalesce(v_remaining_qty,0)<>0 OR coalesce(v_remaining_cost,0)<>0 THEN
    RAISE EXCEPTION
      'Fractional FIFO reconciliation failed: events %, journals %, qty %, allocations %, journal %, event journals %, remaining qty %, cost %',
      v_events,v_journals,v_allocated_qty,v_allocated_cost,v_journal_cost,
      v_event_journal_costs,v_remaining_qty,v_remaining_cost;
  END IF;
END;
$fractional_assert$;


-- Variant dispatch must allocate only from the matching variant FIFO stream.
SET LOCAL ROLE authenticated;
DO $variant_dispatch$
DECLARE
  v_result jsonb;
BEGIN
  SET CONSTRAINTS ALL DEFERRED;
  v_result := public.seller_record_order_fulfillment_dispatch(
    current_setting('khan_ci.cogs_variant_order')::uuid,gen_random_uuid(),
    jsonb_build_array(jsonb_build_object(
      'order_item_id',current_setting('khan_ci.cogs_variant_item')::uuid,
      'quantity_dispatched',1
    )),
    'CI variant dispatch'
  );
  IF v_result->>'status'<>'applied' THEN
    RAISE EXCEPTION 'Variant dispatch did not apply: %',v_result;
  END IF;
  SET CONSTRAINTS ALL IMMEDIATE;
END;
$variant_dispatch$;
RESET ROLE;

DO $variant_assert$
DECLARE
  v_shop uuid := current_setting('khan_ci.cogs_shop')::uuid;
  v_order uuid := current_setting('khan_ci.cogs_variant_order')::uuid;
  v_item uuid := current_setting('khan_ci.cogs_variant_item')::uuid;
  v_variant uuid := current_setting('khan_ci.cogs_variant_id')::uuid;
  v_layer uuid := current_setting('khan_ci.cogs_variant_layer')::uuid;
  v_event uuid;
  v_allocated_qty bigint;
  v_allocated_cost numeric(24,6);
  v_journal_cost numeric(24,4);
  v_remaining_qty bigint;
  v_remaining_cost numeric(24,6);
  v_on_hand bigint;
  v_reserved bigint;
BEGIN
  SELECT id INTO v_event
  FROM private.order_fulfillment_item_events
  WHERE shop_id=v_shop AND order_id=v_order AND order_item_id=v_item
    AND event_type='dispatch';

  SELECT coalesce(sum(a.quantity_allocated),0)::bigint,
         coalesce(sum(a.total_cost),0)::numeric(24,6)
  INTO v_allocated_qty,v_allocated_cost
  FROM private.inventory_movements m
  JOIN private.inventory_cost_source_sale_allocations a ON a.inventory_movement_id=m.id
  WHERE m.fulfillment_event_id=v_event AND m.variant_id=v_variant;

  SELECT coalesce(sum(l.debit),0)::numeric(24,4)
  INTO v_journal_cost
  FROM private.finance_journal_entries j
  JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id AND l.debit>0
  WHERE j.shop_id=v_shop AND j.source_type='sale_cogs' AND j.source_id=v_event;

  SELECT p.good_units_remaining,p.good_cost_remaining
  INTO v_remaining_qty,v_remaining_cost
  FROM private.inventory_cost_source_layer_positions p
  WHERE p.cost_source_layer_id=v_layer;

  SELECT on_hand,reserved INTO v_on_hand,v_reserved
  FROM private.inventory_variant_balances
  WHERE shop_id=v_shop
    AND location_id=(SELECT location_id FROM private.inventory_cost_source_layers WHERE id=v_layer)
    AND product_id=(SELECT product_id FROM private.inventory_cost_source_layers WHERE id=v_layer)
    AND variant_id=v_variant;

  IF v_event IS NULL OR v_allocated_qty<>1 OR v_allocated_cost<>75
     OR v_journal_cost<>75 OR coalesce(v_remaining_qty,0)<>0
     OR coalesce(v_remaining_cost,0)<>0 OR v_on_hand<>0 OR v_reserved<>0
     OR EXISTS (
       SELECT 1 FROM private.inventory_cost_source_sale_allocations a
       WHERE a.order_id=v_order AND a.variant_id IS DISTINCT FROM v_variant
     ) THEN
    RAISE EXCEPTION
      'Variant FIFO isolation failed: event %, qty %, cost %, journal %, remaining qty %, remaining cost %, on_hand %, reserved %',
      v_event,v_allocated_qty,v_allocated_cost,v_journal_cost,
      v_remaining_qty,v_remaining_cost,v_on_hand,v_reserved;
  END IF;
END;
$variant_assert$;

-- Tenant boundary: the first owner cannot dispatch another shop's order.
SET LOCAL ROLE authenticated;
DO $cross_shop_dispatch$
DECLARE
  v_rejected boolean := false;
  v_error text;
BEGIN
  BEGIN
    PERFORM public.seller_record_order_fulfillment_dispatch(
      current_setting('khan_ci.cogs_other_order')::uuid,gen_random_uuid(),
      jsonb_build_array(jsonb_build_object(
        'order_item_id',current_setting('khan_ci.cogs_other_item')::uuid,
        'quantity_dispatched',1
      )),
      'CI cross-shop denied'
    );
  EXCEPTION WHEN OTHERS THEN
    v_rejected:=true;
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
  END;
  IF NOT v_rejected OR v_error NOT LIKE '%Order not found or access denied%' THEN
    RAISE EXCEPTION 'Cross-shop dispatch was not denied: %',v_error;
  END IF;
END;
$cross_shop_dispatch$;
RESET ROLE;

-- The owning tenant can dispatch its own order; only its own cost layer and journal are used.
SELECT set_config('request.jwt.claim.sub',current_setting('khan_ci.cogs_other_user'),true);
SET LOCAL ROLE authenticated;
DO $other_tenant_dispatch$
DECLARE
  v_result jsonb;
BEGIN
  SET CONSTRAINTS ALL DEFERRED;
  v_result:=public.seller_record_order_fulfillment_dispatch(
    current_setting('khan_ci.cogs_other_order')::uuid,gen_random_uuid(),
    jsonb_build_array(jsonb_build_object(
      'order_item_id',current_setting('khan_ci.cogs_other_item')::uuid,
      'quantity_dispatched',1
    )),
    'CI other tenant dispatch'
  );
  IF v_result->>'status'<>'applied' THEN
    RAISE EXCEPTION 'Other tenant dispatch did not apply: %',v_result;
  END IF;
  SET CONSTRAINTS ALL IMMEDIATE;
END;
$other_tenant_dispatch$;
RESET ROLE;

DO $other_tenant_assert$
DECLARE
  v_shop uuid:=current_setting('khan_ci.cogs_other_shop')::uuid;
  v_order uuid:=current_setting('khan_ci.cogs_other_order')::uuid;
  v_item uuid:=current_setting('khan_ci.cogs_other_item')::uuid;
  v_layer uuid:=current_setting('khan_ci.cogs_other_layer')::uuid;
  v_event uuid;
  v_allocation_count bigint;
  v_cost numeric(24,6);
  v_journal_count bigint;
  v_journal_cost numeric(24,4);
  v_remaining_qty bigint;
  v_remaining_cost numeric(24,6);
BEGIN
  SELECT id INTO v_event
  FROM private.order_fulfillment_item_events
  WHERE shop_id=v_shop AND order_id=v_order AND order_item_id=v_item
    AND event_type='dispatch';

  SELECT count(*),coalesce(sum(a.total_cost),0)::numeric(24,6)
  INTO v_allocation_count,v_cost
  FROM private.inventory_movements m
  JOIN private.inventory_cost_source_sale_allocations a ON a.inventory_movement_id=m.id
  WHERE m.fulfillment_event_id=v_event AND a.shop_id=v_shop;

  SELECT count(*),coalesce(sum(l.debit),0)::numeric(24,4)
  INTO v_journal_count,v_journal_cost
  FROM private.finance_journal_entries j
  JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id AND l.debit>0
  WHERE j.shop_id=v_shop AND j.source_type='sale_cogs' AND j.source_id=v_event;

  SELECT p.good_units_remaining,p.good_cost_remaining
  INTO v_remaining_qty,v_remaining_cost
  FROM private.inventory_cost_source_layer_positions p
  WHERE p.cost_source_layer_id=v_layer;

  IF v_event IS NULL OR v_allocation_count<>1 OR v_cost<>500
     OR v_journal_count<>1 OR v_journal_cost<>500
     OR coalesce(v_remaining_qty,0)<>0 OR coalesce(v_remaining_cost,0)<>0
     OR EXISTS (
       SELECT 1 FROM private.inventory_cost_source_sale_allocations a
       WHERE a.order_id=v_order AND a.shop_id<>v_shop
     ) THEN
    RAISE EXCEPTION
      'Cross-shop FIFO isolation failed: event %, allocations %, cost %, journals %, journal cost %, remaining qty %, cost %',
      v_event,v_allocation_count,v_cost,v_journal_count,v_journal_cost,
      v_remaining_qty,v_remaining_cost;
  END IF;
END;
$other_tenant_assert$;

-- Restore the primary fixture owner for the remaining fail-closed tests.
SELECT set_config('request.jwt.claim.sub',current_setting('khan_ci.cogs_user'),true);

DO $insufficient$
DECLARE
  v_order uuid := current_setting('khan_ci.cogs_fail_order')::uuid;
  v_item uuid := current_setting('khan_ci.cogs_fail_item')::uuid;
  v_rejected boolean := false;
  v_error text;
  v_result jsonb;
BEGIN
  SET LOCAL ROLE authenticated;
  BEGIN
    SET CONSTRAINTS ALL DEFERRED;
    v_result := public.seller_record_order_fulfillment_dispatch(
      v_order,gen_random_uuid(),
      jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_dispatched',2)),
      'CI insufficient FIFO'
    );
    SET CONSTRAINTS ALL IMMEDIATE;
  EXCEPTION WHEN OTHERS THEN
    v_rejected:=true;
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
  END;

  RESET ROLE;
  IF NOT v_rejected OR v_error NOT LIKE '%FIFO coverage is insufficient%' THEN
    RAISE EXCEPTION 'Insufficient FIFO coverage did not fail closed: %',v_error;
  END IF;

  IF EXISTS (SELECT 1 FROM private.order_fulfillment_item_events WHERE order_id=v_order)
     OR EXISTS (SELECT 1 FROM private.inventory_movements WHERE reference_id=v_order AND movement_type='sale_commit')
     OR EXISTS (SELECT 1 FROM private.inventory_cost_source_sale_allocations WHERE order_id=v_order)
     OR EXISTS (SELECT 1 FROM private.finance_journal_entries WHERE source_type='sale_cogs' AND source_id IN (
       SELECT id FROM private.order_fulfillment_item_events WHERE order_id=v_order
     )) THEN
    RAISE EXCEPTION 'Insufficient FIFO rollback left event/movement/allocation/journal records';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM private.inventory_balances b
    JOIN public.order_items oi ON oi.product_id=b.product_id
    WHERE oi.id=v_item AND b.reserved=2 AND b.on_hand=2
  ) THEN
    RAISE EXCEPTION 'Insufficient FIFO rollback did not restore stock and reservation';
  END IF;
END;
$insufficient$;

-- Mixed-currency FIFO must reject the dispatch before any partial commit.
DO $mixed_currency$
DECLARE
  v_order uuid := current_setting('khan_ci.cogs_mixed_order')::uuid;
  v_item uuid := current_setting('khan_ci.cogs_mixed_item')::uuid;
  v_rejected boolean := false;
  v_error text;
BEGIN
  SET LOCAL ROLE authenticated;
  BEGIN
    SET CONSTRAINTS ALL DEFERRED;
    PERFORM public.seller_record_order_fulfillment_dispatch(
      v_order,gen_random_uuid(),
      jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_dispatched',2)),
      'CI mixed currency'
    );
    SET CONSTRAINTS ALL IMMEDIATE;
  EXCEPTION WHEN OTHERS THEN
    v_rejected:=true;
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
  END;
  RESET ROLE;
  IF NOT v_rejected OR v_error NOT LIKE '%FIFO coverage is insufficient, unvalued, or mixed-currency%' THEN
    RAISE EXCEPTION 'Mixed-currency FIFO did not fail closed: %',v_error;
  END IF;
  IF EXISTS (SELECT 1 FROM private.order_fulfillment_item_events WHERE order_id=v_order)
     OR EXISTS (SELECT 1 FROM private.inventory_movements WHERE reference_id=v_order AND movement_type='sale_commit')
     OR NOT EXISTS (
       SELECT 1 FROM private.inventory_balances b
       JOIN public.order_items oi ON oi.product_id=b.product_id
       WHERE oi.id=v_item AND b.on_hand=2 AND b.reserved=2
     ) THEN
    RAISE EXCEPTION 'Mixed-currency failure left partial dispatch state';
  END IF;
END;
$mixed_currency$;

-- Unvalued FIFO positions must also reject and roll back the whole dispatch.
DO $unvalued$
DECLARE
  v_order uuid := current_setting('khan_ci.cogs_unvalued_order')::uuid;
  v_item uuid := current_setting('khan_ci.cogs_unvalued_item')::uuid;
  v_rejected boolean := false;
  v_error text;
BEGIN
  SET LOCAL ROLE authenticated;
  BEGIN
    SET CONSTRAINTS ALL DEFERRED;
    PERFORM public.seller_record_order_fulfillment_dispatch(
      v_order,gen_random_uuid(),
      jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_dispatched',1)),
      'CI unvalued FIFO'
    );
    SET CONSTRAINTS ALL IMMEDIATE;
  EXCEPTION WHEN OTHERS THEN
    v_rejected:=true;
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
  END;
  RESET ROLE;
  IF NOT v_rejected OR v_error NOT LIKE '%FIFO coverage is insufficient, unvalued, or mixed-currency%' THEN
    RAISE EXCEPTION 'Unvalued FIFO did not fail closed: %',v_error;
  END IF;
  IF EXISTS (SELECT 1 FROM private.order_fulfillment_item_events WHERE order_id=v_order)
     OR EXISTS (SELECT 1 FROM private.inventory_movements WHERE reference_id=v_order AND movement_type='sale_commit')
     OR NOT EXISTS (
       SELECT 1 FROM private.inventory_balances b
       JOIN public.order_items oi ON oi.product_id=b.product_id
       WHERE oi.id=v_item AND b.on_hand=1 AND b.reserved=1
     ) THEN
    RAISE EXCEPTION 'Unvalued FIFO failure left partial dispatch state';
  END IF;
END;
$unvalued$;

-- A journal insert failure must roll back the complete dispatch transaction.
CREATE TRIGGER ci_fail_dispatch_cogs_journal
  BEFORE INSERT ON private.finance_journal_entries
  FOR EACH ROW EXECUTE FUNCTION private.ci_fail_dispatch_cogs_journal();

DO $journal_failure$
DECLARE
  v_order uuid := current_setting('khan_ci.cogs_fail_journal_order')::uuid;
  v_item uuid := current_setting('khan_ci.cogs_fail_journal_item')::uuid;
  v_rejected boolean := false;
  v_error text;
BEGIN
  SET LOCAL ROLE authenticated;
  BEGIN
    SET CONSTRAINTS ALL DEFERRED;
    PERFORM public.seller_record_order_fulfillment_dispatch(
      v_order,gen_random_uuid(),
      jsonb_build_array(jsonb_build_object('order_item_id',v_item,'quantity_dispatched',1)),
      'CI journal rollback'
    );
    SET CONSTRAINTS ALL IMMEDIATE;
  EXCEPTION WHEN OTHERS THEN
    v_rejected:=true;
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
  END;

  RESET ROLE;
  IF NOT v_rejected OR v_error NOT LIKE '%CI forced dispatch COGS journal failure%' THEN
    RAISE EXCEPTION 'Forced COGS journal failure did not abort dispatch: %',v_error;
  END IF;

  IF EXISTS (SELECT 1 FROM private.order_fulfillment_item_events WHERE order_id=v_order)
     OR EXISTS (SELECT 1 FROM private.inventory_movements WHERE reference_id=v_order AND movement_type='sale_commit')
     OR EXISTS (SELECT 1 FROM private.inventory_cost_source_sale_allocations WHERE order_id=v_order)
     OR EXISTS (SELECT 1 FROM private.finance_journal_entries WHERE source_type='sale_cogs' AND source_id IN (
       SELECT id FROM private.order_fulfillment_item_events WHERE order_id=v_order
     )) THEN
    RAISE EXCEPTION 'Journal failure rollback left partial dispatch COGS records';
  END IF;
END;
$journal_failure$;

DROP TRIGGER ci_fail_dispatch_cogs_journal ON private.finance_journal_entries;
DROP FUNCTION private.ci_fail_dispatch_cogs_journal();

-- Event-level reconciliation audit: every dispatch movement, FIFO allocation,
-- source layer and journal must remain inside the exact shop/order/item/location/
-- product/variant scope and reconcile to the dispatched good-unit quantity.
DO $event_reconciliation$
DECLARE
  v_event record;
  v_movement_qty bigint;
  v_allocation_qty bigint;
  v_allocation_cost numeric(24,6);
  v_journal_count bigint;
  v_line_count bigint;
  v_journal_status text;
  v_journal_currency text;
  v_debits numeric(24,4);
  v_credits numeric(24,4);
BEGIN
  FOR v_event IN
    SELECT e.id,e.shop_id,e.order_id,e.order_item_id,e.quantity_dispatched,
           o.currency,oi.product_id,oi.variant_id
    FROM private.order_fulfillment_item_events e
    JOIN public.orders o ON o.id=e.order_id AND o.shop_id=e.shop_id
    JOIN public.order_items oi ON oi.id=e.order_item_id AND oi.order_id=e.order_id
    WHERE e.event_type='dispatch'
  LOOP
    SELECT coalesce(sum(m.quantity),0)::bigint
    INTO v_movement_qty
    FROM private.inventory_movements m
    WHERE m.fulfillment_event_id=v_event.id
      AND m.shop_id=v_event.shop_id
      AND m.reference_type='order'
      AND m.reference_id=v_event.order_id
      AND m.order_item_id=v_event.order_item_id
      AND m.movement_type='sale_commit'
      AND m.product_id=v_event.product_id
      AND m.variant_id IS NOT DISTINCT FROM v_event.variant_id
      AND m.delta_on_hand=-m.quantity
      AND m.delta_reserved=-m.quantity;

    SELECT coalesce(sum(a.quantity_allocated),0)::bigint,
           coalesce(sum(a.total_cost),0)::numeric(24,6)
    INTO v_allocation_qty,v_allocation_cost
    FROM private.inventory_movements m
    JOIN private.inventory_cost_source_sale_allocations a
      ON a.inventory_movement_id=m.id
    JOIN private.inventory_cost_source_layers s
      ON s.id=a.cost_source_layer_id
    WHERE m.fulfillment_event_id=v_event.id
      AND a.shop_id=v_event.shop_id
      AND a.order_id=v_event.order_id
      AND a.order_item_id=v_event.order_item_id
      AND a.location_id=m.location_id
      AND a.product_id=m.product_id
      AND a.variant_id IS NOT DISTINCT FROM m.variant_id
      AND s.shop_id=m.shop_id
      AND s.location_id=m.location_id
      AND s.product_id=m.product_id
      AND s.variant_id IS NOT DISTINCT FROM m.variant_id
      AND s.currency=v_event.currency;

    SELECT count(DISTINCT j.id),count(l.journal_entry_id),min(j.status),min(j.currency),
           coalesce(sum(l.debit),0)::numeric(24,4),
           coalesce(sum(l.credit),0)::numeric(24,4)
    INTO v_journal_count,v_line_count,v_journal_status,v_journal_currency,v_debits,v_credits
    FROM private.finance_journal_entries j
    LEFT JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id
    WHERE j.shop_id=v_event.shop_id
      AND j.source_type='sale_cogs'
      AND j.source_id=v_event.id;

    IF v_movement_qty<>v_event.quantity_dispatched
       OR v_allocation_qty<>v_event.quantity_dispatched
       OR v_journal_count<>1
       OR v_line_count<>2
       OR v_journal_status<>'posted'
       OR v_journal_currency IS DISTINCT FROM v_event.currency
       OR v_debits<>v_credits THEN
      RAISE EXCEPTION
        'Dispatch event reconciliation failed for %: movement %, allocation %, event qty %, journals %, status %, currency %, debit %, credit %, FIFO cost %',
        v_event.id,v_movement_qty,v_allocation_qty,v_event.quantity_dispatched,
        v_journal_count,v_journal_status,v_journal_currency,v_debits,v_credits,v_allocation_cost;
    END IF;

    IF EXISTS (
      SELECT 1
      FROM private.inventory_movements m
      WHERE m.fulfillment_event_id=v_event.id
        AND (
          m.shop_id IS DISTINCT FROM v_event.shop_id
          OR m.reference_type IS DISTINCT FROM 'order'
          OR m.reference_id IS DISTINCT FROM v_event.order_id
          OR m.order_item_id IS DISTINCT FROM v_event.order_item_id
          OR m.product_id IS DISTINCT FROM v_event.product_id
          OR m.variant_id IS DISTINCT FROM v_event.variant_id
          OR m.movement_type IS DISTINCT FROM 'sale_commit'
        )
    ) THEN
      RAISE EXCEPTION 'Dispatch event % contains an out-of-scope movement',v_event.id;
    END IF;
  END LOOP;

  -- Finance lines are 4-decimal while FIFO allocations are 6-decimal.
  -- Reconcile cumulative item totals, not each event independently, because
  -- the final partial event receives any cumulative rounding residual.
  IF EXISTS (
    WITH fifo AS (
      SELECT e.shop_id,e.order_id,e.order_item_id,
             round(sum(a.total_cost),4)::numeric(24,4) fifo_cost
      FROM private.order_fulfillment_item_events e
      JOIN private.inventory_movements m ON m.fulfillment_event_id=e.id
      JOIN private.inventory_cost_source_sale_allocations a
        ON a.inventory_movement_id=m.id
      WHERE e.event_type='dispatch'
      GROUP BY e.shop_id,e.order_id,e.order_item_id
    ),
    journals AS (
      SELECT e.shop_id,e.order_id,e.order_item_id,
             coalesce(sum(l.debit),0)::numeric(24,4) debit,
             coalesce(sum(l.credit),0)::numeric(24,4) credit
      FROM private.order_fulfillment_item_events e
      JOIN private.finance_journal_entries j
        ON j.shop_id=e.shop_id AND j.source_type='sale_cogs' AND j.source_id=e.id
      JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id
      WHERE e.event_type='dispatch'
      GROUP BY e.shop_id,e.order_id,e.order_item_id
    )
    SELECT 1
    FROM fifo f JOIN journals j
      ON j.shop_id=f.shop_id AND j.order_id=f.order_id AND j.order_item_id=f.order_item_id
    WHERE f.fifo_cost<>j.debit OR j.debit<>j.credit
  ) THEN
    RAISE EXCEPTION 'Cumulative per-item FIFO cost does not reconcile to dispatch COGS journals';
  END IF;
END;
$event_reconciliation$;

ROLLBACK;
