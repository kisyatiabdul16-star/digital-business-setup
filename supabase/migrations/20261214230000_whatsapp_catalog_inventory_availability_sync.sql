-- Keep the native WhatsApp catalogue availability aligned with tracked stock.
CREATE OR REPLACE FUNCTION private.whatsapp_product_catalog_snapshot(
  p_shop_id uuid,
  p_product_id uuid
)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path TO ''
AS $function$
  SELECT pg_catalog.jsonb_build_object(
    'product_id',p.id,
    'name',p.name,
    'description',COALESCE(p.description,''),
    'price',p.price,
    'image_url',p.image_url,
    'is_available',(
      p.is_available
      AND (
        NOT COALESCE(ps.tracking_enabled,false)
        OR COALESCE(inv.available_quantity,0)>0
      )
    ),
    'category',COALESCE(sc.name,'General'),
    'currency',s.currency,
    'shop_slug',s.slug,
    'shop_name',s.shop_name
  )
  FROM public.products p
  JOIN public.shops s ON s.id=p.shop_id
  LEFT JOIN public.shop_categories sc ON sc.id=p.category_id AND sc.shop_id=p.shop_id
  LEFT JOIN private.inventory_product_settings ps
    ON ps.shop_id=p.shop_id AND ps.product_id=p.id
  LEFT JOIN LATERAL (
    SELECT pg_catalog.sum(b.available)::bigint AS available_quantity
    FROM private.inventory_balances b
    JOIN private.inventory_locations l
      ON l.id=b.location_id AND l.shop_id=b.shop_id
    WHERE b.shop_id=p.shop_id
      AND b.product_id=p.id
      AND l.is_active=true
  ) inv ON true
  WHERE p.shop_id=p_shop_id AND p.id=p_product_id;
$function$;

CREATE OR REPLACE FUNCTION private.queue_whatsapp_catalog_product(
  p_shop_id uuid,
  p_product_id uuid
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_snapshot jsonb;
BEGIN
  v_snapshot:=private.whatsapp_product_catalog_snapshot(p_shop_id,p_product_id);
  IF v_snapshot IS NULL THEN RETURN; END IF;

  INSERT INTO private.whatsapp_catalog_sync_queue(
    shop_id,product_id,operation,product_snapshot,status,
    attempt_count,next_attempt_at,updated_at
  )
  VALUES(p_shop_id,p_product_id,'upsert',v_snapshot,'pending',0,pg_catalog.now(),pg_catalog.now())
  ON CONFLICT(shop_id,product_id) DO UPDATE
    SET operation='upsert',
        product_snapshot=EXCLUDED.product_snapshot,
        status='pending',
        attempt_count=0,
        next_attempt_at=pg_catalog.now(),
        last_error_code=NULL,
        updated_at=pg_catalog.now();
END;
$function$;

CREATE OR REPLACE FUNCTION private.queue_whatsapp_product_catalog_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
BEGIN
  IF TG_OP='DELETE' THEN
    INSERT INTO private.whatsapp_catalog_sync_queue(
      shop_id,product_id,operation,product_snapshot,status
    )
    VALUES(OLD.shop_id,OLD.id,'delete',
      pg_catalog.jsonb_build_object('product_id',OLD.id,'name',OLD.name),'pending')
    ON CONFLICT(shop_id,product_id) DO UPDATE
      SET operation='delete',product_snapshot=EXCLUDED.product_snapshot,
          status='pending',attempt_count=0,next_attempt_at=pg_catalog.now(),
          last_error_code=NULL,updated_at=pg_catalog.now();
    RETURN NULL;
  END IF;

  IF TG_OP='UPDATE' AND OLD.shop_id IS DISTINCT FROM NEW.shop_id THEN
    INSERT INTO private.whatsapp_catalog_sync_queue(
      shop_id,product_id,operation,product_snapshot,status
    )
    VALUES(OLD.shop_id,OLD.id,'delete',
      pg_catalog.jsonb_build_object('product_id',OLD.id),'pending')
    ON CONFLICT(shop_id,product_id) DO UPDATE
      SET operation='delete',product_snapshot=EXCLUDED.product_snapshot,
          status='pending',attempt_count=0,next_attempt_at=pg_catalog.now(),
          last_error_code=NULL,updated_at=pg_catalog.now();
  END IF;

  PERFORM private.queue_whatsapp_catalog_product(NEW.shop_id,NEW.id);
  RETURN NULL;
END;
$function$;

CREATE OR REPLACE FUNCTION private.queue_whatsapp_inventory_catalog_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_shop_id uuid;
  v_product_id uuid;
BEGIN
  IF TG_OP='DELETE' THEN
    v_shop_id:=OLD.shop_id;
    v_product_id:=OLD.product_id;
  ELSE
    v_shop_id:=NEW.shop_id;
    v_product_id:=NEW.product_id;
  END IF;

  PERFORM private.queue_whatsapp_catalog_product(v_shop_id,v_product_id);
  RETURN NULL;
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_enqueue_catalog_for_shop(p_shop_id uuid)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_product record;
  v_count integer:=0;
BEGIN
  IF p_shop_id IS NULL THEN RAISE EXCEPTION 'Shop id is required'; END IF;
  FOR v_product IN
    SELECT p.id FROM public.products p WHERE p.shop_id=p_shop_id ORDER BY p.id
  LOOP
    PERFORM private.queue_whatsapp_catalog_product(p_shop_id,v_product.id);
    v_count:=v_count+1;
  END LOOP;
  RETURN v_count;
END;
$function$;

DROP TRIGGER IF EXISTS inventory_balances_whatsapp_catalog_queue ON private.inventory_balances;
CREATE TRIGGER inventory_balances_whatsapp_catalog_queue
AFTER INSERT OR UPDATE OR DELETE ON private.inventory_balances
FOR EACH ROW EXECUTE FUNCTION private.queue_whatsapp_inventory_catalog_change();

DROP TRIGGER IF EXISTS inventory_product_settings_whatsapp_catalog_queue ON private.inventory_product_settings;
CREATE TRIGGER inventory_product_settings_whatsapp_catalog_queue
AFTER INSERT OR UPDATE OR DELETE ON private.inventory_product_settings
FOR EACH ROW EXECUTE FUNCTION private.queue_whatsapp_inventory_catalog_change();

REVOKE ALL ON FUNCTION private.whatsapp_product_catalog_snapshot(uuid,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION private.queue_whatsapp_catalog_product(uuid,uuid) FROM PUBLIC,anon,authenticated;
