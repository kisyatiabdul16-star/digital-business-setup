-- Supplier-return valuation contract regression.
-- This is a source/schema contract test, not a populated end-to-end claim fixture.
DO $test$
DECLARE
  v_function text;
  v_view text;
BEGIN
  SELECT pg_get_functiondef('private.capture_supplier_return_cost_writeoff()'::regprocedure)
  INTO v_function;
  SELECT pg_get_viewdef('private.inventory_receipt_cost_layer_valuation'::regclass, true)
  INTO v_view;

  IF position('valuation_status<>''invoice_confirmed''' IN v_function)=0 THEN
    RAISE EXCEPTION 'Supplier-return trigger does not require invoice_confirmed valuation';
  END IF;
  IF position('valuation_status<>''confirmed''' IN v_function)>0 THEN
    RAISE EXCEPTION 'Supplier-return trigger still uses the incompatible confirmed status';
  END IF;
  IF position('invoice_confirmed' IN v_view)=0 THEN
    RAISE EXCEPTION 'Receipt valuation view no longer exposes invoice_confirmed';
  END IF;
  IF position('provisional' IN v_view)=0 OR position('partially_confirmed' IN v_view)=0 THEN
    RAISE EXCEPTION 'Receipt valuation view status contract changed; review this migration';
  END IF;
  IF position('SECURITY DEFINER' IN upper(v_function))=0
     OR position('SET search_path TO ''''' IN v_function)=0 THEN
    RAISE EXCEPTION 'Supplier-return trigger security boundary changed unexpectedly';
  END IF;
  IF position('supplier-return-cost-layer:' IN v_function)=0
     OR position('inventory_cost_source_valuation_events' IN v_function)=0 THEN
    RAISE EXCEPTION 'Supplier-return locking or valuation-event behavior was lost';
  END IF;
END
$test$;
