ALTER TABLE private.whatsapp_shop_connections
  ADD COLUMN IF NOT EXISTS order_update_template_name text,
  ADD COLUMN IF NOT EXISTS order_update_template_language text,
  ADD COLUMN IF NOT EXISTS order_update_template_approved_at timestamptz;

ALTER TABLE private.whatsapp_customer_notification_outbox
  ADD COLUMN IF NOT EXISTS claim_token uuid,
  ADD COLUMN IF NOT EXISTS claimed_at timestamptz,
  ADD COLUMN IF NOT EXISTS attempt_count integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS next_attempt_at timestamptz NOT NULL DEFAULT now();

ALTER TABLE private.whatsapp_customer_notification_outbox
  DROP CONSTRAINT IF EXISTS whatsapp_customer_notification_outbox_attempt_count_check;
ALTER TABLE private.whatsapp_customer_notification_outbox
  ADD CONSTRAINT whatsapp_customer_notification_outbox_attempt_count_check
  CHECK (attempt_count >= 0 AND attempt_count <= 10);

CREATE INDEX IF NOT EXISTS whatsapp_customer_notification_outbox_dispatch_idx
  ON private.whatsapp_customer_notification_outbox (next_attempt_at, created_at)
  WHERE delivery_policy_state IN ('awaiting_meta_template_or_service_window','ready_for_policy_check');

CREATE OR REPLACE FUNCTION public.whatsapp_claim_customer_notification_events(p_limit integer DEFAULT 20)
RETURNS TABLE (
  event_id uuid,
  shop_id uuid,
  order_id uuid,
  order_reference text,
  customer_phone text,
  phone_number_id text,
  template_name text,
  template_language text,
  claim_token uuid
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 50 THEN
    RAISE EXCEPTION 'Invalid notification batch size';
  END IF;

  RETURN QUERY
  WITH candidates AS (
    SELECT q.id
    FROM private.whatsapp_customer_notification_outbox q
    JOIN public.orders o ON o.id=q.order_id AND o.shop_id=q.shop_id
    JOIN private.whatsapp_shop_connections c ON c.shop_id=q.shop_id
    WHERE q.delivery_policy_state IN ('awaiting_meta_template_or_service_window','ready_for_policy_check')
      AND q.attempt_count < 5
      AND q.next_attempt_at <= now()
      AND (q.claimed_at IS NULL OR q.claimed_at < now() - interval '5 minutes')
      AND c.connection_status='active'
      AND c.order_update_template_name IS NOT NULL
      AND c.order_update_template_language IS NOT NULL
      AND c.order_update_template_approved_at IS NOT NULL
      AND (c.token_expires_at IS NULL OR c.token_expires_at > now())
    ORDER BY q.created_at, q.id
    FOR UPDATE OF q SKIP LOCKED
    LIMIT p_limit
  ), claimed AS (
    UPDATE private.whatsapp_customer_notification_outbox q
    SET delivery_policy_state='ready_for_policy_check',
        claim_token=gen_random_uuid(),
        claimed_at=now(),
        attempt_count=q.attempt_count+1,
        last_error_code=NULL
    FROM candidates c
    WHERE q.id=c.id
    RETURNING q.id,q.shop_id,q.order_id,q.order_reference,q.claim_token
  )
  SELECT cl.id,cl.shop_id,cl.order_id,cl.order_reference,o.customer_phone,
         conn.phone_number_id,conn.order_update_template_name,
         conn.order_update_template_language,cl.claim_token
  FROM claimed cl
  JOIN public.orders o ON o.id=cl.order_id AND o.shop_id=cl.shop_id
  JOIN private.whatsapp_shop_connections conn ON conn.shop_id=cl.shop_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_finish_customer_notification_event(
  p_event_id uuid,p_claim_token uuid,p_outcome text,p_error_code text DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_row private.whatsapp_customer_notification_outbox%ROWTYPE;
BEGIN
  IF p_event_id IS NULL OR p_claim_token IS NULL OR p_outcome NOT IN ('sent','suppressed','retry','failed') THEN
    RAISE EXCEPTION 'Invalid notification completion';
  END IF;
  UPDATE private.whatsapp_customer_notification_outbox q
  SET delivery_policy_state = CASE
        WHEN p_outcome='sent' THEN 'sent'
        WHEN p_outcome='suppressed' THEN 'suppressed'
        WHEN p_outcome='failed' OR q.attempt_count >= 5 THEN 'failed'
        ELSE 'awaiting_meta_template_or_service_window' END,
      sent_at = CASE WHEN p_outcome='sent' THEN now() ELSE q.sent_at END,
      last_error_code = CASE WHEN p_outcome='sent' THEN NULL ELSE left(coalesce(p_error_code,p_outcome),80) END,
      next_attempt_at = CASE WHEN p_outcome='retry' AND q.attempt_count < 5
        THEN now() + make_interval(secs => least(3600, 30 * (2 ^ least(q.attempt_count,7))::integer))
        ELSE q.next_attempt_at END,
      claim_token=NULL,claimed_at=NULL,policy_checked_at=now()
  WHERE q.id=p_event_id AND q.claim_token=p_claim_token AND q.delivery_policy_state='ready_for_policy_check'
  RETURNING * INTO v_row;
  IF v_row.id IS NULL THEN RETURN jsonb_build_object('success',false,'reason','claim_lost_or_stale'); END IF;
  RETURN jsonb_build_object('success',true,'state',v_row.delivery_policy_state,'attempt_count',v_row.attempt_count);
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_claim_customer_notification_events(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_claim_customer_notification_events(integer) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_finish_customer_notification_event(uuid,uuid,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_finish_customer_notification_event(uuid,uuid,text,text) TO service_role;

COMMENT ON COLUMN private.whatsapp_shop_connections.order_update_template_approved_at IS
 'Set only after the exact order-update template has been verified as APPROVED in the connected WABA.';
COMMENT ON FUNCTION public.whatsapp_claim_customer_notification_events(integer) IS
 'Claims due notification events for active shops with a verified-approved WhatsApp order-update template and non-expired token. Sender consent is checked by the worker before sending.';
COMMENT ON FUNCTION public.whatsapp_finish_customer_notification_event(uuid,uuid,text,text) IS
 'Fenced completion/retry/suppression for a claimed customer notification event.';
