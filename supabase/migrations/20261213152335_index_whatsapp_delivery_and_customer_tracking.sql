
CREATE INDEX IF NOT EXISTS whatsapp_order_delivery_sessions_shop_idx
  ON private.whatsapp_order_delivery_sessions(shop_id);

CREATE INDEX IF NOT EXISTS orders_shop_customer_phone_digits_created_idx
  ON public.orders(
    shop_id,
    (pg_catalog.regexp_replace(customer_phone,'[^0-9]','','g')),
    created_at DESC
  );

