-- Prevent multiple simultaneous payment attempts for one order.
-- Reusing an idempotency key with altered payment details is rejected.

CREATE UNIQUE INDEX IF NOT EXISTS order_payment_one_active_per_order_idx
ON private.order_payment_intents(order_id)
WHERE status IN ('pending','processing','verified');

CREATE OR REPLACE FUNCTION public.whatsapp_create_order_payment_intent(
  p_phone_number_id text,
  p_customer_phone text,
  p_order_reference text,
  p_request_id uuid,
  p_method text,
  p_payer_phone text DEFAULT NULL
)
RETURNS TABLE(
  payment_intent_id uuid,
  external_reference text,
  amount numeric,
  currency text,
  payment_status text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_order public.orders%ROWTYPE;
  v_intent private.order_payment_intents%ROWTYPE;
  v_provider text;
BEGIN
  IF p_phone_number_id IS NULL OR pg_catalog.length(p_phone_number_id) NOT BETWEEN 5 AND 40
     OR p_customer_phone IS NULL OR p_customer_phone !~ '^[0-9]{8,15}$'
     OR p_order_reference IS NULL OR pg_catalog.length(p_order_reference)>64
     OR p_request_id IS NULL
     OR p_method NOT IN ('cash_on_delivery','azam_pay','manual_mobile_money') THEN
    RAISE EXCEPTION 'Invalid payment request';
  END IF;

  SELECT c.shop_id INTO v_shop_id
  FROM private.whatsapp_shop_connections c
  WHERE c.phone_number_id=p_phone_number_id AND c.connection_status='active'
  LIMIT 1;
  IF v_shop_id IS NULL THEN RAISE EXCEPTION 'WhatsApp shop connection unavailable'; END IF;

  SELECT o.* INTO v_order
  FROM public.orders o
  WHERE o.shop_id=v_shop_id
    AND o.order_reference=p_order_reference
    AND pg_catalog.regexp_replace(o.customer_phone,'[^0-9]','','g')=p_customer_phone
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found for this WhatsApp customer'; END IF;
  IF v_order.status NOT IN ('pending','confirmed') THEN RAISE EXCEPTION 'Order cannot accept payment in its current status'; END IF;
  IF v_order.payment_status='paid' THEN RAISE EXCEPTION 'Order already paid'; END IF;

  SELECT pi.* INTO v_intent FROM private.order_payment_intents pi
  WHERE pi.order_id=v_order.id AND pi.request_id=p_request_id;
  IF FOUND THEN
    IF v_intent.method IS DISTINCT FROM p_method
       OR v_intent.payer_phone IS DISTINCT FROM p_payer_phone THEN
      RAISE EXCEPTION 'Payment request ID was already used with different details';
    END IF;
    RETURN QUERY SELECT v_intent.id,v_intent.external_reference,v_intent.amount,v_intent.currency,v_intent.status;
    RETURN;
  END IF;

  IF EXISTS (
    SELECT 1 FROM private.order_payment_intents pi
    WHERE pi.order_id=v_order.id AND pi.status IN ('pending','processing','verified')
  ) THEN
    RAISE EXCEPTION 'Another active payment intent already exists for this order';
  END IF;

  v_provider := CASE WHEN p_method='azam_pay' THEN 'azampay'
                    WHEN p_method='manual_mobile_money' THEN 'manual' ELSE 'none' END;

  IF p_method='azam_pay' THEN
    RAISE EXCEPTION 'AzamPay credentials and merchant onboarding are not configured';
  END IF;

  IF p_method='manual_mobile_money' AND
     (p_payer_phone IS NULL OR p_payer_phone !~ '^[0-9]{8,15}$') THEN
    RAISE EXCEPTION 'A valid payer phone number is required';
  END IF;

  INSERT INTO private.order_payment_intents(
    shop_id,order_id,request_id,method,provider,amount,currency,payer_phone,status,external_reference
  ) VALUES (
    v_shop_id,v_order.id,p_request_id,p_method,v_provider,v_order.total_amount,v_order.currency,
    p_payer_phone,'pending','KDP-'||pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(gen_random_uuid()::text,'-',''),1,20))
  ) RETURNING * INTO v_intent;

  UPDATE public.orders
  SET payment_status='pending',payment_method=p_method
  WHERE id=v_order.id;

  INSERT INTO private.order_payment_events(payment_intent_id,event_type,event_source,metadata)
  VALUES(v_intent.id,'created','whatsapp',jsonb_build_object('method',p_method));

  RETURN QUERY SELECT v_intent.id,v_intent.external_reference,v_intent.amount,v_intent.currency,v_intent.status;
END;
$function$;
