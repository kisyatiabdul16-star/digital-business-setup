-- Persist Meta Embedded Signup v5 WhatsApp Business App coexistence metadata.
BEGIN;

ALTER TABLE private.whatsapp_shop_connections
  ADD COLUMN IF NOT EXISTS is_on_biz_app boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS primary_waac_id text;

CREATE OR REPLACE FUNCTION public.whatsapp_meta_store_v5_session_state(
  p_owner_id uuid,
  p_is_on_biz_app boolean,
  p_primary_waac_id text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_shop_id uuid;
BEGIN
  IF p_primary_waac_id IS NOT NULL AND p_primary_waac_id !~ '^[0-9]{5,30}$' THEN
    RAISE EXCEPTION 'Invalid WhatsApp account id';
  END IF;
  SELECT s.id INTO v_shop_id
  FROM public.shops s
  JOIN private.whatsapp_shop_connections c ON c.shop_id=s.id
  WHERE s.owner_id=p_owner_id AND s.status='active' AND c.connection_status='active';
  IF NOT FOUND THEN RETURN false; END IF;

  UPDATE private.whatsapp_shop_connections
  SET is_on_biz_app=COALESCE(p_is_on_biz_app,false),
      primary_waac_id=p_primary_waac_id,
      updated_at=pg_catalog.now()
  WHERE shop_id=v_shop_id;

  INSERT INTO private.whatsapp_connection_audit(shop_id,actor_user_id,action,outcome,metadata)
  VALUES(v_shop_id,p_owner_id,'connected','success',
    pg_catalog.jsonb_build_object(
      'embedded_signup_version','v5',
      'is_on_biz_app',COALESCE(p_is_on_biz_app,false),
      'primary_waac_id',p_primary_waac_id
    ));
  RETURN true;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_meta_store_v5_session_state(uuid,boolean,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_meta_store_v5_session_state(uuid,boolean,text) TO service_role;

COMMIT;
