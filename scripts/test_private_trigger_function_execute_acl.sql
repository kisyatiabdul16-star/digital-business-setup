-- Run after 20261221200000_restrict_private_trigger_function_execute.sql
-- Checks effective ACLs and confirms trigger execution survives EXECUTE revocation.
BEGIN;

DO $$
DECLARE
  v_name text;
  v_oid oid;
  v_names text[] := ARRAY[
    'enqueue_whatsapp_order_status_notification',
    'enqueue_whatsapp_delivery_status_notification',
    'ensure_inventory_default_location',
    'queue_whatsapp_inventory_catalog_change',
    'queue_whatsapp_product_catalog_change',
    'queue_whatsapp_variant_catalog_change',
    'queue_whatsapp_variant_inventory_catalog_change'
  ];
BEGIN
  FOREACH v_name IN ARRAY v_names LOOP
    SELECT p.oid INTO v_oid
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'private'
      AND p.proname = v_name
      AND p.pronargs = 0
      AND p.prorettype = 'trigger'::regtype
      AND p.prosecdef;

    IF v_oid IS NULL THEN
      RAISE EXCEPTION 'Expected SECURITY DEFINER trigger function missing: %', v_name;
    END IF;

    IF has_function_privilege('anon', v_oid, 'EXECUTE')
       OR has_function_privilege('authenticated', v_oid, 'EXECUTE') THEN
      RAISE EXCEPTION 'Direct EXECUTE remains available on private.%', v_name;
    END IF;

    IF NOT EXISTS (
      SELECT 1 FROM pg_trigger t
      WHERE t.tgfoid = v_oid AND NOT t.tgisinternal
    ) THEN
      RAISE EXCEPTION 'No application trigger references private.%', v_name;
    END IF;
  END LOOP;
END;
$$;

CREATE TEMP TABLE khan_trigger_acl_probe (id integer PRIMARY KEY);
CREATE TEMP TABLE khan_trigger_acl_hits (id integer NOT NULL);

CREATE FUNCTION pg_temp.khan_trigger_acl_probe_fn()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  INSERT INTO pg_temp.khan_trigger_acl_hits(id) VALUES (NEW.id);
  RETURN NEW;
END;
$function$;

CREATE TRIGGER khan_trigger_acl_probe_after_insert
AFTER INSERT ON pg_temp.khan_trigger_acl_probe
FOR EACH ROW EXECUTE FUNCTION pg_temp.khan_trigger_acl_probe_fn();

REVOKE ALL PRIVILEGES ON FUNCTION pg_temp.khan_trigger_acl_probe_fn()
  FROM PUBLIC, anon, authenticated;
DO $$
DECLARE
  v_temp_schema text;
BEGIN
  SELECT n.nspname INTO v_temp_schema
  FROM pg_namespace n
  WHERE n.oid = pg_my_temp_schema();
  EXECUTE format('GRANT USAGE ON SCHEMA %I TO authenticated', v_temp_schema);
END;
$$;

GRANT INSERT ON pg_temp.khan_trigger_acl_probe TO authenticated;

SET LOCAL ROLE authenticated;
INSERT INTO pg_temp.khan_trigger_acl_probe(id) VALUES (1);
RESET ROLE;

DO $$
BEGIN
  IF (SELECT count(*) FROM pg_temp.khan_trigger_acl_hits) <> 1 THEN
    RAISE EXCEPTION 'Trigger did not execute after direct EXECUTE was revoked';
  END IF;
END;
$$;

ROLLBACK;
