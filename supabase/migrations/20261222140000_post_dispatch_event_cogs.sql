-- Event-level FIFO COGS for good-unit dispatches.
-- This migration is intended for the isolated schema-only CI clone first.
-- It is not approved for production deployment.

CREATE OR REPLACE FUNCTION private.process_dispatch_event_cogs()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_event private.order_fulfillment_item_events%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_item public.order_items%ROWTYPE;
  v_movement record;
  v_position record;
  v_currency text;
  v_currency_count integer;
  v_has_unvalued boolean;
  v_covered bigint;
  v_remaining bigint;
  v_take bigint;
  v_cost numeric(24,6);
  v_unit_cost numeric(24,12);
  v_total_cost numeric(24,6) := 0;
  v_existing_entry_id uuid;
  v_existing_allocated_qty bigint;
  v_existing_allocated_cost numeric(24,6);
  v_existing_journal_debit numeric(24,6);
  v_existing_journal_credit numeric(24,6);
  v_existing_status text;
  v_prior_allocated_cost numeric(24,6);
  v_cumulative_allocated_cost numeric(24,6);
  v_prior_journal_debit numeric(24,4);
  v_prior_journal_credit numeric(24,4);
  v_cumulative_journal_debit numeric(24,4);
  v_cumulative_journal_credit numeric(24,4);
  v_journal_cost numeric(24,4);
  v_cogs_account uuid;
  v_inventory_account uuid;
  v_entry_id uuid;
  v_entry_ref text;
  v_movement_count bigint;
  v_movement_qty bigint;
  v_good_qty bigint;
