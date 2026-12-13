CREATE OR REPLACE FUNCTION public.whatsapp_payment_reconciliation_snapshot(p_shop_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_result jsonb;
BEGIN
 IF p_shop_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.shops s WHERE s.id=p_shop_id) THEN RAISE EXCEPTION 'Shop not found'; END IF;
 WITH anomalies AS (
  SELECT pi.shop_id,pi.id payment_intent_id,pi.external_reference,pi.status intent_status,o.payment_status order_payment_status,
   CASE
    WHEN pi.status IN ('pending','processing') AND pi.created_at < pg_catalog.now()-interval '15 minutes' THEN 'stale_pending_intent'
    WHEN pi.status='verified' AND o.payment_status<>'paid' THEN 'verified_intent_order_not_paid'
    WHEN pi.status='refunded' AND o.payment_status<>'refunded' THEN 'refunded_intent_order_not_refunded'
    WHEN pi.status IN ('failed','cancelled') AND o.payment_status='paid' THEN 'terminal_intent_order_paid'
   END anomaly_type
  FROM private.order_payment_intents pi JOIN public.orders o ON o.id=pi.order_id AND o.shop_id=pi.shop_id
  WHERE p_shop_id IS NULL OR pi.shop_id=p_shop_id
  UNION ALL
  SELECT o.shop_id,NULL::uuid,o.order_reference,NULL::text,o.payment_status,'azam_pay_order_paid_without_verified_intent'
  FROM public.orders o
  WHERE o.payment_status='paid' AND o.payment_method='azam_pay'
   AND (p_shop_id IS NULL OR o.shop_id=p_shop_id)
   AND NOT EXISTS(SELECT 1 FROM private.order_payment_intents pi WHERE pi.order_id=o.id AND pi.status='verified')
 ), counted AS (
  SELECT anomaly_type,count(*)::integer total FROM anomalies WHERE anomaly_type IS NOT NULL GROUP BY anomaly_type
 ), examples AS (
  SELECT anomaly_type,shop_id,payment_intent_id,external_reference,intent_status,order_payment_status
  FROM anomalies WHERE anomaly_type IS NOT NULL ORDER BY anomaly_type,external_reference LIMIT 25
 ), event_counts AS (
  SELECT count(*) FILTER(WHERE e.event_type='provider_callback_rejected')::integer rejected_callbacks_24h,
   count(*) FILTER(WHERE e.event_type='verified')::integer verified_payment_events_24h
  FROM private.order_payment_events e JOIN private.order_payment_intents pi ON pi.id=e.payment_intent_id
  WHERE e.created_at>=pg_catalog.now()-interval '24 hours' AND (p_shop_id IS NULL OR pi.shop_id=p_shop_id)
 )
 SELECT pg_catalog.jsonb_build_object(
  'generated_at',pg_catalog.now(),'scope',CASE WHEN p_shop_id IS NULL THEN 'all_shops' ELSE 'single_shop' END,'shop_id',p_shop_id,
  'stale_pending_intents_15m',COALESCE((SELECT total FROM counted WHERE anomaly_type='stale_pending_intent'),0),
  'verified_intent_order_not_paid',COALESCE((SELECT total FROM counted WHERE anomaly_type='verified_intent_order_not_paid'),0),
  'refunded_intent_order_not_refunded',COALESCE((SELECT total FROM counted WHERE anomaly_type='refunded_intent_order_not_refunded'),0),
  'terminal_intent_order_paid',COALESCE((SELECT total FROM counted WHERE anomaly_type='terminal_intent_order_paid'),0),
  'azam_pay_paid_without_verified_intent',COALESCE((SELECT total FROM counted WHERE anomaly_type='azam_pay_order_paid_without_verified_intent'),0),
  'rejected_provider_callbacks_24h',(SELECT rejected_callbacks_24h FROM event_counts),
  'verified_payment_events_24h',(SELECT verified_payment_events_24h FROM event_counts),
  'examples',COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(examples)) FROM examples),'[]'::jsonb)
 ) INTO v_result;
 RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.whatsapp_payment_reconciliation_snapshot(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_payment_reconciliation_snapshot(uuid) TO service_role;
