-- Supplier-claim RPC operator-context authorization matrix.
-- Runs only against the disposable schema-only CI clone; all fixtures roll back.
BEGIN;

DO $fixture$
DECLARE
  v_user uuid := gen_random_uuid();
  v_shop uuid;
BEGIN
  INSERT INTO auth.users (id) VALUES (v_user);
  INSERT INTO public.shops (owner_id, shop_name, slug, phone_whatsapp)
  VALUES (v_user, 'CI Supplier Claim Auth Test', 'ci-supplier-claim-auth-test', '255700000019')
  RETURNING id INTO v_shop;

  INSERT INTO private.whatsapp_merchant_operators
    (shop_id, user_id, sender_hash, operator_role, status)
  VALUES
    (v_shop, v_user, repeat('a',64), 'owner', 'active'),
    (v_shop, NULL, repeat('b',64), 'manager', 'active'),
    (v_shop, NULL, repeat('c',64), 'staff', 'active');

  PERFORM set_config('khan_ci.supplier_claim_shop_id',v_shop::text,true);
END;
$fixture$;

-- The schema-only dump intentionally does not restore role grants.
GRANT USAGE ON SCHEMA public, private TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_context(text) TO service_role;
SET LOCAL ROLE service_role;

DO $assertions$
DECLARE
  v_shop uuid := current_setting('khan_ci.supplier_claim_shop_id')::uuid;
  v_owner text := repeat('a',64);
  v_manager text := repeat('b',64);
  v_staff text := repeat('c',64);
  v_signature text;
  v_call text;
  v_message text;
  v_rejected boolean;
  v_snapshot jsonb;
  v_wrappers text[] := ARRAY[
    'public.whatsapp_open_supplier_claim_authorized(text,text,text,bigint,text,uuid)',
    'public.whatsapp_respond_supplier_claim_authorized(text,text,boolean,text,text,uuid)',
    'public.whatsapp_settle_supplier_claim_authorized(text,text,text,uuid)',
    'public.whatsapp_supplier_claim_snapshot_authorized(text)',
    'public.whatsapp_return_supplier_claim_goods_authorized(text,text,bigint,text,uuid)',
    'public.whatsapp_receive_supplier_claim_replacement_authorized(text,text,text,bigint,bigint,text,uuid)'
  ];
  v_owner_calls text[];
  v_manager_calls text[];
  v_staff_calls text[];
