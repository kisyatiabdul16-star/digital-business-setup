CREATE TABLE IF NOT EXISTS private.whatsapp_loyalty_settings (
  shop_id uuid PRIMARY KEY REFERENCES public.shops(id) ON DELETE CASCADE,
  enabled boolean NOT NULL DEFAULT true,
  points_per_currency_unit numeric(12,4) NOT NULL DEFAULT 0.001,
  minimum_order_amount numeric(14,2) NOT NULL DEFAULT 1000,
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT whatsapp_loyalty_points_rate_positive CHECK (points_per_currency_unit > 0 AND points_per_currency_unit <= 1),
  CONSTRAINT whatsapp_loyalty_minimum_positive CHECK (minimum_order_amount >= 0)
);

CREATE TABLE IF NOT EXISTS private.whatsapp_loyalty_ledger (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  customer_phone_hash text NOT NULL CHECK (length(customer_phone_hash) BETWEEN 32 AND 128),
  order_id uuid REFERENCES public.orders(id) ON DELETE RESTRICT,
  entry_type text NOT NULL CHECK (entry_type IN ('earn','redeem','adjustment','expire')),
  points integer NOT NULL CHECK (points <> 0),
  currency text NOT NULL CHECK (length(currency) BETWEEN 3 AND 8),
  note text,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT whatsapp_loyalty_ledger_order_unique UNIQUE (shop_id, order_id, entry_type)
);

CREATE INDEX IF NOT EXISTS whatsapp_loyalty_ledger_customer_idx
 ON private.whatsapp_loyalty_ledger(shop_id, customer_phone_hash, created_at DESC);

ALTER TABLE private.whatsapp_loyalty_settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_loyalty_ledger ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.whatsapp_loyalty_settings, private.whatsapp_loyalty_ledger FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON private.whatsapp_loyalty_settings TO service_role;
GRANT SELECT, INSERT ON private.whatsapp_loyalty_ledger TO service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_loyalty_customer_statement(
 p_shop_id uuid,
 p_customer_phone text,
 p_customer_phone_hash text
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
 v_phone text;
 v_earned integer := 0;
 v_balances jsonb;
 v_history jsonb;
 v_enabled boolean := true;
BEGIN
 IF auth.role() IS NOT NULL AND auth.role() <> 'service_role' THEN
   RAISE EXCEPTION 'Service role required';
 END IF;
 v_phone := regexp_replace(COALESCE(p_customer_phone,''), '[^0-9]', '', 'g');
 IF p_shop_id IS NULL OR v_phone !~ '^[0-9]{8,15}$'
    OR p_customer_phone_hash !~ '^[0-9a-f]{64}$' THEN
   RAISE EXCEPTION 'Invalid loyalty customer identity';
 END IF;
 SELECT COALESCE(s.enabled,true) INTO v_enabled
 FROM (SELECT true) seed
 LEFT JOIN private.whatsapp_loyalty_settings s ON s.shop_id=p_shop_id;

 IF v_enabled THEN
   WITH eligible AS (
     SELECT o.id,o.currency,o.total_amount,
       floor(o.total_amount * COALESCE(cfg.points_per_currency_unit,0.001))::integer points
     FROM public.orders o
     LEFT JOIN private.whatsapp_loyalty_settings cfg ON cfg.shop_id=o.shop_id
     WHERE o.shop_id=p_shop_id
       AND regexp_replace(COALESCE(o.customer_phone,''),'[^0-9]','','g')=v_phone
       AND o.payment_status='paid' AND o.status<>'cancelled'
       AND o.total_amount >= COALESCE(cfg.minimum_order_amount,1000)
       AND floor(o.total_amount * COALESCE(cfg.points_per_currency_unit,0.001)) >= 1
   )
   INSERT INTO private.whatsapp_loyalty_ledger(shop_id,customer_phone_hash,order_id,entry_type,points,currency,note)
   SELECT p_shop_id,p_customer_phone_hash,e.id,'earn',e.points,e.currency,'Pointi za oda iliyolipwa na kuthibitishwa'
   FROM eligible e
   ON CONFLICT (shop_id,order_id,entry_type) DO NOTHING;
 END IF;

 SELECT COALESCE(jsonb_agg(jsonb_build_object('currency',b.currency,'points',b.points) ORDER BY b.currency),'[]'::jsonb)
 INTO v_balances
 FROM (
   SELECT currency,sum(points)::integer points
   FROM private.whatsapp_loyalty_ledger
   WHERE shop_id=p_shop_id AND customer_phone_hash=p_customer_phone_hash
   GROUP BY currency HAVING sum(points)<>0
 ) b;

 SELECT COALESCE(jsonb_agg(jsonb_build_object(
   'entry_type',h.entry_type,'points',h.points,'currency',h.currency,'note',h.note,'created_at',h.created_at
 ) ORDER BY h.created_at DESC),'[]'::jsonb)
 INTO v_history
 FROM (
   SELECT entry_type,points,currency,note,created_at
   FROM private.whatsapp_loyalty_ledger
   WHERE shop_id=p_shop_id AND customer_phone_hash=p_customer_phone_hash
   ORDER BY created_at DESC LIMIT 10
 ) h;

 RETURN jsonb_build_object('enabled',v_enabled,'balances',v_balances,'history',v_history,
   'earn_rule','Pointi 1 kwa kila TSh 1,000 ya oda iliyolipwa; kiwango kinaweza kusanidiwa na duka.',
   'redemption_enabled',false);
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_loyalty_customer_statement(uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_loyalty_customer_statement(uuid,text,text) TO service_role;

