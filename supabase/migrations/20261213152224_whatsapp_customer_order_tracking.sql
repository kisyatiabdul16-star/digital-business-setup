
CREATE OR REPLACE FUNCTION public.whatsapp_customer_recent_orders(
  p_phone_number_id text,
  p_customer_phone text
)
RETURNS TABLE(
  order_reference text,
  status text,
  total_amount numeric,
  currency text,
  created_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
BEGIN
  IF p_phone_number_id IS NULL OR pg_catalog.length(p_phone_number_id) NOT BETWEEN 5 AND 40
     OR p_customer_phone IS NULL
     OR p_customer_phone !~ '^[0-9]{8,15}$' THEN
    RAISE EXCEPTION 'Invalid WhatsApp customer lookup';
  END IF;

  SELECT c.shop_id INTO v_shop_id
  FROM private.whatsapp_shop_connections c
  WHERE c.phone_number_id=p_phone_number_id
    AND c.connection_status='active'
  LIMIT 1;

  IF v_shop_id IS NULL THEN
    RETURN;
  END IF;

  RETURN QUERY
  SELECT o.order_reference,o.status,o.total_amount,o.currency,o.created_at
  FROM public.orders o
  WHERE o.shop_id=v_shop_id
    AND pg_catalog.regexp_replace(o.customer_phone,'[^0-9]','','g')=p_customer_phone
  ORDER BY o.created_at DESC
  LIMIT 5;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_customer_recent_orders(text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_customer_recent_orders(text,text) TO service_role;

