-- Supplier-return valuation fail-closed contract regression.
-- Runs on the isolated schema-only clone after all PR migrations are applied.
DO $test$
DECLARE
  v_function text;
  v_adjustment_function text;
  v_view text;
  v_security_definer boolean;
  v_config text[];
  v_trigger_count integer;
  v_return_count integer;
  v_raise_count integer;
BEGIN
  SELECT pg_get_functiondef(p.oid),p.prosecdef,p.proconfig
  INTO v_function,v_security_definer,v_config
  FROM pg_proc p
  WHERE p.oid='private.capture_supplier_return_cost_writeoff()'::regprocedure;
  IF v_function IS NULL THEN
    RAISE EXCEPTION 'Supplier-return valuation trigger function is missing';
  END IF;

  SELECT pg_get_functiondef('private.capture_inventory_adjustment_out_cost_writeoff()'::regprocedure)
  INTO v_adjustment_function;
  SELECT pg_get_viewdef('private.inventory_receipt_cost_layer_valuation'::regclass,true)
  INTO v_view;
  IF position('valuation_status<>''invoice_confirmed''' IN v_function)=0
     OR position('invoice_confirmed' IN v_view)=0 THEN
    RAISE EXCEPTION 'Supplier-return trigger must require invoice_confirmed valuation';
  END IF;
  IF position('valuation_status<>''confirmed''' IN v_function)>0 THEN
    RAISE EXCEPTION 'Supplier-return trigger still uses incompatible confirmed status';
  END IF;
  IF position('provisional' IN v_view)=0 OR position('partially_confirmed' IN v_view)=0 THEN
    RAISE EXCEPTION 'Receipt valuation status contract changed; review supplier-return gate';
  END IF;

  IF v_security_definer IS DISTINCT FROM true
     OR NOT coalesce(v_config @> ARRAY['search_path=""']::text[],false) THEN
    RAISE EXCEPTION 'Supplier-return trigger security boundary changed unexpectedly';
  END IF;
  IF position('supplier-return-cost:' IN v_function)=0
     OR position('supplier-return-cost-layer:' IN v_function)=0
     OR position('inventory_cost_source_valuation_events' IN v_function)=0 THEN
    RAISE EXCEPTION 'Supplier-return locking or valuation-event behavior was lost';
  END IF;
  IF position('ON CONFLICT DO NOTHING' IN upper(v_function))>0 THEN
    RAISE EXCEPTION 'Supplier-return valuation event must not silently ignore ledger conflicts';
  END IF;
  IF position('reference_type=''supplier_claim''' IN v_adjustment_function)=0 THEN
    RAISE EXCEPTION 'Generic adjustment-out costing must skip supplier_claim movements to prevent a second write-off';
  END IF;

  v_return_count := (length(v_function)-length(replace(v_function,'RETURN NEW;','')))/length('RETURN NEW;');
  v_raise_count := (length(upper(v_function))-length(replace(upper(v_function),'RAISE EXCEPTION','')))/length('RAISE EXCEPTION');
  IF v_return_count<>2 OR v_raise_count<8 THEN
    RAISE EXCEPTION 'Supplier-return trigger must have only unrelated-movement and successful-writeoff returns; RETURN NEW %, RAISE EXCEPTION %',v_return_count,v_raise_count;
  END IF;

  SELECT count(*) INTO v_trigger_count
  FROM pg_trigger t
  JOIN pg_class c ON c.oid=t.tgrelid
  JOIN pg_namespace n ON n.oid=c.relnamespace
  WHERE n.nspname='private' AND c.relname='inventory_movements'
    AND t.tgfoid='private.capture_supplier_return_cost_writeoff()'::regprocedure
    AND NOT t.tgisinternal AND t.tgenabled<>'D';
  IF v_trigger_count=0 THEN
    RAISE EXCEPTION 'Supplier-return cost write-off trigger is not enabled';
  END IF;
END
$test$;
