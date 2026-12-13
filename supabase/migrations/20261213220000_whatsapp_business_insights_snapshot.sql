CREATE OR REPLACE FUNCTION public.whatsapp_business_insights_snapshot(
 p_shop_id uuid DEFAULT NULL,
 p_period_days integer DEFAULT 7
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_result jsonb;
BEGIN
 IF p_period_days NOT BETWEEN 1 AND 90 THEN
  RAISE EXCEPTION 'Period must be between 1 and 90 days';
 END IF;
 IF p_shop_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.shops s WHERE s.id=p_shop_id) THEN
  RAISE EXCEPTION 'Shop not found';
 END IF;

 WITH scoped_orders AS (
  SELECT o.* FROM public.orders o
  WHERE (p_shop_id IS NULL OR o.shop_id=p_shop_id)
   AND o.created_at >= pg_catalog.now() - (p_period_days || ' days')::interval
 ), sales AS (
  SELECT shop_id,currency,
   count(*)::integer orders_total,
   count(*) FILTER (WHERE status='pending')::integer orders_pending,
   count(*) FILTER (WHERE status='confirmed')::integer orders_confirmed,
   count(*) FILTER (WHERE status='completed')::integer orders_completed,
   count(*) FILTER (WHERE status='cancelled')::integer orders_cancelled,
   COALESCE(sum(total_amount) FILTER (WHERE payment_status='paid' AND status<>'cancelled'),0) verified_paid_total,
   COALESCE(sum(total_amount) FILTER (WHERE payment_status<>'paid' AND status<>'cancelled'),0) unpaid_total
  FROM scoped_orders GROUP BY shop_id,currency
 ), best_sellers AS (
  SELECT oi.product_id,oi.product_name_snapshot,
   sum(oi.quantity)::bigint units_sold,
   sum(oi.line_total)::numeric gross_order_value,
   count(DISTINCT o.id)::integer paid_orders
  FROM public.order_items oi
  JOIN scoped_orders o ON o.id=oi.order_id
  WHERE o.payment_status='paid' AND o.status<>'cancelled'
  GROUP BY oi.product_id,oi.product_name_snapshot
  ORDER BY units_sold DESC,gross_order_value DESC
  LIMIT 10
 ), stock AS (
  SELECT b.shop_id,b.product_id,p.name product_name,
   sum(b.on_hand)::bigint on_hand,
   sum(b.reserved)::bigint reserved,
   sum(b.blocked)::bigint blocked,
   sum(b.available)::bigint available,
   COALESCE(max(ps.low_stock_threshold),0)::integer low_stock_threshold,
   bool_or(COALESCE(ps.tracking_enabled,false)) tracking_enabled
  FROM private.inventory_balances b
  JOIN public.products p ON p.id=b.product_id AND p.shop_id=b.shop_id
  LEFT JOIN private.inventory_product_settings ps ON ps.shop_id=b.shop_id AND ps.product_id=b.product_id
  WHERE (p_shop_id IS NULL OR b.shop_id=p_shop_id)
  GROUP BY b.shop_id,b.product_id,p.name
 ), delayed_delivery AS (
  SELECT f.shop_id,f.order_id,o.order_reference,f.delivery_status,f.updated_at,
   CASE WHEN f.delivery_status IN ('preparing','ready_for_pickup') THEN 'preparation_over_60_minutes'
    ELSE 'delivery_over_120_minutes' END delay_reason
  FROM private.whatsapp_order_fulfillments f
  JOIN public.orders o ON o.id=f.order_id AND o.shop_id=f.shop_id
  WHERE (p_shop_id IS NULL OR f.shop_id=p_shop_id)
   AND ((f.delivery_status IN ('preparing','ready_for_pickup') AND f.updated_at < pg_catalog.now()-interval '60 minutes')
    OR (f.delivery_status IN ('assigned','picked_up','in_transit') AND f.updated_at < pg_catalog.now()-interval '120 minutes'))
 ), credit AS (
  SELECT a.shop_id,e.currency,
   COALESCE(sum(CASE WHEN e.entry_type='charge' THEN e.amount ELSE -e.amount END),0) outstanding
  FROM private.whatsapp_customer_credit_accounts a
  JOIN private.whatsapp_customer_credit_entries e ON e.account_id=a.id AND e.shop_id=a.shop_id
  WHERE (p_shop_id IS NULL OR a.shop_id=p_shop_id)
  GROUP BY a.shop_id,e.currency
 )
 SELECT pg_catalog.jsonb_build_object(
  'generated_at',pg_catalog.now(),
  'period_days',p_period_days,
  'scope',CASE WHEN p_shop_id IS NULL THEN 'all_shops' ELSE 'single_shop' END,
  'shop_id',p_shop_id,
  'sales_by_shop_currency',COALESCE((SELECT pg_catalog.jsonb_agg(to_jsonb(s)) FROM sales s),'[]'::jsonb),
  'top_products_by_verified_paid_orders',COALESCE((SELECT pg_catalog.jsonb_agg(to_jsonb(t)) FROM best_sellers t),'[]'::jsonb),
  'low_stock_products',COALESCE((
   SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'shop_id',x.shop_id,'product_id',x.product_id,'product_name',x.product_name,
    'on_hand',x.on_hand,'reserved',x.reserved,'blocked',x.blocked,'available',x.available,
    'low_stock_threshold',x.low_stock_threshold
   ) ORDER BY x.available ASC,x.product_name)
   FROM stock x WHERE x.tracking_enabled AND x.available<=x.low_stock_threshold
  ),'[]'::jsonb),
  'low_stock_count',(SELECT count(*)::integer FROM stock x WHERE x.tracking_enabled AND x.available<=x.low_stock_threshold),
  'delayed_deliveries',COALESCE((
   SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
    'shop_id',d.shop_id,'order_id',d.order_id,'order_reference',d.order_reference,
    'delivery_status',d.delivery_status,'updated_at',d.updated_at,'delay_reason',d.delay_reason
   ) ORDER BY d.updated_at ASC)
   FROM (SELECT * FROM delayed_delivery ORDER BY updated_at ASC LIMIT 100) d
  ),'[]'::jsonb),
  'delayed_delivery_count',(SELECT count(*)::integer FROM delayed_delivery),
  'customer_credit_outstanding_by_shop_currency',COALESCE((SELECT pg_catalog.jsonb_agg(to_jsonb(c)) FROM credit c),'[]'::jsonb),
  'data_policy','aggregated_business_metrics_no_customer_phone_or_sender_hash',
  'revenue_policy','verified_paid_orders_only_excludes_cancelled_orders',
  'automation_policy','read_only_recommendations_no_stock_payment_order_or_delivery_mutations'
 ) INTO v_result;
 RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.whatsapp_business_insights_snapshot(uuid,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_business_insights_snapshot(uuid,integer) TO service_role;
