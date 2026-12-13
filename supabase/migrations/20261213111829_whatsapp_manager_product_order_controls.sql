-- Add safe WhatsApp commands for price edits and order status transitions.
BEGIN;

ALTER TABLE private.whatsapp_command_sessions
  DROP CONSTRAINT IF EXISTS whatsapp_command_sessions_action_type_check;
ALTER TABLE private.whatsapp_command_sessions
  ADD CONSTRAINT whatsapp_command_sessions_action_type_check
  CHECK (action_type IN ('add_product','update_price','update_order_status'));

CREATE OR REPLACE FUNCTION public.whatsapp_manager_prepare_update_price(
  p_sender_hash text,
  p_product_name text,
  p_new_price numeric,
  p_confirmation_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_role text;
  v_matches integer;
  v_product_id uuid;
  v_product_name text;
  v_old_price numeric;
  v_session_id uuid;
  v_expires_at timestamptz;
BEGIN
  SELECT c.shop_id,c.operator_role INTO v_shop_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) AS c;
  IF NOT FOUND OR v_role NOT IN ('owner','manager') THEN
    RAISE EXCEPTION 'Permission denied';
  END IF;

  IF p_product_name IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_product_name)) NOT BETWEEN 1 AND 150
     OR p_new_price IS NULL OR p_new_price <= 0 OR p_new_price > 999999999999.99
     OR p_new_price <> pg_catalog.round(p_new_price,2)
     OR p_confirmation_hash IS NULL OR p_confirmation_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid product price request';
  END IF;

  SELECT pg_catalog.count(*)::integer INTO v_matches
  FROM public.products p
  WHERE p.shop_id=v_shop_id
    AND pg_catalog.lower(pg_catalog.btrim(p.name))=pg_catalog.lower(pg_catalog.btrim(p_product_name));

  IF v_matches=0 THEN RAISE EXCEPTION 'Product not found'; END IF;
  IF v_matches>1 THEN RAISE EXCEPTION 'Product name is ambiguous'; END IF;

  SELECT p.id,p.name,p.price INTO v_product_id,v_product_name,v_old_price
  FROM public.products p
  WHERE p.shop_id=v_shop_id
    AND pg_catalog.lower(pg_catalog.btrim(p.name))=pg_catalog.lower(pg_catalog.btrim(p_product_name))
  FOR UPDATE;

  INSERT INTO private.whatsapp_command_sessions(
    shop_id,sender_hash,action_type,action_payload,confirmation_hash
  )
  VALUES(
    v_shop_id,p_sender_hash,'update_price',
    pg_catalog.jsonb_build_object(
      'product_id',v_product_id,
      'product_name',v_product_name,
      'old_price',v_old_price,
      'new_price',p_new_price
    ),
    p_confirmation_hash
  )
  RETURNING id,expires_at INTO v_session_id,v_expires_at;

  RETURN pg_catalog.jsonb_build_object(
    'session_id',v_session_id,
    'product_name',v_product_name,
    'old_price',v_old_price,
    'new_price',p_new_price,
    'expires_at',v_expires_at,
    'requires_confirmation',true
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_confirm_update_price(
  p_sender_hash text,
  p_confirmation_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_session private.whatsapp_command_sessions%ROWTYPE;
  v_user_id uuid;
  v_role text;
  v_product_id uuid;
  v_product_name text;
  v_old_price numeric;
  v_new_price numeric;
  v_shop_id uuid;
BEGIN
  SELECT c.* INTO v_session
  FROM private.whatsapp_command_sessions c
  WHERE c.sender_hash=p_sender_hash
    AND c.confirmation_hash=p_confirmation_hash
    AND c.action_type='update_price'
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

  v_product_id := (v_session.action_payload->>'product_id')::uuid;
  v_product_name := v_session.action_payload->>'product_name';
  v_old_price := (v_session.action_payload->>'old_price')::numeric;
  v_new_price := (v_session.action_payload->>'new_price')::numeric;

  UPDATE public.products p
  SET price=v_new_price,updated_at=pg_catalog.now()
  WHERE p.id=v_product_id
    AND p.shop_id=v_session.shop_id
    AND p.price=v_old_price;

  IF NOT FOUND THEN
    UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','product_changed');
  END IF;

  UPDATE private.whatsapp_command_sessions
  SET status='executed',executed_at=pg_catalog.now()
  WHERE id=v_session.id;

  INSERT INTO private.whatsapp_command_audit(
    shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
  )
  VALUES(
    v_session.shop_id,v_user_id,p_sender_hash,v_session.id,
    'update_price','success',v_product_id,
    pg_catalog.jsonb_build_object('product_name',v_product_name,'old_price',v_old_price,'new_price',v_new_price)
  );

  RETURN pg_catalog.jsonb_build_object(
    'success',true,'product_id',v_product_id,
    'product_name',v_product_name,'old_price',v_old_price,'new_price',v_new_price
  );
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
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_role text;
  v_matches integer;
  v_order_id uuid;
  v_current_status text;
  v_expires_at timestamptz;
BEGIN
  SELECT c.shop_id,c.operator_role INTO v_shop_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c;
  IF NOT FOUND OR v_role NOT IN ('owner','manager') THEN
    RAISE EXCEPTION 'Permission denied';
  END IF;

  IF p_order_reference IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_order_reference)) NOT BETWEEN 3 AND 80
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

  SELECT o.id,o.status INTO v_order_id,v_current_status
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
SET search_path = ''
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

  SELECT o.status INTO v_current_status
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

REVOKE ALL ON FUNCTION public.whatsapp_manager_prepare_update_price(text,text,numeric,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_confirm_update_price(text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_prepare_order_status(text,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_confirm_order_status(text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_prepare_update_price(text,text,numeric,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_confirm_update_price(text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_prepare_order_status(text,text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_confirm_order_status(text,text) TO service_role;

COMMIT;
