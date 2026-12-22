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
  v_exception_qty bigint;
  v_exception_count bigint;
  v_release_count bigint;
  v_exception_movement_qty bigint;
  v_release_qty bigint;
  v_valued_qty bigint;
  v_writeoff_cost numeric(24,6);
  v_writeoff_currency text;
  v_writeoff_currency_count integer;
  v_writeoff_journal_id uuid;
  v_writeoff_journal_status text;
  v_writeoff_journal_currency text;
  v_writeoff_line_count bigint;
  v_writeoff_debits numeric(24,6);
  v_writeoff_credits numeric(24,6);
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

  v_exception_qty := v_event.quantity_damaged+v_event.quantity_lost;
  v_good_qty := v_event.quantity_dispatched-v_exception_qty;
  IF v_good_qty<0 OR v_exception_qty<0 THEN
    RAISE EXCEPTION 'Dispatch event quantities are internally inconsistent';
  END IF;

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

  SELECT
    count(*) FILTER (WHERE m.movement_type='sale_commit'),
    coalesce(sum(m.quantity) FILTER (WHERE m.movement_type='sale_commit'),0)::bigint,
    count(*) FILTER (WHERE m.movement_type='adjustment_out'),
    coalesce(sum(m.quantity) FILTER (WHERE m.movement_type='adjustment_out'),0)::bigint,
    count(*) FILTER (WHERE m.movement_type='release'),
    coalesce(sum(m.quantity) FILTER (WHERE m.movement_type='release'),0)::bigint
  INTO v_movement_count,v_movement_qty,v_exception_count,
       v_exception_movement_qty,v_release_count,v_release_qty
  FROM private.inventory_movements m
  WHERE m.fulfillment_event_id=v_event.id
    AND m.shop_id=v_event.shop_id
    AND m.reference_id=v_event.order_id
    AND m.order_item_id=v_event.order_item_id;

  IF v_movement_qty<>v_good_qty
     OR v_exception_movement_qty<>v_exception_qty
     OR v_release_qty<>v_exception_qty
     OR (v_good_qty>0 AND v_movement_count=0)
     OR (v_exception_qty>0 AND (v_exception_count=0 OR v_release_count=0))
     OR (v_exception_qty=0 AND (v_exception_count<>0 OR v_release_count<>0)) THEN
    RAISE EXCEPTION
      'Dispatch event movement reconciliation failed: good %, sale %, exception %, writeoff %, release %',
      v_good_qty,v_movement_qty,v_exception_qty,v_exception_movement_qty,v_release_qty;
  END IF;

  IF EXISTS (
    SELECT 1
    FROM private.inventory_movements m
    WHERE m.fulfillment_event_id=v_event.id
      AND (
        m.shop_id IS DISTINCT FROM v_event.shop_id
        OR m.reference_id IS DISTINCT FROM v_event.order_id
        OR m.order_item_id IS DISTINCT FROM v_event.order_item_id
        OR m.product_id IS DISTINCT FROM v_item.product_id
        OR m.variant_id IS DISTINCT FROM v_item.variant_id
        OR NOT (
          (m.movement_type='sale_commit' AND m.reference_type='order'
            AND m.delta_on_hand=-m.quantity AND m.delta_reserved=-m.quantity)
          OR (m.movement_type='release' AND m.reference_type='order'
            AND m.delta_on_hand=0 AND m.delta_reserved=-m.quantity)
          OR (m.movement_type='adjustment_out'
            AND m.reference_type='order_fulfillment_exception'
            AND m.delta_on_hand=-m.quantity AND m.delta_reserved=0)
        )
      )
  ) THEN
    RAISE EXCEPTION 'Dispatch event contains a movement outside its order-item scope';
  END IF;

  -- The existing adjustment-out FIFO trigger handles damaged/lost valuation.
  -- Verify its complete coverage and posted balanced writeoff journal before
  -- allowing this dispatch transaction to commit.
  IF v_exception_qty>0 THEN
    FOR v_movement IN
      SELECT m.id,m.quantity
      FROM private.inventory_movements m
      WHERE m.fulfillment_event_id=v_event.id
        AND m.movement_type='adjustment_out'
      ORDER BY m.id
    LOOP
      SELECT coalesce(sum(e.quantity_affected),0)::bigint,
             coalesce(sum(-e.total_cost_delta),0)::numeric(24,6),
             count(DISTINCT e.currency),min(e.currency)
      INTO v_valued_qty,v_writeoff_cost,v_writeoff_currency_count,v_writeoff_currency
      FROM private.inventory_cost_source_valuation_events e
      WHERE e.shop_id=v_event.shop_id
        AND e.event_type='cost_writeoff'
        AND e.source_table='inventory_movements'
        AND e.source_id=v_movement.id;

      IF v_valued_qty<>v_movement.quantity
         OR v_writeoff_currency_count<>1
         OR v_writeoff_currency IS DISTINCT FROM v_order.currency
         OR v_writeoff_cost<=0 THEN
        RAISE EXCEPTION 'Damaged/lost dispatch writeoff valuation is incomplete or mismatched';
      END IF;

      SELECT j.id,j.status,j.currency
      INTO v_writeoff_journal_id,v_writeoff_journal_status,v_writeoff_journal_currency
      FROM private.finance_journal_entries j
      WHERE j.shop_id=v_event.shop_id
        AND j.source_type='inventory_writeoff'
        AND j.source_id=v_movement.id;

      IF NOT FOUND OR v_writeoff_journal_status<>'posted'
         OR v_writeoff_journal_currency IS DISTINCT FROM v_order.currency THEN
        RAISE EXCEPTION 'Damaged/lost dispatch has no posted writeoff journal';
      END IF;

      SELECT count(*)::bigint,
             coalesce(sum(l.debit),0)::numeric(24,6),
             coalesce(sum(l.credit),0)::numeric(24,6)
      INTO v_writeoff_line_count,v_writeoff_debits,v_writeoff_credits
      FROM private.finance_journal_lines l
      WHERE l.journal_entry_id=v_writeoff_journal_id;

      IF v_writeoff_line_count<>2
         OR round(v_writeoff_debits,6)<>round(v_writeoff_credits,6)
         OR round(v_writeoff_debits,6)<>round(v_writeoff_cost,6) THEN
        RAISE EXCEPTION 'Damaged/lost dispatch writeoff journal is unbalanced';
      END IF;
    END LOOP;
  END IF;

  IF v_good_qty=0 THEN
    IF EXISTS (
      SELECT 1 FROM private.finance_journal_entries j
      WHERE j.shop_id=v_event.shop_id
        AND j.source_type='sale_cogs'
        AND j.source_id=v_event.id
    ) OR EXISTS (
      SELECT 1
      FROM private.inventory_cost_source_sale_allocations a
      JOIN private.inventory_movements m ON m.id=a.inventory_movement_id
      WHERE m.fulfillment_event_id=v_event.id
    ) THEN
      RAISE EXCEPTION 'All-damaged/lost dispatch must not create sale COGS';
    END IF;
    RETURN NEW;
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

CREATE CONSTRAINT TRIGGER order_fulfillment_dispatch_post_cogs
  AFTER INSERT ON private.order_fulfillment_item_events
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  WHEN (NEW.event_type='dispatch')
  EXECUTE FUNCTION private.process_dispatch_event_cogs();