BEGIN
  IF NEW.event_type <> 'dispatch' THEN
    RETURN NEW;
  END IF;

  SELECT *
  INTO v_event
  FROM private.order_fulfillment_item_events e
  WHERE e.id=NEW.id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Dispatch fulfillment event disappeared before COGS processing';
  END IF;

  IF v_event.quantity_damaged<>0 OR v_event.quantity_lost<>0 THEN
    RAISE EXCEPTION 'Dispatch COGS only processes good-unit dispatch events; damaged/lost stock uses the separate exception workflow';
  END IF;
  v_good_qty := v_event.quantity_dispatched;

  SELECT *
  INTO v_order
  FROM public.orders o
  WHERE o.id=v_event.order_id AND o.shop_id=v_event.shop_id
  FOR UPDATE;

  IF NOT FOUND OR v_order.currency IS NULL OR v_order.currency !~ '^[A-Z]{3}$' THEN
    RAISE EXCEPTION 'Dispatch COGS requires a valid matching order currency';
  END IF;

  SELECT *
  INTO v_item
  FROM public.order_items oi
  WHERE oi.id=v_event.order_item_id AND oi.order_id=v_event.order_id
  FOR UPDATE;

  IF NOT FOUND OR v_item.product_id IS NULL
     OR NOT coalesce(v_item.inventory_tracking_enabled_at_creation,false) THEN
    RAISE EXCEPTION 'Dispatch COGS requires a tracked order item';
  END IF;

  SELECT count(*),coalesce(sum(m.quantity),0)::bigint
  INTO v_movement_count,v_movement_qty
  FROM private.inventory_movements m
  WHERE m.fulfillment_event_id=v_event.id
    AND m.shop_id=v_event.shop_id
    AND m.reference_type='order'
    AND m.reference_id=v_event.order_id
    AND m.order_item_id=v_event.order_item_id
    AND m.movement_type='sale_commit'
    AND m.delta_on_hand=-m.quantity
    AND m.delta_reserved=-m.quantity;

  IF v_movement_count=0 OR v_movement_qty<>v_event.quantity_dispatched THEN
    RAISE EXCEPTION 'Dispatch event movement reconciliation failed: expected %, linked %',
      v_event.quantity_dispatched,v_movement_qty;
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
        OR m.movement_type IS DISTINCT FROM 'sale_commit'
        OR m.product_id IS DISTINCT FROM v_item.product_id
        OR m.variant_id IS DISTINCT FROM v_item.variant_id
      )
  ) THEN
    RAISE EXCEPTION 'Dispatch event contains a movement outside its order-item scope';
  END IF;

  SELECT id,status
  INTO v_existing_entry_id,v_existing_status
  FROM private.finance_journal_entries
  WHERE shop_id=v_event.shop_id
    AND source_type='sale_cogs'
    AND source_id=v_event.id;

  IF v_existing_entry_id IS NOT NULL THEN
    SELECT coalesce(sum(a.quantity_allocated),0)::bigint,
           coalesce(sum(a.total_cost),0)::numeric(24,6)
    INTO v_existing_allocated_qty,v_existing_allocated_cost
    FROM private.inventory_cost_source_sale_allocations a
    JOIN private.inventory_movements m ON m.id=a.inventory_movement_id
    WHERE m.fulfillment_event_id=v_event.id;

    SELECT coalesce(sum(a.total_cost),0)::numeric(24,6)
    INTO v_cumulative_allocated_cost
    FROM private.inventory_cost_source_sale_allocations a
    JOIN private.inventory_movements m ON m.id=a.inventory_movement_id
    JOIN private.order_fulfillment_item_events e ON e.id=m.fulfillment_event_id
    WHERE e.shop_id=v_event.shop_id
      AND e.order_id=v_event.order_id
      AND e.order_item_id=v_event.order_item_id
      AND e.event_type='dispatch';

    SELECT coalesce(sum(l.debit),0)::numeric(24,4),
           coalesce(sum(l.credit),0)::numeric(24,4)
    INTO v_cumulative_journal_debit,v_cumulative_journal_credit
    FROM private.finance_journal_entries j
    JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id
    WHERE j.shop_id=v_event.shop_id
      AND j.source_type='sale_cogs'
      AND j.source_id IN (
        SELECT e.id
        FROM private.order_fulfillment_item_events e
        WHERE e.shop_id=v_event.shop_id
          AND e.order_id=v_event.order_id
          AND e.order_item_id=v_event.order_item_id
          AND e.event_type='dispatch'
      );

    IF v_existing_status <> 'posted'
       OR v_existing_allocated_qty <> v_good_qty
       OR round(v_cumulative_allocated_cost,4) <> v_cumulative_journal_debit
       OR v_cumulative_journal_debit <> v_cumulative_journal_credit THEN
      RAISE EXCEPTION 'Existing dispatch COGS journal does not reconcile to cumulative FIFO cost';
    END IF;
    RETURN NEW;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM private.inventory_cost_source_sale_allocations a
    JOIN private.inventory_movements m ON m.id=a.inventory_movement_id
    WHERE m.fulfillment_event_id=v_event.id
  ) THEN
    RAISE EXCEPTION 'Dispatch event has sale allocations without its COGS journal';
  END IF;

  -- Acquire every affected FIFO stream lock in a stable order before reading
  -- positions. This serializes dispatch COGS with adjustment-out write-off.
  FOR v_movement IN
    SELECT DISTINCT m.shop_id,m.location_id,m.product_id,m.variant_id
    FROM private.inventory_movements m
    WHERE m.fulfillment_event_id=v_event.id
    ORDER BY m.shop_id,m.location_id,m.product_id,m.variant_id NULLS FIRST
  LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended(
      v_movement.shop_id::text||':'||v_movement.location_id::text||':'||
      v_movement.product_id::text||':'||coalesce(v_movement.variant_id::text,''),0
    ));
  END LOOP;

  -- Fail closed for every location stream before writing any allocation.
  FOR v_movement IN
    SELECT m.id,m.shop_id,m.location_id,m.product_id,m.variant_id,m.quantity
    FROM private.inventory_movements m
    WHERE m.fulfillment_event_id=v_event.id
      AND m.movement_type='sale_commit'
    ORDER BY m.location_id,m.product_id,m.variant_id NULLS FIRST,m.id
  LOOP
    SELECT min(p.currency),count(DISTINCT p.currency),
           coalesce(bool_or(
             coalesce(p.position_status,'') <> 'valued'
             OR coalesce(p.valuation_status,'') NOT IN ('confirmed','valued')
           ),false),
           coalesce(sum(p.good_units_remaining),0)::bigint
    INTO v_currency,v_currency_count,v_has_unvalued,v_covered
    FROM private.inventory_cost_source_layer_positions p
    WHERE p.shop_id=v_movement.shop_id
      AND p.location_id=v_movement.location_id
      AND p.product_id=v_movement.product_id
      AND p.variant_id IS NOT DISTINCT FROM v_movement.variant_id
      AND p.good_units_remaining>0;

    IF coalesce(v_currency_count,0)<>1
       OR v_currency IS DISTINCT FROM v_order.currency
       OR v_has_unvalued
       OR coalesce(v_covered,0)<v_movement.quantity THEN
      RAISE EXCEPTION
        'Dispatch COGS FIFO coverage is insufficient, unvalued, or mixed-currency for movement %',
        v_movement.id;
    END IF;
  END LOOP;

  -- Allocate FIFO independently per exact movement stream, preserving the
  -- source layer's remaining value and using cumulative proportional rounding.
  FOR v_movement IN
    SELECT m.id,m.shop_id,m.location_id,m.product_id,m.variant_id,m.quantity
    FROM private.inventory_movements m
    WHERE m.fulfillment_event_id=v_event.id
      AND m.movement_type='sale_commit'
    ORDER BY m.location_id,m.product_id,m.variant_id NULLS FIRST,m.id
  LOOP
    v_remaining := v_movement.quantity;

    FOR v_position IN
      SELECT p.cost_source_layer_id,p.good_units_remaining,p.good_cost_remaining
      FROM private.inventory_cost_source_layer_positions p
      JOIN private.inventory_cost_source_layers s
        ON s.id=p.cost_source_layer_id
      WHERE p.shop_id=v_movement.shop_id
        AND p.location_id=v_movement.location_id
        AND p.product_id=v_movement.product_id
        AND p.variant_id IS NOT DISTINCT FROM v_movement.variant_id
        AND p.currency=v_order.currency
        AND p.position_status='valued'
        AND p.valuation_status IN ('confirmed','valued')
        AND p.good_units_remaining>0
      ORDER BY s.created_at,s.id
    LOOP
      EXIT WHEN v_remaining<=0;

      v_take := least(v_remaining,v_position.good_units_remaining);

      IF v_take=v_position.good_units_remaining THEN
        v_cost := coalesce(v_position.good_cost_remaining,0);
      ELSE
        v_cost := round(
          coalesce(v_position.good_cost_remaining,0)*v_take::numeric/
          v_position.good_units_remaining,6
        );
      END IF;

      IF v_cost < 0 THEN
        RAISE EXCEPTION 'Dispatch COGS FIFO layer has a negative remaining cost';
      END IF;

      v_unit_cost := round(v_cost/v_take,12);

      INSERT INTO private.inventory_cost_source_sale_allocations(
        shop_id,inventory_movement_id,order_id,order_item_id,cost_source_layer_id,
        location_id,product_id,variant_id,quantity_allocated,unit_cost,total_cost,
        currency,request_id
      ) VALUES (
        v_movement.shop_id,v_movement.id,v_event.order_id,v_event.order_item_id,
        v_position.cost_source_layer_id,v_movement.location_id,v_movement.product_id,
        v_movement.variant_id,v_take,v_unit_cost,v_cost,v_order.currency,gen_random_uuid()
      );

      v_total_cost := v_total_cost+v_cost;
      v_remaining := v_remaining-v_take;
    END LOOP;

    IF v_remaining<>0 THEN
      RAISE EXCEPTION 'Dispatch FIFO allocation changed during processing; retry transaction';
    END IF;
  END LOOP;

  IF v_total_cost IS NULL OR v_total_cost<=0 THEN
    RAISE EXCEPTION 'Dispatch COGS requires a fully valued positive FIFO cost';
  END IF;

  -- Journal lines are numeric(20,4), while FIFO allocations are numeric(24,6).
  -- Round the cumulative item cost once, then assign this event only the residual
  -- needed to make all per-event journals sum to the rounded cumulative FIFO value.
  SELECT coalesce(sum(a.total_cost),0)::numeric(24,6)
  INTO v_prior_allocated_cost
  FROM private.inventory_cost_source_sale_allocations a
  JOIN private.inventory_movements m ON m.id=a.inventory_movement_id
  JOIN private.order_fulfillment_item_events e ON e.id=m.fulfillment_event_id
  WHERE e.shop_id=v_event.shop_id
    AND e.order_id=v_event.order_id
    AND e.order_item_id=v_event.order_item_id
    AND e.event_type='dispatch'
    AND e.id<>v_event.id;

  SELECT coalesce(sum(l.debit),0)::numeric(24,4),
         coalesce(sum(l.credit),0)::numeric(24,4)
  INTO v_prior_journal_debit,v_prior_journal_credit
  FROM private.finance_journal_entries j
  JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id
  WHERE j.shop_id=v_event.shop_id
    AND j.source_type='sale_cogs'
    AND j.source_id IN (
      SELECT e.id
      FROM private.order_fulfillment_item_events e
      WHERE e.shop_id=v_event.shop_id
        AND e.order_id=v_event.order_id
        AND e.order_item_id=v_event.order_item_id
        AND e.event_type='dispatch'
        AND e.id<>v_event.id
    );

  IF round(v_prior_allocated_cost,4) <> v_prior_journal_debit
     OR v_prior_journal_debit <> v_prior_journal_credit THEN
    RAISE EXCEPTION 'Prior dispatch COGS journals do not reconcile to cumulative FIFO cost';
  END IF;

  v_cumulative_allocated_cost := v_prior_allocated_cost+v_total_cost;
  v_journal_cost := round(v_cumulative_allocated_cost,4)-v_prior_journal_debit;

  IF v_journal_cost<=0 THEN
    RAISE EXCEPTION 'Dispatch COGS is below the finance journal precision threshold';
  END IF;

  -- One journal per item-level dispatch event, not per order item or movement.
  INSERT INTO private.finance_accounts(
    shop_id,account_code,account_name,account_type,currency,is_system
  ) VALUES (
    v_event.shop_id,'COGS-'||v_order.currency,'Cost of goods sold',
    'expense',v_order.currency,true
  )
  ON CONFLICT(shop_id,account_code) DO UPDATE SET is_active=true
  RETURNING id INTO v_cogs_account;

  INSERT INTO private.finance_accounts(
    shop_id,account_code,account_name,account_type,currency,is_system
  ) VALUES (
    v_event.shop_id,'INVENTORY-'||v_order.currency,'Inventory asset',
    'asset',v_order.currency,true
  )
  ON CONFLICT(shop_id,account_code) DO UPDATE SET is_active=true
  RETURNING id INTO v_inventory_account;

  v_entry_ref := 'COGS-DISPATCH-'||replace(v_event.id::text,'-','');

  INSERT INTO private.finance_journal_entries(
    shop_id,entry_reference,entry_date,currency,description,source_type,source_id,
    request_id,status,actor_user_id
  ) VALUES (
    v_event.shop_id,v_entry_ref,v_event.created_at::date,v_order.currency,
    'Dispatch COGS for order '||v_order.order_reference||
      ' item '||v_event.order_item_id||' event '||v_event.id,
    'sale_cogs',v_event.id,v_event.id,'draft',v_event.actor_user_id
  )
  RETURNING id INTO v_entry_id;

  INSERT INTO private.finance_journal_lines(
    journal_entry_id,shop_id,account_id,line_description,debit
  ) VALUES (
    v_entry_id,v_event.shop_id,v_cogs_account,
    'Cost of goods sold - dispatch event '||v_event.id,v_journal_cost
  );

  INSERT INTO private.finance_journal_lines(
    journal_entry_id,shop_id,account_id,line_description,credit
  ) VALUES (
    v_entry_id,v_event.shop_id,v_inventory_account,
    'Inventory asset released - dispatch event '||v_event.id,v_journal_cost
  );

  UPDATE private.finance_journal_entries
  SET status='posted',posted_at=now()
  WHERE id=v_entry_id AND status='draft';

  RETURN NEW;
