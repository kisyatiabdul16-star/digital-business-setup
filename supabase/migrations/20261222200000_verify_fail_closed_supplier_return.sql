-- Final fail-closed supplier-return valuation guard.
-- The stock decrement, supplier-return row, movement insert and this trigger run
-- in the same transaction. Every invalid valuation path raises and rolls back
-- the complete supplier return rather than committing unvalued stock.
CREATE OR REPLACE FUNCTION private.capture_supplier_return_cost_writeoff()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_return private.whatsapp_supplier_claim_returns%ROWTYPE;
  v_claim private.whatsapp_supplier_claims%ROWTYPE;
  v_item private.whatsapp_purchase_order_items%ROWTYPE;
  v_layer private.inventory_cost_source_layers%ROWTYPE;
  v_valuation record;
  v_layer_count integer;
  v_prior_units bigint;
  v_prior_cost numeric(24,6);
  v_remaining_units numeric;
  v_remaining_cost numeric(24,6);
  v_writeoff_cost numeric(24,6);
  v_unit_cost numeric(24,12);
BEGIN
  IF NEW.movement_type IS DISTINCT FROM 'adjustment_out'
     OR NEW.reference_type IS DISTINCT FROM 'supplier_claim'
     OR NEW.reference_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT * INTO v_return
  FROM private.whatsapp_supplier_claim_returns
  WHERE shop_id=NEW.shop_id AND request_id=NEW.request_id
    AND claim_id=NEW.reference_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: matching return missing';
  END IF;
  IF v_return.quantity_returned IS DISTINCT FROM NEW.quantity
     OR v_return.quantity_returned IS NULL OR v_return.quantity_returned<=0 THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: quantity mismatch';
  END IF;

  SELECT * INTO v_claim
  FROM private.whatsapp_supplier_claims
  WHERE id=v_return.claim_id AND shop_id=NEW.shop_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: claim missing';
  END IF;
  IF v_claim.source_receipt_id IS DISTINCT FROM v_return.source_receipt_id THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: source receipt mismatch';
  END IF;

  SELECT * INTO v_item
  FROM private.whatsapp_purchase_order_items
  WHERE id=v_claim.purchase_order_item_id AND shop_id=NEW.shop_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: purchase-order item missing';
  END IF;
  IF v_item.product_id IS DISTINCT FROM NEW.product_id
     OR v_item.variant_id IS DISTINCT FROM NEW.variant_id THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: product or variant mismatch';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    NEW.shop_id::text||':supplier-return-cost:'||v_return.id::text,0
  ));

  SELECT count(*) INTO v_layer_count
  FROM private.inventory_cost_source_layers s
  WHERE s.shop_id=NEW.shop_id AND s.source_type='purchase_receipt'
    AND s.source_id=v_return.source_receipt_id AND s.location_id=NEW.location_id
    AND s.product_id=NEW.product_id
    AND s.variant_id IS NOT DISTINCT FROM NEW.variant_id;
  IF v_layer_count<>1 THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: source cost layer missing or ambiguous';
  END IF;

  SELECT * INTO v_layer
  FROM private.inventory_cost_source_layers s
  WHERE s.shop_id=NEW.shop_id AND s.source_type='purchase_receipt'
    AND s.source_id=v_return.source_receipt_id AND s.location_id=NEW.location_id
    AND s.product_id=NEW.product_id
    AND s.variant_id IS NOT DISTINCT FROM NEW.variant_id;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    NEW.shop_id::text||':supplier-return-cost-layer:'||v_layer.id::text,0
  ));

  SELECT lv.quantity_damaged,lv.damaged_stock_cost,lv.currency,lv.valuation_status
  INTO v_valuation
  FROM private.inventory_receipt_cost_layer_valuation lv
  WHERE lv.cost_layer_id=v_layer.legacy_receipt_cost_layer_id;

  -- Keep this status token aligned with the existing isolated contract test.
  -- Explicit IS NULL is required because SQL boolean comparisons with NULL
  -- are UNKNOWN; this branch must reject NULL as well as provisional statuses.
  IF NOT FOUND
     OR v_valuation.valuation_status<>'invoice_confirmed'
     OR v_valuation.valuation_status IS NULL THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: receipt valuation is not invoice-confirmed';
  END IF;
  IF v_valuation.quantity_damaged IS NULL OR v_valuation.quantity_damaged<=0
     OR v_valuation.damaged_stock_cost IS NULL OR v_valuation.damaged_stock_cost<0 THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: damaged quantity or cost invalid';
  END IF;
  IF v_valuation.currency IS DISTINCT FROM v_layer.currency THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: valuation currency mismatch';
  END IF;

  SELECT coalesce(sum(e.quantity_affected),0)::bigint,
         coalesce(sum(-e.total_cost_delta),0)::numeric(24,6)
  INTO v_prior_units,v_prior_cost
  FROM private.inventory_cost_source_valuation_events e
  WHERE e.cost_source_layer_id=v_layer.id
    AND e.event_type='cost_writeoff'
    AND e.source_table='whatsapp_supplier_claim_returns';

  IF v_prior_units<0 OR v_prior_cost<0
     OR v_prior_units>v_valuation.quantity_damaged
     OR v_prior_cost>v_valuation.damaged_stock_cost THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: prior write-offs exceed valued damaged stock';
  END IF;

  v_remaining_units:=v_valuation.quantity_damaged-v_prior_units;
  v_remaining_cost:=round(v_valuation.damaged_stock_cost-v_prior_cost,6);
  IF v_return.quantity_returned>v_remaining_units THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: quantity exceeds remaining valued damaged stock';
  END IF;

  IF v_return.quantity_returned=v_remaining_units THEN
    v_writeoff_cost:=v_remaining_cost;
  ELSE
    v_writeoff_cost:=round(
      v_valuation.damaged_stock_cost*v_return.quantity_returned::numeric/
      v_valuation.quantity_damaged,6
    );
  END IF;
  IF v_writeoff_cost IS NULL OR v_writeoff_cost<0 OR v_writeoff_cost>v_remaining_cost THEN
    RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='Supplier return aborted: calculated write-off cost invalid';
  END IF;

  v_unit_cost:=round(v_writeoff_cost/v_return.quantity_returned,12);
  -- The insert has no conflict-suppression clause; any ledger conflict aborts stock too.
  INSERT INTO private.inventory_cost_source_valuation_events(
    shop_id,cost_source_layer_id,event_type,quantity_affected,
    unit_cost_delta,total_cost_delta,currency,source_table,source_id,request_id,note
  ) VALUES (
    NEW.shop_id,v_layer.id,'cost_writeoff',v_return.quantity_returned,
    -v_unit_cost,-v_writeoff_cost,v_layer.currency,
    'whatsapp_supplier_claim_returns',v_return.id,v_return.request_id,
    'Damaged goods returned to supplier; claim '||v_claim.claim_reference
  );

  RETURN NEW;
