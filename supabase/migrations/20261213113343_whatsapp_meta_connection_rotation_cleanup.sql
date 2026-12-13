-- Prevent Meta asset crossover during reconnection and securely remove stored tokens on disconnect.
BEGIN;

CREATE OR REPLACE FUNCTION public.whatsapp_meta_prepare_reconnect(
  p_owner_id uuid,
  p_waba_id text,
  p_phone_number_id text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_old_waba_id text;
  v_old_phone_id text;
BEGIN
  SELECT s.id,c.waba_id,c.phone_number_id
  INTO v_shop_id,v_old_waba_id,v_old_phone_id
  FROM public.shops s
  LEFT JOIN private.whatsapp_shop_connections c ON c.shop_id=s.id
  WHERE s.owner_id=p_owner_id AND s.status='active'
  FOR UPDATE OF s;
  IF NOT FOUND THEN RAISE EXCEPTION 'Active shop not found'; END IF;

  IF v_old_waba_id IS DISTINCT FROM p_waba_id
     OR v_old_phone_id IS DISTINCT FROM p_phone_number_id THEN
    DELETE FROM private.whatsapp_catalog_items WHERE shop_id=v_shop_id;
    UPDATE private.whatsapp_catalog_sync_queue
    SET status='failed',last_error_code='meta_asset_changed',updated_at=pg_catalog.now()
    WHERE shop_id=v_shop_id AND status IN ('pending','processing');
    UPDATE private.whatsapp_shop_connections
    SET catalog_id=NULL,catalog_status='needs_catalog',
        last_catalog_sync_error=NULL,updated_at=pg_catalog.now()
    WHERE shop_id=v_shop_id;
  END IF;
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_meta_disconnect(p_owner_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_secret_id uuid;
BEGIN
  SELECT s.id,c.access_token_secret_id
  INTO v_shop_id,v_secret_id
  FROM public.shops s
  LEFT JOIN private.whatsapp_shop_connections c ON c.shop_id=s.id
  WHERE s.owner_id=p_owner_id
  FOR UPDATE OF s;
  IF NOT FOUND THEN RETURN false; END IF;

  UPDATE private.whatsapp_shop_connections
  SET connection_status='disconnected',
      catalog_status='needs_catalog',
      catalog_id=NULL,
      phone_number_id=NULL,
      access_token_secret_id=NULL,
      last_error_code=NULL,
      updated_at=pg_catalog.now()
  WHERE shop_id=v_shop_id;

  UPDATE private.whatsapp_catalog_sync_queue
  SET status='failed',last_error_code='connection_disconnected',updated_at=pg_catalog.now()
  WHERE shop_id=v_shop_id AND status IN ('pending','processing');

  IF v_secret_id IS NOT NULL THEN
    DELETE FROM vault.secrets WHERE id=v_secret_id;
  END IF;

  INSERT INTO private.whatsapp_connection_audit(shop_id,actor_user_id,action,outcome)
  VALUES(v_shop_id,p_owner_id,'disconnected','success');
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_meta_prepare_reconnect(uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_meta_prepare_reconnect(uuid,text,text) TO service_role;

COMMIT;
