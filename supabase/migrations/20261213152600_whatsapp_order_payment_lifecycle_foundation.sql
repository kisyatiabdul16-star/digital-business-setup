-- WhatsApp payment lifecycle foundation.
-- Live provider collection remains gated until credentials and signed callbacks are configured.

ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS payment_status text NOT NULL DEFAULT 'unpaid',
  ADD COLUMN IF NOT EXISTS payment_method text,
  ADD COLUMN IF NOT EXISTS paid_at timestamptz;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname='orders_payment_status_check') THEN
    ALTER TABLE public.orders ADD CONSTRAINT orders_payment_status_check
      CHECK (payment_status IN ('unpaid','pending','paid','failed','refunded'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname='orders_payment_method_check') THEN
    ALTER TABLE public.orders ADD CONSTRAINT orders_payment_method_check
      CHECK (payment_method IS NULL OR payment_method IN ('cash_on_delivery','azam_pay','manual_mobile_money'));
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS private.order_payment_intents (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE CASCADE,
  request_id uuid NOT NULL,
  method text NOT NULL CHECK (method IN ('cash_on_delivery','azam_pay','manual_mobile_money')),
  provider text NOT NULL CHECK (provider IN ('none','azampay','manual')),
  amount numeric(14,2) NOT NULL CHECK (amount > 0),
  currency text NOT NULL CHECK (currency IN ('TZS','USD')),
  payer_phone text,
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','processing','verified','failed','cancelled','refunded')),
  external_reference text NOT NULL UNIQUE,
  provider_transaction_id text,
  failure_code text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  verified_at timestamptz,
  UNIQUE(order_id,request_id)
);
CREATE UNIQUE INDEX IF NOT EXISTS order_payment_one_verified_per_order_idx
  ON private.order_payment_intents(order_id) WHERE status='verified';
CREATE INDEX IF NOT EXISTS order_payment_shop_created_idx
  ON private.order_payment_intents(shop_id,created_at DESC);
CREATE INDEX IF NOT EXISTS order_payment_provider_ref_idx
  ON private.order_payment_intents(provider,provider_transaction_id)
  WHERE provider_transaction_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS private.order_payment_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_intent_id uuid NOT NULL REFERENCES private.order_payment_intents(id) ON DELETE CASCADE,
  event_type text NOT NULL CHECK (event_type IN ('created','processing','verified','failed','cancelled','refunded','provider_callback_rejected')),
  event_source text NOT NULL CHECK (event_source IN ('whatsapp','provider','merchant','system')),
  event_reference text,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE private.order_payment_intents ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.order_payment_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.order_payment_intents,private.order_payment_events FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION private.reject_payment_event_mutation()
RETURNS trigger LANGUAGE plpgsql SET search_path='' AS $$
BEGIN RAISE EXCEPTION 'Payment events are append-only'; END $$;
DROP TRIGGER IF EXISTS order_payment_events_no_mutation ON private.order_payment_events;
CREATE TRIGGER order_payment_events_no_mutation
BEFORE UPDATE OR DELETE OR TRUNCATE ON private.order_payment_events
FOR EACH STATEMENT EXECUTE FUNCTION private.reject_payment_event_mutation();

CREATE OR REPLACE FUNCTION public.whatsapp_create_order_payment_intent(
  p_phone_number_id text,p_customer_phone text,p_order_reference text,
  p_request_id uuid,p_method text,p_payer_phone text DEFAULT NULL
)
RETURNS TABLE(payment_intent_id uuid,external_reference text,amount numeric,currency text,payment_status text)
LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_shop_id uuid; v_order public.orders%ROWTYPE; v_intent private.order_payment_intents%ROWTYPE; v_provider text;
BEGIN
  IF p_phone_number_id IS NULL OR pg_catalog.length(p_phone_number_id) NOT BETWEEN 5 AND 40
     OR p_customer_phone IS NULL OR p_customer_phone !~ '^[0-9]{8,15}$'
     OR p_order_reference IS NULL OR pg_catalog.length(p_order_reference)>64
     OR p_request_id IS NULL OR p_method NOT IN ('cash_on_delivery','azam_pay','manual_mobile_money') THEN
    RAISE EXCEPTION 'Invalid payment request';
  END IF;
  SELECT c.shop_id INTO v_shop_id FROM private.whatsapp_shop_connections c
  WHERE c.phone_number_id=p_phone_number_id AND c.connection_status='active' LIMIT 1;
  IF v_shop_id IS NULL THEN RAISE EXCEPTION 'WhatsApp shop connection unavailable'; END IF;
  SELECT o.* INTO v_order FROM public.orders o
  WHERE o.shop_id=v_shop_id AND o.order_reference=p_order_reference
    AND pg_catalog.regexp_replace(o.customer_phone,'[^0-9]','','g')=p_customer_phone FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found for this WhatsApp customer'; END IF;
  IF v_order.status NOT IN ('pending','confirmed') THEN RAISE EXCEPTION 'Order cannot accept payment in its current status'; END IF;
  IF v_order.payment_status='paid' THEN RAISE EXCEPTION 'Order already paid'; END IF;
  SELECT pi.* INTO v_intent FROM private.order_payment_intents pi
  WHERE pi.order_id=v_order.id AND pi.request_id=p_request_id;
  IF FOUND THEN
    RETURN QUERY SELECT v_intent.id,v_intent.external_reference,v_intent.amount,v_intent.currency,v_intent.status; RETURN;
  END IF;
  v_provider:=CASE WHEN p_method='azam_pay' THEN 'azampay' WHEN p_method='manual_mobile_money' THEN 'manual' ELSE 'none' END;
  IF p_method='azam_pay' THEN RAISE EXCEPTION 'AzamPay credentials and merchant onboarding are not configured'; END IF;
  IF p_method='manual_mobile_money' AND (p_payer_phone IS NULL OR p_payer_phone !~ '^[0-9]{8,15}$') THEN
    RAISE EXCEPTION 'A valid payer phone number is required';
  END IF;
  INSERT INTO private.order_payment_intents(shop_id,order_id,request_id,method,provider,amount,currency,payer_phone,status,external_reference)
  VALUES(v_shop_id,v_order.id,p_request_id,p_method,v_provider,v_order.total_amount,v_order.currency,p_payer_phone,
    'pending','KDP-'||pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(gen_random_uuid()::text,'-',''),1,20)))
  RETURNING * INTO v_intent;
  UPDATE public.orders SET payment_status='pending',payment_method=p_method WHERE id=v_order.id;
  INSERT INTO private.order_payment_events(payment_intent_id,event_type,event_source,metadata)
  VALUES(v_intent.id,'created','whatsapp',jsonb_build_object('method',p_method));
  RETURN QUERY SELECT v_intent.id,v_intent.external_reference,v_intent.amount,v_intent.currency,v_intent.status;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_record_order_payment_result(
  p_external_reference text,p_result text,p_provider_transaction_id text DEFAULT NULL,
  p_amount numeric DEFAULT NULL,p_currency text DEFAULT NULL,p_failure_code text DEFAULT NULL
)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_intent private.order_payment_intents%ROWTYPE;
BEGIN
  IF p_external_reference IS NULL OR p_result NOT IN ('verified','failed','cancelled','refunded') THEN
    RAISE EXCEPTION 'Invalid payment result';
  END IF;
  SELECT * INTO v_intent FROM private.order_payment_intents WHERE external_reference=p_external_reference FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Payment intent not found'; END IF;
  IF p_result='verified' THEN
    IF p_amount IS DISTINCT FROM v_intent.amount OR p_currency IS DISTINCT FROM v_intent.currency
       OR p_provider_transaction_id IS NULL OR pg_catalog.length(p_provider_transaction_id) NOT BETWEEN 1 AND 150 THEN
      INSERT INTO private.order_payment_events(payment_intent_id,event_type,event_source,event_reference,metadata)
      VALUES(v_intent.id,'provider_callback_rejected','provider',p_provider_transaction_id,
        jsonb_build_object('reason','amount_currency_or_reference_mismatch'));
      RETURN false;
    END IF;
    IF v_intent.status='verified' THEN RETURN true; END IF;
    UPDATE private.order_payment_intents SET status='verified',provider_transaction_id=p_provider_transaction_id,verified_at=now(),updated_at=now()
    WHERE id=v_intent.id;
    UPDATE public.orders SET payment_status='paid',paid_at=now() WHERE id=v_intent.order_id;
    INSERT INTO private.order_payment_events(payment_intent_id,event_type,event_source,event_reference)
    VALUES(v_intent.id,'verified','provider',p_provider_transaction_id);
    RETURN true;
  END IF;
  IF v_intent.status='verified' AND p_result<>'refunded' THEN RAISE EXCEPTION 'Verified payment cannot be downgraded'; END IF;
  UPDATE private.order_payment_intents SET status=p_result,failure_code=left(COALESCE(p_failure_code,''),100),updated_at=now()
  WHERE id=v_intent.id;
  UPDATE public.orders SET payment_status=CASE WHEN p_result='refunded' THEN 'refunded' ELSE p_result END WHERE id=v_intent.order_id;
  INSERT INTO private.order_payment_events(payment_intent_id,event_type,event_source,event_reference,metadata)
  VALUES(v_intent.id,p_result,'provider',p_provider_transaction_id,jsonb_build_object('failure_code',left(COALESCE(p_failure_code,''),100)));
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_create_order_payment_intent(text,text,text,uuid,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_record_order_payment_result(text,text,text,numeric,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_order_payment_intent(text,text,text,uuid,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_record_order_payment_result(text,text,text,numeric,text,text) TO service_role;
