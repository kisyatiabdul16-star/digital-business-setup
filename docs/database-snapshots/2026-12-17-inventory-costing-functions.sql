-- KHAN WHATSAPP V1 — INVENTORY COSTING FUNCTION SNAPSHOT
-- Captured from production Supabase on 2026-12-17.
-- Project ref: mrtfagryspzupulbutra
--
-- IMPORTANT:
-- This is a diagnostic source snapshot of 18 current private-schema function definitions.
-- It is NOT a complete database backup and is NOT a replayable migration by itself.
-- It does not include table/view DDL, constraints, indexes, triggers, grants, RLS policies,
-- extensions, Edge Functions, secrets, or data. Review dependencies and compare with the
-- authoritative schema before restoring or applying any definition.
-- No production database objects were changed by this export.
--
-- Function: private.capture_inventory_adjustment_out_cost_writeoff
CREATE OR REPLACE FUNCTION private.capture_inventory_adjustment_out_cost_writeoff()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_currency text;
  v_currency_count integer;
  v_has_unvalued boolean;
  v_covered bigint;
  v_remaining bigint;
  v_take bigint;
  v_cost numeric(24,6);
  v_unit_cost numeric(24,12);
  v_position record;
BEGIN
  IF NEW.movement_type<>'adjustment_out'
     OR NEW.reference_type='supplier_claim'
     OR NEW.reference_type='stock_transfer'
     OR NEW.reference_type='order' THEN
    RETURN NEW;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    NEW.shop_id::text||':'||NEW.location_id::text||':'||
    NEW.product_id::text||':'||coalesce(NEW.variant_id::text,''),0
  ));

  SELECT min(p.currency),count(DISTINCT p.currency),
         coalesce(bool_or(p.position_status<>'valued'
           OR p.valuation_status NOT IN ('confirmed','valued')),false),
         coalesce(sum(p.good_units_remaining),0)::bigint
  INTO v_currency,v_currency_count,v_has_unvalued,v_covered
  FROM private.inventory_cost_source_layer_positions p
  WHERE p.shop_id=NEW.shop_id AND p.location_id=NEW.location_id
    AND p.product_id=NEW.product_id
    AND p.variant_id IS NOT DISTINCT FROM NEW.variant_id
    AND p.good_units_remaining>0;

  -- Do not guess across currencies or provisional/unvalued inventory.
  IF coalesce(v_currency_count,0)<>1 OR v_has_unvalued
     OR coalesce(v_covered,0)<NEW.quantity THEN
    RETURN NEW;
  END IF;

  v_remaining:=NEW.quantity;
  FOR v_position IN
    SELECT p.cost_source_layer_id,p.good_units_remaining,p.good_cost_remaining
    FROM private.inventory_cost_source_layer_positions p
    JOIN private.inventory_cost_source_layers s ON s.id=p.cost_source_layer_id
    WHERE p.shop_id=NEW.shop_id AND p.location_id=NEW.location_id
      AND p.product_id=NEW.product_id
      AND p.variant_id IS NOT DISTINCT FROM NEW.variant_id
      AND p.currency=v_currency AND p.position_status='valued'
      AND p.valuation_status IN ('confirmed','valued')
      AND p.good_units_remaining>0
    ORDER BY s.created_at,s.id
  LOOP
    EXIT WHEN v_remaining<=0;
    v_take:=least(v_remaining,v_position.good_units_remaining);
    IF v_take=v_position.good_units_remaining THEN
      v_cost:=v_position.good_cost_remaining;
    ELSE
      v_cost:=round(v_position.good_cost_remaining*v_take::numeric/
                    v_position.good_units_remaining,6);
    END IF;
    v_unit_cost:=round(v_cost/v_take,12);

    INSERT INTO private.inventory_cost_source_valuation_events(
      shop_id,cost_source_layer_id,event_type,quantity_affected,
      unit_cost_delta,total_cost_delta,currency,source_table,source_id,
      request_id,note
    ) VALUES (
      NEW.shop_id,v_position.cost_source_layer_id,'cost_writeoff',v_take,
      -v_unit_cost,-v_cost,v_currency,'inventory_movements',NEW.id,
      gen_random_uuid(),coalesce(NEW.note,'Inventory adjustment-out cost writeoff')
    )
    ON CONFLICT DO NOTHING;

    v_remaining:=v_remaining-v_take;
  END LOOP;

  IF v_remaining<>0 THEN
    RAISE EXCEPTION 'Inventory adjustment cost allocation changed during movement; retry transaction';
  END IF;
  RETURN NEW;
END;
$function$

-- Function: private.capture_inventory_cost_source_layer
CREATE OR REPLACE FUNCTION private.capture_inventory_cost_source_layer()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_currency text;
  v_receipt record;
  v_source_type text;
  v_replacement record;
  v_parent_count integer;
  v_unit_cost numeric(24,12);
  v_cost_source_id uuid;
