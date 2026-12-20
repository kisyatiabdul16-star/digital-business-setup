-- Atomic damaged/lost order-fulfillment exceptions.
-- This migration is additive. It does not deploy to production by itself.

-- Deferred journal-balance constraint triggers can run after the SECURITY DEFINER
-- seller RPC has returned to the authenticated caller. Keep this trigger's private
-- ledger reads inside its owning role; its existing empty search_path prevents
-- object-shadowing attacks, and the function performs validation only.
ALTER FUNCTION private.finance_assert_journal_balanced() SECURITY DEFINER;

-- A cost_writeoff event is already subtracted from remaining positions below.
-- Do not also fold it into the layer's base manual valuation.
CREATE OR REPLACE VIEW private.inventory_cost_source_layer_valuation AS
WITH legacy_receipt AS (
  SELECT s.id AS cost_source_layer_id,
         v.effective_unit_cost,
         v.receipt_total_cost,
         CASE
           WHEN v.effective_unit_cost IS NULL THEN 'uncosted'::text
           WHEN v.invoice_confirmed_quantity >= v.quantity_received THEN 'confirmed'::text
           ELSE 'provisional'::text
         END AS valuation_status
  FROM private.inventory_cost_source_layers s
  JOIN private.inventory_receipt_cost_layer_valuation v
    ON v.cost_layer_id = s.legacy_receipt_cost_layer_id
  WHERE s.source_type = 'purchase_receipt'
),
manual_events AS (
  SELECT e.cost_source_layer_id,
         sum(e.total_cost_delta)::numeric(24,6) AS event_total_cost
  FROM private.inventory_cost_source_valuation_events e
  WHERE NOT (e.event_type = 'cost_writeoff' AND e.source_table IN ('inventory_movements','whatsapp_supplier_claim_returns'))
  GROUP BY e.cost_source_layer_id
)
SELECT s.id AS cost_source_layer_id,
       s.shop_id,
       s.source_type,
       s.source_movement_id,
       s.source_id,
       s.legacy_receipt_cost_layer_id,
       s.parent_cost_source_layer_id,
       s.location_id,
       s.product_id,
       s.variant_id,
       s.currency,
       s.quantity_total,
       s.quantity_good,
       s.quantity_damaged,
       CASE
         WHEN s.source_type = 'purchase_receipt' THEN lr.effective_unit_cost
         WHEN s.quantity_total > 0 AND me.event_total_cost IS NOT NULL
           THEN round(me.event_total_cost / s.quantity_total::numeric, 6)
         ELSE NULL::numeric
       END AS effective_unit_cost,
       CASE
         WHEN s.source_type = 'purchase_receipt' THEN lr.receipt_total_cost
         ELSE me.event_total_cost
       END AS total_cost,
       CASE
         WHEN s.source_type = 'purchase_receipt' THEN lr.valuation_status
         WHEN me.event_total_cost IS NULL THEN 'uncosted'::text
         ELSE 'valued'::text
       END AS valuation_status
FROM private.inventory_cost_source_layers s
LEFT JOIN legacy_receipt lr ON lr.cost_source_layer_id = s.id
LEFT JOIN manual_events me ON me.cost_source_layer_id = s.id;

CREATE TABLE private.seller_fulfillment_exception_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  request_id uuid NOT NULL UNIQUE,
  actor_user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE RESTRICT,
  items jsonb NOT NULL,
  note text,
  confirmation_hash text NOT NULL,
  status text NOT NULL DEFAULT 'pending',
  result jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL DEFAULT (now() + interval '5 minutes'),
  executed_at timestamptz,
  CONSTRAINT seller_fulfillment_exception_items_chk
    CHECK (jsonb_typeof(items) = 'array' AND jsonb_array_length(items) BETWEEN 1 AND 30),
  CONSTRAINT seller_fulfillment_exception_hash_chk
    CHECK (confirmation_hash ~ '^[0-9a-f]{64}$'),
  CONSTRAINT seller_fulfillment_exception_status_chk
    CHECK (status IN ('pending','executed','expired','failed','cancelled')),
  CONSTRAINT seller_fulfillment_exception_note_chk
    CHECK (note IS NULL OR char_length(note) <= 500)
);

ALTER TABLE private.seller_fulfillment_exception_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.seller_fulfillment_exception_sessions
  FROM PUBLIC, anon, authenticated, service_role;
CREATE INDEX seller_fulfillment_exception_sessions_pending_idx
  ON private.seller_fulfillment_exception_sessions(shop_id, actor_user_id, expires_at)
  WHERE status = 'pending';

