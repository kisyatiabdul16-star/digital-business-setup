-- Allocate tracked order-item reservations across every active inventory location.
-- All writes remain inside the order_items INSERT transaction; insufficient aggregate
-- stock raises and rolls back every partial reservation and ledger movement.
CREATE OR REPLACE FUNCTION private.reserve_inventory_for_order_item()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_status text;
  v_tracking boolean;
  v_balance private.inventory_balances%ROWTYPE;
  v_remaining bigint;
  v_take bigint;
BEGIN
  IF NEW.product_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT o.shop_id, o.status
  INTO v_shop_id, v_status
  FROM public.orders o
  WHERE o.id = NEW.order_id;

  IF NOT FOUND OR v_status <> 'pending' THEN
    RETURN NEW;
  END IF;

  SELECT ps.tracking_enabled
  INTO v_tracking
  FROM private.inventory_product_settings ps
  WHERE ps.shop_id = v_shop_id
    AND ps.product_id = NEW.product_id;

  IF coalesce(v_tracking, false) = false THEN
    RETURN NEW;
  END IF;

  v_remaining := NEW.quantity::bigint;

  -- Lock eligible balances in a stable order, then reserve from each location.
  -- If aggregate stock is insufficient, the exception rolls back all updates
  -- and ledger rows performed by this trigger invocation.
  FOR v_balance IN
    SELECT b.*
    FROM private.inventory_balances b
    JOIN private.inventory_locations l
      ON l.id = b.location_id
     AND l.shop_id = b.shop_id
    WHERE b.shop_id = v_shop_id
      AND b.product_id = NEW.product_id
      AND l.is_active = true
    ORDER BY l.priority, l.created_at, b.location_id
    FOR UPDATE OF b
  LOOP
    EXIT WHEN v_remaining = 0;

    IF v_balance.available <= 0 THEN
      CONTINUE;
    END IF;

    v_take := least(v_remaining, v_balance.available);

    UPDATE private.inventory_balances
    SET reserved = reserved + v_take,
        updated_at = now()
    WHERE id = v_balance.id;

    INSERT INTO private.inventory_movements(
      shop_id, location_id, product_id, movement_type, quantity,
      delta_reserved, reference_type, reference_id, request_id, note
    )
    VALUES (
      v_shop_id, v_balance.location_id, NEW.product_id, 'reserve',
      v_take, v_take, 'order', NEW.order_id, gen_random_uuid(),
      'Automatic order reservation across active inventory locations'
    );

    v_remaining := v_remaining - v_take;
  END LOOP;

  IF v_remaining > 0 THEN
    RAISE EXCEPTION
      'Insufficient aggregate inventory for product %: % units remain unreserved',
      NEW.product_id, v_remaining;
  END IF;

  RETURN NEW;
END;
$function$;
