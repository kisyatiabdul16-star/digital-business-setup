CREATE TABLE IF NOT EXISTS private.whatsapp_checkout_flow_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  flow_token text NOT NULL UNIQUE,
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE RESTRICT,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  phone_number_id text NOT NULL,
  sender_hash text NOT NULL,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','completed','expired')),
  payment_preference text CHECK (payment_preference IS NULL OR payment_preference IN ('mobile_money_prompt','cash_on_delivery')),
  created_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL DEFAULT (now() + interval '20 minutes'),
  completed_at timestamptz,
  UNIQUE (order_id, id)
);

CREATE INDEX IF NOT EXISTS whatsapp_checkout_flow_sessions_pending_idx
  ON private.whatsapp_checkout_flow_sessions (phone_number_id, sender_hash, expires_at)
  WHERE status = 'pending';

ALTER TABLE private.whatsapp_checkout_flow_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.whatsapp_checkout_flow_sessions FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_create_checkout_flow_session(
  p_phone_number_id text,
  p_sender_hash text,
  p_order_id uuid
) RETURNS TABLE(flow_token text, order_reference text, expires_at timestamptz)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_order public.orders%ROWTYPE;
  v_token text;
BEGIN
  IF p_phone_number_id IS NULL OR pg_catalog.length(p_phone_number_id) NOT BETWEEN 5 AND 40
     OR p_sender_hash IS NULL OR pg_catalog.length(p_sender_hash) <> 64
     OR p_order_id IS NULL THEN
    RAISE EXCEPTION 'Invalid checkout Flow session request';
  END IF;

  SELECT c.shop_id INTO v_shop_id
  FROM private.whatsapp_shop_connections c
  WHERE c.phone_number_id = p_phone_number_id AND c.connection_status = 'active'
  LIMIT 1;
  IF v_shop_id IS NULL THEN RAISE EXCEPTION 'WhatsApp shop connection unavailable'; END IF;

  SELECT o.* INTO v_order
  FROM public.orders o
  WHERE o.id = p_order_id AND o.shop_id = v_shop_id
  FOR UPDATE;
  IF NOT FOUND OR v_order.status NOT IN ('pending','confirmed') THEN
    RAISE EXCEPTION 'Checkout order is unavailable';
  END IF;

  UPDATE private.whatsapp_checkout_flow_sessions
  SET status = 'expired'
  WHERE order_id = p_order_id AND status = 'pending' AND expires_at <= now();

  SELECT s.flow_token INTO v_token
  FROM private.whatsapp_checkout_flow_sessions s
  WHERE s.order_id = p_order_id AND s.phone_number_id = p_phone_number_id
    AND s.sender_hash = p_sender_hash AND s.status = 'pending' AND s.expires_at > now()
  ORDER BY s.created_at DESC LIMIT 1;
  IF v_token IS NULL THEN
    v_token := pg_catalog.replace(gen_random_uuid()::text, '-', '') ||
               pg_catalog.replace(gen_random_uuid()::text, '-', '');
    INSERT INTO private.whatsapp_checkout_flow_sessions(
      flow_token, shop_id, order_id, phone_number_id, sender_hash
    ) VALUES (v_token, v_shop_id, p_order_id, p_phone_number_id, p_sender_hash);
  END IF;

  RETURN QUERY
  SELECT v_token, v_order.order_reference,
    (SELECT s.expires_at FROM private.whatsapp_checkout_flow_sessions s WHERE s.flow_token = v_token);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_complete_checkout_flow(
  p_phone_number_id text,
  p_sender_hash text,
  p_flow_token text,
  p_customer_name text,
  p_delivery_area text,
  p_delivery_address text,
  p_delivery_note text,
  p_payment_preference text
) RETURNS TABLE(order_reference text, payment_preference text, payment_status text)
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
      payment_method = CASE WHEN p_payment_preference = 'cash_on_delivery'
        THEN 'cash_on_delivery' ELSE payment_method END
  WHERE id = v_order.id;

  UPDATE private.whatsapp_checkout_flow_sessions
  SET status = 'completed', payment_preference = p_payment_preference, completed_at = now()
  WHERE id = v_session.id;

  RETURN QUERY SELECT v_order.order_reference, p_payment_preference,
    CASE WHEN p_payment_preference = 'cash_on_delivery' THEN v_order.payment_status ELSE 'unpaid' END;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_create_checkout_flow_session(text,text,uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_complete_checkout_flow(text,text,text,text,text,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_checkout_flow_session(text,text,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_complete_checkout_flow(text,text,text,text,text,text,text,text) TO service_role;
