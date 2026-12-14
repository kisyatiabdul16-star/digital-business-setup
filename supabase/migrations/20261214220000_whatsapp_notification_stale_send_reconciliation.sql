-- Close notification sends interrupted after the external send was started.
-- Never retry these automatically: Meta may already have accepted the message.
CREATE OR REPLACE FUNCTION public.whatsapp_reconcile_stale_customer_notification_sends(
  p_older_than interval DEFAULT interval '15 minutes'
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_count integer;
BEGIN
  IF p_older_than IS NULL OR p_older_than < interval '5 minutes'
     OR p_older_than > interval '24 hours' THEN
    RAISE EXCEPTION 'Invalid stale notification age';
  END IF;

  UPDATE private.whatsapp_customer_notification_outbox q
  SET delivery_policy_state='failed',
      last_error_code='worker_interrupted_after_send_started_manual_delivery_check',
      claim_token=NULL,
      claimed_at=NULL,
      policy_checked_at=now()
  WHERE q.delivery_policy_state='ready_for_policy_check'
    AND q.send_started_at IS NOT NULL
    AND q.send_started_at < now()-p_older_than
    AND q.claim_token IS NOT NULL;

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_reconcile_stale_customer_notification_sends(interval) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_reconcile_stale_customer_notification_sends(interval) TO service_role;