BEGIN
  IF NEW.movement_type IN ('opening','adjustment_in')
     OR (NEW.movement_type='receive' AND NEW.reference_type IS NULL) THEN
    SELECT s.currency INTO v_currency FROM public.shops s WHERE s.id=NEW.shop_id;
    IF v_currency IS NULL THEN RAISE EXCEPTION 'Shop currency is required to register inventory cost source'; END IF;
    v_source_type:=CASE WHEN NEW.movement_type='opening' THEN 'opening_stock' ELSE 'adjustment_in' END;
    INSERT INTO private.inventory_cost_source_layers(
      shop_id,source_type,source_movement_id,source_id,location_id,product_id,variant_id,
      currency,quantity_total,quantity_good,quantity_damaged
    ) VALUES(NEW.shop_id,v_source_type,NEW.id,NEW.id,NEW.location_id,NEW.product_id,
      NEW.variant_id,v_currency,NEW.quantity,NEW.quantity,0)
    ON CONFLICT DO NOTHING;

  ELSIF NEW.movement_type='receive' AND NEW.reference_type='purchase_order' THEN
    SELECT r.id receipt_id,l.id legacy_layer_id,v.location_id,v.product_id,v.variant_id,
           v.currency,v.quantity_received,v.quantity_good,v.quantity_damaged
    INTO v_receipt
    FROM private.whatsapp_purchase_receipts r
    JOIN private.inventory_receipt_cost_layers l ON l.receipt_id=r.id AND l.shop_id=r.shop_id
    JOIN private.inventory_receipt_cost_layer_valuation v ON v.cost_layer_id=l.id
    WHERE r.shop_id=NEW.shop_id AND r.request_id=NEW.request_id
    LIMIT 1;
    IF FOUND THEN
      INSERT INTO private.inventory_cost_source_layers(
        shop_id,source_type,source_movement_id,source_id,legacy_receipt_cost_layer_id,
        location_id,product_id,variant_id,currency,quantity_total,quantity_good,quantity_damaged
      ) VALUES(NEW.shop_id,'purchase_receipt',NEW.id,v_receipt.receipt_id,v_receipt.legacy_layer_id,
        v_receipt.location_id,v_receipt.product_id,v_receipt.variant_id,v_receipt.currency,
        v_receipt.quantity_received,v_receipt.quantity_good,v_receipt.quantity_damaged)
      ON CONFLICT DO NOTHING;
    END IF;

  ELSIF NEW.movement_type='receive' AND NEW.reference_type='supplier_claim' THEN
    SELECT rep.id replacement_id,rep.quantity_received,rep.quantity_damaged,
           rep.location_id,rep.variant_id,c.source_receipt_id,i.product_id
    INTO v_replacement
    FROM private.whatsapp_supplier_claim_replacements rep
    JOIN private.whatsapp_supplier_claims c ON c.id=rep.claim_id AND c.shop_id=rep.shop_id
    JOIN private.whatsapp_purchase_order_items i ON i.id=c.purchase_order_item_id AND i.shop_id=c.shop_id
    WHERE rep.shop_id=NEW.shop_id AND rep.request_id=NEW.request_id;

    IF FOUND
       AND v_replacement.quantity_received=NEW.quantity
       AND v_replacement.quantity_damaged=coalesce(NEW.delta_blocked,0)
       AND v_replacement.location_id=NEW.location_id
       AND v_replacement.product_id=NEW.product_id
       AND v_replacement.variant_id IS NOT DISTINCT FROM NEW.variant_id THEN

      SELECT count(*)::integer,(array_agg(s.id ORDER BY s.id))[1]
      INTO v_parent_count,v_cost_source_id
      FROM private.inventory_cost_source_layers s
      WHERE s.shop_id=NEW.shop_id AND s.source_type='purchase_receipt'
        AND s.source_id=v_replacement.source_receipt_id
        AND s.product_id=v_replacement.product_id
        AND s.variant_id IS NOT DISTINCT FROM v_replacement.variant_id;

      IF v_parent_count=1 THEN
        SELECT v.effective_unit_cost,v.valuation_status,s.currency
        INTO v_unit_cost,v_source_type,v_currency
        FROM private.inventory_cost_source_layer_valuation v
        JOIN private.inventory_cost_source_layers s ON s.id=v.cost_source_layer_id
        WHERE v.cost_source_layer_id=v_cost_source_id;

        INSERT INTO private.inventory_cost_source_layers(
          shop_id,source_type,source_movement_id,source_id,location_id,product_id,
          variant_id,currency,quantity_total,quantity_good,quantity_damaged
        ) VALUES(
          NEW.shop_id,'adjustment_in',NEW.id,v_replacement.replacement_id,NEW.location_id,
          NEW.product_id,NEW.variant_id,
          coalesce(v_currency,(SELECT sh.currency FROM public.shops sh WHERE sh.id=NEW.shop_id)),
          NEW.quantity,NEW.quantity-v_replacement.quantity_damaged,v_replacement.quantity_damaged
        ) RETURNING id INTO v_cost_source_id;

        IF v_source_type IN ('confirmed','valued') AND v_unit_cost IS NOT NULL AND v_unit_cost>=0 THEN
          INSERT INTO private.inventory_cost_source_valuation_events(
            shop_id,cost_source_layer_id,event_type,quantity_affected,unit_cost_delta,
            total_cost_delta,currency,source_table,source_id,request_id,note
          ) VALUES(
            NEW.shop_id,v_cost_source_id,'initial_valuation',NEW.quantity,v_unit_cost,
            round(v_unit_cost*NEW.quantity,6),
            coalesce(v_currency,(SELECT sh.currency FROM public.shops sh WHERE sh.id=NEW.shop_id)),
            'whatsapp_supplier_claim_replacements',v_replacement.replacement_id,
            NEW.request_id,'Replacement goods valued at confirmed original receipt unit cost'
          ) ON CONFLICT DO NOTHING;
        END IF;
      END IF;
    END IF;
  END IF;
  RETURN NEW;
END;
$function$

-- Function: private.capture_inventory_landed_cost_allocation
CREATE OR REPLACE FUNCTION private.capture_inventory_landed_cost_allocation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_invoice_currency text;
  v_item_quantity bigint;
  v_layer_event record;
  v_unit_delta numeric(20,6);
  v_total_delta numeric(24,6);
BEGIN
  SELECT i.currency,li.quantity_invoiced
  INTO v_invoice_currency,v_item_quantity
  FROM private.whatsapp_supplier_invoice_items li
  JOIN private.whatsapp_supplier_invoices i
    ON i.id=li.invoice_id AND i.shop_id=li.shop_id
  WHERE li.id=NEW.invoice_item_id AND li.shop_id=NEW.shop_id;
  IF NOT FOUND OR v_item_quantity<=0 THEN
    RAISE EXCEPTION 'Landed cost allocation cannot resolve invoice item';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM private.whatsapp_supplier_invoice_landed_costs lc
    WHERE lc.id=NEW.landed_cost_id AND lc.shop_id=NEW.shop_id
      AND lc.currency=v_invoice_currency
  ) THEN
    RAISE EXCEPTION 'Landed cost currency must match supplier invoice currency';
  END IF;

  v_unit_delta := round(NEW.allocated_amount/v_item_quantity,6);
  FOR v_layer_event IN
    SELECT e.cost_layer_id,e.quantity_affected,l.currency
    FROM private.inventory_receipt_cost_layer_events e
    JOIN private.inventory_receipt_cost_layers l ON l.id=e.cost_layer_id
    WHERE e.shop_id=NEW.shop_id
      AND e.source_table='whatsapp_supplier_invoice_items'
      AND e.source_id=NEW.invoice_item_id
      AND e.event_type='invoice_cost_confirmed'
    ORDER BY l.created_at,l.id
    FOR UPDATE OF l
  LOOP
    IF v_layer_event.currency IS DISTINCT FROM v_invoice_currency THEN
      RAISE EXCEPTION 'Landed cost currency differs from receipt valuation currency';
    END IF;
    v_total_delta := round(v_unit_delta*v_layer_event.quantity_affected,6);
    INSERT INTO private.inventory_receipt_cost_layer_events (
      cost_layer_id,shop_id,event_type,quantity_affected,unit_cost_delta,
      total_cost_delta,currency,source_table,source_id,request_id
    ) VALUES (
      v_layer_event.cost_layer_id,NEW.shop_id,'landed_cost_adjustment',
      v_layer_event.quantity_affected,v_unit_delta,v_total_delta,
      v_invoice_currency,'whatsapp_supplier_invoice_landed_cost_allocations',
      NEW.id,md5(NEW.id::text||v_layer_event.cost_layer_id::text||'landed_cost_adjustment')::uuid
    );
  END LOOP;
  RETURN NEW;
END;
$function$

-- Function: private.capture_inventory_receipt_cost_layer
CREATE OR REPLACE FUNCTION private.capture_inventory_receipt_cost_layer()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_item private.whatsapp_purchase_order_items%ROWTYPE;
  v_currency text;