CREATE OR REPLACE FUNCTION private.validate_order_fulfillment_exception_request(
  p_shop_id uuid,
  p_order_id uuid,
  p_items jsonb
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_order public.orders%ROWTYPE;
  v_item jsonb;
  v_item_id uuid;
  v_item_row public.order_items%ROWTYPE;
  v_damaged bigint;
  v_lost bigint;
  v_exception_qty bigint;
  v_dispatched bigint;
  v_reserved bigint;
  v_total_damaged bigint := 0;
  v_total_lost bigint := 0;
  v_total_exception bigint := 0;
BEGIN
  IF p_shop_id IS NULL OR p_order_id IS NULL OR p_items IS NULL
     OR jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION 'Invalid fulfillment exception request' USING errcode='22023';
  END IF;
  IF jsonb_array_length(p_items) < 1 OR jsonb_array_length(p_items) > 30 THEN
    RAISE EXCEPTION 'Fulfillment exception must contain 1 to 30 items' USING errcode='22023';
  END IF;

  SELECT * INTO v_order
  FROM public.orders o
  WHERE o.id = p_order_id AND o.shop_id = p_shop_id
  FOR UPDATE;
  IF NOT FOUND OR v_order.status <> 'confirmed' THEN
    RAISE EXCEPTION 'Order must be confirmed before recording a delivery exception';
  END IF;

  IF (SELECT count(*) FROM jsonb_array_elements(p_items))
     <> (SELECT count(DISTINCT value->>'order_item_id') FROM jsonb_array_elements(p_items)) THEN
    RAISE EXCEPTION 'Duplicate order_item_id in fulfillment exception request';
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
    IF coalesce(v_item->>'order_item_id','') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       OR coalesce(v_item->>'quantity_damaged','0') !~ '^(0|[1-9][0-9]*)$'
       OR coalesce(v_item->>'quantity_lost','0') !~ '^(0|[1-9][0-9]*)$' THEN
      RAISE EXCEPTION 'Invalid item id or damaged/lost quantity' USING errcode='22023';
    END IF;

    v_item_id := (v_item->>'order_item_id')::uuid;
    v_damaged := coalesce((v_item->>'quantity_damaged')::bigint,0);
    v_lost := coalesce((v_item->>'quantity_lost')::bigint,0);
    v_exception_qty := v_damaged + v_lost;
    IF v_exception_qty <= 0 THEN
      RAISE EXCEPTION 'Each exception item must have damaged or lost quantity greater than zero';
    END IF;

    SELECT * INTO v_item_row
    FROM public.order_items oi
    WHERE oi.id = v_item_id AND oi.order_id = p_order_id
    FOR UPDATE;
    IF NOT FOUND OR v_item_row.inventory_tracking_enabled_at_creation IS DISTINCT FROM true
       OR v_item_row.product_id IS NULL THEN
      RAISE EXCEPTION 'Tracked order item not found';
    END IF;

    SELECT coalesce(sum(e.quantity_dispatched),0)::bigint
    INTO v_dispatched
    FROM private.order_fulfillment_item_events e
    WHERE e.shop_id = p_shop_id AND e.order_id = p_order_id
      AND e.order_item_id = v_item_id;

    IF v_exception_qty > greatest(0,v_item_row.quantity::bigint - v_dispatched) THEN
      RAISE EXCEPTION 'Damaged/lost quantity exceeds remaining ordered quantity for %',v_item_row.product_name_snapshot;
    END IF;

    SELECT coalesce(sum(m.delta_reserved),0)::bigint
    INTO v_reserved
    FROM private.inventory_movements m
    WHERE m.shop_id = p_shop_id
      AND m.reference_type = 'order'
      AND m.reference_id = p_order_id
      AND m.order_item_id = v_item_id
      AND m.movement_type IN ('reserve','release','sale_commit');

    IF v_exception_qty > v_reserved THEN
      RAISE EXCEPTION 'Damaged/lost quantity exceeds outstanding reserved stock for %',v_item_row.product_name_snapshot;
    END IF;

    v_total_damaged := v_total_damaged + v_damaged;
    v_total_lost := v_total_lost + v_lost;
    v_total_exception := v_total_exception + v_exception_qty;
  END LOOP;

  RETURN jsonb_build_object(
    'order_id',p_order_id,
    'order_reference',v_order.order_reference,
    'quantity_damaged',v_total_damaged,
    'quantity_lost',v_total_lost,
    'quantity_written_off',v_total_exception,
    'currency',v_order.currency
  );
END;
$function$;

CREATE OR REPLACE FUNCTION private.assert_inventory_writeoff_cost_coverage(
  p_shop_id uuid,
  p_location_id uuid,
  p_product_id uuid,
  p_variant_id uuid,
  p_quantity bigint,
  p_shop_currency text
)
RETURNS numeric(24,6)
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
  v_expected_cost numeric(24,6) := 0;
  v_position record;
BEGIN
  IF p_quantity IS NULL OR p_quantity <= 0 THEN
    RAISE EXCEPTION 'Writeoff quantity must be positive';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    p_shop_id::text||':'||p_location_id::text||':'||
    p_product_id::text||':'||coalesce(p_variant_id::text,''),0
  ));

  SELECT min(p.currency),count(DISTINCT p.currency),
         coalesce(bool_or(coalesce(p.position_status,'') <> 'valued'
           OR coalesce(p.valuation_status,'') NOT IN ('confirmed','valued')),false),
         coalesce(sum(p.good_units_remaining),0)::bigint
  INTO v_currency,v_currency_count,v_has_unvalued,v_covered
  FROM private.inventory_cost_source_layer_positions p
  WHERE p.shop_id = p_shop_id AND p.location_id = p_location_id
    AND p.product_id = p_product_id
    AND p.variant_id IS NOT DISTINCT FROM p_variant_id
    AND p.good_units_remaining > 0;

  IF coalesce(v_currency_count,0) <> 1
     OR v_currency IS DISTINCT FROM p_shop_currency
     OR v_has_unvalued
     OR coalesce(v_covered,0) < p_quantity THEN
    RAISE EXCEPTION 'Insufficient, unvalued, or mixed-currency FIFO cost coverage for writeoff';
  END IF;

  v_remaining := p_quantity;
  FOR v_position IN
    SELECT p.good_units_remaining,p.good_cost_remaining
    FROM private.inventory_cost_source_layer_positions p
    JOIN private.inventory_cost_source_layers s ON s.id = p.cost_source_layer_id
    WHERE p.shop_id = p_shop_id AND p.location_id = p_location_id
      AND p.product_id = p_product_id
      AND p.variant_id IS NOT DISTINCT FROM p_variant_id
      AND p.currency = v_currency
      AND p.position_status = 'valued'
      AND p.valuation_status IN ('confirmed','valued')
      AND p.good_units_remaining > 0
    ORDER BY s.created_at,s.id
  LOOP
    EXIT WHEN v_remaining <= 0;
    v_take := least(v_remaining,v_position.good_units_remaining);
    IF v_take = v_position.good_units_remaining THEN
      v_cost := coalesce(v_position.good_cost_remaining,0);
    ELSE
      v_cost := round(coalesce(v_position.good_cost_remaining,0) * v_take::numeric /
                      v_position.good_units_remaining,6);
    END IF;
    v_expected_cost := v_expected_cost + v_cost;
    v_remaining := v_remaining - v_take;
  END LOOP;

  IF v_remaining <> 0 OR v_expected_cost IS NULL OR v_expected_cost <= 0 THEN
    RAISE EXCEPTION 'FIFO writeoff cost must be fully valued and positive';
  END IF;

  RETURN round(v_expected_cost,6);
END;
$function$;

