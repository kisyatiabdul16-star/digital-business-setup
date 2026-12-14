CREATE OR REPLACE FUNCTION public.whatsapp_supplier_performance_snapshot(p_shop_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_result jsonb;
BEGIN
 IF p_shop_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.shops s WHERE s.id=p_shop_id) THEN RAISE EXCEPTION 'A valid shop is required'; END IF;
 WITH item_totals AS (
  SELECT shop_id,purchase_order_id,COALESCE(SUM(quantity_ordered),0)::bigint ordered_units,
   COALESCE(SUM(quantity_received),0)::bigint received_units,COUNT(*)::integer line_count
  FROM private.whatsapp_purchase_order_items WHERE shop_id=p_shop_id GROUP BY shop_id,purchase_order_id
 ), receipt_totals AS (
  SELECT shop_id,purchase_order_id,MIN(received_at) first_received_at,COUNT(*)::integer receipt_count
  FROM private.whatsapp_purchase_receipts WHERE shop_id=p_shop_id GROUP BY shop_id,purchase_order_id
 ), po_stats AS (
  SELECT po.id,po.supplier_id,po.order_reference,po.status,po.created_at,po.submitted_at,po.received_at,
   COALESCE(it.ordered_units,0)::bigint ordered_units,COALESCE(it.received_units,0)::bigint received_units,
   COALESCE(it.line_count,0)::integer line_count,rt.first_received_at,COALESCE(rt.receipt_count,0)::integer receipt_count
  FROM private.whatsapp_purchase_orders po
  LEFT JOIN item_totals it ON it.shop_id=po.shop_id AND it.purchase_order_id=po.id
  LEFT JOIN receipt_totals rt ON rt.shop_id=po.shop_id AND rt.purchase_order_id=po.id
  WHERE po.shop_id=p_shop_id AND po.status<>'cancelled'
 ), supplier_rollup AS (
  SELECT s.id supplier_id,s.supplier_name,
   COUNT(p.id)::integer purchase_orders,
   COUNT(p.id) FILTER(WHERE p.status='received')::integer completed_orders,
   COUNT(p.id) FILTER(WHERE p.status IN ('submitted','partially_received'))::integer open_orders,
   COALESCE(SUM(p.ordered_units),0)::bigint ordered_units,
   COALESCE(SUM(p.received_units),0)::bigint received_units,
   COALESCE(SUM(p.ordered_units-p.received_units),0)::bigint outstanding_units,
   AVG(EXTRACT(EPOCH FROM (p.first_received_at-p.submitted_at))/86400)
    FILTER(WHERE p.first_received_at IS NOT NULL AND p.submitted_at IS NOT NULL) average_first_receipt_days,
   AVG(EXTRACT(EPOCH FROM (p.received_at-p.submitted_at))/86400)
    FILTER(WHERE p.status='received' AND p.received_at IS NOT NULL AND p.submitted_at IS NOT NULL) average_completion_days,
   CASE WHEN SUM(p.ordered_units)>0 THEN ROUND(100.0*SUM(p.received_units)/SUM(p.ordered_units),1) ELSE NULL END fill_rate_percent,
   MAX(p.submitted_at) last_submitted_at
  FROM private.whatsapp_suppliers s LEFT JOIN po_stats p ON p.supplier_id=s.id
  WHERE s.shop_id=p_shop_id GROUP BY s.id,s.supplier_name
 )
 SELECT pg_catalog.jsonb_build_object(
  'generated_at',pg_catalog.now(),'shop_id',p_shop_id,'supplier_count',COUNT(*),
  'suppliers',COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
   'supplier',supplier_name,'purchase_orders',purchase_orders,'completed_orders',completed_orders,
   'open_orders',open_orders,'ordered_units',ordered_units,'received_units',received_units,
   'outstanding_units',outstanding_units,'fill_rate_percent',fill_rate_percent,
   'average_first_receipt_days',CASE WHEN average_first_receipt_days IS NULL THEN NULL ELSE ROUND(average_first_receipt_days::numeric,1) END,
   'average_completion_days',CASE WHEN average_completion_days IS NULL THEN NULL ELSE ROUND(average_completion_days::numeric,1) END,
   'last_submitted_at',last_submitted_at,'evidence_level','purchase_order_and_receipt_timestamps'
  ) ORDER BY purchase_orders DESC,supplier_name),'[]'::jsonb),
  'limitations',pg_catalog.jsonb_build_array(
   'No promised delivery date is stored, so on-time delivery cannot be scored.',
   'No damaged/defective supplier quality inspection is stored, so product quality cannot be scored.',
   'Lead-time metrics require submitted purchase orders and recorded goods receipts.'
  ),'read_only',true
 ) INTO v_result FROM supplier_rollup;
 RETURN v_result;
END; $function$;
REVOKE ALL ON FUNCTION public.whatsapp_supplier_performance_snapshot(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_supplier_performance_snapshot(uuid) TO service_role;
