-- Require an active linked WhatsApp operator before cancelling a pending command.
-- Cancellation remains limited to the sender's own unexpired confirmation session.
-- This does not execute or mutate the underlying business action.

CREATE OR REPLACE FUNCTION public.whatsapp_manager_cancel_action(
  p_sender_hash text,
  p_confirmation_hash text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash = ''
     OR p_confirmation_hash IS NULL OR p_confirmation_hash = '' THEN
    RETURN false;
  END IF;

  UPDATE private.whatsapp_command_sessions AS s
  SET status = 'cancelled'
  WHERE s.sender_hash = p_sender_hash
    AND s.confirmation_hash = p_confirmation_hash
    AND s.status = 'pending'
    AND s.expires_at > pg_catalog.now()
    AND EXISTS (
      SELECT 1
      FROM private.whatsapp_merchant_operators AS o
      JOIN public.shops AS sh
        ON sh.id = o.shop_id
      WHERE o.shop_id = s.shop_id
        AND o.sender_hash = s.sender_hash
        AND o.status = 'active'
        AND sh.status = 'active'
    );

  RETURN FOUND;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_manager_cancel_action(text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_cancel_action(text,text)
  TO service_role, postgres;
