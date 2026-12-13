-- Meta Embedded Signup, secure per-shop credentials and automatic product catalogue sync.
-- Additive: keeps existing Khan Digital products and orders as the only source of truth.
BEGIN;

ALTER TABLE private.whatsapp_shop_connections
  ADD COLUMN IF NOT EXISTS business_id text,
  ADD COLUMN IF NOT EXISTS token_expires_at timestamptz,
  ADD COLUMN IF NOT EXISTS catalog_status text NOT NULL DEFAULT 'needs_catalog'
    CHECK (catalog_status IN ('needs_catalog','ready','missing_permissions','syncing','error')),
  ADD COLUMN IF NOT EXISTS last_catalog_sync_at timestamptz,
  ADD COLUMN IF NOT EXISTS last_catalog_sync_error text;

CREATE TABLE IF NOT EXISTS private.whatsapp_catalog_items (
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  product_id uuid NOT NULL,
  catalog_id text NOT NULL,
  product_item_id text NOT NULL,
  retailer_id text NOT NULL,
  synced_hash text NOT NULL CHECK (synced_hash ~ '^[0-9a-f]{64}$'),
  synced_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (shop_id, product_id),
  UNIQUE (catalog_id, retailer_id),
  UNIQUE (product_item_id)
);

CREATE TABLE IF NOT EXISTS private.whatsapp_catalog_sync_queue (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  product_id uuid NOT NULL,
  operation text NOT NULL CHECK (operation IN ('upsert','delete')),
  product_snapshot jsonb NOT NULL CHECK (pg_catalog.jsonb_typeof(product_snapshot)='object'),
  status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending','processing','synced','failed')),
  attempt_count integer NOT NULL DEFAULT 0 CHECK (attempt_count BETWEEN 0 AND 8),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_error_code text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (shop_id,product_id)
);
CREATE INDEX IF NOT EXISTS whatsapp_catalog_sync_ready_idx
  ON private.whatsapp_catalog_sync_queue (shop_id,next_attempt_at,created_at)
  WHERE status='pending';

