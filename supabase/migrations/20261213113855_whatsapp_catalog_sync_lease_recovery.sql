-- Reclaim stale processing leases so interrupted Meta sync jobs can retry safely.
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
  IF p_shop_id IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 50 THEN
    RAISE EXCEPTION 'Invalid sync batch request';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM private.whatsapp_shop_connections c
    WHERE c.shop_id=p_shop_id
      AND c.connection_status='active'
      AND c.catalog_id IS NOT NULL
      AND c.catalog_status IN ('syncing','ready','error')
  ) THEN
    RETURN;
  END IF;

  -- A worker that crashed or timed out leaves a processing job. Requeue it after
  -- ten minutes; Meta product upserts are keyed by retailer_id and remain idempotent.
  UPDATE private.whatsapp_catalog_sync_queue q
  SET status='pending',
      last_error_code='processing_lease_expired',
      next_attempt_at=pg_catalog.now(),
      updated_at=pg_catalog.now()
  WHERE q.shop_id=p_shop_id
    AND q.status='processing'
    AND q.updated_at < pg_catalog.now()-interval '10 minutes'
    AND q.attempt_count < 8;

  UPDATE private.whatsapp_catalog_sync_queue q
  SET status='failed',
      last_error_code='processing_lease_exhausted',
      updated_at=pg_catalog.now()
  WHERE q.shop_id=p_shop_id
    AND q.status='processing'
    AND q.updated_at < pg_catalog.now()-interval '10 minutes'
    AND q.attempt_count >= 8;

  RETURN QUERY
  WITH claimed AS (
    SELECT q.id
    FROM private.whatsapp_catalog_sync_queue q
    WHERE q.shop_id=p_shop_id
      AND q.status='pending'
      AND q.next_attempt_at<=pg_catalog.now()
    ORDER BY q.created_at,q.id
    LIMIT p_limit
    FOR UPDATE SKIP LOCKED
  ),
  changed AS (
    UPDATE private.whatsapp_catalog_sync_queue q
    SET status='processing',
        attempt_count=q.attempt_count+1,
        updated_at=pg_catalog.now()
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

REVOKE ALL ON FUNCTION public.whatsapp_claim_catalog_sync_jobs(uuid,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_claim_catalog_sync_jobs(uuid,integer) TO service_role;