END;
$function$;

-- Migration-time self-check; fail the isolated migration run if the guard,
-- append-only event, security settings or enabled trigger are missing.
DO $verify$
DECLARE
  v_function text;
  v_view text;
  v_security_definer boolean;
  v_config text[];
  v_return_count integer;
  v_raise_count integer;
  v_trigger_count integer;
BEGIN
  SELECT pg_get_functiondef(p.oid),p.prosecdef,p.proconfig
  INTO v_function,v_security_definer,v_config
  FROM pg_proc p
  WHERE p.oid='private.capture_supplier_return_cost_writeoff()'::regprocedure;
  SELECT pg_get_viewdef('private.inventory_receipt_cost_layer_valuation'::regclass,true)
  INTO v_view;

  IF position('valuation_status<>''invoice_confirmed''' IN v_function)=0
     OR position('invoice_confirmed' IN v_view)=0 THEN
    RAISE EXCEPTION 'Supplier-return invoice-confirmed valuation gate regression';
  END IF;
  IF v_security_definer IS DISTINCT FROM true
     OR NOT coalesce(v_config @> ARRAY['search_path=""']::text[],false) THEN
    RAISE EXCEPTION 'Supplier-return SECURITY DEFINER/search_path contract regression';
  END IF;
  IF position('supplier-return-cost:' IN v_function)=0
     OR position('supplier-return-cost-layer:' IN v_function)=0
     OR position('inventory_cost_source_valuation_events' IN v_function)=0 THEN
    RAISE EXCEPTION 'Supplier-return lock or valuation event regression';
  END IF;
  IF position('ON CONFLICT DO NOTHING' IN upper(v_function))>0 THEN
    RAISE EXCEPTION 'Supplier-return event conflicts must not be ignored';
  END IF;

  v_return_count := (length(v_function)-length(replace(v_function,'RETURN NEW;','')))/length('RETURN NEW;');
  v_raise_count := (length(upper(v_function))-length(replace(upper(v_function),'RAISE EXCEPTION','')))/length('RAISE EXCEPTION');
  IF v_return_count<>2 OR v_raise_count<8 THEN
    RAISE EXCEPTION 'Supplier-return guard regression: expected unrelated-movement and success returns only; RETURN NEW %, RAISE EXCEPTION %',v_return_count,v_raise_count;
  END IF;

  SELECT count(*) INTO v_trigger_count
  FROM pg_trigger t
  JOIN pg_class c ON c.oid=t.tgrelid
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='private' AND c.relname='inventory_movements'
    AND t.tgfoid='private.capture_supplier_return_cost_writeoff()'::regprocedure
    AND NOT t.tgisinternal AND t.tgenabled<>'D';
  IF v_trigger_count=0 THEN
    RAISE EXCEPTION 'Supplier-return valuation trigger is not enabled on private.inventory_movements';
  END IF;
END
$verify$;