BEGIN
  SELECT i.* INTO v_item
  FROM private.whatsapp_purchase_order_items i
  WHERE i.id = NEW.purchase_order_item_id
    AND i.shop_id = NEW.shop_id
    AND i.purchase_order_id = NEW.purchase_order_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Receipt cost layer could not resolve its purchase order item';
  END IF;

  SELECT po.currency INTO v_currency
  FROM private.whatsapp_purchase_orders po
  WHERE po.id = NEW.purchase_order_id AND po.shop_id = NEW.shop_id;
  IF NOT FOUND OR v_currency IS NULL THEN
    RAISE EXCEPTION 'Receipt cost layer could not resolve purchase order currency';
  END IF;

  INSERT INTO private.inventory_receipt_cost_layers (
    shop_id,receipt_id,purchase_order_id,purchase_order_item_id,location_id,
    product_id,variant_id,currency,quantity_received,quantity_damaged,
    po_unit_cost,provisional_extended_cost,cost_status
  ) VALUES (
    NEW.shop_id,NEW.id,NEW.purchase_order_id,NEW.purchase_order_item_id,NEW.location_id,
    v_item.product_id,COALESCE(NEW.variant_id,v_item.variant_id),v_currency,
    NEW.quantity_received,NEW.quantity_damaged,
    CASE WHEN v_item.unit_cost > 0 THEN v_item.unit_cost ELSE NULL END,
    CASE WHEN v_item.unit_cost > 0 THEN v_item.unit_cost * NEW.quantity_received ELSE NULL END,
    CASE WHEN v_item.unit_cost > 0 THEN 'provisional' ELSE 'uncosted' END
  );
  RETURN NEW;
END;
$function$

-- Function: private.capture_inventory_sale_cost_allocations
CREATE OR REPLACE FUNCTION private.capture_inventory_sale_cost_allocations()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_order public.orders%ROWTYPE;
  v_item public.order_items%ROWTYPE;
  v_movement record;
  v_position record;
  v_total_movement_qty bigint;
  v_covered bigint;
  v_remaining bigint;
  v_take bigint;
  v_unit_cost numeric(24,12);
  v_total_cost numeric(24,6);
  v_allocated_qty bigint;
  v_allocated_cost numeric(24,6);
  v_cost_currency text;
  v_cost_currency_count integer;
  v_has_unvalued boolean;
BEGIN
  IF NEW.movement_type<>'sale_commit' OR NEW.reference_type<>'order'
     OR NEW.reference_id IS NULL OR NEW.order_item_id IS NULL THEN RETURN NEW; END IF;
  SELECT * INTO v_order FROM public.orders WHERE id=NEW.reference_id AND shop_id=NEW.shop_id;
  IF NOT FOUND OR v_order.status<>'completed' OR v_order.payment_status<>'paid' THEN RETURN NEW; END IF;
  SELECT * INTO v_item FROM public.order_items WHERE id=NEW.order_item_id AND order_id=v_order.id;
  IF NOT FOUND OR v_item.product_id IS DISTINCT FROM NEW.product_id
     OR v_item.variant_id IS DISTINCT FROM NEW.variant_id
     OR v_item.unit_cost_snapshot IS NOT NULL THEN RETURN NEW; END IF;
  IF EXISTS (SELECT 1 FROM private.inventory_cost_source_sale_allocations a
             WHERE a.shop_id=NEW.shop_id AND a.order_item_id=v_item.id) THEN RETURN NEW; END IF;

  SELECT coalesce(sum(m.quantity),0)::bigint INTO v_total_movement_qty
  FROM private.inventory_movements m
  WHERE m.shop_id=NEW.shop_id AND m.reference_type='order'
    AND m.reference_id=v_order.id AND m.order_item_id=v_item.id
    AND m.movement_type='sale_commit';
  IF v_total_movement_qty<>v_item.quantity THEN RETURN NEW; END IF;

  FOR v_movement IN
    SELECT m.id,m.shop_id,m.location_id,m.product_id,m.variant_id,m.quantity
    FROM private.inventory_movements m
    WHERE m.shop_id=NEW.shop_id AND m.reference_type='order'
      AND m.reference_id=v_order.id AND m.order_item_id=v_item.id
      AND m.movement_type='sale_commit'
    ORDER BY m.location_id,m.product_id,m.variant_id NULLS FIRST,m.id
  LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended(
      v_movement.shop_id::text||':'||v_movement.location_id::text||':'||
      v_movement.product_id::text||':'||coalesce(v_movement.variant_id::text,''),0
    ));

    SELECT min(p.currency),count(DISTINCT p.currency),
           coalesce(bool_or(p.position_status<>'valued'
             OR p.valuation_status NOT IN ('confirmed','valued')),false)
    INTO v_cost_currency,v_cost_currency_count,v_has_unvalued
    FROM private.inventory_cost_source_layer_positions p
    WHERE p.shop_id=v_movement.shop_id AND p.location_id=v_movement.location_id
      AND p.product_id=v_movement.product_id
      AND p.variant_id IS NOT DISTINCT FROM v_movement.variant_id
      AND p.good_units_remaining>0;
    IF coalesce(v_cost_currency_count,0)<>1
       OR v_cost_currency IS DISTINCT FROM v_order.currency
       OR v_has_unvalued THEN RETURN NEW; END IF;

    SELECT coalesce(sum(p.good_units_remaining),0)::bigint INTO v_covered
    FROM private.inventory_cost_source_layer_positions p
    WHERE p.shop_id=v_movement.shop_id AND p.location_id=v_movement.location_id
      AND p.product_id=v_movement.product_id
      AND p.variant_id IS NOT DISTINCT FROM v_movement.variant_id
      AND p.currency=v_order.currency AND p.position_status='valued'
      AND p.valuation_status IN ('confirmed','valued') AND p.good_units_remaining>0;
    IF v_covered<v_movement.quantity THEN RETURN NEW; END IF;
  END LOOP;

  FOR v_movement IN
    SELECT m.id,m.shop_id,m.location_id,m.product_id,m.variant_id,m.quantity
    FROM private.inventory_movements m
    WHERE m.shop_id=NEW.shop_id AND m.reference_type='order'
      AND m.reference_id=v_order.id AND m.order_item_id=v_item.id
      AND m.movement_type='sale_commit'
    ORDER BY m.location_id,m.product_id,m.variant_id NULLS FIRST,m.id
  LOOP
    v_remaining:=v_movement.quantity;
    FOR v_position IN
      SELECT p.cost_source_layer_id,p.good_units_remaining,p.good_cost_remaining,
             p.currency,s.created_at
      FROM private.inventory_cost_source_layer_positions p
      JOIN private.inventory_cost_source_layers s ON s.id=p.cost_source_layer_id
      WHERE p.shop_id=v_movement.shop_id AND p.location_id=v_movement.location_id
        AND p.product_id=v_movement.product_id
        AND p.variant_id IS NOT DISTINCT FROM v_movement.variant_id
        AND p.currency=v_order.currency AND p.position_status='valued'
        AND p.valuation_status IN ('confirmed','valued') AND p.good_units_remaining>0
      ORDER BY s.created_at,s.id
    LOOP
      EXIT WHEN v_remaining<=0;
      v_take:=least(v_remaining,v_position.good_units_remaining);
      IF v_take=v_position.good_units_remaining THEN
        v_total_cost:=v_position.good_cost_remaining;
      ELSE
        v_total_cost:=round(v_position.good_cost_remaining*v_take::numeric/v_position.good_units_remaining,6);
      END IF;
      v_unit_cost:=round(v_total_cost/v_take,12);
      INSERT INTO private.inventory_cost_source_sale_allocations(
        shop_id,inventory_movement_id,order_id,order_item_id,cost_source_layer_id,
        location_id,product_id,variant_id,quantity_allocated,unit_cost,total_cost,currency,request_id
      ) VALUES (
        v_movement.shop_id,v_movement.id,v_order.id,v_item.id,v_position.cost_source_layer_id,
        v_movement.location_id,v_movement.product_id,v_movement.variant_id,
        v_take,v_unit_cost,v_total_cost,v_order.currency,gen_random_uuid()
      );
      v_remaining:=v_remaining-v_take;
    END LOOP;
    IF v_remaining<>0 THEN RAISE EXCEPTION 'Sale cost allocation changed during commit; transaction must retry'; END IF;
  END LOOP;

  SELECT coalesce(sum(a.quantity_allocated),0)::bigint,
         coalesce(sum(a.total_cost),0)::numeric(24,6)
  INTO v_allocated_qty,v_allocated_cost
  FROM private.inventory_cost_source_sale_allocations a
  WHERE a.shop_id=NEW.shop_id AND a.order_item_id=v_item.id;
  IF v_allocated_qty=v_item.quantity THEN
    UPDATE public.order_items
    SET unit_cost_snapshot=round(v_allocated_cost/v_item.quantity,12),
        total_cost_snapshot=v_allocated_cost,
        cost_currency_snapshot=v_order.currency,
        cost_valuation_status='valued'
    WHERE id=v_item.id AND unit_cost_snapshot IS NULL;
  END IF;
  RETURN NEW;
