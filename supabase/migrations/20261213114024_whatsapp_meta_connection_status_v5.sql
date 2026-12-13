CREATE OR REPLACE FUNCTION public.whatsapp_meta_connection_status(p_owner_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_result jsonb;
BEGIN
  SELECT pg_catalog.jsonb_build_object(
    'connected',c.connection_status='active',
    'connection_status',c.connection_status,
    'waba_id',c.waba_id,
    'phone_number_id',c.phone_number_id,
    'display_phone_number',c.display_phone_number,
    'business_id',c.business_id,
    'catalog_id',c.catalog_id,
    'catalog_status',c.catalog_status,
    'is_on_biz_app',COALESCE(c.is_on_biz_app,false),
    'primary_waac_id',c.primary_waac_id,
    'token_expires_at',c.token_expires_at,
    'connected_at',c.connected_at,
    'last_catalog_sync_at',c.last_catalog_sync_at,
    'last_catalog_sync_error',c.last_catalog_sync_error,
    'shop_name',s.shop_name,
    'shop_id',s.id
  ) INTO v_result
  FROM public.shops s
  LEFT JOIN private.whatsapp_shop_connections c ON c.shop_id=s.id
  WHERE s.owner_id=p_owner_id AND s.status='active';

  RETURN COALESCE(
    v_result,
    pg_catalog.jsonb_build_object('connected',false,'shop_exists',false)
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_meta_connection_status(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_meta_connection_status(uuid) TO service_role;
