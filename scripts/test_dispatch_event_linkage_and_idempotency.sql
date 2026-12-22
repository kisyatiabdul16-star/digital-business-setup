-- Dispatch event linkage and payload-bound idempotency tests.
-- Runs only against the isolated schema-only CI clone. All fixtures roll back.
BEGIN;

GRANT USAGE ON SCHEMA public, private TO authenticated;
GRANT EXECUTE ON FUNCTION public.seller_record_order_fulfillment_dispatch(uuid,uuid,jsonb,text)
  TO authenticated;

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

CREATE FUNCTION pg_temp.seed_item(
  p_order_id uuid,p_product_id uuid,p_quantity bigint,p_name text
)
RETURNS uuid
LANGUAGE plpgsql
AS $function$
DECLARE v_id uuid := gen_random_uuid();
BEGIN
  INSERT INTO public.order_items(
    id,order_id,product_id,product_name_snapshot,quantity,
    unit_price_snapshot,line_total,inventory_tracking_enabled_at_creation
  ) VALUES(
    v_id,p_order_id,p_product_id,p_name,p_quantity,100,p_quantity*100,true
  );
  RETURN v_id;
END;
$function$;

CREATE FUNCTION pg_temp.seed_reservation(
  p_shop_id uuid,p_order_id uuid,p_item_id uuid,p_location_id uuid,
  p_product_id uuid,p_quantity bigint
)
RETURNS void
LANGUAGE plpgsql
AS $function$
DECLARE v_rows integer;
BEGIN
  UPDATE private.inventory_balances
  SET on_hand=on_hand+p_quantity,reserved=reserved+p_quantity,updated_at=now()
  WHERE shop_id=p_shop_id AND location_id=p_location_id AND product_id=p_product_id;
  GET DIAGNOSTICS v_rows=ROW_COUNT;

  IF v_rows=0 THEN
    INSERT INTO private.inventory_balances(
      shop_id,location_id,product_id,on_hand,reserved,blocked
    ) VALUES(p_shop_id,p_location_id,p_product_id,p_quantity,p_quantity,0);
  END IF;

  INSERT INTO private.inventory_movements(
    shop_id,location_id,product_id,movement_type,quantity,
    delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
    order_item_id,request_id,note
  ) VALUES(
    p_shop_id,p_location_id,p_product_id,'reserve',p_quantity,
    0,p_quantity,0,'order',p_order_id,p_item_id,gen_random_uuid(),'CI dispatch reservation'
  );
END;
$function$;

DO $seed$
DECLARE
  v_user uuid := gen_random_uuid();
  v_shop uuid;
  v_loc_a uuid := gen_random_uuid();
  v_loc_b uuid := gen_random_uuid();
  v_order uuid := gen_random_uuid();
  v_product_a uuid;
  v_product_b uuid;
  v_item_a uuid;
  v_item_b uuid;
  v_legacy_order uuid := gen_random_uuid();
  v_legacy_product uuid;
  v_legacy_item uuid;
  v_request uuid := gen_random_uuid();
  v_legacy_request uuid := gen_random_uuid();
  v_event_id uuid;
  v_result jsonb;
  v_count bigint;
  v_rejected boolean;
  v_error text;