END;
$function$

-- Function: private.capture_inventory_supplier_invoice_cost
CREATE OR REPLACE FUNCTION private.capture_inventory_supplier_invoice_cost()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_invoice private.whatsapp_supplier_invoices%ROWTYPE;
  v_item private.whatsapp_purchase_order_items%ROWTYPE;
  v_layer record;
  v_remaining bigint;
  v_take bigint;
  v_delta numeric(20,6);
  v_currency text;
BEGIN
  SELECT i.* INTO v_invoice
  FROM private.whatsapp_supplier_invoices i
  WHERE i.id = NEW.invoice_id AND i.shop_id = NEW.shop_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Supplier invoice cost event cannot resolve invoice'; END IF;

  SELECT poi.* INTO v_item
  FROM private.whatsapp_purchase_order_items poi
  WHERE poi.id = NEW.purchase_order_item_id
    AND poi.shop_id = NEW.shop_id
    AND poi.product_id = NEW.product_id
    AND poi.variant_id IS NOT DISTINCT FROM NEW.variant_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Supplier invoice cost event cannot resolve matching purchase order item'; END IF;

  SELECT po.currency INTO v_currency
  FROM private.whatsapp_purchase_orders po
  WHERE po.id = v_invoice.purchase_order_id
    AND po.shop_id = NEW.shop_id
    AND po.id = v_item.purchase_order_id;
  IF NOT FOUND OR v_currency IS DISTINCT FROM v_invoice.currency THEN
    RAISE EXCEPTION 'Supplier invoice and purchase order currencies must match before valuation';
  END IF;

  v_remaining := NEW.quantity_invoiced;
  FOR v_layer IN
    SELECT l.id,l.quantity_received,l.po_unit_cost,l.currency,
      l.quantity_received - COALESCE((
        SELECT sum(e.quantity_affected)
        FROM private.inventory_receipt_cost_layer_events e
        WHERE e.cost_layer_id=l.id AND e.event_type='invoice_cost_confirmed'
      ),0)::bigint AS unconfirmed_quantity
    FROM private.inventory_receipt_cost_layers l
    WHERE l.shop_id=NEW.shop_id
      AND l.purchase_order_item_id=NEW.purchase_order_item_id
      AND l.product_id=NEW.product_id
      AND l.variant_id IS NOT DISTINCT FROM NEW.variant_id
    ORDER BY l.created_at,l.id
    FOR UPDATE
  LOOP
    EXIT WHEN v_remaining=0;
    IF v_layer.currency IS DISTINCT FROM v_invoice.currency THEN
      RAISE EXCEPTION 'Foreign currency receipt cost layer cannot be valued without approved FX';
    END IF;
    IF v_layer.unconfirmed_quantity<=0 THEN CONTINUE; END IF;

    v_take := LEAST(v_remaining,v_layer.unconfirmed_quantity);
    v_delta := NEW.invoice_unit_cost - COALESCE(v_layer.po_unit_cost,0);

    INSERT INTO private.inventory_receipt_cost_layer_events (
      cost_layer_id,shop_id,event_type,quantity_affected,unit_cost_delta,
      total_cost_delta,currency,source_table,source_id,request_id
    ) VALUES (
      v_layer.id,NEW.shop_id,'invoice_cost_confirmed',v_take,v_delta,
      round(v_delta*v_take,6),v_invoice.currency,
      'whatsapp_supplier_invoice_items',NEW.id,
      md5(NEW.id::text||v_layer.id::text||'invoice_cost_confirmed')::uuid
    );
    v_remaining := v_remaining-v_take;
  END LOOP;

  IF v_remaining>0 THEN
    RAISE EXCEPTION 'Supplier invoice quantity exceeds receipt cost layers by % units',v_remaining;
  END IF;
  RETURN NEW;
END;
$function$

-- Function: private.capture_inventory_transfer_cost_source
CREATE OR REPLACE FUNCTION private.capture_inventory_transfer_cost_source()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_parent_id uuid;
  v_legacy_id uuid;
  v_source private.inventory_cost_source_layers%rowtype;
  v_good bigint;
  v_damaged bigint;
begin
  if new.event_type not in ('receive_good_cost_in','receive_damaged_cost_in') then
    return new;
  end if;

  if new.source_cost_source_layer_id is not null then
    v_parent_id := new.source_cost_source_layer_id;
  else
    select s.id into v_parent_id
    from private.inventory_cost_source_layers s
    where s.legacy_receipt_cost_layer_id = new.source_cost_layer_id
      and s.shop_id = new.shop_id;

    if v_parent_id is null then
      raise exception 'Legacy transfer source cost layer has no unified source layer';
    end if;
  end if;

  select * into v_source
  from private.inventory_cost_source_layers
  where id = v_parent_id and shop_id = new.shop_id
  for update;

  if not found then raise exception 'Transfer parent cost source layer not found'; end if;

  v_good := case when new.event_type='receive_good_cost_in' then new.quantity else 0 end;
  v_damaged := case when new.event_type='receive_damaged_cost_in' then new.quantity else 0 end;

  insert into private.inventory_cost_source_layers(
    shop_id,source_type,source_movement_id,source_id,parent_cost_source_layer_id,
    location_id,product_id,variant_id,currency,quantity_total,quantity_good,quantity_damaged
  ) values (
    new.shop_id,'transfer_in',new.inventory_movement_id,new.id,v_parent_id,
    new.destination_location_id,new.product_id,new.variant_id,new.currency,
    new.quantity,v_good,v_damaged
  );

  insert into private.inventory_cost_source_valuation_events(
    shop_id,cost_source_layer_id,event_type,quantity_affected,
    unit_cost_delta,total_cost_delta,currency,source_table,source_id,request_id
  ) values (
    new.shop_id,
    (select s.id from private.inventory_cost_source_layers s
      where s.source_id=new.id and s.source_type='transfer_in'
        and s.source_movement_id=new.inventory_movement_id),
    'initial_valuation',new.quantity,new.unit_cost,new.total_cost,new.currency,
    'inventory_transfer_cost_events',new.id,new.id
  );

  return new;
