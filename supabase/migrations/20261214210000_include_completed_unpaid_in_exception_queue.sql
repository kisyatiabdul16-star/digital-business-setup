-- Surface legacy completed-but-unpaid orders as read-only operational exceptions.
CREATE OR REPLACE FUNCTION public.whatsapp_order_exception_queue(p_shop_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_result jsonb;
BEGIN
  IF p_shop_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.shops s WHERE s.id=p_shop_id
  ) THEN
    RAISE EXCEPTION 'Shop not found';
  END IF;

  WITH order_exceptions AS (
    SELECT o.shop_id,o.id order_id,o.order_reference,o.status order_status,o.payment_status,
      o.payment_method,o.total_amount,o.currency,o.created_at,
      f.delivery_status,f.courier_name,f.updated_at delivery_updated_at,
      CASE
        WHEN f.delivery_status='failed' THEN 'delivery_failed'
        WHEN f.delivery_status='returned' THEN 'delivery_returned'
        WHEN o.status IN ('pending','confirmed') AND o.created_at < now()-interval '30 minutes'
          THEN 'stale_open_order'
        WHEN o.status='confirmed' AND o.delivery_location_received_at IS NULL
          AND o.created_at < now()-interval '15 minutes' THEN 'confirmed_order_missing_delivery_location'
        ELSE NULL
      END exception_type,
      CASE
        WHEN f.delivery_status='failed' THEN 'review_failure_then_reassign_registered_courier_with_confirmation'
        WHEN f.delivery_status='returned' THEN 'inspect_return_condition_before_any_stock_adjustment'
        WHEN o.status='confirmed' AND o.delivery_location_received_at IS NULL THEN 'restart_delivery_location_request_or_confirm_pickup'
        ELSE 'merchant_review_order_then_use_existing_confirm_or_cancel_flow'
      END recommended_action,
      COALESCE(f.updated_at,o.created_at) exception_since
    FROM public.orders o
    LEFT JOIN private.whatsapp_order_fulfillments f ON f.shop_id=o.shop_id AND f.order_id=o.id
    WHERE (p_shop_id IS NULL OR o.shop_id=p_shop_id)
      AND (
        f.delivery_status IN ('failed','returned')
        OR (o.status IN ('pending','confirmed') AND o.created_at < now()-interval '30 minutes')
        OR (o.status='confirmed' AND o.delivery_location_received_at IS NULL
          AND o.created_at < now()-interval '15 minutes')
      )
  ),
  completed_unpaid_orders AS (
    SELECT o.shop_id,o.id order_id,o.order_reference,o.status order_status,
      'completed_order_unpaid'::text exception_type,
      'verify_actual_cash_receipt_or_provider_confirmation_before_manual_reconciliation; never_assume_paid'::text recommended_action,
      o.created_at exception_since
    FROM public.orders o
    WHERE (p_shop_id IS NULL OR o.shop_id=p_shop_id)
      AND o.status='completed'
      AND o.payment_status <> 'paid'
  ),
  expired_delivery_sessions AS (
    SELECT s.shop_id,s.order_id,o.order_reference,o.status order_status,
      'expired_delivery_location_session'::text exception_type,
      'restart_delivery_location_request_if_order_is_still_active'::text recommended_action,
      s.expires_at exception_since
    FROM private.whatsapp_order_delivery_sessions s
    JOIN public.orders o ON o.id=s.order_id AND o.shop_id=s.shop_id
    WHERE s.status='pending' AND s.expires_at<=now()
      AND (p_shop_id IS NULL OR s.shop_id=p_shop_id)
  ),
  combined AS (
    SELECT shop_id,order_id,order_reference,order_status,exception_type,recommended_action,exception_since
    FROM order_exceptions WHERE exception_type IS NOT NULL
    UNION ALL
    SELECT shop_id,order_id,order_reference,order_status,exception_type,recommended_action,exception_since
    FROM completed_unpaid_orders
    UNION ALL
    SELECT shop_id,order_id,order_reference,order_status,exception_type,recommended_action,exception_since
    FROM expired_delivery_sessions
  ),
  counts AS (
    SELECT exception_type,count(*)::integer total FROM combined GROUP BY exception_type
  )
  SELECT jsonb_build_object(
    'generated_at',now(),
    'scope',CASE WHEN p_shop_id IS NULL THEN 'all_shops' ELSE 'single_shop' END,
    'shop_id',p_shop_id,
    'exception_count',(SELECT count(*)::integer FROM combined),
    'exceptions_by_type',COALESCE((SELECT jsonb_object_agg(exception_type,total) FROM counts),'{}'::jsonb),
    'exceptions',COALESCE((
      SELECT jsonb_agg(to_jsonb(q)) FROM (
        SELECT c.shop_id,c.order_id,c.order_reference,c.order_status,c.exception_type,
          c.recommended_action,c.exception_since,
          o.payment_status,o.payment_method,o.total_amount,o.currency,
          f.delivery_status,f.courier_name,
          COALESCE(fe.recent_events,'[]'::jsonb) recent_fulfillment_events,
          ma.last_manager_action_at,ma.last_manager_action
        FROM combined c
        JOIN public.orders o ON o.id=c.order_id AND o.shop_id=c.shop_id
        LEFT JOIN private.whatsapp_order_fulfillments f ON f.shop_id=c.shop_id AND f.order_id=c.order_id
        LEFT JOIN LATERAL (
          SELECT jsonb_agg(jsonb_build_object(
            'event_type',x.event_type,'old_status',x.old_status,'new_status',x.new_status,
            'created_at',x.created_at
          ) ORDER BY x.created_at DESC) recent_events
          FROM (
            SELECT e.event_type,e.old_status,e.new_status,e.created_at
            FROM private.whatsapp_fulfillment_events e
            WHERE e.shop_id=c.shop_id AND e.order_id=c.order_id
            ORDER BY e.created_at DESC LIMIT 5
          ) x
        ) fe ON true
        LEFT JOIN LATERAL (
          SELECT a.created_at last_manager_action_at,a.action_type last_manager_action
          FROM private.whatsapp_command_audit a
          WHERE a.shop_id=c.shop_id AND a.target_id=c.order_id
          ORDER BY a.created_at DESC LIMIT 1
        ) ma ON true
        ORDER BY c.exception_since ASC,c.order_reference
        LIMIT 100
      ) q
    ),'[]'::jsonb),
    'automation_policy','read_only_no_order_payment_inventory_or_delivery_state_changes',
    'recovery_policy','Use existing owner_manager_confirmed_flows; inspect stock and provider evidence before corrections'
  ) INTO v_result;

  RETURN v_result;
END;
$function$;