BEGIN
  INSERT INTO auth.users(id) VALUES(v_user);

  INSERT INTO public.shops(owner_id,shop_name,slug,phone_whatsapp,currency)
  VALUES(v_user,'CI Dispatch Link Shop','ci-dispatch-link-shop','255700000012','TZS')
  RETURNING id INTO v_shop;

  INSERT INTO private.inventory_locations(id,shop_id,name,location_type,is_active)
  VALUES
    (v_loc_a,v_shop,'CI Dispatch Location A','store',true),
    (v_loc_b,v_shop,'CI Dispatch Location B','store',true);

  v_product_a := pg_temp.seed_product(v_shop,'CI Dispatch Product A');
  v_product_b := pg_temp.seed_product(v_shop,'CI Dispatch Product B');

  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_order,v_shop,'CI-DISPATCH-LINK','CI Dispatch Customer','255700000012',700,'TZS','confirmed'
  );

  v_item_a := pg_temp.seed_item(v_order,v_product_a,5,'CI Dispatch Product A');
  v_item_b := pg_temp.seed_item(v_order,v_product_b,2,'CI Dispatch Product B');

  -- Item A is reserved across two locations; item B is reserved at location A.
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item_a,v_loc_a,v_product_a,3);
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item_a,v_loc_b,v_product_a,2);
  PERFORM pg_temp.seed_reservation(v_shop,v_order,v_item_b,v_loc_a,v_product_b,2);

  PERFORM set_config('khan_ci.dispatch_user',v_user::text,true);
  PERFORM set_config('khan_ci.dispatch_shop',v_shop::text,true);
  PERFORM set_config('khan_ci.dispatch_order',v_order::text,true);
  PERFORM set_config('khan_ci.dispatch_item_a',v_item_a::text,true);
  PERFORM set_config('khan_ci.dispatch_item_b',v_item_b::text,true);
  PERFORM set_config('khan_ci.dispatch_request',v_request::text,true);
  PERFORM set_config('khan_ci.dispatch_note','CI exact dispatch payload',true);

  -- Seed a pre-migration event with no request_payload to prove legacy retry reconstruction.
  INSERT INTO public.orders(
    id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
  ) VALUES(
    v_legacy_order,v_shop,'CI-DISPATCH-LEGACY','CI Legacy Customer','255700000012',100,'TZS','confirmed'
  );
  v_legacy_product := pg_temp.seed_product(v_shop,'CI Legacy Dispatch Product');
  v_legacy_item := pg_temp.seed_item(v_legacy_order,v_legacy_product,1,'CI Legacy Dispatch Product');

  INSERT INTO private.order_fulfillment_item_events(
    shop_id,order_id,order_item_id,request_id,event_type,
    quantity_dispatched,quantity_damaged,quantity_lost,note,actor_user_id
  ) VALUES(
    v_shop,v_legacy_order,v_legacy_item,v_legacy_request,'dispatch',
    1,0,0,'legacy exact note',v_user
  );

  PERFORM set_config('khan_ci.legacy_order',v_legacy_order::text,true);
  PERFORM set_config('khan_ci.legacy_item',v_legacy_item::text,true);
  PERFORM set_config('khan_ci.legacy_request',v_legacy_request::text,true);
  PERFORM set_config('khan_ci.legacy_user',v_user::text,true);
END;
$seed$;

-- Execute the real seller RPC as authenticated, with a valid auth.uid().
SELECT set_config('request.jwt.claim.sub',current_setting('khan_ci.dispatch_user'),true);
SET LOCAL ROLE authenticated;

DO $dispatch$
DECLARE
  v_result jsonb;
  v_order uuid := current_setting('khan_ci.dispatch_order')::uuid;
  v_item_a uuid := current_setting('khan_ci.dispatch_item_a')::uuid;
  v_item_b uuid := current_setting('khan_ci.dispatch_item_b')::uuid;
  v_request uuid := current_setting('khan_ci.dispatch_request')::uuid;
  v_note text := current_setting('khan_ci.dispatch_note');
  v_rejected boolean;
  v_error text;