end;
$function$

-- Function: private.capture_inventory_transfer_dispatch_cost
CREATE OR REPLACE FUNCTION private.capture_inventory_transfer_dispatch_cost()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_transfer private.whatsapp_stock_transfers%ROWTYPE;
  v_currency text;
  v_covered bigint;
  v_remaining bigint;
  v_take bigint;
  v_unit_cost numeric(24,6);
  v_total_cost numeric(24,2);
  v_position record;
  v_currency_count integer;
  v_has_unvalued boolean;
BEGIN
  IF NEW.movement_type<>'transfer_out' OR NEW.reference_type<>'stock_transfer'
     OR NEW.reference_id IS NULL THEN RETURN NEW; END IF;
  SELECT * INTO v_transfer FROM private.whatsapp_stock_transfers
  WHERE id=NEW.reference_id AND shop_id=NEW.shop_id;
  IF NOT FOUND OR NEW.location_id<>v_transfer.source_location_id
     OR NEW.product_id<>v_transfer.product_id
     OR NEW.variant_id IS DISTINCT FROM v_transfer.variant_id
     OR NEW.quantity<>v_transfer.quantity THEN RETURN NEW; END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    NEW.shop_id::text||':'||NEW.location_id::text||':'||NEW.product_id::text||':'||
    coalesce(NEW.variant_id::text,''),0
  ));
  SELECT min(p.currency),sum(p.good_units_remaining)::bigint,count(DISTINCT p.currency),
         coalesce(bool_or(p.position_status<>'valued'
           OR p.valuation_status NOT IN ('confirmed','valued')),false)
  INTO v_currency,v_covered,v_currency_count,v_has_unvalued
  FROM private.inventory_cost_source_layer_positions p
  WHERE p.shop_id=NEW.shop_id AND p.location_id=NEW.location_id
    AND p.product_id=NEW.product_id
    AND p.variant_id IS NOT DISTINCT FROM NEW.variant_id
    AND p.good_units_remaining>0;
  IF coalesce(v_currency_count,0)<>1 OR v_has_unvalued
     OR coalesce(v_covered,0)<NEW.quantity THEN RETURN NEW; END IF;

  v_remaining:=NEW.quantity;
  FOR v_position IN
    SELECT p.cost_source_layer_id,p.good_units_remaining,p.good_cost_remaining,
           p.currency,s.created_at
    FROM private.inventory_cost_source_layer_positions p
    JOIN private.inventory_cost_source_layers s ON s.id=p.cost_source_layer_id
    WHERE p.shop_id=NEW.shop_id AND p.location_id=NEW.location_id
      AND p.product_id=NEW.product_id
      AND p.variant_id IS NOT DISTINCT FROM NEW.variant_id
      AND p.currency=v_currency AND p.position_status='valued'
      AND p.valuation_status IN ('confirmed','valued') AND p.good_units_remaining>0
    ORDER BY s.created_at,s.id
  LOOP
    EXIT WHEN v_remaining<=0;
    v_take:=least(v_remaining,v_position.good_units_remaining);
    IF v_take=v_position.good_units_remaining THEN
      v_total_cost:=round(v_position.good_cost_remaining,2);
    ELSE
      v_total_cost:=round(
        v_position.good_cost_remaining*v_take::numeric/v_position.good_units_remaining,2
      );
    END IF;
    v_unit_cost:=round(v_total_cost/v_take,6);
    INSERT INTO private.inventory_transfer_cost_events(
      shop_id,transfer_id,transfer_receipt_id,inventory_movement_id,
      source_cost_layer_id,source_cost_source_layer_id,event_type,quantity,
      unit_cost,total_cost,currency,source_location_id,destination_location_id,
      product_id,variant_id,request_id
    ) VALUES (
      NEW.shop_id,v_transfer.id,NULL,NEW.id,NULL,v_position.cost_source_layer_id,
      'dispatch_cost_out',v_take,v_unit_cost,v_total_cost,v_currency,
      v_transfer.source_location_id,v_transfer.destination_location_id,
      NEW.product_id,NEW.variant_id,gen_random_uuid()
    );
    v_remaining:=v_remaining-v_take;
  END LOOP;
  IF v_remaining<>0 THEN RAISE EXCEPTION 'Transfer cost allocation changed during dispatch; retry transaction'; END IF;
  RETURN NEW;
END;
$function$

-- Function: private.capture_inventory_transfer_receipt_cost
CREATE OR REPLACE FUNCTION private.capture_inventory_transfer_receipt_cost()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_transfer private.whatsapp_stock_transfers%ROWTYPE;
  v_receipt private.whatsapp_stock_transfer_receipts%ROWTYPE;
  v_dispatch_total bigint;
  v_currency text;
  v_category text;
  v_need bigint;
  v_take bigint;
  v_used bigint;
  v_used_cost numeric(24,2);
  v_available bigint;
  v_unit_cost numeric(24,12);
  v_total_cost numeric(24,2);
  v_dispatch record;
  v_currency_count integer;
  v_loss_receipt_count integer;
