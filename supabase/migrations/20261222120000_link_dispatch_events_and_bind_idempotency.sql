-- Link every new good-unit dispatch movement to its immutable item event.
-- This is a forward-only migration. CI applies it only to the disposable schema clone;
-- production rollout requires a separate explicit approval.

ALTER TABLE private.order_fulfillment_item_events
  ADD COLUMN request_payload jsonb;

ALTER TABLE private.order_fulfillment_item_events
  ADD CONSTRAINT order_fulfillment_item_events_event_scope_key
  UNIQUE (id, shop_id, order_id, order_item_id);

ALTER TABLE private.inventory_movements
  ADD COLUMN fulfillment_event_id uuid;

ALTER TABLE private.inventory_movements
  ADD CONSTRAINT inventory_movements_fulfillment_event_scope_fkey
  FOREIGN KEY (fulfillment_event_id, shop_id, reference_id, order_item_id)
  REFERENCES private.order_fulfillment_item_events (id, shop_id, order_id, order_item_id)
  ON DELETE RESTRICT;

ALTER TABLE private.inventory_movements
  ADD CONSTRAINT inventory_movements_fulfillment_event_shape_check
  CHECK (
    fulfillment_event_id IS NULL
    OR (
      reference_id IS NOT NULL
      AND order_item_id IS NOT NULL
      AND (
        (movement_type = 'sale_commit'
          AND reference_type = 'order'
          AND delta_on_hand = -quantity
          AND delta_reserved = -quantity)
        OR
        (movement_type = 'release'
          AND reference_type = 'order'
          AND delta_on_hand = 0
          AND delta_reserved = -quantity)
        OR
        (movement_type = 'adjustment_out'
          AND reference_type = 'order_fulfillment_exception'
          AND delta_on_hand = -quantity
          AND delta_reserved = 0)
      )
    )
  );

CREATE INDEX inventory_movements_fulfillment_event_idx
  ON private.inventory_movements (fulfillment_event_id)
  WHERE fulfillment_event_id IS NOT NULL;

-- Keep the legacy full-order allocator for historical/unlinked movements only.
DROP TRIGGER inventory_movements_capture_sale_cost_allocations
  ON private.inventory_movements;

CREATE CONSTRAINT TRIGGER inventory_movements_capture_sale_cost_allocations
  AFTER INSERT ON private.inventory_movements
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  WHEN (NEW.fulfillment_event_id IS NULL)
  EXECUTE FUNCTION private.capture_inventory_sale_cost_allocations();

