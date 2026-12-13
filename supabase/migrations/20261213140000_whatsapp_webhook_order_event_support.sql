-- Accept WhatsApp catalogue order events in the shared webhook event ledger.
CREATE OR REPLACE FUNCTION public.whatsapp_record_webhook_event(
  p_provider_message_id text,
  p_receiver_phone_number_id text,
  p_sender_hash text,
  p_message_type text,
  p_payload_hash text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_accepted boolean := false;
BEGIN
  IF p_provider_message_id IS NULL OR pg_catalog.length(p_provider_message_id)>200
    OR p_receiver_phone_number_id IS NULL
    OR p_sender_hash !~ '^[0-9a-f]{64}$'
    OR p_payload_hash !~ '^[0-9a-f]{64}$'
    OR p_message_type NOT IN ('text','interactive','image','document','audio','video','button','order','unknown') THEN
    RAISE EXCEPTION 'Invalid WhatsApp webhook event';
  END IF;

  INSERT INTO private.whatsapp_webhook_events(
    provider_message_id,receiver_phone_number_id,sender_hash,message_type,payload_hash
  )
  VALUES(p_provider_message_id,p_receiver_phone_number_id,p_sender_hash,p_message_type,p_payload_hash)
  ON CONFLICT(provider_message_id) DO UPDATE
    SET processing_status='received',
        attempt_count=private.whatsapp_webhook_events.attempt_count+1,
        error_code=NULL,
        received_at=pg_catalog.now(),
        processed_at=NULL
    WHERE private.whatsapp_webhook_events.processing_status='failed'
      AND private.whatsapp_webhook_events.attempt_count<5
  RETURNING true INTO v_accepted;

  RETURN COALESCE(v_accepted,false);
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_record_webhook_event(text,text,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_record_webhook_event(text,text,text,text,text) TO service_role;