CREATE TABLE IF NOT EXISTS private.whatsapp_connection_audit (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
  actor_user_id uuid REFERENCES auth.users(id) ON DELETE SET NULL,
  action text NOT NULL CHECK (action IN ('connected','catalog_selected','disconnected','sync_started','sync_completed','sync_failed')),
  outcome text NOT NULL CHECK (outcome IN ('success','failed')),
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb CHECK (pg_catalog.jsonb_typeof(metadata)='object'),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS whatsapp_connection_audit_shop_created_idx
  ON private.whatsapp_connection_audit(shop_id,created_at DESC);

ALTER TABLE private.whatsapp_catalog_items ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_catalog_sync_queue ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_connection_audit ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE
  private.whatsapp_catalog_items,
  private.whatsapp_catalog_sync_queue,
  private.whatsapp_connection_audit
FROM PUBLIC,anon,authenticated,service_role;

-- Store the Meta access token only in Vault; never return it to a browser client.
CREATE OR REPLACE FUNCTION public.whatsapp_store_meta_connection(
  p_owner_id uuid,
  p_business_id text,
  p_waba_id text,
  p_phone_number_id text,
  p_display_phone_number text,
  p_access_token text,
  p_token_expires_at timestamptz,
  p_catalog_status text DEFAULT 'needs_catalog'
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_shop_name text;
  v_secret_id uuid;
  v_old_secret_id uuid;
BEGIN
  IF p_owner_id IS NULL
    OR p_waba_id IS NULL OR p_waba_id !~ '^[0-9]{5,30}$'
    OR p_phone_number_id IS NULL OR p_phone_number_id !~ '^[0-9]{5,30}$'
    OR (p_business_id IS NOT NULL AND p_business_id !~ '^[0-9]{5,30}$')
    OR p_access_token IS NULL OR pg_catalog.length(p_access_token)<30
    OR pg_catalog.length(p_access_token)>10000
    OR p_catalog_status NOT IN ('needs_catalog','missing_permissions') THEN
    RAISE EXCEPTION 'Invalid WhatsApp connection details';
  END IF;

  SELECT s.id,s.shop_name INTO v_shop_id,v_shop_name
  FROM public.shops s
  WHERE s.owner_id=p_owner_id AND s.status='active';
  IF NOT FOUND THEN RAISE EXCEPTION 'Active shop not found'; END IF;

  SELECT c.access_token_secret_id INTO v_old_secret_id
  FROM private.whatsapp_shop_connections c
  WHERE c.shop_id=v_shop_id
  FOR UPDATE;

  IF v_old_secret_id IS NULL THEN
    v_secret_id := vault.create_secret(
      p_access_token,
      'khan-whatsapp-' || v_shop_id::text,
      'Meta WhatsApp Cloud API access token for shop ' || v_shop_id::text,
      NULL
    );
  ELSE
    PERFORM vault.update_secret(
      v_old_secret_id,
      p_access_token,
      'khan-whatsapp-' || v_shop_id::text,
      'Meta WhatsApp Cloud API access token for shop ' || v_shop_id::text,
      NULL
    );
    v_secret_id := v_old_secret_id;
  END IF;

  INSERT INTO private.whatsapp_shop_connections(
    shop_id,waba_id,phone_number_id,display_phone_number,business_id,
    access_token_secret_id,connection_status,connected_at,token_expires_at,
    catalog_status,last_error_code,updated_at
  )
  VALUES(
    v_shop_id,p_waba_id,p_phone_number_id,p_display_phone_number,p_business_id,
    v_secret_id,'active',pg_catalog.now(),p_token_expires_at,
    p_catalog_status,NULL,pg_catalog.now()
  )
  ON CONFLICT(shop_id) DO UPDATE
    SET waba_id=EXCLUDED.waba_id,
        phone_number_id=EXCLUDED.phone_number_id,
        display_phone_number=EXCLUDED.display_phone_number,
        business_id=EXCLUDED.business_id,
        access_token_secret_id=EXCLUDED.access_token_secret_id,
        connection_status='active',
        connected_at=pg_catalog.now(),
        token_expires_at=EXCLUDED.token_expires_at,
        catalog_status=EXCLUDED.catalog_status,
        last_error_code=NULL,
        updated_at=pg_catalog.now();

  INSERT INTO private.whatsapp_connection_audit(shop_id,actor_user_id,action,outcome,metadata)
  VALUES(v_shop_id,p_owner_id,'connected','success',
    pg_catalog.jsonb_build_object('waba_id',p_waba_id,'phone_number_id',p_phone_number_id,
      'business_id',p_business_id,'catalog_status',p_catalog_status));

  RETURN pg_catalog.jsonb_build_object(
    'shop_id',v_shop_id,'shop_name',v_shop_name,
    'waba_id',p_waba_id,'phone_number_id',p_phone_number_id,
    'display_phone_number',p_display_phone_number,
    'catalog_status',p_catalog_status
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_meta_connection_status(p_owner_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_result jsonb;
BEGIN
  SELECT pg_catalog.jsonb_build_object(
    'connected',c.connection_status='active',
    'connection_status',c.connection_status,
    'waba_id',c.waba_id,
    'phone_number_id',c.phone_number_id,
    'display_phone_number',c.display_phone_number,
    'business_id',c.business_id,
    'catalog_id',c.catalog_id,
    'catalog_status',c.catalog_status,
    'connected_at',c.connected_at,
    'last_catalog_sync_at',c.last_catalog_sync_at,
    'last_catalog_sync_error',c.last_catalog_sync_error,
    'shop_name',s.shop_name,
    'shop_id',s.id
  ) INTO v_result
  FROM public.shops s
  LEFT JOIN private.whatsapp_shop_connections c ON c.shop_id=s.id
  WHERE s.owner_id=p_owner_id AND s.status='active';
  RETURN COALESCE(v_result,pg_catalog.jsonb_build_object('connected',false,'shop_exists',false));
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_meta_set_catalog(
  p_owner_id uuid,
  p_catalog_id text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_shop_id uuid; v_waba_id text;
BEGIN
  IF p_catalog_id IS NULL OR p_catalog_id !~ '^[0-9]{5,30}$' THEN
    RAISE EXCEPTION 'Invalid catalog id';
  END IF;
  SELECT s.id,c.waba_id INTO v_shop_id,v_waba_id
  FROM public.shops s
  JOIN private.whatsapp_shop_connections c ON c.shop_id=s.id
  WHERE s.owner_id=p_owner_id AND s.status='active' AND c.connection_status='active'
  FOR UPDATE OF c;
  IF NOT FOUND THEN RAISE EXCEPTION 'WhatsApp business number is not connected'; END IF;

  UPDATE private.whatsapp_shop_connections
  SET catalog_id=p_catalog_id,
      catalog_status='syncing',
      last_catalog_sync_error=NULL,
      last_error_code=NULL,
      updated_at=pg_catalog.now()
  WHERE shop_id=v_shop_id;

  PERFORM public.whatsapp_enqueue_catalog_for_shop(v_shop_id);

  INSERT INTO private.whatsapp_connection_audit(shop_id,actor_user_id,action,outcome,metadata)
  VALUES(v_shop_id,p_owner_id,'catalog_selected','success',
    pg_catalog.jsonb_build_object('waba_id',v_waba_id,'catalog_id',p_catalog_id));

  RETURN pg_catalog.jsonb_build_object('shop_id',v_shop_id,'catalog_id',p_catalog_id,'status','syncing');
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_meta_disconnect(p_owner_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_shop_id uuid;
BEGIN
  SELECT s.id INTO v_shop_id FROM public.shops s WHERE s.owner_id=p_owner_id;
  IF NOT FOUND THEN RETURN false; END IF;

  UPDATE private.whatsapp_shop_connections
  SET connection_status='disconnected',catalog_status='needs_catalog',
      catalog_id=NULL,phone_number_id=NULL,updated_at=pg_catalog.now()
  WHERE shop_id=v_shop_id;

  UPDATE private.whatsapp_catalog_sync_queue
  SET status='failed',last_error_code='connection_disconnected',updated_at=pg_catalog.now()
  WHERE shop_id=v_shop_id AND status IN ('pending','processing');

  INSERT INTO private.whatsapp_connection_audit(shop_id,actor_user_id,action,outcome)
  VALUES(v_shop_id,p_owner_id,'disconnected','success');
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_get_meta_token(p_shop_id uuid)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_token text;
BEGIN
  SELECT d.decrypted_secret INTO v_token
  FROM private.whatsapp_shop_connections c
  JOIN vault.decrypted_secrets d ON d.id=c.access_token_secret_id
  WHERE c.shop_id=p_shop_id AND c.connection_status='active';
  RETURN v_token;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_get_meta_webhook_connection(p_phone_number_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_result jsonb;
BEGIN
  SELECT pg_catalog.jsonb_build_object(
    'shop_id',s.id,
    'shop_name',s.shop_name,
    'shop_slug',s.slug,
    'currency',s.currency,
    'catalog_id',c.catalog_id,
    'catalog_status',c.catalog_status,
    'waba_id',c.waba_id,
    'phone_number_id',c.phone_number_id,
    'token',d.decrypted_secret
  ) INTO v_result
  FROM private.whatsapp_shop_connections c
  JOIN public.shops s ON s.id=c.shop_id
  JOIN vault.decrypted_secrets d ON d.id=c.access_token_secret_id
  WHERE c.phone_number_id=p_phone_number_id
    AND c.connection_status='active'
    AND s.status='active'
  LIMIT 1;
  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_enqueue_catalog_for_shop(p_shop_id uuid)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE v_count integer;
BEGIN
  INSERT INTO private.whatsapp_catalog_sync_queue(
    shop_id,product_id,operation,product_snapshot,status,attempt_count,next_attempt_at,updated_at
  )
  SELECT p.shop_id,p.id,'upsert',
    pg_catalog.jsonb_build_object(
      'product_id',p.id,'name',p.name,'description',COALESCE(p.description,''),
      'price',p.price,'image_url',p.image_url,'is_available',p.is_available,
      'category',COALESCE(sc.name,'General'),'currency',s.currency,
      'shop_slug',s.slug,'shop_name',s.shop_name
    ),
    'pending',0,pg_catalog.now(),pg_catalog.now()
  FROM public.products p
  JOIN public.shops s ON s.id=p.shop_id
  LEFT JOIN public.shop_categories sc ON sc.id=p.category_id AND sc.shop_id=p.shop_id
  WHERE p.shop_id=p_shop_id
  ON CONFLICT(shop_id,product_id) DO UPDATE
    SET operation='upsert',
        product_snapshot=EXCLUDED.product_snapshot,
        status='pending',attempt_count=0,next_attempt_at=pg_catalog.now(),
        last_error_code=NULL,updated_at=pg_catalog.now();
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_claim_catalog_sync_jobs(
  p_shop_id uuid,
  p_limit integer DEFAULT 20
)
RETURNS TABLE(
  job_id uuid,
  product_id uuid,
  operation text,
  product_snapshot jsonb,
  catalog_id text,
  product_item_id text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 50 THEN
    RAISE EXCEPTION 'Invalid sync batch size';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM private.whatsapp_shop_connections c
    WHERE c.shop_id=p_shop_id AND c.connection_status='active'
      AND c.catalog_id IS NOT NULL AND c.catalog_status IN ('syncing','ready','error')
  ) THEN
    RETURN;
  END IF;

  RETURN QUERY
  WITH claimed AS (
    SELECT q.id
    FROM private.whatsapp_catalog_sync_queue q
    WHERE q.shop_id=p_shop_id AND q.status='pending'
      AND q.next_attempt_at<=pg_catalog.now()
    ORDER BY q.created_at,q.id
    LIMIT p_limit
    FOR UPDATE SKIP LOCKED
  ),
  changed AS (
    UPDATE private.whatsapp_catalog_sync_queue q
    SET status='processing',attempt_count=q.attempt_count+1,updated_at=pg_catalog.now()
    FROM claimed
    WHERE q.id=claimed.id
    RETURNING q.id,q.product_id,q.operation,q.product_snapshot
  )
  SELECT changed.id,changed.product_id,changed.operation,changed.product_snapshot,
    c.catalog_id,m.product_item_id
  FROM changed
  JOIN private.whatsapp_shop_connections c ON c.shop_id=p_shop_id
  LEFT JOIN private.whatsapp_catalog_items m
    ON m.shop_id=p_shop_id AND m.product_id=changed.product_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_finish_catalog_sync_job(
  p_job_id uuid,
  p_success boolean,
  p_product_item_id text DEFAULT NULL,
  p_error_code text DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_job private.whatsapp_catalog_sync_queue%ROWTYPE;
BEGIN
  SELECT * INTO v_job
  FROM private.whatsapp_catalog_sync_queue q
  WHERE q.id=p_job_id AND q.status='processing'
  FOR UPDATE;
  IF NOT FOUND THEN RETURN false; END IF;

  IF p_success IS TRUE THEN
    IF v_job.operation='delete' THEN
      DELETE FROM private.whatsapp_catalog_items m
      WHERE m.shop_id=v_job.shop_id AND m.product_id=v_job.product_id;
    ELSE
      IF p_product_item_id IS NULL OR pg_catalog.length(p_product_item_id)>100 THEN
        RAISE EXCEPTION 'Meta product item id is required';
      END IF;
      INSERT INTO private.whatsapp_catalog_items(
        shop_id,product_id,catalog_id,product_item_id,retailer_id,synced_hash,synced_at
      )
      SELECT v_job.shop_id,v_job.product_id,c.catalog_id,p_product_item_id,
        v_job.product_id::text,
        encode(extensions.digest(v_job.product_snapshot::text,'sha256'),'hex'),
        pg_catalog.now()
      FROM private.whatsapp_shop_connections c
      WHERE c.shop_id=v_job.shop_id
      ON CONFLICT(shop_id,product_id) DO UPDATE
        SET catalog_id=EXCLUDED.catalog_id,
            product_item_id=EXCLUDED.product_item_id,
            retailer_id=EXCLUDED.retailer_id,
            synced_hash=EXCLUDED.synced_hash,
            synced_at=EXCLUDED.synced_at;
    END IF;

    UPDATE private.whatsapp_catalog_sync_queue
    SET status='synced',last_error_code=NULL,updated_at=pg_catalog.now()
    WHERE id=p_job_id;

    UPDATE private.whatsapp_shop_connections
    SET catalog_status='ready',last_catalog_sync_at=pg_catalog.now(),
        last_catalog_sync_error=NULL,updated_at=pg_catalog.now()
    WHERE shop_id=v_job.shop_id;
  ELSE
    UPDATE private.whatsapp_catalog_sync_queue
    SET status=CASE WHEN attempt_count>=8 THEN 'failed' ELSE 'pending' END,
        last_error_code=pg_catalog.left(COALESCE(p_error_code,'meta_sync_failed'),80),
        next_attempt_at=pg_catalog.now() + (pg_catalog.power(2,pg_catalog.least(attempt_count,8))::integer * interval '1 minute'),
        updated_at=pg_catalog.now()
    WHERE id=p_job_id;

    UPDATE private.whatsapp_shop_connections
    SET catalog_status='error',
        last_catalog_sync_error=pg_catalog.left(COALESCE(p_error_code,'meta_sync_failed'),160),
        updated_at=pg_catalog.now()
    WHERE shop_id=v_job.shop_id;
  END IF;
  RETURN true;
END;
$function$;

-- Every catalogue-relevant product change is captured, including delete.
CREATE OR REPLACE FUNCTION private.queue_whatsapp_product_catalog_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_product_id uuid;
  v_operation text;
  v_snapshot jsonb;
BEGIN
  IF TG_OP='DELETE' THEN
    v_shop_id:=OLD.shop_id;
    v_product_id:=OLD.id;
    v_operation:='delete';
    v_snapshot:=pg_catalog.jsonb_build_object('product_id',OLD.id,'name',OLD.name);
  ELSE
    v_shop_id:=NEW.shop_id;
    v_product_id:=NEW.id;
    v_operation:='upsert';
    SELECT pg_catalog.jsonb_build_object(
      'product_id',NEW.id,'name',NEW.name,'description',COALESCE(NEW.description,''),
      'price',NEW.price,'image_url',NEW.image_url,'is_available',NEW.is_available,
      'category',COALESCE(sc.name,'General'),'currency',s.currency,
      'shop_slug',s.slug,'shop_name',s.shop_name
    ) INTO v_snapshot
    FROM public.shops s
    LEFT JOIN public.shop_categories sc ON sc.id=NEW.category_id AND sc.shop_id=NEW.shop_id
    WHERE s.id=NEW.shop_id;

    IF TG_OP='UPDATE' AND OLD.shop_id IS DISTINCT FROM NEW.shop_id THEN
      INSERT INTO private.whatsapp_catalog_sync_queue(shop_id,product_id,operation,product_snapshot,status)
      VALUES(OLD.shop_id,OLD.id,'delete',pg_catalog.jsonb_build_object('product_id',OLD.id),'pending');
    END IF;
  END IF;

  INSERT INTO private.whatsapp_catalog_sync_queue(shop_id,product_id,operation,product_snapshot,status,
    attempt_count,next_attempt_at,updated_at)
  VALUES(v_shop_id,v_product_id,v_operation,COALESCE(v_snapshot,'{}'::jsonb),'pending',0,pg_catalog.now(),pg_catalog.now())
  ON CONFLICT(shop_id,product_id) DO UPDATE
    SET operation=EXCLUDED.operation,
        product_snapshot=EXCLUDED.product_snapshot,
        status='pending',attempt_count=0,next_attempt_at=pg_catalog.now(),
        last_error_code=NULL,updated_at=pg_catalog.now();

  RETURN COALESCE(NEW,OLD);
END;
$function$;

DROP TRIGGER IF EXISTS products_whatsapp_catalog_queue ON public.products;
CREATE TRIGGER products_whatsapp_catalog_queue
  AFTER INSERT OR UPDATE OF name,description,price,image_url,is_available,category_id,shop_id OR DELETE
  ON public.products
  FOR EACH ROW EXECUTE FUNCTION private.queue_whatsapp_product_catalog_change();

REVOKE ALL ON FUNCTION public.whatsapp_store_meta_connection(uuid,text,text,text,text,text,timestamptz,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_meta_connection_status(uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_meta_set_catalog(uuid,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_meta_disconnect(uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_get_meta_token(uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_get_meta_webhook_connection(text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_enqueue_catalog_for_shop(uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_claim_catalog_sync_jobs(uuid,integer) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_finish_catalog_sync_job(uuid,boolean,text,text) FROM PUBLIC,anon,authenticated;

GRANT EXECUTE ON FUNCTION public.whatsapp_store_meta_connection(uuid,text,text,text,text,text,timestamptz,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_meta_connection_status(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_meta_set_catalog(uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_meta_disconnect(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_get_meta_token(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_get_meta_webhook_connection(text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_enqueue_catalog_for_shop(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_claim_catalog_sync_jobs(uuid,integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_finish_catalog_sync_job(uuid,boolean,text,text) TO service_role;

COMMIT;
