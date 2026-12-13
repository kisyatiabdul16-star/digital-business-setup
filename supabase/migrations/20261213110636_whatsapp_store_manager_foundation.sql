-- Khan Digital WhatsApp Store Manager foundation.
-- Additive-only migration. Existing catalogue and order flows are untouched.
BEGIN;

CREATE TABLE IF NOT EXISTS private.whatsapp_link_codes (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  owner_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  code_hash text NOT NULL UNIQUE CHECK (code_hash ~ '^[0-9a-f]{64}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL DEFAULT (now() + interval '10 minutes'),
  consumed_at timestamptz,
  revoked_at timestamptz
);
CREATE INDEX IF NOT EXISTS whatsapp_link_codes_owner_created_idx
  ON private.whatsapp_link_codes (owner_id, created_at DESC);

CREATE TABLE IF NOT EXISTS private.whatsapp_merchant_operators (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  sender_hash text NOT NULL CHECK (sender_hash ~ '^[0-9a-f]{64}$'),
  operator_role text NOT NULL DEFAULT 'owner' CHECK (operator_role IN ('owner','manager','staff')),
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','revoked')),
  linked_at timestamptz NOT NULL DEFAULT now(),
  revoked_at timestamptz,
  UNIQUE (shop_id, sender_hash)
);
CREATE UNIQUE INDEX IF NOT EXISTS whatsapp_one_active_owner_operator_idx
  ON private.whatsapp_merchant_operators (shop_id)
  WHERE operator_role = 'owner' AND status = 'active';
CREATE INDEX IF NOT EXISTS whatsapp_merchant_operators_sender_idx
  ON private.whatsapp_merchant_operators (sender_hash, status);

CREATE TABLE IF NOT EXISTS private.whatsapp_sender_rate_limits (
  sender_hash text NOT NULL CHECK (sender_hash ~ '^[0-9a-f]{64}$'),
  window_started_at timestamptz NOT NULL,
  request_count integer NOT NULL DEFAULT 1 CHECK (request_count > 0),
  PRIMARY KEY (sender_hash, window_started_at)
);

CREATE TABLE IF NOT EXISTS private.whatsapp_webhook_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  provider_message_id text NOT NULL UNIQUE,
  receiver_phone_number_id text NOT NULL,
  sender_hash text NOT NULL CHECK (sender_hash ~ '^[0-9a-f]{64}$'),
  message_type text NOT NULL,
  payload_hash text NOT NULL CHECK (payload_hash ~ '^[0-9a-f]{64}$'),
  processing_status text NOT NULL DEFAULT 'received' CHECK (processing_status IN ('received','processed','ignored','failed')),
  attempt_count integer NOT NULL DEFAULT 1 CHECK (attempt_count BETWEEN 1 AND 5),
  error_code text,
  received_at timestamptz NOT NULL DEFAULT now(),
  processed_at timestamptz
);
CREATE INDEX IF NOT EXISTS whatsapp_webhook_events_received_idx
  ON private.whatsapp_webhook_events (received_at DESC);

CREATE TABLE IF NOT EXISTS private.whatsapp_command_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  sender_hash text NOT NULL CHECK (sender_hash ~ '^[0-9a-f]{64}$'),
  action_type text NOT NULL CHECK (action_type IN ('add_product')),
  action_payload jsonb NOT NULL CHECK (
    pg_catalog.jsonb_typeof(action_payload) = 'object'
    AND pg_catalog.pg_column_size(action_payload) <= 4096
  ),
  confirmation_hash text NOT NULL CHECK (confirmation_hash ~ '^[0-9a-f]{64}$'),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','executed','cancelled','expired','failed')),
  created_at timestamptz NOT NULL DEFAULT now(),
  expires_at timestamptz NOT NULL DEFAULT (now() + interval '5 minutes'),
  executed_at timestamptz,
  UNIQUE (sender_hash, confirmation_hash)
);
CREATE INDEX IF NOT EXISTS whatsapp_command_sessions_pending_idx
  ON private.whatsapp_command_sessions (sender_hash, expires_at DESC)
  WHERE status = 'pending';

