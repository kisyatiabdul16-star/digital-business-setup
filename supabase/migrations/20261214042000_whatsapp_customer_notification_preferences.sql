CREATE TABLE IF NOT EXISTS private.whatsapp_customer_notification_preferences (
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  sender_hash text NOT NULL CHECK (length(sender_hash) BETWEEN 32 AND 256),
  order_updates_enabled boolean NOT NULL DEFAULT false,
  opted_in_at timestamptz,
  opted_out_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (shop_id, sender_hash),
  CHECK (
    (order_updates_enabled = true AND opted_in_at IS NOT NULL AND opted_out_at IS NULL)
    OR
    (order_updates_enabled = false AND opted_out_at IS NOT NULL)
    OR
    (order_updates_enabled = false AND opted_in_at IS NULL AND opted_out_at IS NULL)
  )
);

ALTER TABLE private.whatsapp_customer_notification_preferences ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.whatsapp_customer_notification_preferences FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON TABLE private.whatsapp_customer_notification_preferences TO service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_set_customer_order_notifications(
  p_shop_id uuid,
  p_sender_hash text,
  p_enabled boolean
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_row private.whatsapp_customer_notification_preferences%ROWTYPE;
BEGIN
  IF p_shop_id IS NULL OR NOT EXISTS (SELECT 1 FROM public.shops s WHERE s.id = p_shop_id) THEN
    RAISE EXCEPTION 'Shop not found';
  END IF;
  IF p_sender_hash IS NULL OR length(p_sender_hash) < 32 OR length(p_sender_hash) > 256 THEN
    RAISE EXCEPTION 'Invalid sender identity';
  END IF;
  IF p_enabled IS NULL THEN
    RAISE EXCEPTION 'Notification preference is required';
  END IF;

  INSERT INTO private.whatsapp_customer_notification_preferences (
    shop_id, sender_hash, order_updates_enabled, opted_in_at, opted_out_at, updated_at
  )
  VALUES (
    p_shop_id, p_sender_hash, p_enabled,
    CASE WHEN p_enabled THEN now() ELSE NULL END,
    CASE WHEN p_enabled THEN NULL ELSE now() END,
    now()
  )
  ON CONFLICT (shop_id, sender_hash) DO UPDATE SET
    order_updates_enabled = EXCLUDED.order_updates_enabled,
    opted_in_at = CASE WHEN EXCLUDED.order_updates_enabled THEN now()
      ELSE private.whatsapp_customer_notification_preferences.opted_in_at END,
    opted_out_at = CASE WHEN EXCLUDED.order_updates_enabled THEN NULL ELSE now() END,
    updated_at = now()
  RETURNING * INTO v_row;

  RETURN jsonb_build_object(
    'shop_id', v_row.shop_id,
    'order_updates_enabled', v_row.order_updates_enabled,
    'updated_at', v_row.updated_at
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_get_customer_order_notification_preferences(
  p_shop_id uuid,
  p_sender_hash text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_row private.whatsapp_customer_notification_preferences%ROWTYPE;
BEGIN
  IF p_shop_id IS NULL OR p_sender_hash IS NULL OR length(p_sender_hash) < 32 OR length(p_sender_hash) > 256 THEN
    RAISE EXCEPTION 'Invalid preference lookup';
  END IF;
  SELECT * INTO v_row
  FROM private.whatsapp_customer_notification_preferences
  WHERE shop_id = p_shop_id AND sender_hash = p_sender_hash;

  RETURN jsonb_build_object(
    'order_updates_enabled', COALESCE(v_row.order_updates_enabled, false),
    'preference_exists', v_row.shop_id IS NOT NULL,
    'updated_at', v_row.updated_at
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_set_customer_order_notifications(uuid,text,boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_set_customer_order_notifications(uuid,text,boolean) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_get_customer_order_notification_preferences(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_get_customer_order_notification_preferences(uuid,text) TO service_role;

COMMENT ON TABLE private.whatsapp_customer_notification_preferences IS
 'Per-shop customer opt-in preference for future order-status notifications; sender identity is HMAC hashed, never a raw phone number.';
