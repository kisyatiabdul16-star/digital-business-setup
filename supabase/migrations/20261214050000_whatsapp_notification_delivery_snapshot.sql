CREATE OR REPLACE FUNCTION public.whatsapp_notification_delivery_snapshot(p_shop_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_result jsonb;
BEGIN
  SELECT jsonb_build_object(
    'generated_at', now(),
    'scope', CASE WHEN p_shop_id IS NULL THEN 'all_shops' ELSE 'single_shop' END,
    'totals', (
      SELECT jsonb_build_object(
        'events_total', count(*),
        'queued', count(*) FILTER (WHERE q.delivery_policy_state IN ('awaiting_meta_template_or_service_window','ready_for_policy_check')),
        'awaiting_prerequisites', count(*) FILTER (WHERE q.delivery_policy_state='awaiting_meta_template_or_service_window'),
        'in_flight', count(*) FILTER (WHERE q.delivery_policy_state='ready_for_policy_check' AND q.send_started_at IS NULL AND q.claimed_at >= now()-interval '5 minutes'),
        'stale_claims', count(*) FILTER (WHERE q.delivery_policy_state='ready_for_policy_check' AND q.send_started_at IS NULL AND q.claimed_at < now()-interval '5 minutes'),
        'ambiguous_send_review', count(*) FILTER (WHERE q.send_started_at IS NOT NULL AND q.sent_at IS NULL),
        'retry_due', count(*) FILTER (WHERE q.delivery_policy_state='awaiting_meta_template_or_service_window' AND q.attempt_count > 0 AND q.next_attempt_at <= now()),
        'sent_total', count(*) FILTER (WHERE q.delivery_policy_state='sent'),
        'sent_last_24h', count(*) FILTER (WHERE q.sent_at >= now()-interval '24 hours'),
        'failed_total', count(*) FILTER (WHERE q.delivery_policy_state='failed'),
        'failed_last_24h', count(*) FILTER (WHERE q.delivery_policy_state='failed' AND q.policy_checked_at >= now()-interval '24 hours'),
        'suppressed_total', count(*) FILTER (WHERE q.delivery_policy_state='suppressed'),
        'suppressed_last_24h', count(*) FILTER (WHERE q.delivery_policy_state='suppressed' AND q.policy_checked_at >= now()-interval '24 hours'),
        'created_last_24h', count(*) FILTER (WHERE q.created_at >= now()-interval '24 hours')
      )
      FROM private.whatsapp_customer_notification_outbox q
      WHERE p_shop_id IS NULL OR q.shop_id=p_shop_id
    ),
    'template_connections', (
      SELECT jsonb_build_object(
        'active_with_approved_template', count(*) FILTER (
          WHERE c.connection_status='active'
            AND c.order_update_template_name IS NOT NULL
            AND c.order_update_template_language IS NOT NULL
            AND c.order_update_template_approved_at IS NOT NULL
        ),
        'active_missing_approved_template', count(*) FILTER (
          WHERE c.connection_status='active'
            AND (c.order_update_template_name IS NULL
              OR c.order_update_template_language IS NULL
              OR c.order_update_template_approved_at IS NULL)
        )
      )
      FROM private.whatsapp_shop_connections c
      WHERE p_shop_id IS NULL OR c.shop_id=p_shop_id
    ),
    'failure_codes', coalesce((
      SELECT jsonb_agg(jsonb_build_object('code', f.last_error_code, 'count', f.total) ORDER BY f.total DESC, f.last_error_code)
      FROM (
        SELECT q.last_error_code, count(*)::integer AS total
        FROM private.whatsapp_customer_notification_outbox q
        WHERE (p_shop_id IS NULL OR q.shop_id=p_shop_id)
          AND q.last_error_code IS NOT NULL
          AND q.policy_checked_at >= now()-interval '24 hours'
        GROUP BY q.last_error_code
        ORDER BY count(*) DESC, q.last_error_code
        LIMIT 10
      ) f
    ), '[]'::jsonb),
    'recent_events', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'event_id', e.id,
        'order_reference', e.order_reference,
        'event_type', e.event_type,
        'state', e.delivery_policy_state,
        'attempt_count', e.attempt_count,
        'last_error_code', e.last_error_code,
        'created_at', e.created_at,
        'claimed_at', e.claimed_at,
        'send_started_at', e.send_started_at,
        'sent_at', e.sent_at
      ) ORDER BY e.created_at DESC)
      FROM (
        SELECT q.id,q.order_reference,q.event_type,q.delivery_policy_state,q.attempt_count,
          q.last_error_code,q.created_at,q.claimed_at,q.send_started_at,q.sent_at
        FROM private.whatsapp_customer_notification_outbox q
        WHERE p_shop_id IS NULL OR q.shop_id=p_shop_id
        ORDER BY q.created_at DESC
        LIMIT 25
      ) e
    ), '[]'::jsonb)
  ) INTO v_result;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_notification_delivery_snapshot(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_notification_delivery_snapshot(uuid) TO service_role;

COMMENT ON FUNCTION public.whatsapp_notification_delivery_snapshot(uuid) IS
  'Read-only notification delivery monitoring. Excludes customer/courier PII and tokens. Ambiguous sends are review-only; this function never retries or mutates outbox rows.';