BEGIN
  IF NEW.movement_type NOT IN ('transfer_in','transfer_loss')
     OR NEW.reference_type <> 'stock_transfer'
     OR NEW.reference_id IS NULL THEN RETURN NEW; END IF;

  SELECT * INTO v_transfer FROM private.whatsapp_stock_transfers
  WHERE id=NEW.reference_id AND shop_id=NEW.shop_id;
  IF NOT FOUND THEN RETURN NEW; END IF;

  IF NEW.movement_type='transfer_in' THEN
    SELECT * INTO v_receipt FROM private.whatsapp_stock_transfer_receipts
    WHERE shop_id=NEW.shop_id AND transfer_id=v_transfer.id
      AND request_id=NEW.request_id
      AND variant_id IS NOT DISTINCT FROM v_transfer.variant_id;
  ELSE
    SELECT count(*) INTO v_loss_receipt_count
    FROM private.whatsapp_stock_transfer_receipts r
    WHERE r.shop_id=NEW.shop_id AND r.transfer_id=v_transfer.id
      AND r.xmin=NEW.xmin AND r.lost_units=NEW.quantity
      AND r.variant_id IS NOT DISTINCT FROM v_transfer.variant_id;
    IF v_loss_receipt_count<>1 THEN RETURN NEW; END IF;
    SELECT * INTO v_receipt FROM private.whatsapp_stock_transfer_receipts r
    WHERE r.shop_id=NEW.shop_id AND r.transfer_id=v_transfer.id
      AND r.xmin=NEW.xmin AND r.lost_units=NEW.quantity
      AND r.variant_id IS NOT DISTINCT FROM v_transfer.variant_id
    LIMIT 1;
  END IF;
  IF v_receipt.id IS NULL THEN RETURN NEW; END IF;

  IF NEW.product_id IS DISTINCT FROM v_transfer.product_id
     OR NEW.variant_id IS DISTINCT FROM v_transfer.variant_id
     OR NEW.location_id IS DISTINCT FROM v_transfer.destination_location_id THEN
    RETURN NEW;
  END IF;

  IF NEW.movement_type='transfer_in'
     AND NEW.quantity IS DISTINCT FROM (v_receipt.good_units+v_receipt.damaged_units) THEN
    RETURN NEW;
  END IF;
  IF NEW.movement_type='transfer_loss'
     AND NEW.quantity IS DISTINCT FROM v_receipt.lost_units THEN
    RETURN NEW;
  END IF;

  SELECT sum(quantity)::bigint,min(currency),count(DISTINCT currency)
  INTO v_dispatch_total,v_currency,v_currency_count
  FROM private.inventory_transfer_cost_events
  WHERE shop_id=NEW.shop_id AND transfer_id=v_transfer.id
    AND event_type='dispatch_cost_out'
    AND product_id=NEW.product_id
    AND variant_id IS NOT DISTINCT FROM NEW.variant_id;

  IF coalesce(v_dispatch_total,0)<>v_transfer.quantity
     OR v_currency_count<>1
     OR v_receipt.good_units+v_receipt.damaged_units+v_receipt.lost_units<=0 THEN
    RETURN NEW;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    NEW.shop_id::text||':transfer-cost:'||v_transfer.id::text,0
  ));

  IF NEW.movement_type='transfer_in' THEN
    FOREACH v_category IN ARRAY ARRAY['good','damaged'] LOOP
      v_need:=CASE WHEN v_category='good' THEN v_receipt.good_units ELSE v_receipt.damaged_units END;
      IF v_need<=0 THEN CONTINUE; END IF;

      FOR v_dispatch IN
        SELECT e.source_cost_source_layer_id,e.source_cost_layer_id,e.currency,
               e.quantity,e.total_cost,e.created_at,e.id
        FROM private.inventory_transfer_cost_events e
        WHERE e.shop_id=NEW.shop_id AND e.transfer_id=v_transfer.id
          AND e.event_type='dispatch_cost_out'
          AND e.product_id=NEW.product_id
          AND e.variant_id IS NOT DISTINCT FROM NEW.variant_id
        ORDER BY e.created_at,e.id
      LOOP
        EXIT WHEN v_need<=0;
        SELECT coalesce(sum(a.quantity),0)::bigint,
               coalesce(sum(a.total_cost),0)::numeric(24,2)
        INTO v_used,v_used_cost
        FROM private.inventory_transfer_cost_events a
        WHERE a.shop_id=NEW.shop_id AND a.transfer_id=v_transfer.id
          AND a.product_id=NEW.product_id
          AND a.variant_id IS NOT DISTINCT FROM NEW.variant_id
          AND a.event_type IN ('receive_good_cost_in','receive_damaged_cost_in','transfer_loss_cost_out')
          AND (
            (v_dispatch.source_cost_source_layer_id IS NOT NULL
             AND a.source_cost_source_layer_id=v_dispatch.source_cost_source_layer_id)
            OR (v_dispatch.source_cost_layer_id IS NOT NULL
             AND a.source_cost_layer_id=v_dispatch.source_cost_layer_id)
          );

        v_available:=greatest(v_dispatch.quantity-v_used,0);
        IF v_available<=0 THEN CONTINUE; END IF;
        v_take:=least(v_need,v_available);

        -- Cumulative rounding makes the final received/lost cents equal dispatch cost exactly.
        v_total_cost:=round(v_dispatch.total_cost*(v_used+v_take)::numeric/v_dispatch.quantity,2)-v_used_cost;
        IF v_total_cost<0 THEN RAISE EXCEPTION 'Transfer cost rounding produced a negative allocation'; END IF;
        v_unit_cost:=round(v_total_cost/v_take,12);

        INSERT INTO private.inventory_transfer_cost_events(
          shop_id,transfer_id,transfer_receipt_id,inventory_movement_id,
          source_cost_layer_id,source_cost_source_layer_id,event_type,quantity,
          unit_cost,total_cost,currency,source_location_id,destination_location_id,
          product_id,variant_id,request_id
        ) VALUES (
          NEW.shop_id,v_transfer.id,v_receipt.id,NEW.id,
          v_dispatch.source_cost_layer_id,v_dispatch.source_cost_source_layer_id,
          CASE WHEN v_category='good' THEN 'receive_good_cost_in' ELSE 'receive_damaged_cost_in' END,
          v_take,v_unit_cost,v_total_cost,v_dispatch.currency,
          v_transfer.source_location_id,v_transfer.destination_location_id,
          NEW.product_id,NEW.variant_id,gen_random_uuid()
        );
        v_need:=v_need-v_take;
      END LOOP;
      IF v_need<>0 THEN RAISE EXCEPTION 'Transfer receipt cost allocation mismatch; receipt transaction rolled back'; END IF;
    END LOOP;
  ELSE
    v_need:=v_receipt.lost_units;
    IF v_need<=0 THEN RETURN NEW; END IF;

    FOR v_dispatch IN
      SELECT e.source_cost_source_layer_id,e.source_cost_layer_id,e.currency,
             e.quantity,e.total_cost,e.created_at,e.id
      FROM private.inventory_transfer_cost_events e
      WHERE e.shop_id=NEW.shop_id AND e.transfer_id=v_transfer.id
        AND e.event_type='dispatch_cost_out'
        AND e.product_id=NEW.product_id
        AND e.variant_id IS NOT DISTINCT FROM NEW.variant_id
      ORDER BY e.created_at,e.id
    LOOP
      EXIT WHEN v_need<=0;
      SELECT coalesce(sum(a.quantity),0)::bigint,
             coalesce(sum(a.total_cost),0)::numeric(24,2)
      INTO v_used,v_used_cost
      FROM private.inventory_transfer_cost_events a
      WHERE a.shop_id=NEW.shop_id AND a.transfer_id=v_transfer.id
        AND a.product_id=NEW.product_id
        AND a.variant_id IS NOT DISTINCT FROM NEW.variant_id
        AND a.event_type IN ('receive_good_cost_in','receive_damaged_cost_in','transfer_loss_cost_out')
        AND (
          (v_dispatch.source_cost_source_layer_id IS NOT NULL
           AND a.source_cost_source_layer_id=v_dispatch.source_cost_source_layer_id)
          OR (v_dispatch.source_cost_layer_id IS NOT NULL
           AND a.source_cost_layer_id=v_dispatch.source_cost_layer_id)
        );

      v_available:=greatest(v_dispatch.quantity-v_used,0);
      IF v_available<=0 THEN CONTINUE; END IF;
      v_take:=least(v_need,v_available);
      v_total_cost:=round(v_dispatch.total_cost*(v_used+v_take)::numeric/v_dispatch.quantity,2)-v_used_cost;
      IF v_total_cost<0 THEN RAISE EXCEPTION 'Transfer loss cost rounding produced a negative allocation'; END IF;
      v_unit_cost:=round(v_total_cost/v_take,12);

      INSERT INTO private.inventory_transfer_cost_events(
        shop_id,transfer_id,transfer_receipt_id,inventory_movement_id,
        source_cost_layer_id,source_cost_source_layer_id,event_type,quantity,
        unit_cost,total_cost,currency,source_location_id,destination_location_id,
        product_id,variant_id,request_id
      ) VALUES (
        NEW.shop_id,v_transfer.id,NULL,NEW.id,
        v_dispatch.source_cost_layer_id,v_dispatch.source_cost_source_layer_id,
        'transfer_loss_cost_out',v_take,v_unit_cost,v_total_cost,v_dispatch.currency,
        v_transfer.source_location_id,v_transfer.destination_location_id,
        NEW.product_id,NEW.variant_id,gen_random_uuid()
      );
      v_need:=v_need-v_take;
    END LOOP;
    IF v_need<>0 THEN RAISE EXCEPTION 'Transfer loss cost allocation mismatch; receipt transaction rolled back'; END IF;
  END IF;
  RETURN NEW;