CREATE TABLE IF NOT EXISTS private.whatsapp_command_audit (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  actor_user_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  sender_hash text NOT NULL CHECK (sender_hash ~ '^[0-9a-f]{64}$'),
  request_id uuid NOT NULL UNIQUE,
  action_type text NOT NULL,
  result text NOT NULL CHECK (result IN ('success','rejected','failed')),
  target_id uuid,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (pg_catalog.jsonb_typeof(metadata) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS whatsapp_command_audit_shop_created_idx
  ON private.whatsapp_command_audit (shop_id, created_at DESC);

CREATE TABLE IF NOT EXISTS private.whatsapp_shop_connections (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL UNIQUE REFERENCES public.shops(id) ON DELETE CASCADE,
  waba_id text,
  phone_number_id text UNIQUE,
  display_phone_number text,
  catalog_id text,
  access_token_secret_id uuid,
  connection_status text NOT NULL DEFAULT 'not_connected'
    CHECK (connection_status IN ('not_connected','pending','active','paused','disconnected','error')),
  connected_at timestamptz,
  last_error_code text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (connection_status <> 'active' OR
    (waba_id IS NOT NULL AND phone_number_id IS NOT NULL AND access_token_secret_id IS NOT NULL))
);

COMMENT ON TABLE private.whatsapp_shop_connections IS
  'WhatsApp Business Platform connection metadata. Access tokens belong in Supabase Vault; only a Vault secret id is stored here.';
COMMENT ON TABLE private.whatsapp_merchant_operators IS
  'Authorized manager identities represented by keyed hashes of WhatsApp sender IDs; raw sender phone numbers are not stored.';
COMMENT ON TABLE private.whatsapp_webhook_events IS
  'Webhook deduplication and processing metadata only; raw incoming messages are not persisted.';
COMMENT ON TABLE private.whatsapp_command_audit IS
  'Append-only audit trail for actions initiated through WhatsApp.';

ALTER TABLE private.whatsapp_link_codes ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_merchant_operators ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_sender_rate_limits ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_webhook_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_command_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_command_audit ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_shop_connections ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE
  private.whatsapp_link_codes,
  private.whatsapp_merchant_operators,
  private.whatsapp_sender_rate_limits,
  private.whatsapp_webhook_events,
  private.whatsapp_command_sessions,
  private.whatsapp_command_audit,
  private.whatsapp_shop_connections
FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION private.reject_whatsapp_audit_mutation()
RETURNS trigger LANGUAGE plpgsql SET search_path = ''
AS $function$
BEGIN
  RAISE EXCEPTION 'WhatsApp command audit is append-only';
END;
$function$;

DROP TRIGGER IF EXISTS whatsapp_command_audit_no_update_delete ON private.whatsapp_command_audit;
CREATE TRIGGER whatsapp_command_audit_no_update_delete
  BEFORE UPDATE OR DELETE ON private.whatsapp_command_audit
  FOR EACH ROW EXECUTE FUNCTION private.reject_whatsapp_audit_mutation();
DROP TRIGGER IF EXISTS whatsapp_command_audit_no_truncate ON private.whatsapp_command_audit;
CREATE TRIGGER whatsapp_command_audit_no_truncate
  BEFORE TRUNCATE ON private.whatsapp_command_audit
  FOR EACH STATEMENT EXECUTE FUNCTION private.reject_whatsapp_audit_mutation();

CREATE OR REPLACE FUNCTION public.whatsapp_issue_link_code(p_owner_id uuid, p_code_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_shop_name text;
  v_expires_at timestamptz;
BEGIN
  IF p_owner_id IS NULL OR p_code_hash IS NULL OR p_code_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid link request';
  END IF;
  SELECT s.id, s.shop_name INTO v_shop_id, v_shop_name
  FROM public.shops AS s
  WHERE s.owner_id = p_owner_id AND s.status = 'active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Active shop not found'; END IF;
  IF EXISTS (
    SELECT 1 FROM private.whatsapp_merchant_operators AS o
    WHERE o.shop_id = v_shop_id AND o.operator_role = 'owner' AND o.status = 'active'
  ) THEN
    RAISE EXCEPTION 'A WhatsApp owner number is already linked. Disconnect it first.';
  END IF;
  UPDATE private.whatsapp_link_codes SET revoked_at = pg_catalog.now()
  WHERE owner_id = p_owner_id AND consumed_at IS NULL AND revoked_at IS NULL;
  INSERT INTO private.whatsapp_link_codes (shop_id, owner_id, code_hash)
  VALUES (v_shop_id, p_owner_id, p_code_hash)
  RETURNING expires_at INTO v_expires_at;
  RETURN pg_catalog.jsonb_build_object('shop_id',v_shop_id,'shop_name',v_shop_name,'expires_at',v_expires_at);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_owner_link_status(p_owner_id uuid)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_shop_name text;
  v_linked boolean := false;
  v_operator_count integer := 0;
  v_linked_at timestamptz;
BEGIN
  SELECT s.id, s.shop_name INTO v_shop_id, v_shop_name
  FROM public.shops AS s WHERE s.owner_id = p_owner_id AND s.status = 'active';
  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object('has_shop',false,'linked',false,'operator_count',0);
  END IF;
  SELECT
    pg_catalog.count(*) FILTER (WHERE o.operator_role='owner') > 0,
    pg_catalog.count(*),
    pg_catalog.max(o.linked_at) FILTER (WHERE o.operator_role='owner')
  INTO v_linked,v_operator_count,v_linked_at
  FROM private.whatsapp_merchant_operators AS o
  WHERE o.shop_id=v_shop_id AND o.status='active';
  RETURN pg_catalog.jsonb_build_object(
    'has_shop',true,'shop_id',v_shop_id,'shop_name',v_shop_name,
    'linked',COALESCE(v_linked,false),'operator_count',COALESCE(v_operator_count,0),'linked_at',v_linked_at
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_revoke_owner_link(p_owner_id uuid)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_shop_id uuid;
BEGIN
  SELECT s.id INTO v_shop_id FROM public.shops AS s WHERE s.owner_id=p_owner_id;
  IF NOT FOUND THEN RETURN false; END IF;
  UPDATE private.whatsapp_merchant_operators
  SET status='revoked',revoked_at=pg_catalog.now()
  WHERE shop_id=v_shop_id AND user_id=p_owner_id AND operator_role='owner' AND status='active';
  UPDATE private.whatsapp_link_codes
  SET revoked_at=pg_catalog.now()
  WHERE owner_id=p_owner_id AND consumed_at IS NULL AND revoked_at IS NULL;
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_record_webhook_event(
  p_provider_message_id text,p_receiver_phone_number_id text,p_sender_hash text,p_message_type text,p_payload_hash text
)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_accepted boolean := false;
BEGIN
  IF p_provider_message_id IS NULL OR pg_catalog.length(p_provider_message_id)>200
    OR p_receiver_phone_number_id IS NULL
    OR p_sender_hash !~ '^[0-9a-f]{64}$'
    OR p_payload_hash !~ '^[0-9a-f]{64}$'
    OR p_message_type NOT IN ('text','interactive','image','document','audio','video','button','unknown') THEN
    RAISE EXCEPTION 'Invalid WhatsApp webhook event';
  END IF;
  INSERT INTO private.whatsapp_webhook_events(
    provider_message_id,receiver_phone_number_id,sender_hash,message_type,payload_hash
  ) VALUES (p_provider_message_id,p_receiver_phone_number_id,p_sender_hash,p_message_type,p_payload_hash)
  ON CONFLICT (provider_message_id) DO UPDATE
    SET processing_status='received',
        attempt_count=private.whatsapp_webhook_events.attempt_count+1,
        error_code=NULL,received_at=pg_catalog.now(),processed_at=NULL
    WHERE private.whatsapp_webhook_events.processing_status='failed'
      AND private.whatsapp_webhook_events.attempt_count<5
  RETURNING true INTO v_accepted;
  RETURN COALESCE(v_accepted,false);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_finish_webhook_event(
  p_provider_message_id text,p_status text,p_error_code text DEFAULT NULL
)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
BEGIN
  IF p_status NOT IN ('processed','ignored','failed') THEN RAISE EXCEPTION 'Invalid webhook result'; END IF;
  UPDATE private.whatsapp_webhook_events
  SET processing_status=p_status,
      error_code=CASE WHEN p_status='failed' THEN NULLIF(pg_catalog.left(COALESCE(p_error_code,'processing_failed'),64),'') ELSE NULL END,
      processed_at=CASE WHEN p_status IN ('processed','ignored') THEN pg_catalog.now() ELSE NULL END
  WHERE provider_message_id=p_provider_message_id;
  RETURN FOUND;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_consume_sender_limit(p_sender_hash text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_bucket timestamptz; v_count integer;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN RETURN false; END IF;
  v_bucket := pg_catalog.to_timestamp(pg_catalog.floor(pg_catalog.date_part('epoch', pg_catalog.now())/600)*600);
  INSERT INTO private.whatsapp_sender_rate_limits(sender_hash,window_started_at,request_count)
  VALUES(p_sender_hash,v_bucket,1)
  ON CONFLICT(sender_hash,window_started_at)
  DO UPDATE SET request_count=private.whatsapp_sender_rate_limits.request_count+1
  RETURNING request_count INTO v_count;
  RETURN v_count<=20;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_complete_link(p_code_hash text,p_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_code private.whatsapp_link_codes%ROWTYPE; v_shop_name text;
BEGIN
  IF p_code_hash IS NULL OR p_code_hash !~ '^[0-9a-f]{64}$'
    OR p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$' THEN RETURN NULL; END IF;
  SELECT * INTO v_code FROM private.whatsapp_link_codes AS c
  WHERE c.code_hash=p_code_hash AND c.consumed_at IS NULL AND c.revoked_at IS NULL
    AND c.expires_at>pg_catalog.now() FOR UPDATE;
  IF NOT FOUND THEN RETURN NULL; END IF;
  IF EXISTS (
    SELECT 1 FROM private.whatsapp_merchant_operators AS o
    WHERE o.shop_id=v_code.shop_id AND o.operator_role='owner' AND o.status='active'
      AND o.sender_hash<>p_sender_hash
  ) THEN RETURN NULL; END IF;
  SELECT s.shop_name INTO v_shop_name FROM public.shops AS s
  WHERE s.id=v_code.shop_id AND s.owner_id=v_code.owner_id AND s.status='active';
  IF NOT FOUND THEN RETURN NULL; END IF;
  INSERT INTO private.whatsapp_merchant_operators(shop_id,user_id,sender_hash,operator_role,status)
  VALUES(v_code.shop_id,v_code.owner_id,p_sender_hash,'owner','active')
  ON CONFLICT(shop_id,sender_hash) DO UPDATE
    SET user_id=EXCLUDED.user_id,operator_role='owner',status='active',linked_at=pg_catalog.now(),revoked_at=NULL;
  UPDATE private.whatsapp_link_codes SET consumed_at=pg_catalog.now() WHERE id=v_code.id;
  INSERT INTO private.whatsapp_command_audit(shop_id,actor_user_id,sender_hash,request_id,action_type,result,metadata)
  VALUES(v_code.shop_id,v_code.owner_id,p_sender_hash,v_code.id,'link_whatsapp_operator','success','{}'::jsonb)
  ON CONFLICT(request_id) DO NOTHING;
  RETURN pg_catalog.jsonb_build_object('shop_id',v_code.shop_id,'shop_name',v_shop_name,'linked',true);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_context(p_sender_hash text)
RETURNS TABLE(shop_id uuid,shop_name text,user_id uuid,operator_role text)
LANGUAGE sql SECURITY DEFINER SET search_path = ''
AS $function$
  SELECT s.id,s.shop_name,o.user_id,o.operator_role
  FROM private.whatsapp_merchant_operators AS o
  JOIN public.shops AS s ON s.id=o.shop_id
  WHERE o.sender_hash=p_sender_hash AND o.status='active' AND s.status='active'
  ORDER BY o.linked_at DESC LIMIT 1
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_summary(p_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_shop_id uuid; v_shop_name text;
BEGIN
  SELECT c.shop_id,c.shop_name INTO v_shop_id,v_shop_name
  FROM public.whatsapp_manager_context(p_sender_hash) AS c;
  IF NOT FOUND THEN RAISE EXCEPTION 'WhatsApp operator not linked'; END IF;
  RETURN pg_catalog.jsonb_build_object(
    'shop_name',v_shop_name,
    'products_total',(SELECT pg_catalog.count(*) FROM public.products p WHERE p.shop_id=v_shop_id),
    'products_available',(SELECT pg_catalog.count(*) FROM public.products p WHERE p.shop_id=v_shop_id AND p.is_available),
    'orders_total',(SELECT pg_catalog.count(*) FROM public.orders o WHERE o.shop_id=v_shop_id),
    'orders_pending',(SELECT pg_catalog.count(*) FROM public.orders o WHERE o.shop_id=v_shop_id AND o.status='pending'),
    'orders_today',(SELECT pg_catalog.count(*) FROM public.orders o WHERE o.shop_id=v_shop_id AND o.created_at>=pg_catalog.date_trunc('day',pg_catalog.now()))
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_products(p_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_shop_id uuid;
BEGIN
  SELECT c.shop_id INTO v_shop_id FROM public.whatsapp_manager_context(p_sender_hash) AS c;
  IF NOT FOUND THEN RAISE EXCEPTION 'WhatsApp operator not linked'; END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('name',q.name,'price',q.price,'available',q.is_available) ORDER BY q.created_at DESC)
    FROM (SELECT p.name,p.price,p.is_available,p.created_at FROM public.products p WHERE p.shop_id=v_shop_id ORDER BY p.created_at DESC LIMIT 10) q
  ),'[]'::jsonb);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_orders(p_sender_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_shop_id uuid;
BEGIN
  SELECT c.shop_id INTO v_shop_id FROM public.whatsapp_manager_context(p_sender_hash) AS c;
  IF NOT FOUND THEN RAISE EXCEPTION 'WhatsApp operator not linked'; END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'reference',q.order_reference,'status',q.status,'total',q.total_amount,'currency',q.currency,'created_at',q.created_at
    ) ORDER BY q.created_at DESC)
    FROM (SELECT o.order_reference,o.status,o.total_amount,o.currency,o.created_at
      FROM public.orders o WHERE o.shop_id=v_shop_id ORDER BY o.created_at DESC LIMIT 5) q
  ),'[]'::jsonb);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_prepare_add_product(
  p_sender_hash text,p_name text,p_price numeric,p_confirmation_hash text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE v_shop_id uuid; v_role text; v_session_id uuid; v_expires_at timestamptz;
BEGIN
  SELECT c.shop_id,c.operator_role INTO v_shop_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) AS c;
  IF NOT FOUND OR v_role NOT IN ('owner','manager') THEN RAISE EXCEPTION 'Permission denied'; END IF;
  IF p_name IS NULL OR pg_catalog.char_length(pg_catalog.btrim(p_name))<1
    OR pg_catalog.char_length(pg_catalog.btrim(p_name))>150
    OR p_price IS NULL OR p_price<=0 OR p_price>999999999999.99
    OR p_price<>pg_catalog.round(p_price,2)
    OR p_confirmation_hash IS NULL OR p_confirmation_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid product details';
  END IF;
  IF EXISTS(SELECT 1 FROM public.products p WHERE p.shop_id=v_shop_id
    AND pg_catalog.lower(pg_catalog.btrim(p.name))=pg_catalog.lower(pg_catalog.btrim(p_name))) THEN
    RAISE EXCEPTION 'A product with this name already exists';
  END IF;
  INSERT INTO private.whatsapp_command_sessions(shop_id,sender_hash,action_type,action_payload,confirmation_hash)
  VALUES(v_shop_id,p_sender_hash,'add_product',pg_catalog.jsonb_build_object('name',pg_catalog.btrim(p_name),'price',p_price),p_confirmation_hash)
  RETURNING id,expires_at INTO v_session_id,v_expires_at;
  RETURN pg_catalog.jsonb_build_object('session_id',v_session_id,'name',pg_catalog.btrim(p_name),'price',p_price,'expires_at',v_expires_at,'requires_confirmation',true);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_confirm_add_product(p_sender_hash text,p_confirmation_hash text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
DECLARE
  v_session private.whatsapp_command_sessions%ROWTYPE;
  v_user_id uuid;
  v_role text;
  v_product_id uuid;
  v_name text;
  v_price numeric;
BEGIN
  SELECT c.* INTO v_session FROM private.whatsapp_command_sessions c
  WHERE c.sender_hash=p_sender_hash AND c.confirmation_hash=p_confirmation_hash
    AND c.action_type='add_product' AND c.status='pending'
  FOR UPDATE;
  IF NOT FOUND THEN RETURN pg_catalog.jsonb_build_object('success',false,'reason','confirmation_not_found'); END IF;
  IF v_session.expires_at<=pg_catalog.now() THEN
    UPDATE private.whatsapp_command_sessions SET status='expired' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','confirmation_expired');
  END IF;
  SELECT c.user_id,c.operator_role INTO v_user_id,v_role
  FROM public.whatsapp_manager_context(p_sender_hash) c WHERE c.shop_id=v_session.shop_id;
  IF NOT FOUND OR v_role NOT IN ('owner','manager') THEN
    UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','permission_denied');
  END IF;
  v_name:=v_session.action_payload->>'name';
  v_price:=(v_session.action_payload->>'price')::numeric;
  IF EXISTS(SELECT 1 FROM public.products p WHERE p.shop_id=v_session.shop_id
    AND pg_catalog.lower(pg_catalog.btrim(p.name))=pg_catalog.lower(pg_catalog.btrim(v_name))) THEN
    UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    RETURN pg_catalog.jsonb_build_object('success',false,'reason','duplicate_product');
  END IF;
  INSERT INTO public.products(shop_id,name,price,is_available) VALUES(v_session.shop_id,v_name,v_price,true)
  RETURNING id INTO v_product_id;
  UPDATE private.whatsapp_command_sessions SET status='executed',executed_at=pg_catalog.now() WHERE id=v_session.id;
  INSERT INTO private.whatsapp_command_audit(shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata)
  VALUES(v_session.shop_id,v_user_id,p_sender_hash,v_session.id,'add_product','success',v_product_id,
    pg_catalog.jsonb_build_object('name',v_name,'price',v_price));
  RETURN pg_catalog.jsonb_build_object('success',true,'product_id',v_product_id,'name',v_name,'price',v_price);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_cancel_action(p_sender_hash text,p_confirmation_hash text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = ''
AS $function$
BEGIN
  UPDATE private.whatsapp_command_sessions
  SET status='cancelled'
  WHERE sender_hash=p_sender_hash AND confirmation_hash=p_confirmation_hash AND status='pending';
  RETURN FOUND;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_issue_link_code(uuid,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_owner_link_status(uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_revoke_owner_link(uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_record_webhook_event(text,text,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_finish_webhook_event(text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_consume_sender_limit(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_complete_link(text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_context(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_summary(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_products(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_orders(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_prepare_add_product(text,text,numeric,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_confirm_add_product(text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_cancel_action(text,text) FROM PUBLIC,anon,authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_issue_link_code(uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_owner_link_status(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_revoke_owner_link(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_record_webhook_event(text,text,text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_finish_webhook_event(text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_consume_sender_limit(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_complete_link(text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_context(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_summary(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_products(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_orders(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_prepare_add_product(text,text,numeric,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_confirm_add_product(text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_cancel_action(text,text) TO service_role;

COMMIT;
