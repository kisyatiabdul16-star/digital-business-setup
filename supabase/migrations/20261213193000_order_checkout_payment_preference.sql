ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS checkout_payment_preference text;

ALTER TABLE public.orders
  ADD CONSTRAINT orders_checkout_payment_preference_check
  CHECK (checkout_payment_preference IS NULL OR checkout_payment_preference IN ('mobile_money_prompt','cash_on_delivery'));

CREATE OR REPLACE FUNCTION public.whatsapp_complete_checkout_flow(
  p_phone_number_id text,
  p_sender_hash text,
  p_flow_token text,
  p_customer_name text,
  p_delivery_area text,
  p_delivery_address text,
  p_delivery_note text,
  p_payment_preference text
) RETURNS TABLE(order_id uuid, order_reference text, payment_preference text, payment_status text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_session private.whatsapp_checkout_flow_sessions%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_delivery_note text;
BEGIN
  IF p_phone_number_id IS NULL OR p_sender_hash IS NULL OR p_flow_token IS NULL
     OR pg_catalog.length(p_flow_token) NOT BETWEEN 32 AND 100
     OR p_customer_name IS NULL OR pg_catalog.length(pg_catalog.btrim(p_customer_name)) NOT BETWEEN 2 AND 100
     OR p_delivery_area IS NULL OR pg_catalog.length(pg_catalog.btrim(p_delivery_area)) NOT BETWEEN 2 AND 120
     OR p_delivery_address IS NULL OR pg_catalog.length(pg_catalog.btrim(p_delivery_address)) NOT BETWEEN 3 AND 300
     OR (p_delivery_note IS NOT NULL AND pg_catalog.length(p_delivery_note) > 150)
     OR p_payment_preference NOT IN ('mobile_money_prompt','cash_on_delivery') THEN
    RAISE EXCEPTION 'Invalid checkout Flow response';
  END IF;

  SELECT s.* INTO v_session
  FROM private.whatsapp_checkout_flow_sessions s
  WHERE s.flow_token = p_flow_token
  FOR UPDATE;
  IF NOT FOUND OR v_session.status <> 'pending' OR v_session.expires_at <= now()
     OR v_session.phone_number_id <> p_phone_number_id OR v_session.sender_hash <> p_sender_hash THEN
    RAISE EXCEPTION 'Checkout Flow session is invalid, expired or already used';
  END IF;

  SELECT o.* INTO v_order
  FROM public.orders o
  WHERE o.id = v_session.order_id AND o.shop_id = v_session.shop_id
  FOR UPDATE;
  IF NOT FOUND OR v_order.status NOT IN ('pending','confirmed') THEN
    RAISE EXCEPTION 'Order cannot be updated from this checkout';
  END IF;

  v_delivery_note := 'Eneo: ' || pg_catalog.btrim(p_delivery_area) ||
    E'\nAnwani: ' || pg_catalog.btrim(p_delivery_address) ||
    CASE WHEN p_delivery_note IS NOT NULL AND pg_catalog.length(pg_catalog.btrim(p_delivery_note)) > 0
      THEN E'\nMaelekezo: ' || pg_catalog.btrim(p_delivery_note) ELSE '' END;
  v_delivery_note := pg_catalog.left(v_delivery_note, 500);

  UPDATE public.orders
  SET customer_name = pg_catalog.btrim(p_customer_name),
      delivery_note = v_delivery_note,
      checkout_payment_preference = p_payment_preference,
      payment_method = CASE WHEN p_payment_preference = 'cash_on_delivery'
        THEN 'cash_on_delivery' ELSE payment_method END
  WHERE id = v_order.id;

  UPDATE private.whatsapp_checkout_flow_sessions
  SET status = 'completed', payment_preference = p_payment_preference, completed_at = now()
  WHERE id = v_session.id;

  RETURN QUERY SELECT v_order.id, v_order.order_reference, p_payment_preference,
    CASE WHEN p_payment_preference = 'cash_on_delivery' THEN v_order.payment_status ELSE 'unpaid' END;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_complete_checkout_flow(text,text,text,text,text,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_complete_checkout_flow(text,text,text,text,text,text,text,text) TO service_role;