END;
$function$

-- Function: private.capture_supplier_return_cost_writeoff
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

  -- Wait for supplier invoice confirmation; never write off a provisional estimate.
  IF NOT FOUND OR v_valuation.valuation_status<>'confirmed'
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
$function$

-- Function: private.post_order_item_cogs_journal
CREATE OR REPLACE FUNCTION private.post_order_item_cogs_journal()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_order public.orders%ROWTYPE;
  v_payment_count integer;
  v_allocated_qty bigint;
  v_allocated_cost numeric(24,6);
  v_movement_qty bigint;
  v_cogs_account uuid;
  v_inventory_account uuid;
  v_entry_id uuid;
  v_existing_id uuid;
  v_entry_ref text;
BEGIN
  IF NEW.unit_cost_snapshot IS NULL
     OR OLD.unit_cost_snapshot IS NOT NULL
     OR NEW.total_cost_snapshot IS NULL
     OR NEW.cost_currency_snapshot IS NULL THEN
    RETURN NEW;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    NEW.order_id::text||':sale-cogs:'||NEW.id::text,0
  ));

  SELECT * INTO v_order FROM public.orders WHERE id=NEW.order_id FOR UPDATE;
  IF NOT FOUND OR v_order.status<>'completed'
     OR v_order.payment_status<>'paid'
     OR v_order.currency IS DISTINCT FROM NEW.cost_currency_snapshot THEN
    RETURN NEW;
  END IF;

  SELECT count(*) INTO v_payment_count
  FROM private.order_payment_intents pi
  WHERE pi.order_id=v_order.id AND pi.shop_id=v_order.shop_id
    AND pi.status='verified' AND pi.verified_at IS NOT NULL
    AND pi.currency=v_order.currency AND pi.amount=v_order.total_amount;
  IF v_payment_count<>1 THEN RETURN NEW; END IF;

  SELECT coalesce(sum(a.quantity_allocated),0)::bigint,
         coalesce(sum(a.total_cost),0)::numeric(24,6)
  INTO v_allocated_qty,v_allocated_cost
  FROM private.inventory_cost_source_sale_allocations a
  WHERE a.shop_id=v_order.shop_id AND a.order_id=v_order.id
    AND a.order_item_id=NEW.id;

  SELECT coalesce(sum(m.quantity),0)::bigint INTO v_movement_qty
  FROM private.inventory_movements m
  WHERE m.shop_id=v_order.shop_id AND m.reference_type='order'
    AND m.reference_id=v_order.id AND m.order_item_id=NEW.id
    AND m.movement_type='sale_commit';

  IF v_allocated_qty<>NEW.quantity
     OR v_movement_qty<>NEW.quantity
     OR round(v_allocated_cost,6)<>round(NEW.total_cost_snapshot,6)
     OR EXISTS (
       SELECT 1
       FROM private.inventory_movements m
       WHERE m.shop_id=v_order.shop_id AND m.reference_type='order'
         AND m.reference_id=v_order.id AND m.order_item_id=NEW.id
         AND m.movement_type='sale_commit'
         AND coalesce((
           SELECT sum(a.quantity_allocated)
           FROM private.inventory_cost_source_sale_allocations a
           WHERE a.inventory_movement_id=m.id
         ),0)<>m.quantity
     ) THEN
    RETURN NEW;
  END IF;

  SELECT id INTO v_existing_id
  FROM private.finance_journal_entries
  WHERE shop_id=v_order.shop_id AND source_type='sale_cogs' AND source_id=NEW.id;
  IF v_existing_id IS NOT NULL THEN RETURN NEW; END IF;

  IF NEW.total_cost_snapshot<=0 THEN RETURN NEW; END IF;

  INSERT INTO private.finance_accounts(
    shop_id,account_code,account_name,account_type,currency,is_system
  ) VALUES (
    v_order.shop_id,'COGS-'||v_order.currency,'Cost of goods sold','expense',v_order.currency,true
  )
  ON CONFLICT(shop_id,account_code) DO UPDATE SET is_active=true
  RETURNING id INTO v_cogs_account;

  INSERT INTO private.finance_accounts(
    shop_id,account_code,account_name,account_type,currency,is_system
  ) VALUES (
    v_order.shop_id,'INVENTORY-'||v_order.currency,'Inventory asset','asset',v_order.currency,true
  )
  ON CONFLICT(shop_id,account_code) DO UPDATE SET is_active=true
  RETURNING id INTO v_inventory_account;

  v_entry_ref:='COGS-'||v_order.order_reference||'-'||left(replace(NEW.id::text,'-',''),12);

  INSERT INTO private.finance_journal_entries(
    shop_id,entry_reference,entry_date,currency,description,source_type,source_id,
    request_id,status,actor_user_id
  ) VALUES (
    v_order.shop_id,v_entry_ref,coalesce(v_order.paid_at,v_order.created_at)::date,
    v_order.currency,'COGS for order '||v_order.order_reference||' item '||NEW.id,
    'sale_cogs',NEW.id,gen_random_uuid(),'draft',NULL
  ) RETURNING id INTO v_entry_id;

  INSERT INTO private.finance_journal_lines(
    journal_entry_id,shop_id,account_id,line_description,debit
  ) VALUES (
    v_entry_id,v_order.shop_id,v_cogs_account,
    'Cost of goods sold - '||v_order.order_reference,NEW.total_cost_snapshot
  );

  INSERT INTO private.finance_journal_lines(
    journal_entry_id,shop_id,account_id,line_description,credit
  ) VALUES (
    v_entry_id,v_order.shop_id,v_inventory_account,
    'Inventory asset released - '||v_order.order_reference,NEW.total_cost_snapshot
  );

  UPDATE private.finance_journal_entries
  SET status='posted',posted_at=now()
  WHERE id=v_entry_id AND status='draft';

  RETURN NEW;
END;
$function$

-- Function: private.reject_inventory_cost_event_mutation
CREATE OR REPLACE FUNCTION private.reject_inventory_cost_event_mutation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  RAISE EXCEPTION 'Inventory cost history is append-only';
END;
$function$

-- Function: private.reject_inventory_cost_source_mutation
CREATE OR REPLACE FUNCTION private.reject_inventory_cost_source_mutation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  raise exception 'Inventory cost source ledger is append-only';
end;
$function$

