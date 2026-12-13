-- Return only the currency for an already-authorised WhatsApp operator.
-- Do not grant direct table access to service_role or expose shop rows to clients.
BEGIN;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_currency(p_sender_hash text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_currency text;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid WhatsApp operator';
  END IF;

  SELECT s.currency
    INTO v_currency
  FROM private.whatsapp_merchant_operators AS o
  JOIN public.shops AS s ON s.id = o.shop_id
  WHERE o.sender_hash = p_sender_hash
    AND o.status = 'active'
    AND s.status = 'active'
  ORDER BY o.linked_at DESC
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'WhatsApp operator not linked';
  END IF;

  RETURN v_currency;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_manager_currency(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_currency(text) TO service_role;

COMMIT;
