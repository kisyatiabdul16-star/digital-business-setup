ALTER TABLE private.whatsapp_webhook_events
  ADD COLUMN IF NOT EXISTS claim_token text;

CREATE OR REPLACE FUNCTION public.whatsapp_record_webhook_event(
  p_provider_message_id text,
  p_receiver_phone_number_id text,
  p_sender_hash text,
  p_message_type text,
  p_payload_hash text,
  p_claim_token text
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_accepted boolean := false;
BEGIN
  IF p_provider_message_id IS NULL OR pg_catalog.length(p_provider_message_id) NOT BETWEEN 1 AND 200
    OR p_receiver_phone_number_id IS NULL OR pg_catalog.length(p_receiver_phone_number_id) NOT BETWEEN 5 AND 40
    OR p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$'
    OR p_payload_hash IS NULL OR p_payload_hash !~ '^[0-9a-f]{64}$'
    OR p_claim_token IS NULL OR p_claim_token !~ '^[0-9a-f-]{36}$'
    OR p_message_type NOT IN ('text','interactive','image','document','audio','video','button','order','location','unknown') THEN
    RAISE EXCEPTION 'Invalid WhatsApp webhook event';
  END IF;

  INSERT INTO private.whatsapp_webhook_events(
    provider_message_id,receiver_phone_number_id,sender_hash,message_type,payload_hash,claim_token
  )
  VALUES(p_provider_message_id,p_receiver_phone_number_id,p_sender_hash,p_message_type,p_payload_hash,p_claim_token)
  ON CONFLICT(provider_message_id) DO UPDATE
    SET processing_status='received',
        attempt_count=private.whatsapp_webhook_events.attempt_count+1,
        error_code=NULL,
        received_at=pg_catalog.now(),
        processed_at=NULL,
        claim_token=EXCLUDED.claim_token
    WHERE private.whatsapp_webhook_events.receiver_phone_number_id=EXCLUDED.receiver_phone_number_id
      AND private.whatsapp_webhook_events.sender_hash=EXCLUDED.sender_hash
      AND private.whatsapp_webhook_events.payload_hash=EXCLUDED.payload_hash
      AND private.whatsapp_webhook_events.attempt_count<5
      AND (
        private.whatsapp_webhook_events.processing_status='failed'
        OR (private.whatsapp_webhook_events.processing_status='received'
            AND private.whatsapp_webhook_events.received_at < pg_catalog.now() - interval '5 minutes')
      )
  RETURNING true INTO v_accepted;

  RETURN COALESCE(v_accepted,false);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_finish_webhook_event(
  p_provider_message_id text,
  p_claim_token text,
  p_status text,
  p_error_code text DEFAULT NULL
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF p_provider_message_id IS NULL OR pg_catalog.length(p_provider_message_id) NOT BETWEEN 1 AND 200
     OR p_claim_token IS NULL OR p_claim_token !~ '^[0-9a-f-]{36}$'
     OR p_status IS NULL OR p_status NOT IN ('processed','ignored','failed') THEN
    RAISE EXCEPTION 'Invalid webhook result';
  END IF;
  UPDATE private.whatsapp_webhook_events
  SET processing_status=p_status,
      error_code=CASE WHEN p_status='failed' THEN NULLIF(pg_catalog.left(COALESCE(p_error_code,'processing_failed'),64),'') ELSE NULL END,
      processed_at=CASE WHEN p_status IN ('processed','ignored') THEN pg_catalog.now() ELSE NULL END
  WHERE provider_message_id=p_provider_message_id
    AND claim_token=p_claim_token
    AND processing_status='received';
  RETURN FOUND;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_record_webhook_event(text,text,text,text,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.whatsapp_record_webhook_event(text,text,text,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_record_webhook_event(text,text,text,text,text,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_finish_webhook_event(text,text,text) FROM PUBLIC,anon,authenticated,service_role;
REVOKE ALL ON FUNCTION public.whatsapp_finish_webhook_event(text,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_finish_webhook_event(text,text,text,text) TO service_role;

DROP FUNCTION public.whatsapp_record_webhook_event(text,text,text,text,text);
DROP FUNCTION public.whatsapp_finish_webhook_event(text,text,text);