BEGIN
  IF current_user <> 'service_role' THEN
    RAISE EXCEPTION 'Supplier-claim authorization tests must execute as service_role';
  END IF;

  FOREACH v_signature IN ARRAY v_wrappers LOOP
    IF to_regprocedure(v_signature) IS NULL
       OR NOT has_function_privilege('service_role',v_signature,'EXECUTE')
       OR has_function_privilege('authenticated',v_signature,'EXECUTE')
       OR has_function_privilege('anon',v_signature,'EXECUTE') THEN
      RAISE EXCEPTION 'Unexpected supplier-claim wrapper grants or missing RPC: %',v_signature;
    END IF;
  END LOOP;

  IF has_function_privilege('service_role','public.whatsapp_open_supplier_claim(uuid,text,text,bigint,text,uuid,uuid)','EXECUTE')
     OR has_function_privilege('authenticated','public.whatsapp_open_supplier_claim(uuid,text,text,bigint,text,uuid,uuid)','EXECUTE')
     OR has_function_privilege('anon','public.whatsapp_open_supplier_claim(uuid,text,text,bigint,text,uuid,uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'Legacy supplier-claim mutation RPC remains executable';
  END IF;

  v_owner_calls := ARRAY[
    format('SELECT public.whatsapp_open_supplier_claim_authorized(%L::text,%L::text,%L::text,1,%L::text,gen_random_uuid())',v_owner,'PO-CI-MISSING','CI Product','CI authorization test'),
    format('SELECT public.whatsapp_respond_supplier_claim_authorized(%L::text,%L::text,true,%L::text,%L::text,gen_random_uuid())',v_owner,'SC-CI-MISSING','refund','CI authorization test'),
    format('SELECT public.whatsapp_settle_supplier_claim_authorized(%L::text,%L::text,%L::text,gen_random_uuid())',v_owner,'SC-CI-MISSING','CI authorization test'),
    format('SELECT public.whatsapp_return_supplier_claim_goods_authorized(%L::text,%L::text,1,%L::text,gen_random_uuid())',v_owner,'SC-CI-MISSING','CI authorization test'),
    format('SELECT public.whatsapp_receive_supplier_claim_replacement_authorized(%L::text,%L::text,%L::text,1,0,%L::text,gen_random_uuid())',v_owner,'SC-CI-MISSING','CI Location','CI authorization test')
  ];
  v_manager_calls := ARRAY[
    format('SELECT public.whatsapp_open_supplier_claim_authorized(%L::text,%L::text,%L::text,1,%L::text,gen_random_uuid())',v_manager,'PO-CI-MISSING','CI Product','CI authorization test'),
    format('SELECT public.whatsapp_respond_supplier_claim_authorized(%L::text,%L::text,true,%L::text,%L::text,gen_random_uuid())',v_manager,'SC-CI-MISSING','refund','CI authorization test'),
    format('SELECT public.whatsapp_settle_supplier_claim_authorized(%L::text,%L::text,%L::text,gen_random_uuid())',v_manager,'SC-CI-MISSING','CI authorization test'),
    format('SELECT public.whatsapp_return_supplier_claim_goods_authorized(%L::text,%L::text,1,%L::text,gen_random_uuid())',v_manager,'SC-CI-MISSING','CI authorization test'),
    format('SELECT public.whatsapp_receive_supplier_claim_replacement_authorized(%L::text,%L::text,%L::text,1,0,%L::text,gen_random_uuid())',v_manager,'SC-CI-MISSING','CI Location','CI authorization test')
  ];
  v_staff_calls := ARRAY[
    format('SELECT public.whatsapp_open_supplier_claim_authorized(%L::text,%L::text,%L::text,1,%L::text,gen_random_uuid())',v_staff,'PO-CI-MISSING','CI Product','CI authorization test'),
    format('SELECT public.whatsapp_respond_supplier_claim_authorized(%L::text,%L::text,true,%L::text,%L::text,gen_random_uuid())',v_staff,'SC-CI-MISSING','refund','CI authorization test'),
    format('SELECT public.whatsapp_settle_supplier_claim_authorized(%L::text,%L::text,%L::text,gen_random_uuid())',v_staff,'SC-CI-MISSING','CI authorization test'),
    format('SELECT public.whatsapp_return_supplier_claim_goods_authorized(%L::text,%L::text,1,%L::text,gen_random_uuid())',v_staff,'SC-CI-MISSING','CI authorization test'),
    format('SELECT public.whatsapp_receive_supplier_claim_replacement_authorized(%L::text,%L::text,%L::text,1,0,%L::text,gen_random_uuid())',v_staff,'SC-CI-MISSING','CI Location','CI authorization test')
  ];

  -- Owner and manager must pass sender-context authorization and reach the
  -- underlying business validation (the deliberately missing PO/claim).
  FOREACH v_call IN ARRAY v_owner_calls || v_manager_calls LOOP
    v_rejected := false;
    BEGIN
      EXECUTE v_call;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
      IF v_message = 'Active owner or manager required'
         OR v_message = 'Invalid WhatsApp sender context' THEN
        RAISE EXCEPTION 'Authorized owner/manager failed sender-context guard: %, %',v_call,v_message;
      END IF;
      v_rejected := true;
    END;
    IF NOT v_rejected THEN
      RAISE EXCEPTION 'Missing purchase order/claim unexpectedly passed business validation: %',v_call;
    END IF;
  END LOOP;

  -- Staff must fail closed before any claim business logic is reached.
  FOREACH v_call IN ARRAY v_staff_calls LOOP
    v_rejected := false;
    BEGIN
      EXECUTE v_call;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
      IF v_message = 'Active owner or manager required' THEN
        v_rejected := true;
      ELSE
        RAISE EXCEPTION 'Staff call failed for an unexpected reason: %, %',v_call,v_message;
      END IF;
    END;
    IF NOT v_rejected THEN
      RAISE EXCEPTION 'Staff reached a protected supplier-claim RPC: %',v_call;
    END IF;
  END LOOP;

  -- Read-only snapshot is available to owner/manager and never to staff.
  v_snapshot := public.whatsapp_supplier_claim_snapshot_authorized(v_owner);
  IF v_snapshot->>'read_only' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'Owner supplier-claim snapshot is not marked read-only: %',v_snapshot;
  END IF;
  v_snapshot := public.whatsapp_supplier_claim_snapshot_authorized(v_manager);
  IF v_snapshot->>'read_only' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'Manager supplier-claim snapshot is not marked read-only: %',v_snapshot;
  END IF;

  v_rejected := false;
  BEGIN
    PERFORM public.whatsapp_supplier_claim_snapshot_authorized(v_staff);
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message = 'Active owner or manager required' THEN v_rejected := true;
    ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN
    RAISE EXCEPTION 'Staff accessed supplier-claim snapshot';
  END IF;

  v_rejected := false;
  BEGIN
    PERFORM public.whatsapp_supplier_claim_snapshot_authorized('not-a-valid-hash');
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message = 'Invalid WhatsApp sender context' THEN v_rejected := true;
    ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN
    RAISE EXCEPTION 'Malformed sender hash was accepted';
  END IF;

  RAISE NOTICE 'Supplier-claim authorization matrix passed: owner/manager context, staff denial, malformed sender rejection, read-only snapshot, wrapper grants, and legacy RPC revocation.';
END;
$assertions$;

ROLLBACK;
