CREATE OR REPLACE FUNCTION public.seller_update_order_status(p_order_id uuid, p_new_status text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
    v_current_status text;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Authentication required';
    END IF;

    IF p_new_status IS NULL
       OR p_new_status NOT IN ('confirmed', 'completed', 'cancelled') THEN
        RAISE EXCEPTION 'Invalid order status';
    END IF;

    SELECT o.status
    INTO v_current_status
    FROM public.orders AS o
    INNER JOIN public.shops AS s
        ON s.id = o.shop_id
    WHERE o.id = p_order_id
      AND s.owner_id = auth.uid()
    FOR UPDATE OF o;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Order not found or access denied';
    END IF;

    -- Idempotent: requesting the current status changes nothing.
    IF v_current_status = p_new_status THEN
        RETURN true;
    END IF;

    -- Allowed transitions only.
    IF NOT (
        (v_current_status = 'pending'
            AND p_new_status IN ('confirmed', 'cancelled'))
        OR
        (v_current_status = 'confirmed'
            AND p_new_status IN ('completed', 'cancelled'))
    ) THEN
        RAISE EXCEPTION 'Order status transition not allowed';
    END IF;

    UPDATE public.orders
    SET status = p_new_status
    WHERE id = p_order_id;

    RETURN true;
END;
$function$

