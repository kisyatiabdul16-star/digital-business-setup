DROP FUNCTION IF EXISTS public.whatsapp_claim_customer_notification_events(integer);
CREATE FUNCTION public.whatsapp_claim_customer_notification_events(p_limit integer DEFAULT 20)
RETURNS TABLE (
  event_id uuid,shop_id uuid,order_id uuid,order_reference text,event_type text,
  old_status text,new_status text,customer_phone text,phone_number_id text,
  template_name text,template_language text,claim_token uuid
)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN RAISE EXCEPTION 'Invalid notification batch size'; END IF;
  RETURN QUERY
  WITH candidates AS (
    SELECT q.id FROM private.whatsapp_customer_notification_outbox q
    JOIN public.orders o ON o.id=q.order_id AND o.shop_id=q.shop_id
    JOIN private.whatsapp_shop_connections c ON c.shop_id=q.shop_id
    WHERE q.delivery_policy_state IN ('awaiting_meta_template_or_service_window','ready_for_policy_check')
      AND q.attempt_count < 5 AND q.next_attempt_at <= now()
      AND (q.claimed_at IS NULL OR q.claimed_at < now()-interval '5 minutes')
      AND c.connection_status='active'
      AND c.order_update_template_name IS NOT NULL
      AND c.order_update_template_language IS NOT NULL
      AND c.order_update_template_approved_at IS NOT NULL
      AND (c.token_expires_at IS NULL OR c.token_expires_at > now())
    ORDER BY q.created_at,q.id FOR UPDATE OF q SKIP LOCKED LIMIT p_limit
  ), claimed AS (
    UPDATE private.whatsapp_customer_notification_outbox q
    SET delivery_policy_state='ready_for_policy_check',claim_token=gen_random_uuid(),
        claimed_at=now(),attempt_count=q.attempt_count+1,last_error_code=NULL
    FROM candidates c WHERE q.id=c.id
    RETURNING q.id,q.shop_id,q.order_id,q.order_reference,q.event_type,q.old_status,q.new_status,q.claim_token
  )
  SELECT cl.id,cl.shop_id,cl.order_id,cl.order_reference,cl.event_type,cl.old_status,cl.new_status,
    o.customer_phone,conn.phone_number_id,conn.order_update_template_name,conn.order_update_template_language,cl.claim_token
  FROM claimed cl JOIN public.orders o ON o.id=cl.order_id AND o.shop_id=cl.shop_id
  JOIN private.whatsapp_shop_connections conn ON conn.shop_id=cl.shop_id;
END;
$function$;
REVOKE ALL ON FUNCTION public.whatsapp_claim_customer_notification_events(integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_claim_customer_notification_events(integer) TO service_role;
