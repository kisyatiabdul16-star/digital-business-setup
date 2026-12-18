CREATE OR REPLACE FUNCTION public.whatsapp_manager_prepare_order_status(p_sender_hash text, p_order_reference text, p_new_status text, p_confirmation_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_shop_id uuid; v_role text; v_matches integer; v_order_id uuid;
  v_current_status text; v_expires_at timestamptz;
BEGIN
  SELECT c.shop_id,c.operator_role INTO v_shop_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c;
  IF NOT FOUND OR v_role NOT IN ('owner','manager') THEN RAISE EXCEPTION 'Permission denied'; END IF;
  IF p_order_reference IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_order_reference)) NOT BETWEEN 3 AND 80
    OR p_new_status IS NULL OR p_new_status NOT IN ('confirmed','completed','cancelled')
    OR p_confirmation_hash IS NULL OR p_confirmation_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid order status request';
  END IF;
  SELECT pg_catalog.count(*)::integer INTO v_matches FROM public.orders o
  WHERE o.shop_id=v_shop_id
    AND pg_catalog.upper(o.order_reference)=pg_catalog.upper(pg_catalog.btrim(p_order_reference));
  IF v_matches=0 THEN RAISE EXCEPTION 'Order not found'; END IF;
  IF v_matches>1 THEN RAISE EXCEPTION 'Order reference is ambiguous'; END IF;
  SELECT o.id,o.status INTO v_order_id,v_current_status
  FROM public.orders o WHERE o.shop_id=v_shop_id
    AND pg_catalog.upper(o.order_reference)=pg_catalog.upper(pg_catalog.btrim(p_order_reference));
  IF NOT ((v_current_status='pending' AND p_new_status IN ('confirmed','cancelled'))
       OR (v_current_status='confirmed' AND p_new_status IN ('completed','cancelled'))
       OR v_current_status=p_new_status) THEN
    RAISE EXCEPTION 'Order status transition not allowed';
  END IF;
  INSERT INTO private.whatsapp_command_sessions(shop_id,sender_hash,action_type,action_payload,confirmation_hash)
  VALUES(v_shop_id,p_sender_hash,'update_order_status',
    pg_catalog.jsonb_build_object('order_id',v_order_id,'order_reference',pg_catalog.btrim(p_order_reference),
      'old_status',v_current_status,'new_status',p_new_status),p_confirmation_hash)
  RETURNING expires_at INTO v_expires_at;
  RETURN pg_catalog.jsonb_build_object('order_reference',p_order_reference,'old_status',v_current_status,
    'new_status',p_new_status,'expires_at',v_expires_at,'requires_confirmation',true);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_confirm_order_status(p_sender_hash text, p_confirmation_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_session private.whatsapp_command_sessions%ROWTYPE;
  v_user_id uuid; v_role text; v_order_id uuid; v_order_reference text;
  v_old_status text; v_new_status text; v_current_status text;
BEGIN
  SELECT c.* INTO v_session FROM private.whatsapp_command_sessions c
  WHERE c.sender_hash=p_sender_hash AND c.confirmation_hash=p_confirmation_hash
    AND c.action_type='update_order_status' AND c.status='pending' FOR UPDATE;
  IF NOT FOUND THEN RETURN pg_catalog.jsonb_build_object('success',false,'reason','confirmation_not_found'); END IF;
  IF v_session.expires_at<=pg_catalog.now() THEN
    UPDATE private.whatsapp_command_sessions SET status='expired' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','confirmation_expired');
  END IF;
  SELECT c.user_id,c.operator_role INTO v_user_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c WHERE c.shop_id=v_session.shop_id;
  IF NOT FOUND OR v_role NOT IN ('owner','manager') THEN
    UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','permission_denied');
  END IF;
  v_order_id := (v_session.action_payload->>'order_id')::uuid;
  v_order_reference := v_session.action_payload->>'order_reference';
  v_old_status := v_session.action_payload->>'old_status';
  v_new_status := v_session.action_payload->>'new_status';
  SELECT o.status INTO v_current_status
  FROM public.orders o WHERE o.id=v_order_id AND o.shop_id=v_session.shop_id FOR UPDATE;
  IF NOT FOUND THEN
    UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','order_not_found');
  END IF;
  IF v_current_status IS DISTINCT FROM v_old_status THEN
    UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','order_changed');
  END IF;
  IF v_current_status IS DISTINCT FROM v_new_status THEN
    IF NOT ((v_current_status='pending' AND v_new_status IN ('confirmed','cancelled'))
         OR (v_current_status='confirmed' AND v_new_status IN ('completed','cancelled'))) THEN
      UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
      RETURN pg_catalog.jsonb_build_object('success',false,'reason','transition_not_allowed');
    END IF;
    UPDATE public.orders SET status=v_new_status WHERE id=v_order_id AND shop_id=v_session.shop_id;
  END IF;
  UPDATE private.whatsapp_command_sessions SET status='executed',executed_at=pg_catalog.now() WHERE id=v_session.id;
  INSERT INTO private.whatsapp_command_audit(shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata)
  VALUES(v_session.shop_id,v_user_id,p_sender_hash,v_session.id,'update_order_status','success',v_order_id,
    pg_catalog.jsonb_build_object('order_reference',v_order_reference,'old_status',v_old_status,'new_status',v_new_status));
  RETURN pg_catalog.jsonb_build_object('success',true,'order_reference',v_order_reference,
    'old_status',v_old_status,'new_status',v_new_status);
END;
$function$;