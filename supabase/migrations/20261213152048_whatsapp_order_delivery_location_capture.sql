
ALTER TABLE public.orders
  ADD COLUMN IF NOT EXISTS delivery_latitude double precision,
  ADD COLUMN IF NOT EXISTS delivery_longitude double precision,
  ADD COLUMN IF NOT EXISTS delivery_location_name text,
  ADD COLUMN IF NOT EXISTS delivery_location_address text,
  ADD COLUMN IF NOT EXISTS delivery_location_received_at timestamptz;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname='orders_delivery_coordinates_pair_check') THEN
    ALTER TABLE public.orders ADD CONSTRAINT orders_delivery_coordinates_pair_check
      CHECK ((delivery_latitude IS NULL AND delivery_longitude IS NULL) OR
             (delivery_latitude BETWEEN -90 AND 90 AND delivery_longitude BETWEEN -180 AND 180));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname='orders_delivery_location_name_length_check') THEN
    ALTER TABLE public.orders ADD CONSTRAINT orders_delivery_location_name_length_check
      CHECK (delivery_location_name IS NULL OR char_length(delivery_location_name) <= 200);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname='orders_delivery_location_address_length_check') THEN
    ALTER TABLE public.orders ADD CONSTRAINT orders_delivery_location_address_length_check
      CHECK (delivery_location_address IS NULL OR char_length(delivery_location_address) <= 500);
  END IF;
END $$;

CREATE TABLE IF NOT EXISTS private.whatsapp_order_delivery_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  order_id uuid NOT NULL UNIQUE REFERENCES public.orders(id) ON DELETE CASCADE,
  phone_number_id text NOT NULL,
  sender_hash text NOT NULL,
  status text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending','received','expired','cancelled')),
  expires_at timestamptz NOT NULL DEFAULT (now() + interval '24 hours'),
  created_at timestamptz NOT NULL DEFAULT now(),
  received_at timestamptz
);

CREATE INDEX IF NOT EXISTS whatsapp_order_delivery_session_lookup_idx
  ON private.whatsapp_order_delivery_sessions(phone_number_id, sender_hash, created_at DESC)
  WHERE status='pending';

ALTER TABLE private.whatsapp_order_delivery_sessions ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.whatsapp_order_delivery_sessions FROM PUBLIC, anon, authenticated;
REVOKE ALL ON TABLE private.whatsapp_order_delivery_sessions FROM service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_begin_order_delivery_location(
  p_shop_id uuid,
  p_order_id uuid,
  p_phone_number_id text,
  p_sender_hash text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF p_shop_id IS NULL OR p_order_id IS NULL
     OR p_phone_number_id IS NULL OR pg_catalog.length(p_phone_number_id) NOT BETWEEN 5 AND 40
     OR p_sender_hash IS NULL OR pg_catalog.length(p_sender_hash) <> 64 THEN
    RAISE EXCEPTION 'Invalid delivery session request';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.orders o
    WHERE o.id=p_order_id AND o.shop_id=p_shop_id
  ) THEN
    RAISE EXCEPTION 'Order does not belong to shop';
  END IF;

  UPDATE private.whatsapp_order_delivery_sessions
  SET status='expired'
  WHERE phone_number_id=p_phone_number_id
    AND sender_hash=p_sender_hash
    AND status='pending';

  INSERT INTO private.whatsapp_order_delivery_sessions
    (shop_id,order_id,phone_number_id,sender_hash,status,expires_at)
  VALUES
    (p_shop_id,p_order_id,p_phone_number_id,p_sender_hash,'pending',now()+interval '24 hours')
  ON CONFLICT (order_id) DO UPDATE
    SET phone_number_id=EXCLUDED.phone_number_id,
        sender_hash=EXCLUDED.sender_hash,
        status='pending',
        expires_at=EXCLUDED.expires_at,
        created_at=now(),
        received_at=NULL;

  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_complete_order_delivery_location(
  p_phone_number_id text,
  p_sender_hash text,
  p_latitude double precision,
  p_longitude double precision,
  p_location_name text DEFAULT NULL,
  p_location_address text DEFAULT NULL
)
RETURNS TABLE(order_reference text, shop_id uuid)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_session private.whatsapp_order_delivery_sessions%ROWTYPE;
BEGIN
  IF p_phone_number_id IS NULL OR p_sender_hash IS NULL
     OR p_latitude IS NULL OR p_longitude IS NULL
     OR p_latitude NOT BETWEEN -90 AND 90
     OR p_longitude NOT BETWEEN -180 AND 180
     OR (p_location_name IS NOT NULL AND pg_catalog.length(p_location_name)>200)
     OR (p_location_address IS NOT NULL AND pg_catalog.length(p_location_address)>500) THEN
    RAISE EXCEPTION 'Invalid delivery location';
  END IF;

  SELECT s.* INTO v_session
  FROM private.whatsapp_order_delivery_sessions s
  WHERE s.phone_number_id=p_phone_number_id
    AND s.sender_hash=p_sender_hash
    AND s.status='pending'
    AND s.expires_at>now()
  ORDER BY s.created_at DESC
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'No active delivery location request';
  END IF;

  UPDATE public.orders o
  SET delivery_latitude=p_latitude,
      delivery_longitude=p_longitude,
      delivery_location_name=NULLIF(pg_catalog.btrim(COALESCE(p_location_name,'')),''),
      delivery_location_address=NULLIF(pg_catalog.btrim(COALESCE(p_location_address,'')),''),
      delivery_location_received_at=now()
  WHERE o.id=v_session.order_id AND o.shop_id=v_session.shop_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Order no longer available';
  END IF;

  UPDATE private.whatsapp_order_delivery_sessions
  SET status='received', received_at=now()
  WHERE id=v_session.id;

  RETURN QUERY
  SELECT o.order_reference,o.shop_id
  FROM public.orders o
  WHERE o.id=v_session.order_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_begin_order_delivery_location(uuid,uuid,text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_complete_order_delivery_location(text,text,double precision,double precision,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_begin_order_delivery_location(uuid,uuid,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_complete_order_delivery_location(text,text,double precision,double precision,text,text) TO service_role;