CREATE OR REPLACE FUNCTION public.seller_record_order_fulfillment_dispatch(
  p_order_id uuid,
  p_request_id uuid,
  p_items jsonb,
  p_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_item jsonb;
  v_order_item_id uuid;
  v_qty bigint;
  v_damaged bigint;
  v_lost bigint;
  v_good bigint;
  v_exception_qty bigint;
  v_good_remaining bigint;
  v_exception_remaining bigint;
  v_location_count bigint;
  v_sale_take bigint;
  v_already_dispatched bigint;
  v_reserved bigint;
  v_remaining bigint;
  v_take bigint;
  v_balance record;
  v_applied bigint := 0;
  v_result jsonb := '[]'::jsonb;
  v_existing jsonb;
  v_existing_payload jsonb;
  v_payload jsonb;
  v_existing_count bigint;
  v_existing_payload_count bigint;
  v_existing_note_count bigint;
  v_item_qty bigint;
  v_event_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF p_order_id IS NULL OR p_request_id IS NULL OR p_items IS NULL
     OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION 'Order, request id and non-empty item array are required';
  END IF;

  IF EXISTS (
    SELECT 1 FROM jsonb_array_elements(p_items) x(value)
    WHERE jsonb_typeof(x.value) <> 'object'
  ) THEN
    RAISE EXCEPTION 'Each dispatch item must be an object';
  END IF;

  IF (SELECT count(*) FROM jsonb_array_elements(p_items))
     <> (SELECT count(DISTINCT (value->>'order_item_id')::uuid) FROM jsonb_array_elements(p_items)) THEN
    RAISE EXCEPTION 'Duplicate or missing order_item_id in one dispatch request';
  END IF;

  -- Validate and canonicalize the request before checking idempotency.
  IF EXISTS (
    SELECT 1
    FROM jsonb_array_elements(p_items) x(value)
    WHERE nullif(x.value->>'order_item_id','') IS NULL
       OR nullif(x.value->>'quantity_dispatched','') IS NULL
       OR (x.value->>'quantity_dispatched') !~ '^[0-9]+$'
       OR coalesce(x.value->>'quantity_damaged','0') !~ '^[0-9]+$'
       OR coalesce(x.value->>'quantity_lost','0') !~ '^[0-9]+$'
  ) THEN
    RAISE EXCEPTION 'Invalid fulfillment quantities';
  END IF;

  v_payload := jsonb_build_object(
    'order_id', p_order_id,
    'items', (
      SELECT coalesce(
        jsonb_agg(
          jsonb_build_object(
            'order_item_id', (x.value->>'order_item_id')::uuid,
            'quantity_dispatched', (x.value->>'quantity_dispatched')::bigint,
            'quantity_damaged', coalesce((x.value->>'quantity_damaged')::bigint,0),
            'quantity_lost', coalesce((x.value->>'quantity_lost')::bigint,0)
          ) ORDER BY (x.value->>'order_item_id')::uuid
        ),
        '[]'::jsonb
      )
      FROM jsonb_array_elements(p_items) x(value)
    ),
    'note', nullif(btrim(p_note),'')
  );

  SELECT o.shop_id
  INTO v_shop_id
  FROM public.orders o
  JOIN public.shops s ON s.id=o.shop_id
  WHERE o.id=p_order_id AND s.owner_id=auth.uid()
  FOR UPDATE OF o;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order not found or access denied';
  END IF;

  SELECT count(*) INTO v_existing_count
  FROM private.order_fulfillment_item_events e
  WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id
    AND e.request_id=p_request_id;

  IF v_existing_count > 0 THEN
    IF EXISTS (
      SELECT 1 FROM private.order_fulfillment_item_events e
      WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id
        AND e.request_id=p_request_id AND e.event_type <> 'dispatch'
    ) THEN
      RAISE EXCEPTION USING
        ERRCODE='23505',
        MESSAGE='Dispatch request_id is already used by a different fulfillment event';
    END IF;

    SELECT count(DISTINCT e.request_payload::text),
           count(e.request_payload)
    INTO v_existing_payload_count,v_existing_count
    FROM private.order_fulfillment_item_events e
    WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id
      AND e.request_id=p_request_id AND e.event_type='dispatch';

    IF v_existing_payload_count > 1 THEN
      RAISE EXCEPTION 'Stored dispatch request payload is inconsistent';
    END IF;

    IF v_existing_count = (
      SELECT count(*) FROM private.order_fulfillment_item_events e
      WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id
        AND e.request_id=p_request_id AND e.event_type='dispatch'
    ) AND v_existing_payload_count = 1 THEN
      SELECT e.request_payload INTO v_existing_payload
      FROM private.order_fulfillment_item_events e
      WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id
        AND e.request_id=p_request_id AND e.event_type='dispatch'
      LIMIT 1;
    ELSE
      -- Legacy events predate request_payload. Reconstruct their canonical payload
      -- from the immutable item-event rows; inconsistent historical notes fail closed.
      SELECT count(DISTINCT coalesce(e.note,'')) INTO v_existing_note_count
      FROM private.order_fulfillment_item_events e
      WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id
        AND e.request_id=p_request_id AND e.event_type='dispatch';

      IF v_existing_note_count > 1 THEN
        RAISE EXCEPTION 'Legacy dispatch request has inconsistent notes; manual reconciliation required';
      END IF;

      SELECT jsonb_build_object(
        'order_id',p_order_id,
        'items',coalesce(
          jsonb_agg(
            jsonb_build_object(
              'order_item_id',e.order_item_id,
              'quantity_dispatched',e.quantity_dispatched,
              'quantity_damaged',e.quantity_damaged,
              'quantity_lost',e.quantity_lost
            ) ORDER BY e.order_item_id
          ),
          '[]'::jsonb
        ),
        'note',nullif(btrim(min(e.note)),'')
      )
      INTO v_existing_payload
      FROM private.order_fulfillment_item_events e
      WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id
        AND e.request_id=p_request_id AND e.event_type='dispatch';
    END IF;

    IF v_existing_payload IS DISTINCT FROM v_payload THEN
      RAISE EXCEPTION USING
        ERRCODE='23505',
        MESSAGE='Dispatch request_id already applied with a different payload';
    END IF;

    SELECT jsonb_agg(
      jsonb_build_object(
        'order_item_id',e.order_item_id,
        'quantity_dispatched',e.quantity_dispatched,
        'quantity_damaged',e.quantity_damaged,
        'quantity_lost',e.quantity_lost
      ) ORDER BY e.order_item_id
    )
    INTO v_existing
    FROM private.order_fulfillment_item_events e
    WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id
      AND e.request_id=p_request_id AND e.event_type='dispatch';

    RETURN jsonb_build_object(
      'status','already_applied',
      'items',coalesce(v_existing,'[]'::jsonb)
    );
  END IF;

  IF (SELECT status FROM public.orders WHERE id=p_order_id) <> 'confirmed' THEN
    RAISE EXCEPTION 'Only confirmed orders can be dispatched in parts';
  END IF;

  FOR v_item IN SELECT value FROM jsonb_array_elements(p_items) LOOP
    v_order_item_id := (v_item->>'order_item_id')::uuid;
    v_qty := (v_item->>'quantity_dispatched')::bigint;
    v_damaged := coalesce((v_item->>'quantity_damaged')::bigint,0);
    v_lost := coalesce((v_item->>'quantity_lost')::bigint,0);

    IF v_order_item_id IS NULL OR v_qty IS NULL OR v_qty<=0
       OR v_damaged<0 OR v_lost<0 OR v_damaged+v_lost>v_qty THEN
      RAISE EXCEPTION 'Invalid fulfillment quantities';
    END IF;

    SELECT oi.quantity
    INTO v_item_qty
    FROM public.order_items oi
    WHERE oi.id=v_order_item_id
      AND oi.order_id=p_order_id
      AND oi.inventory_tracking_enabled_at_creation=true
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Tracked order item not found';
    END IF;

    v_exception_qty := v_damaged+v_lost;
    v_good := v_qty-v_exception_qty;

    -- Aggregate damaged/lost quantities can only be attributed safely when
    -- the outstanding reservation is in one location. Multi-location exception
    -- dispatch must wait for the explicit per-location payload extension.
    IF v_exception_qty>0 THEN
      SELECT count(*) INTO v_location_count
      FROM (
        SELECT m.location_id,m.product_id,m.variant_id
        FROM private.inventory_movements m
        WHERE m.shop_id=v_shop_id
          AND m.reference_type='order'
          AND m.reference_id=p_order_id
          AND m.order_item_id=v_order_item_id
          AND m.movement_type IN ('reserve','release','sale_commit')
        GROUP BY m.location_id,m.product_id,m.variant_id
        HAVING sum(m.delta_reserved)>0
      ) outstanding_locations;

      IF v_location_count<>1 THEN
        RAISE EXCEPTION 'Damaged/lost dispatch across multiple locations requires explicit per-location attribution';
      END IF;
    END IF;

    SELECT coalesce(sum(e.quantity_dispatched),0)::bigint
    INTO v_already_dispatched
    FROM private.order_fulfillment_item_events e
    WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id
      AND e.order_item_id=v_order_item_id;

    IF v_already_dispatched+v_qty>v_item_qty THEN
      RAISE EXCEPTION 'Dispatch exceeds ordered quantity';
    END IF;

    SELECT coalesce(sum(m.delta_reserved),0)::bigint
    INTO v_reserved
    FROM private.inventory_movements m
    WHERE m.shop_id=v_shop_id
      AND m.reference_type='order'
      AND m.reference_id=p_order_id
      AND m.order_item_id=v_order_item_id
      AND m.movement_type IN ('reserve','release','sale_commit');

    IF v_qty>v_reserved THEN
      RAISE EXCEPTION 'Dispatch quantity exceeds outstanding reservation';
    END IF;

    -- Create the immutable event first. Its ID is the explicit parent identity
    -- for every location-level sale_commit movement created below.
    INSERT INTO private.order_fulfillment_item_events(
      shop_id,order_id,order_item_id,request_id,event_type,
      quantity_dispatched,quantity_damaged,quantity_lost,note,actor_user_id,
      request_payload
    ) VALUES (
      v_shop_id,p_order_id,v_order_item_id,p_request_id,'dispatch',
      v_qty,v_damaged,v_lost,nullif(btrim(p_note),''),auth.uid(),v_payload
    )
    RETURNING id INTO v_event_id;

    v_remaining := v_qty;
    v_good_remaining := v_good;
    v_exception_remaining := v_exception_qty;

    FOR v_balance IN
      SELECT m.location_id,m.product_id,m.variant_id,
             sum(m.delta_reserved)::bigint outstanding
      FROM private.inventory_movements m
      WHERE m.shop_id=v_shop_id
        AND m.reference_type='order'
        AND m.reference_id=p_order_id
        AND m.order_item_id=v_order_item_id
        AND m.movement_type IN ('reserve','release','sale_commit')
      GROUP BY m.location_id,m.product_id,m.variant_id
      HAVING sum(m.delta_reserved)>0
      ORDER BY m.location_id,m.product_id,m.variant_id NULLS FIRST
    LOOP
      EXIT WHEN v_remaining=0;
      v_take := least(v_remaining,v_balance.outstanding);

      IF v_balance.variant_id IS NOT NULL THEN
        UPDATE private.inventory_variant_balances
        SET on_hand=on_hand-v_take,
            reserved=reserved-v_take,
            updated_at=now()
        WHERE shop_id=v_shop_id
          AND location_id=v_balance.location_id
          AND product_id=v_balance.product_id
          AND variant_id=v_balance.variant_id
          AND on_hand>=v_take AND reserved>=v_take;
      ELSE
        UPDATE private.inventory_balances
        SET on_hand=on_hand-v_take,
            reserved=reserved-v_take,
            updated_at=now()
        WHERE shop_id=v_shop_id
          AND location_id=v_balance.location_id
          AND product_id=v_balance.product_id
          AND on_hand>=v_take AND reserved>=v_take;
      END IF;

      IF NOT FOUND THEN
        RAISE EXCEPTION 'Inventory balance does not cover reserved dispatch quantity';
      END IF;

      v_sale_take := least(v_good_remaining,v_take);

      IF v_sale_take>0 THEN
        INSERT INTO private.inventory_movements(
          shop_id,location_id,product_id,variant_id,movement_type,quantity,
          delta_on_hand,delta_reserved,reference_type,reference_id,request_id,
          note,order_item_id,fulfillment_event_id,actor_user_id
        ) VALUES (
          v_shop_id,v_balance.location_id,v_balance.product_id,v_balance.variant_id,
          'sale_commit',v_sale_take,-v_sale_take,-v_sale_take,'order',p_order_id,gen_random_uuid(),
          'Good-unit partial fulfillment dispatch commit',v_order_item_id,v_event_id,auth.uid()
        );
      END IF;

      IF v_exception_remaining>0 THEN
        v_take := least(v_exception_remaining,v_take-v_sale_take);

        IF v_take>0 THEN
          INSERT INTO private.inventory_movements(
            shop_id,location_id,product_id,variant_id,movement_type,quantity,
            delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
            order_item_id,request_id,actor_user_id,note,fulfillment_event_id
          ) VALUES (
            v_shop_id,v_balance.location_id,v_balance.product_id,v_balance.variant_id,
            'release',v_take,0,-v_take,0,'order',p_order_id,v_order_item_id,
            gen_random_uuid(),auth.uid(),
            left('Damaged/lost dispatch reservation release. '||coalesce(p_note,''),500),
            v_event_id
          );

          INSERT INTO private.inventory_movements(
            shop_id,location_id,product_id,variant_id,movement_type,quantity,
            delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
            order_item_id,request_id,actor_user_id,note,fulfillment_event_id
          ) VALUES (
            v_shop_id,v_balance.location_id,v_balance.product_id,v_balance.variant_id,
            'adjustment_out',v_take,-v_take,0,0,'order_fulfillment_exception',p_order_id,
            v_order_item_id,gen_random_uuid(),auth.uid(),
            left('Damaged/lost dispatch writeoff. '||coalesce(p_note,''),500),
            v_event_id
          );

          v_exception_remaining := v_exception_remaining-v_take;
        END IF;
      END IF;

      v_good_remaining := v_good_remaining-v_sale_take;
      v_remaining := v_remaining-(v_sale_take+least(v_exception_remaining+v_take,v_take-v_sale_take));
    END LOOP;

    IF v_remaining<>0 OR v_good_remaining<>0 OR v_exception_remaining<>0 THEN
      RAISE EXCEPTION 'Reservation allocation is incomplete';
    END IF;

    v_applied := v_applied+v_qty;
    v_result := v_result||jsonb_build_array(jsonb_build_object(
      'order_item_id',v_order_item_id,
      'quantity_dispatched',v_qty,
      'quantity_damaged',0,
      'quantity_lost',0,
      'remaining_to_dispatch',v_item_qty-v_already_dispatched-v_qty
    ));
  END LOOP;

  -- Ensure the existing FIFO writeoff trigger has posted all damaged/lost
  -- valuation journals before the deferred event-level COGS verifier executes.
  IF EXISTS (
    SELECT 1 FROM private.order_fulfillment_item_events e
    WHERE e.shop_id=v_shop_id AND e.order_id=p_order_id
      AND e.request_id=p_request_id
      AND (e.quantity_damaged+e.quantity_lost)>0
  ) THEN
    SET CONSTRAINTS private.inventory_cost_events_post_adjustment_writeoff_journal IMMEDIATE;
    SET CONSTRAINTS private.inventory_cost_events_post_adjustment_writeoff_journal DEFERRED;
  END IF;

  RETURN jsonb_build_object(
    'status','applied',
    'order_id',p_order_id,
    'quantity_committed',v_applied,
    'items',v_result,
    'note','Stock committed for dispatched quantities only; no customer sale payment handled.'
  );
END;
$function$;
