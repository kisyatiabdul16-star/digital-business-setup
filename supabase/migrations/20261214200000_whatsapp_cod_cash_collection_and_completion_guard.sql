-- Add an audited merchant-confirmed cash collection path for cash-on-delivery orders.
-- Order completion is blocked until payment is paid; COD can be marked paid only by
-- an owner/manager confirmation with exact order amount and an idempotency key.

ALTER TABLE private.order_payment_events
  DROP CONSTRAINT order_payment_events_event_type_check;
ALTER TABLE private.order_payment_events
  ADD CONSTRAINT order_payment_events_event_type_check
  CHECK (event_type = ANY (ARRAY[
    'created','processing','verified','failed','cancelled','refunded',
    'provider_callback_rejected','cash_collected'
  ]));

CREATE OR REPLACE FUNCTION public.whatsapp_record_order_cash_collection(
  p_sender_hash text,
  p_order_reference text,
  p_amount numeric,
  p_request_id uuid,
  p_note text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_user_id uuid;
  v_role text;
  v_order public.orders%ROWTYPE;
  v_existing private.order_payment_intents%ROWTYPE;
  v_intent private.order_payment_intents%ROWTYPE;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$'
     OR p_order_reference IS NULL
     OR pg_catalog.char_length(pg_catalog.btrim(p_order_reference)) NOT BETWEEN 3 AND 80
     OR p_amount IS NULL OR p_amount <= 0 OR p_amount > 999999999999.99
     OR p_request_id IS NULL
     OR (p_note IS NOT NULL AND pg_catalog.char_length(pg_catalog.btrim(p_note)) > 500) THEN
    RAISE EXCEPTION 'Invalid cash collection request';
  END IF;

  SELECT c.shop_id,c.user_id,c.operator_role
  INTO v_shop_id,v_user_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c;

  IF NOT FOUND OR v_role NOT IN ('owner','manager') THEN
    RAISE EXCEPTION 'Permission denied';
  END IF;

  SELECT o.* INTO v_order
  FROM public.orders o
  WHERE o.shop_id=v_shop_id
    AND pg_catalog.upper(o.order_reference)=pg_catalog.upper(pg_catalog.btrim(p_order_reference))
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order not found';
  END IF;

  IF p_amount IS DISTINCT FROM v_order.total_amount THEN
    RAISE EXCEPTION 'Cash amount must exactly match the order total';
  END IF;

  IF v_order.payment_status='paid' AND v_order.payment_method='cash_on_delivery' THEN
    RETURN pg_catalog.jsonb_build_object(
      'success',true,'duplicate',true,'order_reference',v_order.order_reference,
      'amount',v_order.total_amount,'currency',v_order.currency
    );
  END IF;

  IF v_order.checkout_payment_preference IS DISTINCT FROM 'cash_on_delivery'
     AND v_order.payment_method IS DISTINCT FROM 'cash_on_delivery' THEN
    RAISE EXCEPTION 'Order is not cash on delivery';
  END IF;

  IF v_order.status NOT IN ('confirmed','completed') THEN
    RAISE EXCEPTION 'Order must be confirmed before cash collection';
  END IF;

  IF v_order.payment_status <> 'unpaid' THEN
    RAISE EXCEPTION 'Order payment is not eligible for cash collection';
  END IF;

  SELECT pi.* INTO v_existing
  FROM private.order_payment_intents pi
  WHERE pi.order_id=v_order.id
    AND pi.request_id=p_request_id;

  IF FOUND THEN
    IF v_existing.method='cash_on_delivery' AND v_existing.status='verified' THEN
      RETURN pg_catalog.jsonb_build_object(
        'success',true,'duplicate',true,'order_reference',v_order.order_reference,
        'amount',v_order.total_amount,'currency',v_order.currency
      );
    END IF;
    RAISE EXCEPTION 'Cash collection request ID was already used';
  END IF;

  IF EXISTS (
    SELECT 1 FROM private.order_payment_intents pi
    WHERE pi.order_id=v_order.id
      AND pi.status IN ('pending','processing','verified')
  ) THEN
    RAISE EXCEPTION 'Another payment intent already exists for this order';
  END IF;

  INSERT INTO private.order_payment_intents(
    shop_id,order_id,request_id,method,provider,amount,currency,
    status,external_reference,verified_at
  )
  VALUES(
    v_shop_id,v_order.id,p_request_id,'cash_on_delivery','none',
    v_order.total_amount,v_order.currency,'verified',
    'KHC-' || pg_catalog.upper(pg_catalog.substr(pg_catalog.replace(gen_random_uuid()::text,'-',''),1,20)),
    pg_catalog.now()
  )
  RETURNING * INTO v_intent;

  UPDATE public.orders
  SET payment_status='paid',
      payment_method='cash_on_delivery',
      paid_at=pg_catalog.now()
  WHERE id=v_order.id AND shop_id=v_shop_id;

  INSERT INTO private.order_payment_events(
    payment_intent_id,event_type,event_source,event_reference,metadata
  )
  VALUES(
    v_intent.id,'cash_collected','merchant',v_order.order_reference,
    pg_catalog.jsonb_build_object(
      'verification_method','owner_or_manager_cash_confirmation',
      'amount',v_order.total_amount,
      'currency',v_order.currency,
      'actor_user_id',v_user_id,
      'note',nullif(pg_catalog.btrim(coalesce(p_note,'')),'')
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'duplicate',false,'order_reference',v_order.order_reference,
    'amount',v_order.total_amount,'currency',v_order.currency,
    'payment_status','paid'
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_record_order_cash_collection(text,text,numeric,uuid,text)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_record_order_cash_collection(text,text,numeric,uuid,text)
  TO service_role;

CREATE OR REPLACE FUNCTION public.seller_update_order_status(p_order_id uuid, p_new_status text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_current_status text;
  v_payment_status text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Authentication required';
  END IF;

  IF p_new_status IS NULL
     OR p_new_status NOT IN ('confirmed', 'completed', 'cancelled') THEN
    RAISE EXCEPTION 'Invalid order status';
  END IF;

  SELECT o.status,o.payment_status
  INTO v_current_status,v_payment_status
  FROM public.orders AS o
  INNER JOIN public.shops AS s ON s.id=o.shop_id
  WHERE o.id=p_order_id AND s.owner_id=auth.uid()
  FOR UPDATE OF o;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order not found or access denied';
  END IF;

  IF v_current_status=p_new_status THEN
    RETURN true;
  END IF;

  IF NOT (
    (v_current_status='pending' AND p_new_status IN ('confirmed','cancelled'))
    OR
    (v_current_status='confirmed' AND p_new_status IN ('completed','cancelled'))
  ) THEN
    RAISE EXCEPTION 'Order status transition not allowed';
  END IF;

  IF p_new_status='completed' AND v_payment_status <> 'paid' THEN
    RAISE EXCEPTION 'Order payment must be confirmed before completion';
  END IF;

  UPDATE public.orders SET status=p_new_status WHERE id=p_order_id;
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_prepare_order_status(
  p_sender_hash text,
  p_order_reference text,
  p_new_status text,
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
  v_matches integer;
  v_order_id uuid;
  v_current_status text;
  v_payment_status text;
  v_expires_at timestamptz;
BEGIN
  SELECT c.shop_id,c.operator_role INTO v_shop_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c;

  IF NOT FOUND OR v_role NOT IN ('owner','manager') THEN
    RAISE EXCEPTION 'Permission denied';
  END IF;

  IF p_order_reference IS NULL
    OR pg_catalog.char_length(pg_catalog.btrim(p_order_reference)) NOT BETWEEN 3 AND 80
    OR p_new_status IS NULL OR p_new_status NOT IN ('confirmed','completed','cancelled')
    OR p_confirmation_hash IS NULL OR p_confirmation_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid order status request';
  END IF;

  SELECT pg_catalog.count(*)::integer INTO v_matches
  FROM public.orders o
  WHERE o.shop_id=v_shop_id
    AND pg_catalog.upper(o.order_reference)=pg_catalog.upper(pg_catalog.btrim(p_order_reference));

  IF v_matches=0 THEN RAISE EXCEPTION 'Order not found'; END IF;
  IF v_matches>1 THEN RAISE EXCEPTION 'Order reference is ambiguous'; END IF;

  SELECT o.id,o.status,o.payment_status
  INTO v_order_id,v_current_status,v_payment_status
  FROM public.orders o
  WHERE o.shop_id=v_shop_id
    AND pg_catalog.upper(o.order_reference)=pg_catalog.upper(pg_catalog.btrim(p_order_reference));

  IF NOT (
    (v_current_status='pending' AND p_new_status IN ('confirmed','cancelled'))
    OR (v_current_status='confirmed' AND p_new_status IN ('completed','cancelled'))
    OR v_current_status=p_new_status
  ) THEN
    RAISE EXCEPTION 'Order status transition not allowed';
  END IF;

  IF p_new_status='completed' AND v_payment_status <> 'paid' THEN
    RAISE EXCEPTION 'Order payment must be confirmed before completion';
  END IF;

  INSERT INTO private.whatsapp_command_sessions(
    shop_id,sender_hash,action_type,action_payload,confirmation_hash
  )
  VALUES(
    v_shop_id,p_sender_hash,'update_order_status',
    pg_catalog.jsonb_build_object(
      'order_id',v_order_id,
      'order_reference',pg_catalog.btrim(p_order_reference),
      'old_status',v_current_status,
      'new_status',p_new_status
    ),
    p_confirmation_hash
  )
  RETURNING expires_at INTO v_expires_at;

  RETURN pg_catalog.jsonb_build_object(
    'order_reference',p_order_reference,
    'old_status',v_current_status,
    'new_status',p_new_status,
    'expires_at',v_expires_at,
    'requires_confirmation',true
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_confirm_order_status(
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
  v_order_reference text;
  v_old_status text;
  v_new_status text;
  v_current_status text;
  v_payment_status text;
BEGIN
  SELECT c.* INTO v_session
  FROM private.whatsapp_command_sessions c
  WHERE c.sender_hash=p_sender_hash
    AND c.confirmation_hash=p_confirmation_hash
    AND c.action_type='update_order_status'
    AND c.status='pending'
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','confirmation_not_found');
  END IF;

  IF v_session.expires_at<=pg_catalog.now() THEN
    UPDATE private.whatsapp_command_sessions SET status='expired' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','confirmation_expired');
  END IF;

  SELECT c.user_id,c.operator_role INTO v_user_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c
  WHERE c.shop_id=v_session.shop_id;

  IF NOT FOUND OR v_role NOT IN ('owner','manager') THEN
    UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','permission_denied');
  END IF;

  v_order_id := (v_session.action_payload->>'order_id')::uuid;
  v_order_reference := v_session.action_payload->>'order_reference';
  v_old_status := v_session.action_payload->>'old_status';
  v_new_status := v_session.action_payload->>'new_status';

  SELECT o.status,o.payment_status
  INTO v_current_status,v_payment_status
  FROM public.orders o
  WHERE o.id=v_order_id AND o.shop_id=v_session.shop_id
  FOR UPDATE;

  IF NOT FOUND THEN
    UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','order_not_found');
  END IF;

  IF v_current_status IS DISTINCT FROM v_old_status THEN
    UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','order_changed');
  END IF;

  IF v_new_status='completed' AND v_payment_status <> 'paid' THEN
    UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','payment_not_confirmed');
  END IF;

  IF v_current_status IS DISTINCT FROM v_new_status THEN
    IF NOT (
      (v_current_status='pending' AND v_new_status IN ('confirmed','cancelled'))
      OR (v_current_status='confirmed' AND v_new_status IN ('completed','cancelled'))
    ) THEN
      UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
      RETURN pg_catalog.jsonb_build_object('success',false,'reason','transition_not_allowed');
    END IF;

    UPDATE public.orders
    SET status=v_new_status
    WHERE id=v_order_id AND shop_id=v_session.shop_id;
  END IF;

  UPDATE private.whatsapp_command_sessions
  SET status='executed',executed_at=pg_catalog.now()
  WHERE id=v_session.id;

  INSERT INTO private.whatsapp_command_audit(
    shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
  )
  VALUES(
    v_session.shop_id,v_user_id,p_sender_hash,v_session.id,
    'update_order_status','success',v_order_id,
    pg_catalog.jsonb_build_object(
      'order_reference',v_order_reference,
      'old_status',v_old_status,
      'new_status',v_new_status
    )
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'order_reference',v_order_reference,
    'old_status',v_old_status,'new_status',v_new_status
  );
END;
$function$;
