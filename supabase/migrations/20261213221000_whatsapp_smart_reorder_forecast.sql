CREATE OR REPLACE FUNCTION public.whatsapp_smart_reorder_snapshot(
  p_shop_id uuid, p_lookback_days integer DEFAULT 30, p_target_cover_days integer DEFAULT 14
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $function$
DECLARE v_result jsonb;
BEGIN
  IF p_shop_id IS NULL OR NOT EXISTS (SELECT 1 FROM public.shops s WHERE s.id=p_shop_id) THEN RAISE EXCEPTION 'A valid shop is required'; END IF;
  IF p_lookback_days NOT BETWEEN 7 AND 90 OR p_target_cover_days NOT BETWEEN 3 AND 60 THEN RAISE EXCEPTION 'Forecast period or target coverage is outside allowed range'; END IF;
  WITH sold AS (
    SELECT oi.product_id,sum(oi.quantity)::bigint units_sold,count(DISTINCT o.id)::integer paid_orders
    FROM public.order_items oi JOIN public.orders o ON o.id=oi.order_id
    WHERE o.shop_id=p_shop_id AND o.created_at>=pg_catalog.now()-(p_lookback_days||' days')::interval
      AND o.payment_status='paid' AND o.status<>'cancelled' GROUP BY oi.product_id
  ), stock AS (
    SELECT b.product_id,sum(b.available)::bigint available
    FROM private.inventory_balances b WHERE b.shop_id=p_shop_id GROUP BY b.product_id
  ), forecast AS (
    SELECT p.id product_id,p.name product_name,COALESCE(st.available,0)::bigint available,
      COALESCE(ps.low_stock_threshold,0)::integer low_stock_threshold,
      COALESCE(s.units_sold,0)::bigint units_sold_in_period,COALESCE(s.paid_orders,0)::integer paid_orders_in_period,
      (COALESCE(s.units_sold,0)::numeric/p_lookback_days)::numeric average_daily_units,
      CASE WHEN COALESCE(s.units_sold,0)>0 THEN COALESCE(st.available,0)::numeric/(COALESCE(s.units_sold,0)::numeric/p_lookback_days) END estimated_days_of_cover,
      CASE WHEN COALESCE(s.units_sold,0)>0 THEN greatest(0::numeric,
        ceil((COALESCE(s.units_sold,0)::numeric/p_lookback_days)*p_target_cover_days)-COALESCE(st.available,0))::bigint END suggested_reorder_units
    FROM public.products p JOIN private.inventory_product_settings ps
      ON ps.shop_id=p.shop_id AND ps.product_id=p.id AND ps.tracking_enabled=true
    LEFT JOIN stock st ON st.product_id=p.id LEFT JOIN sold s ON s.product_id=p.id
    WHERE p.shop_id=p_shop_id AND p.is_available=true
  ), ranked AS (
    SELECT *,CASE WHEN units_sold_in_period=0 THEN 'insufficient_sales_history'
      WHEN available<=low_stock_threshold THEN 'reorder_now'
      WHEN estimated_days_of_cover<=p_target_cover_days THEN 'reorder_soon' ELSE 'stock_healthy' END recommendation
    FROM forecast
  )
  SELECT pg_catalog.jsonb_build_object(
    'generated_at',pg_catalog.now(),'shop_id',p_shop_id,'lookback_days',p_lookback_days,'target_cover_days',p_target_cover_days,
    'tracked_product_count',count(*),'reorder_now_count',count(*) FILTER(WHERE recommendation='reorder_now'),
    'reorder_soon_count',count(*) FILTER(WHERE recommendation='reorder_soon'),
    'products_without_sales_history',count(*) FILTER(WHERE recommendation='insufficient_sales_history'),
    'recommendations',COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'product_id',product_id,'product_name',product_name,'available',available,'low_stock_threshold',low_stock_threshold,
      'units_sold_in_period',units_sold_in_period,'paid_orders_in_period',paid_orders_in_period,
      'average_daily_units',pg_catalog.round(average_daily_units,2),
      'estimated_days_of_cover',CASE WHEN estimated_days_of_cover IS NULL THEN NULL ELSE pg_catalog.round(estimated_days_of_cover,1) END,
      'suggested_reorder_units',suggested_reorder_units,'recommendation',recommendation
    ) ORDER BY CASE recommendation WHEN 'reorder_now' THEN 1 WHEN 'reorder_soon' THEN 2 WHEN 'insufficient_sales_history' THEN 3 ELSE 4 END,
      estimated_days_of_cover NULLS LAST,product_name),'[]'::jsonb),
    'policy','read_only_forecast_based_on_verified_paid_order_units_and_current_available_stock; no purchase orders or stock changes'
  ) INTO v_result FROM ranked;
  RETURN v_result;
END; $function$;
REVOKE ALL ON FUNCTION public.whatsapp_smart_reorder_snapshot(uuid,integer,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_smart_reorder_snapshot(uuid,integer,integer) TO service_role;