-- Function: private.reject_inventory_cost_source_sale_allocation_mutation
CREATE OR REPLACE FUNCTION private.reject_inventory_cost_source_sale_allocation_mutation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  raise exception 'Inventory sale cost allocations are append-only';
end;
$function$

-- Function: private.reject_inventory_sale_cost_allocation_mutation
CREATE OR REPLACE FUNCTION private.reject_inventory_sale_cost_allocation_mutation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  RAISE EXCEPTION 'Inventory sale cost allocations are append-only';
END;
$function$

-- Function: private.reject_inventory_transfer_cost_event_mutation
CREATE OR REPLACE FUNCTION private.reject_inventory_transfer_cost_event_mutation()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  raise exception 'Inventory transfer cost events are append-only';
end;
$function$

-- Function: private.validate_inventory_cost_source_sale_allocation
CREATE OR REPLACE FUNCTION private.validate_inventory_cost_source_sale_allocation()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_movement private.inventory_movements%rowtype;
  v_order public.orders%rowtype;
  v_item public.order_items%rowtype;
  v_layer private.inventory_cost_source_layers%rowtype;
begin
  select * into v_movement
  from private.inventory_movements
  where id=new.inventory_movement_id and shop_id=new.shop_id;
  if not found
     or v_movement.movement_type<>'sale_commit'
     or v_movement.reference_type<>'order'
     or v_movement.reference_id<>new.order_id
     or v_movement.location_id<>new.location_id
     or v_movement.product_id<>new.product_id
     or v_movement.variant_id is distinct from new.variant_id
     or v_movement.order_item_id is distinct from new.order_item_id
     or v_movement.quantity<new.quantity_allocated then
    raise exception 'Sale cost allocation does not match its inventory movement/order item';
  end if;

  select * into v_order
  from public.orders
  where id=new.order_id and shop_id=new.shop_id;
  if not found then raise exception 'Sale cost allocation order/shop mismatch'; end if;

  select * into v_item
  from public.order_items
  where id=new.order_item_id and order_id=new.order_id;
  if not found
     or v_item.product_id is distinct from new.product_id
     or v_item.variant_id is distinct from new.variant_id
     or v_item.quantity<new.quantity_allocated then
    raise exception 'Sale cost allocation does not match its order item';
  end if;

  select * into v_layer
  from private.inventory_cost_source_layers
  where id=new.cost_source_layer_id and shop_id=new.shop_id;
  if not found
     or v_layer.location_id<>new.location_id
     or v_layer.product_id<>new.product_id
     or v_layer.variant_id is distinct from new.variant_id
     or v_layer.currency<>new.currency then
    raise exception 'Sale cost allocation does not match its cost source layer';
  end if;

  if v_order.currency<>new.currency then
    raise exception 'Sale cost allocation currency differs from order currency';
  end if;
  return new;
end;
$function$

-- Function: private.validate_inventory_transfer_cost_event
CREATE OR REPLACE FUNCTION private.validate_inventory_transfer_cost_event()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  v_transfer private.whatsapp_stock_transfers%rowtype;
  v_legacy private.inventory_receipt_cost_layers%rowtype;
  v_source private.inventory_cost_source_layers%rowtype;
  v_movement private.inventory_movements%rowtype;
  v_receipt private.whatsapp_stock_transfer_receipts%rowtype;
begin
  select * into v_transfer
  from private.whatsapp_stock_transfers
  where id = new.transfer_id and shop_id = new.shop_id;
  if not found then raise exception 'Transfer cost event references an unknown transfer'; end if;

  if new.source_cost_source_layer_id is not null then
    select * into v_source
    from private.inventory_cost_source_layers
    where id = new.source_cost_source_layer_id and shop_id = new.shop_id;
    if not found
       or v_source.product_id is distinct from new.product_id
       or v_source.variant_id is distinct from new.variant_id
       or v_source.currency is distinct from new.currency then
      raise exception 'Transfer event does not match unified source cost layer';
    end if;
  else
    select * into v_legacy
    from private.inventory_receipt_cost_layers
    where id = new.source_cost_layer_id and shop_id = new.shop_id;
    if not found
       or v_legacy.product_id is distinct from new.product_id
       or v_legacy.variant_id is distinct from new.variant_id
       or v_legacy.currency is distinct from new.currency then
      raise exception 'Transfer event does not match legacy source cost layer';
    end if;
    select * into v_source
    from private.inventory_cost_source_layers
    where legacy_receipt_cost_layer_id = new.source_cost_layer_id
      and shop_id = new.shop_id;
  end if;

  select * into v_movement
  from private.inventory_movements
  where id = new.inventory_movement_id and shop_id = new.shop_id;
  if not found
     or v_movement.product_id is distinct from new.product_id
     or v_movement.variant_id is distinct from new.variant_id
     or v_movement.reference_type is distinct from 'stock_transfer'
     or v_movement.reference_id is distinct from new.transfer_id
     or v_movement.quantity < new.quantity then
    raise exception 'Transfer cost event does not match its inventory movement';
  end if;

  if new.event_type = 'dispatch_cost_out' then
    if new.transfer_receipt_id is not null
       or v_movement.movement_type <> 'transfer_out'
       or v_movement.location_id <> v_transfer.source_location_id
       or new.source_location_id <> v_transfer.source_location_id
       or new.destination_location_id <> v_transfer.destination_location_id
       or new.quantity > v_transfer.quantity
       or (v_source.id is not null and v_source.location_id <> v_transfer.source_location_id) then
      raise exception 'Invalid transfer dispatch cost event';
    end if;
  elsif new.event_type = 'transfer_loss_cost_out' then
    if new.transfer_receipt_id is not null
       or v_movement.movement_type <> 'transfer_loss'
       or new.destination_location_id <> v_transfer.destination_location_id
       or new.source_location_id <> v_transfer.source_location_id
       or new.quantity > v_transfer.quantity then
      raise exception 'Invalid transfer loss cost event';
    end if;
  else
    if new.transfer_receipt_id is null then raise exception 'Transfer receipt cost event requires a receipt'; end if;
    select * into v_receipt
    from private.whatsapp_stock_transfer_receipts
    where id = new.transfer_receipt_id and shop_id = new.shop_id and transfer_id = new.transfer_id;
    if not found then raise exception 'Transfer cost event references an unknown receipt'; end if;

    if new.destination_location_id <> v_transfer.destination_location_id
       or new.source_location_id <> v_transfer.source_location_id
       or v_movement.location_id <> v_transfer.destination_location_id then
      raise exception 'Transfer receipt cost event has invalid locations';
    end if;

    if new.event_type in ('receive_good_cost_in','receive_damaged_cost_in') then
      if v_movement.movement_type <> 'transfer_in' then raise exception 'Receipt cost-in event requires transfer_in movement'; end if;
      if new.event_type = 'receive_good_cost_in' and new.quantity > v_receipt.good_units then
        raise exception 'Good cost quantity exceeds receipt good units';
      end if;
      if new.event_type = 'receive_damaged_cost_in' and new.quantity > v_receipt.damaged_units then
        raise exception 'Damaged cost quantity exceeds receipt damaged units';
      end if;
    end if;
  end if;
  return new;
end;
$function$
