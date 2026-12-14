CREATE OR REPLACE FUNCTION public.platform_admin_overview_snapshot()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'shops_total', (SELECT count(*) FROM public.shops),
    'shops_active', (SELECT count(*) FROM public.shops WHERE status = 'active'),
    'products_total', (SELECT count(*) FROM public.products),
    'orders_total', (SELECT count(*) FROM public.orders),
    'orders_last_30_days', (
      SELECT count(*) FROM public.orders
      WHERE created_at >= now() - interval '30 days'
    ),
    'orders_marked_paid', (
      SELECT count(*) FROM public.orders WHERE payment_status = 'paid'
    ),
    'registered_accounts', (
      SELECT count(*) FROM auth.users
      WHERE deleted_at IS NULL AND coalesce(is_anonymous, false) = false
    ),
    'accounts_active_last_30_days', (
      SELECT count(*) FROM auth.users
      WHERE deleted_at IS NULL
        AND coalesce(is_anonymous, false) = false
        AND last_sign_in_at >= now() - interval '30 days'
    ),
    'merchant_accounts', (
      SELECT count(DISTINCT owner_id) FROM public.shops WHERE owner_id IS NOT NULL
    ),
    'customers_with_orders', (
      SELECT count(DISTINCT regexp_replace(customer_phone, '[^0-9]', '', 'g'))
      FROM public.orders
      WHERE customer_phone IS NOT NULL
        AND regexp_replace(customer_phone, '[^0-9]', '', 'g') <> ''
    ),
    'whatsapp_customer_profiles', (
      SELECT count(DISTINCT sender_hash)
      FROM (
        SELECT e.sender_hash
        FROM private.whatsapp_webhook_events e
        WHERE e.receiver_phone_number_id IN (
          SELECT c.phone_number_id FROM private.whatsapp_shop_connections c
          WHERE c.connection_status = 'active' AND c.phone_number_id IS NOT NULL
        )
        UNION
        SELECT p.sender_hash
        FROM private.whatsapp_customer_language_preferences p
        WHERE p.phone_number_id IN (
          SELECT c.phone_number_id FROM private.whatsapp_shop_connections c
          WHERE c.connection_status = 'active' AND c.phone_number_id IS NOT NULL
        )
        UNION
        SELECT p.sender_hash
        FROM private.whatsapp_customer_notification_preferences p
        JOIN private.whatsapp_shop_connections c ON c.shop_id = p.shop_id
        WHERE c.connection_status = 'active' AND c.phone_number_id IS NOT NULL
        UNION
        SELECT f.sender_hash
        FROM private.whatsapp_checkout_flow_sessions f
        WHERE f.phone_number_id IN (
          SELECT c.phone_number_id FROM private.whatsapp_shop_connections c
          WHERE c.connection_status = 'active' AND c.phone_number_id IS NOT NULL
        )
        UNION
        SELECT d.sender_hash
        FROM private.whatsapp_order_delivery_sessions d
        WHERE d.phone_number_id IN (
          SELECT c.phone_number_id FROM private.whatsapp_shop_connections c
          WHERE c.connection_status = 'active' AND c.phone_number_id IS NOT NULL
        )
      ) AS customer_identities
      WHERE sender_hash IS NOT NULL AND sender_hash <> ''
    ),
    'whatsapp_customers_active_last_30_days', (
      SELECT count(DISTINCT e.sender_hash)
      FROM private.whatsapp_webhook_events e
      WHERE e.receiver_phone_number_id IN (
        SELECT c.phone_number_id FROM private.whatsapp_shop_connections c
        WHERE c.connection_status = 'active' AND c.phone_number_id IS NOT NULL
      )
        AND e.sender_hash IS NOT NULL AND e.sender_hash <> ''
        AND e.received_at >= now() - interval '30 days'
    ),
    'payment_intents_total', (
      SELECT count(*) FROM private.order_payment_intents
    ),
    'payment_intents_pending', (
      SELECT count(*) FROM private.order_payment_intents
      WHERE status IN ('pending', 'processing')
    ),
    'generated_at', now(),
    'window_days', 30
  );
$function$;

REVOKE ALL ON FUNCTION public.platform_admin_overview_snapshot() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.platform_admin_overview_snapshot() TO service_role;

