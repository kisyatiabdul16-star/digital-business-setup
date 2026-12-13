ALTER TABLE private.whatsapp_shop_connections
  ADD COLUMN IF NOT EXISTS checkout_flow_id text;

ALTER TABLE private.whatsapp_shop_connections
  ADD CONSTRAINT whatsapp_shop_connections_checkout_flow_id_format
  CHECK (checkout_flow_id IS NULL OR checkout_flow_id ~ '^[0-9]{5,40}$');

CREATE OR REPLACE FUNCTION public.whatsapp_get_meta_webhook_connection(p_phone_number_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_result jsonb;
BEGIN
  SELECT pg_catalog.jsonb_build_object(
    'shop_id',s.id,
    'shop_name',s.shop_name,
    'shop_slug',s.slug,
    'currency',s.currency,
    'catalog_id',c.catalog_id,
    'catalog_status',c.catalog_status,
    'waba_id',c.waba_id,
    'phone_number_id',c.phone_number_id,
    'checkout_flow_id',c.checkout_flow_id,
    'token',d.decrypted_secret
  ) INTO v_result
  FROM private.whatsapp_shop_connections c
  JOIN public.shops s ON s.id=c.shop_id
  JOIN vault.decrypted_secrets d ON d.id=c.access_token_secret_id
  WHERE c.phone_number_id=p_phone_number_id
    AND c.connection_status='active'
    AND s.status='active'
  LIMIT 1;
  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_set_shop_checkout_flow_id(
  p_phone_number_id text,
  p_flow_id text
) RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF p_phone_number_id IS NULL OR pg_catalog.length(p_phone_number_id) NOT BETWEEN 5 AND 40
     OR (p_flow_id IS NOT NULL AND p_flow_id !~ '^[0-9]{5,40}$') THEN
    RAISE EXCEPTION 'Invalid WhatsApp checkout Flow configuration';
  END IF;
  UPDATE private.whatsapp_shop_connections
  SET checkout_flow_id=p_flow_id, updated_at=now()
  WHERE phone_number_id=p_phone_number_id AND connection_status='active';
  RETURN FOUND;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_set_shop_checkout_flow_id(text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_set_shop_checkout_flow_id(text,text) TO service_role;