BEGIN
  -- Damaged/lost quantities across multiple outstanding locations are
  -- ambiguous without an explicit per-location split and must fail closed.
  v_rejected:=false; v_error:=NULL;
  BEGIN
    PERFORM public.seller_record_order_fulfillment_dispatch(
      v_order,gen_random_uuid(),
      jsonb_build_array(
        jsonb_build_object('order_item_id',v_item_a,'quantity_dispatched',1,'quantity_damaged',1)
      ),
      v_note
    );
  EXCEPTION WHEN OTHERS THEN
    v_rejected:=true;
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
  END;
  IF NOT v_rejected OR v_error NOT LIKE '%requires explicit per-location attribution%' THEN
    RAISE EXCEPTION 'Ambiguous multi-location damaged dispatch was not rejected: %',v_error;
  END IF;

  v_result := public.seller_record_order_fulfillment_dispatch(
    v_order,v_request,
    jsonb_build_array(
      jsonb_build_object('order_item_id',v_item_a,'quantity_dispatched',4),
      jsonb_build_object('order_item_id',v_item_b,'quantity_dispatched',1)
    ),
    v_note
  );

  IF v_result->>'status' <> 'applied'
     OR (v_result->>'quantity_committed')::bigint <> 5 THEN
    RAISE EXCEPTION 'Initial partial dispatch did not apply: %',v_result;
  END IF;

  -- Reordered items are semantically identical because the request fingerprint is canonical.
  v_result := public.seller_record_order_fulfillment_dispatch(
    v_order,v_request,
    jsonb_build_array(
      jsonb_build_object('order_item_id',v_item_b,'quantity_dispatched',1),
      jsonb_build_object('order_item_id',v_item_a,'quantity_dispatched',4)
    ),
    v_note
  );

  IF v_result->>'status' <> 'already_applied' THEN
    RAISE EXCEPTION 'Identical reordered retry was not idempotent: %',v_result;
  END IF;

  -- A changed quantity with the same request ID must fail closed.
  v_rejected:=false; v_error:=NULL;
  BEGIN
    PERFORM public.seller_record_order_fulfillment_dispatch(
      v_order,v_request,
      jsonb_build_array(
        jsonb_build_object('order_item_id',v_item_a,'quantity_dispatched',3),
        jsonb_build_object('order_item_id',v_item_b,'quantity_dispatched',1)
      ),
      v_note
    );
  EXCEPTION WHEN unique_violation THEN
    v_rejected:=true;
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
  END;
  IF NOT v_rejected OR v_error NOT LIKE '%different payload%' THEN
    RAISE EXCEPTION 'Changed dispatch quantity was not rejected: %',v_error;
  END IF;

  -- A changed note is also a changed payload.
  v_rejected:=false; v_error:=NULL;
  BEGIN
    PERFORM public.seller_record_order_fulfillment_dispatch(
      v_order,v_request,
      jsonb_build_array(
        jsonb_build_object('order_item_id',v_item_a,'quantity_dispatched',4),
        jsonb_build_object('order_item_id',v_item_b,'quantity_dispatched',1)
      ),
      'different note'
    );
  EXCEPTION WHEN unique_violation THEN
    v_rejected:=true;
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
  END;
  IF NOT v_rejected OR v_error NOT LIKE '%different payload%' THEN
    RAISE EXCEPTION 'Changed dispatch note was not rejected: %',v_error;
  END IF;

END;
$dispatch$;

-- Reconstruct and replay an identical pre-migration request whose payload column is NULL.
DO $legacy_retry$
DECLARE
  v_result jsonb;
BEGIN
  v_result := public.seller_record_order_fulfillment_dispatch(
    current_setting('khan_ci.legacy_order')::uuid,
    current_setting('khan_ci.legacy_request')::uuid,
    jsonb_build_array(jsonb_build_object(
      'order_item_id',current_setting('khan_ci.legacy_item')::uuid,
      'quantity_dispatched',1
    )),
    'legacy exact note'
  );

  IF v_result->>'status' <> 'already_applied' THEN
    RAISE EXCEPTION 'Legacy identical retry did not reconstruct idempotency payload: %',v_result;
  END IF;
END;
$legacy_retry$;

RESET ROLE;

-- Verify one item event per item, the full request payload on both rows, and exact movement linkage.
DO $assert$
DECLARE
  v_shop uuid := current_setting('khan_ci.dispatch_shop')::uuid;
  v_order uuid := current_setting('khan_ci.dispatch_order')::uuid;
  v_item_a uuid := current_setting('khan_ci.dispatch_item_a')::uuid;
  v_item_b uuid := current_setting('khan_ci.dispatch_item_b')::uuid;
  v_request uuid := current_setting('khan_ci.dispatch_request')::uuid;
  v_payload jsonb;
  v_count bigint;
  v_qty bigint;
  v_legacy_payload jsonb;
  v_rejected boolean;