END;
$function$;

REVOKE ALL PRIVILEGES ON FUNCTION private.process_dispatch_event_cogs()
  FROM PUBLIC, anon, authenticated;

-- Event-linked dispatch movements are costed by the per-dispatch processor.
-- Prevent the legacy order-item snapshot trigger from posting a second full-order
-- COGS journal when a completed order later receives aggregate cost snapshots.
CREATE OR REPLACE FUNCTION private.post_order_item_cogs_journal()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_order public.orders%ROWTYPE;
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

  IF EXISTS (
    SELECT 1
    FROM private.inventory_movements m
    WHERE m.order_item_id=NEW.id
      AND m.fulfillment_event_id IS NOT NULL
      AND m.movement_type='sale_commit'
  ) THEN
    RETURN NEW;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    NEW.order_id::text||':sale-cogs:'||NEW.id::text,0
  ));

  SELECT * INTO v_order FROM public.orders WHERE id=NEW.order_id FOR UPDATE;
  IF NOT FOUND OR v_order.status<>'completed'
     OR v_order.currency IS DISTINCT FROM NEW.cost_currency_snapshot THEN
    RETURN NEW;
  END IF;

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
    v_order.shop_id,v_entry_ref,v_order.created_at::date,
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
$function$;

REVOKE ALL ON FUNCTION private.process_dispatch_event_cogs() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.post_order_item_cogs_journal() FROM PUBLIC, anon, authenticated;

CREATE CONSTRAINT TRIGGER order_fulfillment_dispatch_post_cogs
  AFTER INSERT ON private.order_fulfillment_item_events
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  WHEN (NEW.event_type='dispatch')
  EXECUTE FUNCTION private.process_dispatch_event_cogs();
