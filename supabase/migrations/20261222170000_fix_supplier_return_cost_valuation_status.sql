-- Correct supplier-return valuation gate to match the receipt valuation view contract.
-- The receipt valuation view reports fully invoice-confirmed layers as
-- 'invoice_confirmed'; it never emits the legacy literal 'confirmed'.
-- Keep the existing SECURITY DEFINER boundary, advisory locks, damaged-position
-- accounting, append-only valuation event, and idempotent conflict handling intact.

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
  v_remaining_units bigint;
  v_writeoff_cost numeric(24,6);
  v_unit_cost numeric(24,12);
BEGIN
  IF NEW.movement_type <> 'adjustment_out'
     OR NEW.reference_type <> 'supplier_claim'
     OR NEW.reference_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT * INTO v_return
  FROM private.whatsapp_supplier_claim_returns
  WHERE shop_id=NEW.shop_id AND request_id=NEW.request_id
    AND claim_id=NEW.reference_id;

  IF NOT FOUND OR v_return.quantity_returned<>NEW.quantity THEN RETURN NEW; END IF;

  SELECT * INTO v_claim
  FROM private.whatsapp_supplier_claims
  WHERE id=v_return.claim_id AND shop_id=NEW.shop_id;
  IF NOT FOUND OR v_claim.source_receipt_id IS DISTINCT FROM v_return.source_receipt_id THEN
    RETURN NEW;
  END IF;

  SELECT * INTO v_item
  FROM private.whatsapp_purchase_order_items
  WHERE id=v_claim.purchase_order_item_id AND shop_id=NEW.shop_id;
  IF NOT FOUND OR v_item.product_id IS DISTINCT FROM NEW.product_id
     OR v_item.variant_id IS DISTINCT FROM NEW.variant_id THEN RETURN NEW; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    NEW.shop_id::text||':supplier-return-cost:'||v_return.id::text,0
  ));

  SELECT count(*) INTO v_layer_count
  FROM private.inventory_cost_source_layers s
  WHERE s.shop_id=NEW.shop_id AND s.source_type='purchase_receipt'
    AND s.source_id=v_return.source_receipt_id
    AND s.location_id=NEW.location_id
    AND s.product_id=NEW.product_id
    AND s.variant_id IS NOT DISTINCT FROM NEW.variant_id;

  -- A return is never attached to an ambiguous or missing source layer.
  IF v_layer_count<>1 THEN RETURN NEW; END IF;

  SELECT * INTO v_layer
  FROM private.inventory_cost_source_layers s
  WHERE s.shop_id=NEW.shop_id AND s.source_type='purchase_receipt'
    AND s.source_id=v_return.source_receipt_id
    AND s.location_id=NEW.location_id
    AND s.product_id=NEW.product_id
    AND s.variant_id IS NOT DISTINCT FROM NEW.variant_id;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    NEW.shop_id::text||':supplier-return-cost-layer:'||v_layer.id::text,0
  ));

  SELECT lv.quantity_damaged,lv.damaged_stock_cost,lv.currency,
         lv.valuation_status
  INTO v_valuation
  FROM private.inventory_receipt_cost_layer_valuation lv
  WHERE lv.cost_layer_id=v_layer.legacy_receipt_cost_layer_id;

  -- Wait for full supplier invoice confirmation; never write off a provisional
  -- estimate. This view's confirmed state is named 'invoice_confirmed'.
  IF NOT FOUND OR v_valuation.valuation_status<>'invoice_confirmed'
     OR v_valuation.quantity_damaged IS NULL
     OR v_valuation.quantity_damaged<=0
     OR v_valuation.currency<>v_layer.currency THEN
    RETURN NEW;
  END IF;

  SELECT coalesce(sum(e.quantity_affected),0)::bigint,
         coalesce(sum(-e.total_cost_delta),0)::numeric(24,6)
  INTO v_prior_units,v_prior_cost
  FROM private.inventory_cost_source_valuation_events e
  WHERE e.cost_source_layer_id=v_layer.id
    AND e.event_type='cost_writeoff'
    AND e.source_table='whatsapp_supplier_claim_returns';

  v_remaining_units:=v_valuation.quantity_damaged-v_prior_units;
  IF v_return.quantity_returned>v_remaining_units THEN RETURN NEW; END IF;

  IF v_return.quantity_returned=v_remaining_units THEN
    v_writeoff_cost:=round(v_valuation.damaged_stock_cost-v_prior_cost,6);
  ELSE
    v_writeoff_cost:=round(
      v_valuation.damaged_stock_cost*v_return.quantity_returned::numeric/
      v_valuation.quantity_damaged,6
    );
  END IF;

  IF v_writeoff_cost<0 OR v_writeoff_cost>v_valuation.damaged_stock_cost-v_prior_cost THEN
    RETURN NEW;
  END IF;

  v_unit_cost:=round(v_writeoff_cost/v_return.quantity_returned,12);

  INSERT INTO private.inventory_cost_source_valuation_events(
    shop_id,cost_source_layer_id,event_type,quantity_affected,
    unit_cost_delta,total_cost_delta,currency,source_table,source_id,
    request_id,note
  ) VALUES (
    NEW.shop_id,v_layer.id,'cost_writeoff',v_return.quantity_returned,
    -v_unit_cost,-v_writeoff_cost,v_layer.currency,
    'whatsapp_supplier_claim_returns',v_return.id,v_return.request_id,
    'Damaged goods returned to supplier; claim '||v_claim.claim_reference
  )
  ON CONFLICT DO NOTHING;

  RETURN NEW;
END;
$function$;
