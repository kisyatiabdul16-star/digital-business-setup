CREATE OR REPLACE FUNCTION public.whatsapp_payment_recovery_queue(p_shop_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_result jsonb;
BEGIN
 IF p_shop_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.shops s WHERE s.id=p_shop_id) THEN
  RAISE EXCEPTION 'Shop not found';
 END IF;
 WITH latest_intent AS (
  SELECT DISTINCT ON (pi.order_id)
   pi.order_id,pi.id payment_intent_id,pi.provider,pi.method,pi.status intent_status,
   pi.amount,pi.currency,pi.external_reference,pi.created_at intent_created_at,pi.updated_at intent_updated_at
  FROM private.order_payment_intents pi
  WHERE p_shop_id IS NULL OR pi.shop_id=p_shop_id
  ORDER BY pi.order_id,pi.created_at DESC,pi.id DESC
 ), candidates AS (
  SELECT o.shop_id,o.id order_id,o.order_reference,o.status order_status,o.payment_status,
   o.payment_method,o.total_amount,o.currency,o.created_at order_created_at,
   li.payment_intent_id,li.provider,li.method intent_method,li.intent_status,
   li.amount intent_amount,li.currency intent_currency,li.external_reference,
   CASE
    WHEN li.intent_status IN ('pending','processing') AND li.intent_created_at < pg_catalog.now()-interval '15 minutes' THEN 'stale_payment_intent'
    WHEN li.intent_status='failed' AND o.payment_status IN ('unpaid','failed') THEN 'failed_payment_attempt'
    WHEN li.intent_status='cancelled' AND o.payment_status IN ('unpaid','failed') THEN 'cancelled_payment_attempt'
    WHEN li.intent_status IS NULL AND o.payment_status IN ('unpaid','pending') AND o.created_at < pg_catalog.now()-interval '15 minutes' THEN 'awaiting_payment_without_intent'
    ELSE NULL
   END recovery_reason,
   CASE
    WHEN li.provider='azampay' THEN 'provider_status_check_required_when_credentials_available'
    WHEN li.provider='manual' THEN 'manual_review_required_never_auto_verify'
    WHEN li.provider='none' OR li.payment_intent_id IS NULL THEN 'merchant_or_customer_follow_up_required'
    ELSE 'operator_review_required'
   END next_safe_action,
   pg_catalog.greatest(o.created_at,COALESCE(li.intent_created_at,o.created_at)) recovery_since
  FROM public.orders o LEFT JOIN latest_intent li ON li.order_id=o.id
  WHERE (p_shop_id IS NULL OR o.shop_id=p_shop_id) AND o.status IN ('pending','confirmed')
   AND o.payment_status IN ('unpaid','pending','failed')
 )
 SELECT pg_catalog.jsonb_build_object(
  'generated_at',pg_catalog.now(),'scope',CASE WHEN p_shop_id IS NULL THEN 'all_shops' ELSE 'single_shop' END,
  'shop_id',p_shop_id,'candidate_count',(SELECT count(*)::integer FROM candidates WHERE recovery_reason IS NOT NULL),
  'candidates',COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
   'shop_id',shop_id,'order_id',order_id,'order_reference',order_reference,'order_status',order_status,
   'payment_status',payment_status,'payment_method',payment_method,'amount',total_amount,'currency',currency,
   'order_created_at',order_created_at,'payment_intent_id',payment_intent_id,'provider',provider,
   'intent_method',intent_method,'intent_status',intent_status,'intent_amount',intent_amount,
   'intent_currency',intent_currency,'external_reference',external_reference,'recovery_reason',recovery_reason,
   'next_safe_action',next_safe_action,'recovery_since',recovery_since
  ) ORDER BY recovery_since ASC) FROM (SELECT * FROM candidates WHERE recovery_reason IS NOT NULL ORDER BY recovery_since ASC LIMIT 100) q),'[]'::jsonb)
 ) INTO v_result;
 RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.whatsapp_payment_recovery_queue(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_payment_recovery_queue(uuid) TO service_role;