CREATE OR REPLACE FUNCTION private.apply_order_fulfillment_exception(
  p_shop_id uuid,
  p_order_id uuid,
  p_request_id uuid,
  p_items jsonb,
  p_note text,
  p_actor_user_id uuid,
  p_actor_sender_hash text,
  p_actor_role text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_shop public.shops%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_item jsonb;
  v_item_id uuid;
  v_item_row public.order_items%ROWTYPE;
  v_damaged bigint;
  v_lost bigint;
  v_exception_qty bigint;
  v_dispatched bigint;
  v_reserved bigint;
  v_remaining bigint;
  v_event_id uuid;
  v_reservation record;
  v_take bigint;
  v_rows integer;
  v_release_request_id uuid;
  v_adjustment_request_id uuid;
  v_adjustment_movement_id uuid;
  v_expected_cost numeric(24,6);
  v_expected_costs numeric(24,6)[] := ARRAY[]::numeric(24,6)[];
  v_expected_quantities bigint[] := ARRAY[]::bigint[];
  v_movement_ids uuid[] := ARRAY[]::uuid[];
  v_journal_ids uuid[] := ARRAY[]::uuid[];
  v_valued_qty bigint;
  v_actual_cost numeric(24,6);
  v_cost_currency text;
  v_cost_currency_count integer;
  v_journal_id uuid;
  v_journal_currency text;
  v_journal_status text;
  v_line_count bigint;
  v_debits numeric(24,6);
  v_credits numeric(24,6);
  v_total_damaged bigint := 0;
  v_total_lost bigint := 0;
  v_total_exception bigint := 0;
  v_total_cost numeric(24,6) := 0;
  v_existing_count bigint;
  v_existing_event private.order_fulfillment_item_events%ROWTYPE;
  v_existing_written bigint;
  v_existing_released bigint;
  v_existing_movement record;
  v_existing_valued_qty bigint;
  v_existing_cost numeric(24,6);
  v_existing_currency text;
  v_existing_currency_count bigint;
  v_existing_journal_id uuid;
  v_existing_journal_currency text;
  v_existing_journal_status text;
  v_existing_line_count bigint;
  v_existing_debits numeric(24,6);
  v_existing_credits numeric(24,6);
  v_existing_journal_ids uuid[] := ARRAY[]::uuid[];
  v_existing_total_cost numeric(24,6) := 0;
  v_existing_total_damaged bigint := 0;
  v_existing_total_lost bigint := 0;
  v_existing_total_qty bigint := 0;
  v_order_reference text;
  v_i integer;
  v_message text;
BEGIN
  IF p_shop_id IS NULL OR p_order_id IS NULL OR p_request_id IS NULL
     OR p_actor_role IS NULL OR p_actor_role NOT IN ('owner','manager') THEN
    RAISE EXCEPTION 'Invalid fulfillment exception actor or request';
  END IF;

  SELECT * INTO v_shop
  FROM public.shops s
  WHERE s.id = p_shop_id AND s.status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Active shop not found'; END IF;

  IF p_actor_role = 'owner' THEN
    IF p_actor_user_id IS NULL OR p_actor_user_id IS DISTINCT FROM v_shop.owner_id THEN
      RAISE EXCEPTION 'Active shop owner required' USING errcode='42501';
    END IF;
  ELSE
    IF p_actor_sender_hash IS NULL OR p_actor_sender_hash !~ '^[0-9a-f]{64}$'
       OR NOT EXISTS (
         SELECT 1
         FROM public.whatsapp_manager_context(p_actor_sender_hash) c
         WHERE c.shop_id = p_shop_id AND c.operator_role = 'manager'
           AND c.user_id IS NOT DISTINCT FROM p_actor_user_id
       ) THEN
      RAISE EXCEPTION 'Active owner or manager required' USING errcode='42501';
    END IF;
  END IF;

  -- Stable idempotency: a committed event for this request must match the full payload.
  SELECT count(*) INTO v_existing_count
  FROM private.order_fulfillment_item_events e
  WHERE e.shop_id = p_shop_id AND e.request_id = p_request_id;

  IF v_existing_count > 0 THEN
    IF jsonb_array_length(p_items) <> v_existing_count THEN
      RAISE EXCEPTION 'Idempotency key already used with a different fulfillment exception payload';
    END IF;
    FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
      v_item_id := (v_item->>'order_item_id')::uuid;
      v_damaged := coalesce((v_item->>'quantity_damaged')::bigint,0);
      v_lost := coalesce((v_item->>'quantity_lost')::bigint,0);
      v_exception_qty := v_damaged + v_lost;
      SELECT * INTO v_existing_event
      FROM private.order_fulfillment_item_events e
      WHERE e.shop_id = p_shop_id AND e.request_id = p_request_id
        AND e.order_item_id = v_item_id;
      IF NOT FOUND OR v_existing_event.order_id IS DISTINCT FROM p_order_id
         OR v_existing_event.event_type IS DISTINCT FROM 'delivery_exception'
         OR v_existing_event.quantity_dispatched IS DISTINCT FROM v_exception_qty
         OR v_existing_event.quantity_damaged IS DISTINCT FROM v_damaged
         OR v_existing_event.quantity_lost IS DISTINCT FROM v_lost
         OR v_existing_event.note IS DISTINCT FROM left(coalesce(p_note,''),500) THEN
        RAISE EXCEPTION 'Idempotency key already used with a different fulfillment exception payload';
      END IF;

      SELECT coalesce(sum(m.quantity),0)::bigint
      INTO v_existing_written
      FROM private.inventory_movements m
      WHERE m.shop_id = p_shop_id AND m.reference_type = 'order_fulfillment_exception'
        AND m.reference_id = p_order_id AND m.order_item_id = v_item_id
        AND m.movement_type = 'adjustment_out'
        AND m.request_id = md5(v_existing_event.id::text||':'||m.location_id::text||':adjustment_out')::uuid;

      SELECT coalesce(sum(-m.delta_reserved),0)::bigint
      INTO v_existing_released
      FROM private.inventory_movements m
      WHERE m.shop_id = p_shop_id AND m.reference_type = 'order'
        AND m.reference_id = p_order_id AND m.order_item_id = v_item_id
        AND m.movement_type = 'release'
        AND m.request_id = md5(v_existing_event.id::text||':'||m.location_id::text||':release')::uuid;

      IF v_existing_written <> v_exception_qty OR v_existing_released <> v_exception_qty THEN
        RAISE EXCEPTION 'Existing fulfillment exception is missing its complete stock ledger';
      END IF;

      v_existing_total_damaged := v_existing_total_damaged + v_existing_event.quantity_damaged;
      v_existing_total_lost := v_existing_total_lost + v_existing_event.quantity_lost;
      v_existing_total_qty := v_existing_total_qty + v_existing_event.quantity_dispatched;

      FOR v_existing_movement IN
        SELECT m.id,m.quantity
        FROM private.inventory_movements m
        WHERE m.shop_id=p_shop_id AND m.reference_type='order_fulfillment_exception'
          AND m.reference_id=p_order_id AND m.order_item_id=v_item_id
          AND m.movement_type='adjustment_out'
          AND m.request_id=md5(v_existing_event.id::text||':'||m.location_id::text||':adjustment_out')::uuid
      LOOP
        SELECT coalesce(sum(e.quantity_affected),0)::bigint,
               coalesce(sum(-e.total_cost_delta),0)::numeric(24,6),
               count(DISTINCT e.currency),min(e.currency)
        INTO v_existing_valued_qty,v_existing_cost,v_existing_currency_count,v_existing_currency
        FROM private.inventory_cost_source_valuation_events e
        WHERE e.event_type='cost_writeoff' AND e.source_table='inventory_movements'
          AND e.source_id=v_existing_movement.id AND e.shop_id=p_shop_id;
        IF v_existing_valued_qty<>v_existing_movement.quantity
           OR v_existing_currency_count<>1
           OR v_existing_currency IS DISTINCT FROM v_shop.currency
           OR v_existing_cost<=0 THEN
          RAISE EXCEPTION 'Existing fulfillment exception has incomplete FIFO valuation';
        END IF;

        SELECT j.id,j.currency,j.status
        INTO v_existing_journal_id,v_existing_journal_currency,v_existing_journal_status
        FROM private.finance_journal_entries j
        WHERE j.shop_id=p_shop_id AND j.source_type='inventory_writeoff'
          AND j.source_id=v_existing_movement.id;
        IF NOT FOUND OR v_existing_journal_status<>'posted'
           OR v_existing_journal_currency IS DISTINCT FROM v_shop.currency THEN
          RAISE EXCEPTION 'Existing fulfillment exception has no posted writeoff journal';
        END IF;
        SELECT count(*)::bigint,coalesce(sum(l.debit),0)::numeric(24,6),
               coalesce(sum(l.credit),0)::numeric(24,6)
        INTO v_existing_line_count,v_existing_debits,v_existing_credits
        FROM private.finance_journal_lines l
        WHERE l.journal_entry_id=v_existing_journal_id;
        IF v_existing_line_count<>2
           OR round(v_existing_debits,6)<>round(v_existing_credits,6)
           OR round(v_existing_debits,6)<>round(v_existing_cost,6) THEN
          RAISE EXCEPTION 'Existing fulfillment exception writeoff journal is unbalanced';
        END IF;
        v_existing_total_cost := v_existing_total_cost + v_existing_cost;
        v_existing_journal_ids := array_append(v_existing_journal_ids,v_existing_journal_id);
      END LOOP;
    END LOOP;

    SELECT o.order_reference INTO v_order_reference
    FROM public.orders o WHERE o.id=p_order_id AND o.shop_id=p_shop_id;

    RETURN jsonb_build_object(
      'success',true,'already_applied',true,'request_id',p_request_id,
      'order_id',p_order_id,'order_reference',v_order_reference,
      'quantity_damaged',v_existing_total_damaged,
      'quantity_lost',v_existing_total_lost,
      'quantity_written_off',v_existing_total_qty,
      'writeoff_cost',round(v_existing_total_cost,6),
      'currency',v_shop.currency,
      'journal_entry_ids',to_jsonb(v_existing_journal_ids)
    );
  END IF;

  PERFORM private.validate_order_fulfillment_exception_request(p_shop_id,p_order_id,p_items);

  SELECT * INTO v_order
  FROM public.orders o
  WHERE o.id = p_order_id AND o.shop_id = p_shop_id
  FOR UPDATE;
  IF NOT FOUND OR v_order.status <> 'confirmed' THEN
    RAISE EXCEPTION 'Order must remain confirmed before exception commit';
  END IF;
  v_order_reference := v_order.order_reference;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
    v_item_id := (v_item->>'order_item_id')::uuid;
    v_damaged := coalesce((v_item->>'quantity_damaged')::bigint,0);
    v_lost := coalesce((v_item->>'quantity_lost')::bigint,0);
    v_exception_qty := v_damaged + v_lost;

    SELECT * INTO v_item_row
    FROM public.order_items oi
    WHERE oi.id = v_item_id AND oi.order_id = p_order_id
    FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Tracked order item not found'; END IF;

    INSERT INTO private.order_fulfillment_item_events(
      shop_id,order_id,order_item_id,request_id,event_type,
      quantity_dispatched,quantity_damaged,quantity_lost,note,actor_user_id
    ) VALUES (
      p_shop_id,p_order_id,v_item_id,p_request_id,'delivery_exception',
      v_exception_qty,v_damaged,v_lost,left(coalesce(p_note,''),500),p_actor_user_id
    ) RETURNING id INTO v_event_id;

    v_remaining := v_exception_qty;
    FOR v_reservation IN
      SELECT m.location_id,m.product_id,m.variant_id,
             sum(m.delta_reserved)::bigint AS reserved_qty
      FROM private.inventory_movements m
      WHERE m.shop_id = p_shop_id
        AND m.reference_type = 'order'
        AND m.reference_id = p_order_id
        AND m.order_item_id = v_item_id
        AND m.movement_type IN ('reserve','release','sale_commit')
      GROUP BY m.location_id,m.product_id,m.variant_id
      HAVING sum(m.delta_reserved) > 0
      ORDER BY m.location_id,m.product_id,m.variant_id NULLS FIRST
    LOOP
      EXIT WHEN v_remaining <= 0;
      IF v_reservation.product_id IS DISTINCT FROM v_item_row.product_id
         OR v_reservation.variant_id IS DISTINCT FROM v_item_row.variant_id THEN
        RAISE EXCEPTION 'Outstanding reservation product/variant does not match order item';
      END IF;
      v_take := least(v_remaining,v_reservation.reserved_qty);
      IF v_take <= 0 THEN CONTINUE; END IF;

      v_expected_cost := private.assert_inventory_writeoff_cost_coverage(
        p_shop_id,v_reservation.location_id,v_reservation.product_id,
        v_reservation.variant_id,v_take,v_shop.currency
      );

      IF v_reservation.variant_id IS NULL THEN
        UPDATE private.inventory_balances b
        SET on_hand = b.on_hand - v_take,
            reserved = b.reserved - v_take,
            updated_at = now()
        WHERE b.shop_id = p_shop_id AND b.location_id = v_reservation.location_id
          AND b.product_id = v_reservation.product_id
          AND b.on_hand >= v_take AND b.reserved >= v_take;
      ELSE
        UPDATE private.inventory_variant_balances b
        SET on_hand = b.on_hand - v_take,
            reserved = b.reserved - v_take,
            updated_at = now()
        WHERE b.shop_id = p_shop_id AND b.location_id = v_reservation.location_id
          AND b.product_id = v_reservation.product_id
          AND b.variant_id = v_reservation.variant_id
          AND b.on_hand >= v_take AND b.reserved >= v_take;
      END IF;
      GET DIAGNOSTICS v_rows = ROW_COUNT;
      IF v_rows <> 1 THEN
        RAISE EXCEPTION 'Insufficient on-hand or reserved balance at fulfillment location';
      END IF;

      v_release_request_id := md5(v_event_id::text||':'||v_reservation.location_id::text||':release')::uuid;
      v_adjustment_request_id := md5(v_event_id::text||':'||v_reservation.location_id::text||':adjustment_out')::uuid;

      INSERT INTO private.inventory_movements(
        shop_id,location_id,product_id,variant_id,movement_type,quantity,
        delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
        order_item_id,request_id,actor_user_id,note
      ) VALUES (
        p_shop_id,v_reservation.location_id,v_reservation.product_id,v_reservation.variant_id,
        'release',v_take,0,-v_take,0,'order',p_order_id,v_item_id,
        v_release_request_id,p_actor_user_id,
        left('Fulfillment exception reservation release. '||coalesce(p_note,''),500)
      );

      INSERT INTO private.inventory_movements(
        shop_id,location_id,product_id,variant_id,movement_type,quantity,
        delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
        order_item_id,request_id,actor_user_id,note
      ) VALUES (
        p_shop_id,v_reservation.location_id,v_reservation.product_id,v_reservation.variant_id,
        'adjustment_out',v_take,-v_take,0,0,'order_fulfillment_exception',p_order_id,
        v_item_id,v_adjustment_request_id,p_actor_user_id,
        left('Damaged/lost order fulfillment writeoff. '||coalesce(p_note,''),500)
      ) RETURNING id INTO v_adjustment_movement_id;

      v_movement_ids := array_append(v_movement_ids,v_adjustment_movement_id);
      v_expected_costs := array_append(v_expected_costs,v_expected_cost);
      v_expected_quantities := array_append(v_expected_quantities,v_take);
      v_total_cost := v_total_cost + v_expected_cost;
      v_remaining := v_remaining - v_take;
    END LOOP;

    IF v_remaining <> 0 THEN
      RAISE EXCEPTION 'Outstanding reservation changed before exception allocation; retry';
    END IF;

    v_total_damaged := v_total_damaged + v_damaged;
    v_total_lost := v_total_lost + v_lost;
    v_total_exception := v_total_exception + v_exception_qty;
  END LOOP;

  -- The cost-writeoff journal trigger is deferred; force it now so its output can be verified.
  SET CONSTRAINTS private.inventory_cost_events_post_adjustment_writeoff_journal IMMEDIATE;

  FOR v_i IN 1..coalesce(array_length(v_movement_ids,1),0) LOOP
    SELECT coalesce(sum(e.quantity_affected),0)::bigint,
           coalesce(sum(-e.total_cost_delta),0)::numeric(24,6),
           count(DISTINCT e.currency),
           min(e.currency)
    INTO v_valued_qty,v_actual_cost,v_cost_currency_count,v_cost_currency
    FROM private.inventory_cost_source_valuation_events e
    WHERE e.event_type = 'cost_writeoff'
      AND e.source_table = 'inventory_movements'
      AND e.source_id = v_movement_ids[v_i]
      AND e.shop_id = p_shop_id;

    IF v_valued_qty <> v_expected_quantities[v_i]
       OR v_cost_currency_count <> 1
       OR v_cost_currency IS DISTINCT FROM v_shop.currency
       OR round(v_actual_cost,6) <> round(v_expected_costs[v_i],6)
       OR v_actual_cost <= 0 THEN
      RAISE EXCEPTION 'FIFO writeoff valuation was incomplete or did not match the expected cost';
    END IF;

    SELECT j.id,j.currency,j.status
    INTO v_journal_id,v_journal_currency,v_journal_status
    FROM private.finance_journal_entries j
    WHERE j.shop_id = p_shop_id AND j.source_type = 'inventory_writeoff'
      AND j.source_id = v_movement_ids[v_i];
    IF NOT FOUND OR v_journal_status <> 'posted'
       OR v_journal_currency IS DISTINCT FROM v_shop.currency THEN
      RAISE EXCEPTION 'Balanced posted inventory writeoff journal was not created';
    END IF;

    SELECT count(*)::bigint,
           coalesce(sum(l.debit),0)::numeric(24,6),
           coalesce(sum(l.credit),0)::numeric(24,6)
    INTO v_line_count,v_debits,v_credits
    FROM private.finance_journal_lines l
    WHERE l.journal_entry_id = v_journal_id;
    IF v_line_count <> 2 OR round(v_debits,6) <> round(v_credits,6)
       OR round(v_debits,6) <> round(v_actual_cost,6) THEN
      RAISE EXCEPTION 'Inventory writeoff journal lines are missing or unbalanced (journal %, lines %, debit %, credit %, valuation cost %, currency %, status %)', v_journal_id, v_line_count, v_debits, v_credits, v_actual_cost, v_journal_currency, v_journal_status;
    END IF;

    v_journal_ids := array_append(v_journal_ids,v_journal_id);
  END LOOP;

  -- SET CONSTRAINTS IMMEDIATE is transaction-scoped; restore the deferred mode so
  -- later exceptions in the same transaction batch all FIFO valuation rows before
  -- the writeoff journal trigger runs. Otherwise a split FIFO layer can post only
  -- its first cost event and permanently understate the journal.
  SET CONSTRAINTS private.inventory_cost_events_post_adjustment_writeoff_journal DEFERRED;

  RETURN jsonb_build_object(
    'success',true,'already_applied',false,'request_id',p_request_id,
    'order_id',p_order_id,'order_reference',v_order_reference,
    'quantity_damaged',v_total_damaged,'quantity_lost',v_total_lost,
    'quantity_written_off',v_total_exception,'writeoff_cost',round(v_total_cost,6),
    'currency',v_shop.currency,'movement_ids',to_jsonb(v_movement_ids),
    'journal_entry_ids',to_jsonb(v_journal_ids)
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.seller_prepare_order_fulfillment_exception(
  p_order_id uuid,
  p_request_id uuid,
  p_items jsonb,
  p_note text,
  p_confirmation_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_shop_id uuid;
  v_order_reference text;
  v_summary jsonb;
  v_existing private.seller_fulfillment_exception_sessions%ROWTYPE;
BEGIN
  IF v_user_id IS NULL OR p_request_id IS NULL
     OR p_confirmation_hash IS NULL OR p_confirmation_hash !~ '^[0-9a-f]{64}$'
     OR coalesce(char_length(p_note),0) > 500 THEN
    RAISE EXCEPTION 'Invalid seller fulfillment exception request' USING errcode='22023';
  END IF;

  SELECT o.shop_id,o.order_reference
  INTO v_shop_id,v_order_reference
  FROM public.orders o
  JOIN public.shops s ON s.id = o.shop_id
  WHERE o.id = p_order_id AND s.owner_id = v_user_id AND s.status = 'active'
    AND o.status = 'confirmed'
  FOR UPDATE OF o;
  IF NOT FOUND THEN RAISE EXCEPTION 'Confirmed seller order not found'; END IF;

  v_summary := private.validate_order_fulfillment_exception_request(v_shop_id,p_order_id,p_items);

  SELECT * INTO v_existing
  FROM private.seller_fulfillment_exception_sessions s
  WHERE s.request_id = p_request_id
  FOR UPDATE;
  IF FOUND THEN
    IF v_existing.shop_id IS DISTINCT FROM v_shop_id
       OR v_existing.order_id IS DISTINCT FROM p_order_id
       OR v_existing.actor_user_id IS DISTINCT FROM v_user_id
       OR v_existing.items IS DISTINCT FROM p_items
       OR v_existing.note IS DISTINCT FROM left(coalesce(p_note,''),500) THEN
      RAISE EXCEPTION 'Idempotency key already used with a different seller exception payload';
    END IF;
    IF v_existing.status = 'executed' THEN
      RETURN coalesce(v_existing.result,'{}'::jsonb) || jsonb_build_object('already_applied',true);
    END IF;
    UPDATE private.seller_fulfillment_exception_sessions
    SET confirmation_hash = p_confirmation_hash,
        status = 'pending',
        expires_at = now() + interval '5 minutes',
        result = NULL
    WHERE id = v_existing.id;
  ELSE
    INSERT INTO private.seller_fulfillment_exception_sessions(
      shop_id,order_id,request_id,actor_user_id,items,note,confirmation_hash
    ) VALUES (
      v_shop_id,p_order_id,p_request_id,v_user_id,p_items,
      left(coalesce(p_note,''),500),p_confirmation_hash
    );
  END IF;

  RETURN jsonb_build_object(
    'success',true,'requires_confirmation',true,'request_id',p_request_id,
    'order_reference',v_order_reference,'summary',v_summary,
    'expires_at',now()+interval '5 minutes'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.seller_confirm_order_fulfillment_exception(
  p_request_id uuid,
  p_confirmation_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_user_id uuid := auth.uid();
  v_session private.seller_fulfillment_exception_sessions%ROWTYPE;
  v_result jsonb;
BEGIN
  IF v_user_id IS NULL OR p_request_id IS NULL
     OR p_confirmation_hash IS NULL OR p_confirmation_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid seller exception confirmation' USING errcode='22023';
  END IF;

  SELECT s.* INTO v_session
  FROM private.seller_fulfillment_exception_sessions s
  JOIN public.shops sh ON sh.id = s.shop_id
  WHERE s.request_id = p_request_id
    AND s.actor_user_id = v_user_id
    AND sh.owner_id = v_user_id
  FOR UPDATE OF s;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success',false,'reason','confirmation_not_found');
  END IF;
  IF v_session.status = 'executed' THEN
    RETURN coalesce(v_session.result,'{}'::jsonb) || jsonb_build_object('already_applied',true);
  END IF;
  IF v_session.status <> 'pending' THEN
    RETURN jsonb_build_object('success',false,'reason','confirmation_not_pending');
  END IF;
  IF v_session.expires_at <= now() THEN
    UPDATE private.seller_fulfillment_exception_sessions
    SET status='expired' WHERE id=v_session.id;
    RETURN jsonb_build_object('success',false,'reason','confirmation_expired');
  END IF;
  IF v_session.confirmation_hash IS DISTINCT FROM p_confirmation_hash THEN
    RETURN jsonb_build_object('success',false,'reason','confirmation_mismatch');
  END IF;

  BEGIN
    v_result := private.apply_order_fulfillment_exception(
      v_session.shop_id,v_session.order_id,v_session.request_id,
      v_session.items,v_session.note,v_user_id,NULL,'owner'
    );
  EXCEPTION WHEN OTHERS THEN
    UPDATE private.seller_fulfillment_exception_sessions
    SET status='failed'
    WHERE id=v_session.id AND status='pending';
    RETURN jsonb_build_object('success',false,'reason','writeoff_failed',
      'message','No inventory or accounting changes were committed.');
  END;

  UPDATE private.seller_fulfillment_exception_sessions
  SET status='executed',executed_at=now(),result=v_result
  WHERE id=v_session.id;

  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_prepare_delivery_exception(
  p_sender_hash text,
  p_order_reference text,
  p_items jsonb,
  p_note text,
  p_confirmation_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_role text;
  v_order_id uuid;
  v_reference text;
  v_summary jsonb;
  v_payload jsonb;
  v_expires_at timestamptz;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$'
     OR p_confirmation_hash IS NULL OR p_confirmation_hash !~ '^[0-9a-f]{64}$'
     OR p_order_reference IS NULL OR char_length(btrim(p_order_reference)) NOT BETWEEN 3 AND 80
     OR coalesce(char_length(p_note),0) > 500 THEN
    RAISE EXCEPTION 'Invalid WhatsApp fulfillment exception request' USING errcode='22023';
  END IF;

  SELECT c.shop_id,c.operator_role
  INTO v_shop_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c
  WHERE c.operator_role IN ('owner','manager')
  LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'Permission denied' USING errcode='42501'; END IF;

  SELECT o.id,o.order_reference
  INTO v_order_id,v_reference
  FROM public.orders o
  WHERE o.shop_id = v_shop_id
    AND upper(o.order_reference) = upper(btrim(p_order_reference))
    AND o.status = 'confirmed'
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Confirmed order not found'; END IF;

  v_summary := private.validate_order_fulfillment_exception_request(v_shop_id,v_order_id,p_items);
  v_payload := jsonb_build_object(
    'action_kind','delivery_exception',
    'order_id',v_order_id,
    'order_reference',v_reference,
    'items',p_items,
    'note',left(coalesce(p_note,''),500)
  );

  UPDATE private.whatsapp_command_sessions
  SET status='cancelled'
  WHERE shop_id=v_shop_id AND sender_hash=p_sender_hash
    AND action_type='update_fulfillment'
    AND action_payload->>'action_kind'='delivery_exception'
    AND action_payload->>'order_id'=v_order_id::text
    AND status='pending';

  INSERT INTO private.whatsapp_command_sessions(
    shop_id,sender_hash,action_type,action_payload,confirmation_hash
  ) VALUES (
    v_shop_id,p_sender_hash,'update_fulfillment',v_payload,p_confirmation_hash
  ) RETURNING expires_at INTO v_expires_at;

  RETURN jsonb_build_object(
    'success',true,'requires_confirmation',true,'order_reference',v_reference,
    'items',p_items,'summary',v_summary,'expires_at',v_expires_at
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_confirm_delivery_exception(
  p_sender_hash text,
  p_confirmation_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_session private.whatsapp_command_sessions%ROWTYPE;
  v_user_id uuid;
  v_role text;
  v_order_id uuid;
  v_locked_order_id uuid;
  v_result jsonb;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$'
     OR p_confirmation_hash IS NULL OR p_confirmation_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid delivery exception confirmation' USING errcode='22023';
  END IF;

  SELECT s.* INTO v_session
  FROM private.whatsapp_command_sessions s
  WHERE s.sender_hash=p_sender_hash
    AND s.confirmation_hash=p_confirmation_hash
    AND s.action_type='update_fulfillment'
    AND s.action_payload->>'action_kind'='delivery_exception'
    AND s.status IN ('pending','executed')
  FOR UPDATE;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('success',false,'reason','confirmation_not_found');
  END IF;

  SELECT c.user_id,c.operator_role INTO v_user_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c
  WHERE c.shop_id=v_session.shop_id
    AND c.operator_role IN ('owner','manager')
  LIMIT 1;
  IF NOT FOUND THEN
    IF v_session.status='pending' THEN
      UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    END IF;
    RETURN jsonb_build_object('success',false,'reason','permission_denied');
  END IF;

  v_order_id := (v_session.action_payload->>'order_id')::uuid;

  IF v_session.status='executed' THEN
    v_result := private.apply_order_fulfillment_exception(
      v_session.shop_id,v_order_id,v_session.id,
      v_session.action_payload->'items',v_session.action_payload->>'note',
      v_user_id,p_sender_hash,v_role
    );
    RETURN v_result || jsonb_build_object('already_applied',true);
  END IF;

  IF v_session.expires_at <= now() THEN
    UPDATE private.whatsapp_command_sessions SET status='expired' WHERE id=v_session.id;
    RETURN jsonb_build_object('success',false,'reason','confirmation_expired');
  END IF;

  SELECT o.id INTO v_locked_order_id
  FROM public.orders o
  WHERE o.id=v_order_id AND o.shop_id=v_session.shop_id AND o.status='confirmed'
  FOR UPDATE;
  IF NOT FOUND THEN
    UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    RETURN jsonb_build_object('success',false,'reason','order_changed');
  END IF;

  BEGIN
    v_result := private.apply_order_fulfillment_exception(
      v_session.shop_id,v_order_id,v_session.id,
      v_session.action_payload->'items',v_session.action_payload->>'note',
      v_user_id,p_sender_hash,v_role
    );
  EXCEPTION WHEN OTHERS THEN
    UPDATE private.whatsapp_command_sessions
    SET status='failed'
    WHERE id=v_session.id AND status='pending';
    INSERT INTO private.whatsapp_command_audit(
      shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
    ) VALUES (
      v_session.shop_id,v_user_id,p_sender_hash,v_session.id,
      'order_fulfillment_exception','failed',v_order_id,
      jsonb_build_object('order_reference',v_session.action_payload->>'order_reference')
    ) ON CONFLICT(request_id) DO NOTHING;
    RETURN jsonb_build_object('success',false,'reason','writeoff_failed',
      'message','No inventory or accounting changes were committed.');
  END;

  UPDATE private.whatsapp_command_sessions
  SET status='executed',executed_at=now()
  WHERE id=v_session.id;

  INSERT INTO private.whatsapp_command_audit(
    shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
  ) VALUES (
    v_session.shop_id,v_user_id,p_sender_hash,v_session.id,
    'order_fulfillment_exception','success',v_order_id,
    jsonb_build_object('order_reference',v_session.action_payload->>'order_reference',
      'items',v_session.action_payload->'items',
      'writeoff_cost',v_result->'writeoff_cost',
      'currency',v_result->'currency')
  ) ON CONFLICT(request_id) DO NOTHING;

  RETURN jsonb_build_object(
    'success',true,
    'order_reference',v_session.action_payload->>'order_reference',
    'exception',v_result
  );
END;
$function$;

REVOKE ALL ON FUNCTION private.validate_order_fulfillment_exception_request(uuid,uuid,jsonb)
  FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION private.assert_inventory_writeoff_cost_coverage(uuid,uuid,uuid,uuid,bigint,text)
  FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION private.apply_order_fulfillment_exception(uuid,uuid,uuid,jsonb,text,uuid,text,text)
  FROM PUBLIC,anon,authenticated,service_role;

REVOKE ALL ON FUNCTION public.seller_prepare_order_fulfillment_exception(uuid,uuid,jsonb,text,text)
  FROM PUBLIC,anon,service_role;
REVOKE ALL ON FUNCTION public.seller_confirm_order_fulfillment_exception(uuid,text)
  FROM PUBLIC,anon,service_role;
GRANT EXECUTE ON FUNCTION public.seller_prepare_order_fulfillment_exception(uuid,uuid,jsonb,text,text)
  TO authenticated;
GRANT EXECUTE ON FUNCTION public.seller_confirm_order_fulfillment_exception(uuid,text)
  TO authenticated;

REVOKE ALL ON FUNCTION public.whatsapp_manager_prepare_delivery_exception(text,text,jsonb,text,text)
  FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_confirm_delivery_exception(text,text)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_prepare_delivery_exception(text,text,jsonb,text,text)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_confirm_delivery_exception(text,text)
  TO service_role;


-- Progress reports distinguish good dispatches from separately recorded exceptions.
DO $patch$
DECLARE v_def text; v_new text;
BEGIN
  SELECT pg_get_functiondef('public.seller_order_fulfillment_progress(uuid)'::regprocedure) INTO v_def;
  v_new:=replace(v_def,
    'SELECT order_item_id,sum(quantity_dispatched)::bigint quantity_dispatched,
          sum(quantity_damaged)::bigint quantity_damaged,
          sum(quantity_lost)::bigint quantity_lost
   FROM private.order_fulfillment_item_events',
    'SELECT order_item_id,
          sum(quantity_dispatched) FILTER (WHERE event_type=''dispatch'')::bigint quantity_dispatched,
          sum(quantity_damaged)::bigint quantity_damaged,
          sum(quantity_lost)::bigint quantity_lost,
          sum(quantity_damaged+quantity_lost) FILTER (WHERE event_type=''delivery_exception'')::bigint exception_qty
   FROM private.order_fulfillment_item_events');
  v_new:=replace(v_new,
    '''quantity_remaining'',greatest(0,oi.quantity-coalesce(e.quantity_dispatched,0)),',
    '''quantity_remaining'',greatest(0,oi.quantity-coalesce(e.quantity_dispatched,0)-coalesce(e.exception_qty,0)),');
  v_new:=replace(v_new,
    'WHERE shop_id=v_shop_id AND order_id=p_order_id),',
    'WHERE shop_id=v_shop_id AND order_id=p_order_id AND event_type=''dispatch''),');
  IF v_new=v_def OR position('exception_qty' in v_new)=0 THEN
    RAISE EXCEPTION 'Could not patch seller fulfillment progress exception totals';
  END IF;
  EXECUTE v_new;
END
$patch$;

DO $patch$
DECLARE v_def text; v_new text;
BEGIN
  SELECT pg_get_functiondef('public.whatsapp_manager_fulfillment_progress(text,text)'::regprocedure) INTO v_def;
  v_new:=replace(v_def,
    'select ev.order_item_id,
      sum(ev.quantity_dispatched)::bigint quantity_dispatched,
      sum(ev.quantity_damaged)::bigint quantity_damaged,
      sum(ev.quantity_lost)::bigint quantity_lost
    from private.order_fulfillment_item_events ev',
    'select ev.order_item_id,
      sum(ev.quantity_dispatched) FILTER (WHERE ev.event_type=''dispatch'')::bigint quantity_dispatched,
      sum(ev.quantity_damaged)::bigint quantity_damaged,
      sum(ev.quantity_lost)::bigint quantity_lost,
      sum(ev.quantity_damaged+ev.quantity_lost) FILTER (WHERE ev.event_type=''delivery_exception'')::bigint exception_qty
    from private.order_fulfillment_item_events ev');
  v_new:=replace(v_new,
    '''quantity_remaining'',greatest(0,oi.quantity-coalesce(e.quantity_dispatched,0)),',
    '''quantity_remaining'',greatest(0,oi.quantity-coalesce(e.quantity_dispatched,0)-coalesce(e.exception_qty,0)),');
  v_new:=replace(v_new,
    'where ev.shop_id=v_shop_id and ev.order_id=v_order_id),',
    'where ev.shop_id=v_shop_id and ev.order_id=v_order_id and ev.event_type=''dispatch''),');
  IF v_new=v_def OR position('exception_qty' in v_new)=0 THEN
    RAISE EXCEPTION 'Could not patch WhatsApp fulfillment progress exception totals';
  END IF;
  EXECUTE v_new;
END
$patch$;

-- The reconciliation view must treat delivery_exception rows as stock write-offs,
-- never as good dispatches or sale COGS.
CREATE OR REPLACE VIEW private.order_fulfillment_reconciliation
WITH (security_invoker=true)
AS
WITH event_totals AS (
  SELECT e.shop_id,e.order_id,e.order_item_id,
    coalesce(sum(e.quantity_dispatched) FILTER(WHERE e.event_type='dispatch'),0)::bigint dispatched_qty,
    coalesce(sum(e.quantity_damaged),0)::bigint damaged_qty,
    coalesce(sum(e.quantity_lost),0)::bigint lost_qty,
    coalesce(sum(e.quantity_damaged) FILTER(WHERE e.event_type='delivery_exception'),0)::bigint exception_damaged_qty,
    coalesce(sum(e.quantity_lost) FILTER(WHERE e.event_type='delivery_exception'),0)::bigint exception_lost_qty,
    coalesce(sum(e.quantity_damaged) FILTER(WHERE e.event_type='dispatch'),0)::bigint legacy_dispatch_damaged_qty,
    coalesce(sum(e.quantity_lost) FILTER(WHERE e.event_type='dispatch'),0)::bigint legacy_dispatch_lost_qty
  FROM private.order_fulfillment_item_events e
  GROUP BY e.shop_id,e.order_id,e.order_item_id
),
movement_totals AS (
  SELECT m.shop_id,m.reference_id order_id,m.order_item_id,
    coalesce(sum(m.quantity) FILTER(WHERE m.movement_type='sale_commit' AND m.reference_type='order'),0)::bigint sale_commit_qty,
    coalesce(sum(m.quantity) FILTER(WHERE m.movement_type='adjustment_out' AND m.reference_type='order_fulfillment_exception'),0)::bigint exception_writeoff_qty,
    coalesce(sum(m.delta_reserved) FILTER(WHERE m.movement_type IN ('reserve','release','sale_commit')),0)::bigint current_reserved_ledger_qty,
    count(*) FILTER(WHERE m.movement_type='adjustment_out' AND m.reference_type='order_fulfillment_exception')::bigint exception_movement_count
  FROM private.inventory_movements m
  WHERE m.reference_type IN ('order','order_fulfillment_exception')
  GROUP BY m.shop_id,m.reference_id,m.order_item_id
),
cost_totals AS (
  SELECT a.shop_id,a.order_id,a.order_item_id,
    sum(a.quantity_allocated)::bigint cogs_allocated_qty,
    sum(a.total_cost)::numeric(24,6) cogs_allocated_cost
  FROM private.inventory_cost_source_sale_allocations a
  GROUP BY a.shop_id,a.order_id,a.order_item_id
),
exception_cost_totals AS (
  SELECT m.shop_id,m.reference_id order_id,m.order_item_id,
    coalesce(sum(e.quantity_affected),0)::bigint valued_qty,
    coalesce(sum(-e.total_cost_delta),0)::numeric(24,6) writeoff_cost
  FROM private.inventory_movements m
  LEFT JOIN private.inventory_cost_source_valuation_events e
    ON e.shop_id=m.shop_id AND e.source_table='inventory_movements'
    AND e.source_id=m.id AND e.event_type='cost_writeoff'
  WHERE m.reference_type='order_fulfillment_exception' AND m.movement_type='adjustment_out'
  GROUP BY m.shop_id,m.reference_id,m.order_item_id
),
exception_journal_totals AS (
  SELECT m.shop_id,m.reference_id order_id,m.order_item_id,
    count(DISTINCT j.id)::bigint journal_count,
    coalesce(sum(l.debit),0)::numeric(24,6) journal_debit,
    coalesce(sum(l.credit),0)::numeric(24,6) journal_credit
  FROM private.inventory_movements m
  LEFT JOIN private.finance_journal_entries j
    ON j.shop_id=m.shop_id AND j.source_type='inventory_writeoff'
    AND j.source_id=m.id AND j.status='posted'
  LEFT JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id
  WHERE m.reference_type='order_fulfillment_exception' AND m.movement_type='adjustment_out'
  GROUP BY m.shop_id,m.reference_id,m.order_item_id
)
SELECT o.shop_id,o.id order_id,o.order_reference,o.status order_status,
  oi.id order_item_id,oi.product_name_snapshot,oi.variant_name_snapshot,
  oi.quantity quantity_ordered,
  coalesce(e.dispatched_qty,0)::bigint quantity_dispatched,
  coalesce(e.damaged_qty,0)::bigint quantity_damaged,
  coalesce(e.lost_qty,0)::bigint quantity_lost,
  greatest(0,coalesce(e.dispatched_qty,0)-coalesce(e.legacy_dispatch_damaged_qty,0)-coalesce(e.legacy_dispatch_lost_qty,0))::bigint quantity_good_dispatched,
  coalesce(m.sale_commit_qty,0)::bigint sale_commit_qty,
  coalesce(m.exception_writeoff_qty,0)::bigint exception_writeoff_qty,
  coalesce(m.current_reserved_ledger_qty,0)::bigint reservation_ledger_balance,
  coalesce(c.cogs_allocated_qty,0)::bigint cogs_allocated_qty,
  coalesce(c.cogs_allocated_cost,0)::numeric(24,6) cogs_allocated_cost,
  CASE
    WHEN NOT oi.inventory_tracking_enabled_at_creation THEN 'not_tracked'
    WHEN coalesce(e.dispatched_qty,0)>oi.quantity THEN 'dispatch_over_ordered'
    WHEN coalesce(e.damaged_qty,0)+coalesce(e.lost_qty,0)>coalesce(e.dispatched_qty,0)+coalesce(m.exception_writeoff_qty,0) THEN 'exception_over_dispatch'
    WHEN coalesce(m.sale_commit_qty,0)<>greatest(0,coalesce(e.dispatched_qty,0)-coalesce(e.legacy_dispatch_damaged_qty,0)-coalesce(e.legacy_dispatch_lost_qty,0)) THEN 'sale_commit_mismatch'
    WHEN coalesce(m.exception_writeoff_qty,0)<>coalesce(e.exception_damaged_qty,0)+coalesce(e.exception_lost_qty,0) THEN 'exception_writeoff_mismatch'
    WHEN coalesce(m.current_reserved_ledger_qty,0)<0 THEN 'negative_reservation_ledger'
    WHEN o.status='completed' AND coalesce(m.current_reserved_ledger_qty,0)<>0 THEN 'completed_with_reserved_balance'
    WHEN coalesce(c.cogs_allocated_qty,0) NOT IN (0,coalesce(m.sale_commit_qty,0)) THEN 'cogs_allocation_mismatch'
    WHEN coalesce(ec.valued_qty,0)<>coalesce(m.exception_writeoff_qty,0) THEN 'exception_valuation_mismatch'
    WHEN coalesce(e.exception_damaged_qty,0)+coalesce(e.exception_lost_qty,0)>0
      AND (coalesce(ej.journal_count,0)<>coalesce(m.exception_movement_count,0)
        OR coalesce(ej.journal_debit,0)<>coalesce(ec.writeoff_cost,0)
        OR coalesce(ej.journal_credit,0)<>coalesce(ec.writeoff_cost,0)) THEN 'exception_journal_mismatch'
    ELSE 'reconciled'
  END reconciliation_status,
  coalesce(ec.valued_qty,0)::bigint exception_valued_qty,
  coalesce(ec.writeoff_cost,0)::numeric(24,6) exception_writeoff_cost,
  coalesce(m.exception_movement_count,0)::bigint exception_movement_count,
  coalesce(ej.journal_count,0)::bigint exception_journal_count,
  coalesce(ej.journal_debit,0)::numeric(24,6) exception_journal_debit,
  coalesce(ej.journal_credit,0)::numeric(24,6) exception_journal_credit
FROM public.orders o
JOIN public.order_items oi ON oi.order_id=o.id
LEFT JOIN event_totals e ON e.shop_id=o.shop_id AND e.order_id=o.id AND e.order_item_id=oi.id
LEFT JOIN movement_totals m ON m.shop_id=o.shop_id AND m.order_id=o.id AND m.order_item_id=oi.id
LEFT JOIN cost_totals c ON c.shop_id=o.shop_id AND c.order_id=o.id AND c.order_item_id=oi.id
LEFT JOIN exception_cost_totals ec ON ec.shop_id=o.shop_id AND ec.order_id=o.id AND ec.order_item_id=oi.id
LEFT JOIN exception_journal_totals ej ON ej.shop_id=o.shop_id AND ej.order_id=o.id AND ej.order_item_id=oi.id;

REVOKE ALL ON private.order_fulfillment_reconciliation FROM PUBLIC,anon,authenticated;
GRANT SELECT ON private.order_fulfillment_reconciliation TO service_role;
