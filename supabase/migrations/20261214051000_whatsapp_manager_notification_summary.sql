CREATE OR REPLACE FUNCTION public.whatsapp_manager_notification_summary(p_sender_hash text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_role text;
  v_snapshot jsonb;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid WhatsApp operator';
  END IF;
  SELECT o.shop_id, o.operator_role INTO v_shop_id, v_role
  FROM private.whatsapp_merchant_operators o
  JOIN public.shops s ON s.id=o.shop_id
  WHERE o.sender_hash=p_sender_hash AND o.status='active' AND s.status='active'
  ORDER BY o.linked_at DESC LIMIT 1;
  IF v_shop_id IS NULL THEN RAISE EXCEPTION 'WhatsApp operator not linked'; END IF;
  IF v_role NOT IN ('owner','manager') THEN RAISE EXCEPTION 'Permission denied: owner or manager required'; END IF;
  v_snapshot := public.whatsapp_notification_delivery_snapshot(v_shop_id);
  RETURN jsonb_build_object(
    'generated_at', v_snapshot->'generated_at',
    'totals', v_snapshot->'totals',
    'template_connections', v_snapshot->'template_connections',
    'failure_codes', v_snapshot->'failure_codes'
  );
END;
$function$;
REVOKE ALL ON FUNCTION public.whatsapp_manager_notification_summary(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_notification_summary(text) TO service_role;
COMMENT ON FUNCTION public.whatsapp_manager_notification_summary(text) IS
  'WhatsApp-native notification health summary. Resolves only the active operator shop and requires owner/manager role; returns aggregate metrics without customer PII.';
