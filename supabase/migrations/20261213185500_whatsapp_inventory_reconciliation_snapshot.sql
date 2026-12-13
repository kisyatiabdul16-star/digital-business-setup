CREATE OR REPLACE FUNCTION public.whatsapp_inventory_reconciliation_snapshot(p_shop_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_result jsonb;
BEGIN
 IF p_shop_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.shops s WHERE s.id=p_shop_id) THEN RAISE EXCEPTION 'Shop not found'; END IF;
 WITH balance_ledger AS (
  SELECT b.shop_id,b.location_id,b.product_id,b.on_hand,b.reserved,
   COALESCE(sum(m.delta_on_hand),0)::bigint ledger_on_hand,
   COALESCE(sum(m.delta_reserved),0)::bigint ledger_reserved,count(m.id)::integer movement_count
  FROM private.inventory_balances b
  LEFT JOIN private.inventory_movements m ON m.shop_id=b.shop_id AND m.location_id=b.location_id AND m.product_id=b.product_id
  WHERE p_shop_id IS NULL OR b.shop_id=p_shop_id
  GROUP BY b.shop_id,b.location_id,b.product_id,b.on_hand,b.reserved
 ), balance_anomalies AS (
  SELECT *,CASE
   WHEN on_hand<>ledger_on_hand AND reserved<>ledger_reserved THEN 'on_hand_and_reserved_ledger_mismatch'
   WHEN on_hand<>ledger_on_hand THEN 'on_hand_ledger_mismatch'
   WHEN reserved<>ledger_reserved THEN 'reserved_ledger_mismatch'
  END anomaly_type FROM balance_ledger
 ), order_items_tracked AS (
  SELECT o.shop_id,o.id order_id,o.order_reference,o.status order_status,oi.product_id,sum(oi.quantity)::bigint expected_quantity
  FROM public.orders o JOIN public.order_items oi ON oi.order_id=o.id AND oi.product_id IS NOT NULL
  JOIN private.inventory_product_settings ps ON ps.shop_id=o.shop_id AND ps.product_id=oi.product_id AND ps.tracking_enabled=true
  WHERE p_shop_id IS NULL OR o.shop_id=p_shop_id
  GROUP BY o.shop_id,o.id,o.order_reference,o.status,oi.product_id
 ), order_movements AS (
  SELECT omt.shop_id,omt.order_id,omt.order_reference,omt.order_status,omt.product_id,omt.expected_quantity,
   COALESCE(sum(m.quantity) FILTER(WHERE m.movement_type='reserve'),0)::bigint reserved_qty,
   COALESCE(sum(m.quantity) FILTER(WHERE m.movement_type='release'),0)::bigint released_qty,
   COALESCE(sum(m.quantity) FILTER(WHERE m.movement_type='sale_commit'),0)::bigint committed_qty,
   count(m.id)::integer movement_count
  FROM order_items_tracked omt LEFT JOIN private.inventory_movements m
   ON m.shop_id=omt.shop_id AND m.reference_type='order' AND m.reference_id=omt.order_id AND m.product_id=omt.product_id
  GROUP BY omt.shop_id,omt.order_id,omt.order_reference,omt.order_status,omt.product_id,omt.expected_quantity
 ), order_anomalies AS (
  SELECT *,CASE
   WHEN order_status IN ('pending','confirmed') AND (reserved_qty<>expected_quantity OR released_qty<>0 OR committed_qty<>0) THEN 'active_order_reservation_mismatch'
   WHEN order_status='cancelled' AND (reserved_qty<>expected_quantity OR released_qty<>expected_quantity OR committed_qty<>0) THEN 'cancelled_order_release_mismatch'
   WHEN order_status='completed' AND (reserved_qty<>expected_quantity OR released_qty<>0 OR committed_qty<>expected_quantity) THEN 'completed_order_stock_commit_mismatch'
  END anomaly_type FROM order_movements WHERE movement_count>0
 ), examples AS (
  SELECT anomaly_type,shop_id,location_id,product_id,NULL::uuid order_id,NULL::text order_reference,
   on_hand,reserved,ledger_on_hand,ledger_reserved,movement_count
  FROM balance_anomalies WHERE anomaly_type IS NOT NULL
  UNION ALL
  SELECT anomaly_type,shop_id,NULL::uuid,product_id,order_id,order_reference,
   NULL::bigint,NULL::bigint,NULL::bigint,NULL::bigint,movement_count
  FROM order_anomalies WHERE anomaly_type IS NOT NULL
 ), counts AS (SELECT anomaly_type,count(*)::integer total FROM examples GROUP BY anomaly_type)
 SELECT pg_catalog.jsonb_build_object(
  'generated_at',pg_catalog.now(),'scope',CASE WHEN p_shop_id IS NULL THEN 'all_shops' ELSE 'single_shop' END,
  'shop_id',p_shop_id,'balance_count',(SELECT count(*)::integer FROM balance_ledger),
  'movement_count',(SELECT count(*)::integer FROM private.inventory_movements m WHERE p_shop_id IS NULL OR m.shop_id=p_shop_id),
  'tracked_order_product_count',(SELECT count(*)::integer FROM order_movements),
  'anomaly_count',(SELECT count(*)::integer FROM examples),
  'anomalies_by_type',COALESCE((SELECT pg_catalog.jsonb_object_agg(anomaly_type,total) FROM counts),'{}'::jsonb),
  'examples',COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(q)) FROM (SELECT * FROM examples ORDER BY anomaly_type,order_reference NULLS FIRST LIMIT 50) q),'[]'::jsonb)
 ) INTO v_result;
 RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.whatsapp_inventory_reconciliation_snapshot(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_inventory_reconciliation_snapshot(uuid) TO service_role;