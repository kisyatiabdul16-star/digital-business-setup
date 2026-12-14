CREATE TABLE private.order_payment_refunds (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  payment_intent_id uuid NOT NULL REFERENCES private.order_payment_intents(id) ON DELETE RESTRICT,
  provider text NOT NULL CHECK (provider = 'azampay'),
  provider_refund_id text NOT NULL CHECK (length(provider_refund_id) BETWEEN 1 AND 150),
  amount numeric NOT NULL CHECK (amount > 0),
  currency text NOT NULL CHECK (currency IN ('TZS','USD')),
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT order_payment_refunds_provider_refund_id_key UNIQUE (provider, provider_refund_id),
  CONSTRAINT order_payment_refunds_one_full_refund_per_intent_key UNIQUE (payment_intent_id)
);

ALTER TABLE private.order_payment_refunds ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.order_payment_refunds FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE private.order_payment_refunds TO service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_record_order_payment_result(
  p_external_reference text,
  p_result text,
  p_provider_transaction_id text DEFAULT NULL,
  p_amount numeric DEFAULT NULL,
  p_currency text DEFAULT NULL,
  p_failure_code text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_intent private.order_payment_intents%ROWTYPE;
  v_order public.orders%ROWTYPE;
  v_reason text;
  v_existing_refund private.order_payment_refunds%ROWTYPE;
BEGIN
  IF p_external_reference IS NULL
     OR pg_catalog.length(p_external_reference) NOT BETWEEN 4 AND 64
     OR p_result NOT IN ('verified','failed','cancelled','refunded') THEN
    RAISE EXCEPTION 'Invalid payment result';
  END IF;

  SELECT * INTO v_intent
  FROM private.order_payment_intents
  WHERE external_reference=p_external_reference
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Payment intent not found';
  END IF;

  IF v_intent.provider <> 'azampay' THEN
    INSERT INTO private.order_payment_events(
      payment_intent_id,event_type,event_source,event_reference,metadata
    ) VALUES (
      v_intent.id,'provider_callback_rejected','provider',p_provider_transaction_id,
      jsonb_build_object('reason','provider_not_eligible_for_automated_verification')
    );
    RETURN false;
  END IF;

  SELECT * INTO v_order
  FROM public.orders
  WHERE id=v_intent.order_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Payment order not found';
  END IF;

  IF p_result='verified' THEN
    IF p_amount IS DISTINCT FROM v_intent.amount
       OR p_currency IS DISTINCT FROM v_intent.currency
       OR p_provider_transaction_id IS NULL
       OR pg_catalog.length(p_provider_transaction_id) NOT BETWEEN 1 AND 150 THEN
      v_reason := 'amount_currency_or_reference_mismatch';
    ELSIF v_intent.status='verified' THEN
      IF v_intent.provider_transaction_id=p_provider_transaction_id
         AND v_order.payment_status='paid' THEN
        RETURN true;
      END IF;
      v_reason := 'verified_intent_replayed_with_different_transaction';
    ELSIF v_intent.status NOT IN ('pending','processing') THEN
      v_reason := 'intent_not_in_verifiable_state';
    ELSIF v_order.status NOT IN ('pending','confirmed')
       OR v_order.payment_status IN ('paid','refunded') THEN
      v_reason := 'order_not_payable';
    ELSIF EXISTS (
      SELECT 1 FROM private.order_payment_intents other
      WHERE other.order_id=v_intent.order_id
        AND other.id<>v_intent.id
        AND other.status='verified'
    ) THEN
      v_reason := 'another_payment_already_verified_for_order';
    END IF;

    IF v_reason IS NOT NULL THEN
      INSERT INTO private.order_payment_events(
        payment_intent_id,event_type,event_source,event_reference,metadata
      ) VALUES (
        v_intent.id,'provider_callback_rejected','provider',p_provider_transaction_id,
        jsonb_build_object('reason',v_reason)
      );
      RETURN false;
    END IF;

    UPDATE private.order_payment_intents
    SET status='verified',
        provider_transaction_id=p_provider_transaction_id,
        verified_at=now(),
        updated_at=now()
    WHERE id=v_intent.id;

    UPDATE public.orders
    SET payment_status='paid',paid_at=now()
    WHERE id=v_intent.order_id;

    INSERT INTO private.order_payment_events(
      payment_intent_id,event_type,event_source,event_reference
    ) VALUES (
      v_intent.id,'verified','provider',p_provider_transaction_id
    );
    RETURN true;
  END IF;

  IF p_result='refunded' THEN
    IF v_intent.status='refunded' THEN
      SELECT * INTO v_existing_refund
      FROM private.order_payment_refunds
      WHERE payment_intent_id=v_intent.id;

      IF FOUND
         AND v_existing_refund.provider_refund_id=p_provider_transaction_id
         AND v_existing_refund.amount=p_amount
         AND v_existing_refund.currency=p_currency THEN
        RETURN true;
      END IF;

      INSERT INTO private.order_payment_events(
        payment_intent_id,event_type,event_source,event_reference,metadata
      ) VALUES (
        v_intent.id,'provider_callback_rejected','provider',p_provider_transaction_id,
        jsonb_build_object('reason','refund_replay_mismatch')
      );
      RETURN false;
    END IF;

    IF v_intent.status<>'verified' OR v_order.payment_status<>'paid' THEN
      v_reason := 'refund_requires_verified_paid_intent';
    ELSIF p_amount IS DISTINCT FROM v_intent.amount
       OR p_currency IS DISTINCT FROM v_intent.currency
       OR p_provider_transaction_id IS NULL
       OR pg_catalog.length(p_provider_transaction_id) NOT BETWEEN 1 AND 150 THEN
      v_reason := 'refund_amount_currency_or_reference_mismatch';
    ELSIF EXISTS (
      SELECT 1 FROM private.order_payment_refunds r
      WHERE r.provider='azampay'
        AND r.provider_refund_id=p_provider_transaction_id
    ) THEN
      v_reason := 'provider_refund_reference_already_used';
    END IF;

    IF v_reason IS NOT NULL THEN
      INSERT INTO private.order_payment_events(
        payment_intent_id,event_type,event_source,event_reference,metadata
      ) VALUES (
        v_intent.id,'provider_callback_rejected','provider',p_provider_transaction_id,
        jsonb_build_object('reason',v_reason)
      );
      RETURN false;
    END IF;

    INSERT INTO private.order_payment_refunds(
      payment_intent_id,provider,provider_refund_id,amount,currency
    ) VALUES (
      v_intent.id,'azampay',p_provider_transaction_id,p_amount,p_currency
    );

    UPDATE private.order_payment_intents
    SET status='refunded',
        failure_code=pg_catalog.left(COALESCE(p_failure_code,''),100),
        updated_at=now()
    WHERE id=v_intent.id;

    UPDATE public.orders
    SET payment_status='refunded'
    WHERE id=v_intent.order_id;

    INSERT INTO private.order_payment_events(
      payment_intent_id,event_type,event_source,event_reference,metadata
    ) VALUES (
      v_intent.id,'refunded','provider',p_provider_transaction_id,
      jsonb_build_object(
        'amount',p_amount,
        'currency',p_currency,
        'failure_code',pg_catalog.left(COALESCE(p_failure_code,''),100)
      )
    );
    RETURN true;
  END IF;

  IF v_intent.status IN ('verified','refunded') THEN
    INSERT INTO private.order_payment_events(
      payment_intent_id,event_type,event_source,event_reference,metadata
    ) VALUES (
      v_intent.id,'provider_callback_rejected','provider',p_provider_transaction_id,
      jsonb_build_object('reason','verified_or_refunded_payment_cannot_be_downgraded')
    );
    RETURN false;
  END IF;

  IF v_intent.status=p_result THEN
    RETURN true;
  END IF;

  IF v_intent.status NOT IN ('pending','processing') THEN
    INSERT INTO private.order_payment_events(
      payment_intent_id,event_type,event_source,event_reference,metadata
    ) VALUES (
      v_intent.id,'provider_callback_rejected','provider',p_provider_transaction_id,
      jsonb_build_object('reason','intent_not_in_terminal_transition_state')
    );
    RETURN false;
  END IF;

  UPDATE private.order_payment_intents
  SET status=p_result,
      failure_code=pg_catalog.left(COALESCE(p_failure_code,''),100),
      updated_at=now()
  WHERE id=v_intent.id;

  UPDATE public.orders
  SET payment_status=p_result
  WHERE id=v_intent.order_id
    AND payment_status<>'paid';

  INSERT INTO private.order_payment_events(
    payment_intent_id,event_type,event_source,event_reference,metadata
  ) VALUES (
    v_intent.id,p_result,'provider',p_provider_transaction_id,
    jsonb_build_object('failure_code',pg_catalog.left(COALESCE(p_failure_code,''),100))
  );
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_record_order_payment_result(text,text,text,numeric,text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_record_order_payment_result(text,text,text,numeric,text,text)
  TO service_role;