BEGIN
  SELECT count(*),min(request_payload::text)::jsonb
  INTO v_count,v_payload
  FROM private.order_fulfillment_item_events
  WHERE shop_id=v_shop AND order_id=v_order
    AND request_id=v_request AND event_type='dispatch';

  IF v_count<>2 OR v_payload IS NULL
     OR jsonb_array_length(v_payload->'items')<>2
     OR v_payload->>'note'<>'CI exact dispatch payload' THEN
    RAISE EXCEPTION 'Dispatch request fingerprint was not stored consistently: count %, payload %',v_count,v_payload;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM private.order_fulfillment_item_events e
    WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.request_id=v_request
      AND e.request_payload IS DISTINCT FROM v_payload
  ) THEN
    RAISE EXCEPTION 'Item events for one request do not share one canonical payload';
  END IF;

  SELECT count(*),coalesce(sum(m.quantity),0)::bigint
  INTO v_count,v_qty
  FROM private.inventory_movements m
  WHERE m.shop_id=v_shop AND m.reference_type='order'
    AND m.reference_id=v_order
    AND m.fulfillment_event_id IN (
      SELECT e.id FROM private.order_fulfillment_item_events e
      WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.request_id=v_request
    );

  IF v_count<>3 OR v_qty<>5 THEN
    RAISE EXCEPTION 'Expected three linked location movements totalling five units; count %, quantity %',v_count,v_qty;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM private.order_fulfillment_item_events e
    WHERE e.shop_id=v_shop AND e.order_id=v_order AND e.request_id=v_request
      AND (
        SELECT coalesce(sum(m.quantity),0)
        FROM private.inventory_movements m
        WHERE m.fulfillment_event_id=e.id
      ) <> e.quantity_dispatched
  ) THEN
    RAISE EXCEPTION 'At least one item event does not reconcile to its linked movements';
  END IF;

  IF EXISTS (
    SELECT 1 FROM private.inventory_movements m
    WHERE m.shop_id=v_shop AND m.reference_id=v_order
      AND m.movement_type='sale_commit'
      AND m.order_item_id IN (v_item_a,v_item_b)
      AND m.fulfillment_event_id IS NULL
  ) THEN
    RAISE EXCEPTION 'New dispatch inserted an unlinked sale_commit movement';
  END IF;

  -- Legacy event remains unmodified and has no synthetic movement link.
  SELECT request_payload INTO v_legacy_payload
  FROM private.order_fulfillment_item_events
  WHERE request_id=current_setting('khan_ci.legacy_request')::uuid;
  IF v_legacy_payload IS NOT NULL THEN
    RAISE EXCEPTION 'Historical append-only event was unexpectedly backfilled';
  END IF;

  -- Cross-order/item event links must be rejected by the composite foreign key.
  v_rejected:=false;
  BEGIN
    INSERT INTO private.inventory_movements(
      shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,
      delta_reserved,reference_type,reference_id,order_item_id,request_id,fulfillment_event_id
    )
    SELECT v_shop,loc.id,p.id,'sale_commit',1,-1,-1,'order',
           gen_random_uuid(),v_item_b,gen_random_uuid(),e.id
    FROM private.order_fulfillment_item_events e
    JOIN private.inventory_locations loc ON loc.shop_id=v_shop
    JOIN public.products p ON p.shop_id=v_shop
    WHERE e.shop_id=v_shop AND e.order_id=v_order
      AND e.request_id=v_request AND e.order_item_id=v_item_a
    LIMIT 1;
  EXCEPTION WHEN foreign_key_violation THEN
    v_rejected:=true;
  END;
  IF NOT v_rejected THEN
    RAISE EXCEPTION 'Cross-item fulfillment event link was accepted';
  END IF;
END;
$assert$;

ROLLBACK;
