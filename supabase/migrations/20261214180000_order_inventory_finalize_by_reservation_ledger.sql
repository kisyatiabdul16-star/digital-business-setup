CREATE OR REPLACE FUNCTION private.finalize_order_inventory_reservation()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_item record;
  v_balance private.inventory_balances%ROWTYPE;
  v_kind text;
  v_on_hand_delta bigint;
BEGIN
  IF OLD.status IS NOT DISTINCT FROM NEW.status THEN
    RETURN NEW;
  END IF;

  IF NEW.status NOT IN ('cancelled', 'completed') THEN
    RETURN NEW;
  END IF;

  -- Finalize the exact reservations recorded for this order, grouped by
  -- location and product. Do not re-derive a single aggregate quantity from
  -- order_items: one product can have reservations in multiple locations.
  FOR v_item IN
    SELECT
      m.shop_id,
      m.location_id,
      m.product_id,
      sum(m.delta_reserved)::bigint AS outstanding_reserved
    FROM private.inventory_movements m
    WHERE m.reference_type = 'order'
      AND m.reference_id = NEW.id
      AND m.shop_id = NEW.shop_id
      AND m.movement_type IN ('reserve', 'release', 'sale_commit')
    GROUP BY m.shop_id, m.location_id, m.product_id
    HAVING sum(m.delta_reserved) > 0
    ORDER BY m.location_id, m.product_id
  LOOP
    SELECT b.* INTO v_balance
    FROM private.inventory_balances b
    WHERE b.shop_id = v_item.shop_id
      AND b.location_id = v_item.location_id
      AND b.product_id = v_item.product_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Reserved inventory balance missing for order %', NEW.id;
    END IF;

    IF v_balance.reserved < v_item.outstanding_reserved
       OR v_balance.on_hand < v_item.outstanding_reserved THEN
      RAISE EXCEPTION 'Reserved inventory is inconsistent for order %', NEW.id;
    END IF;

    IF NEW.status = 'cancelled' THEN
      v_kind := 'release';
      v_on_hand_delta := 0;
    ELSE
      v_kind := 'sale_commit';
      v_on_hand_delta := -v_item.outstanding_reserved;
    END IF;

    UPDATE private.inventory_balances
    SET reserved = reserved - v_item.outstanding_reserved,
        on_hand = on_hand + v_on_hand_delta,
        updated_at = now()
    WHERE id = v_balance.id;

    INSERT INTO private.inventory_movements(
      shop_id,
      location_id,
      product_id,
      movement_type,
      quantity,
      delta_on_hand,
      delta_reserved,
      reference_type,
      reference_id,
      request_id,
      note
    )
    VALUES (
      v_item.shop_id,
      v_item.location_id,
      v_item.product_id,
      v_kind,
      v_item.outstanding_reserved,
      v_on_hand_delta,
      -v_item.outstanding_reserved,
      'order',
      NEW.id,
      gen_random_uuid(),
      CASE
        WHEN NEW.status = 'cancelled'
          THEN 'Outstanding order reservation released after cancellation'
        ELSE 'Outstanding order reservation committed after completion'
      END
    );
  END LOOP;

  RETURN NEW;
END;
$function$;
