-- Runtime mutation authorization matrix for WhatsApp owner/manager/staff.
-- Runs only against the isolated schema-only CI clone. All fixtures are rolled back.
BEGIN;

DO $fixture$
DECLARE
  v_user uuid := gen_random_uuid();
  v_wrong_user uuid := gen_random_uuid();
  v_shop uuid;
  v_mismatch_shop uuid;
  v_a uuid := gen_random_uuid();
  v_b uuid := gen_random_uuid();
  v_inactive uuid := gen_random_uuid();
  v_product uuid := gen_random_uuid();
BEGIN
  INSERT INTO auth.users (id) VALUES (v_user), (v_wrong_user);
  INSERT INTO public.shops (owner_id, shop_name, slug, phone_whatsapp)
  VALUES (v_user, 'CI Operator Mutation Test', 'ci-operator-mutation-test', '255700000011')
  RETURNING id INTO v_shop;
  INSERT INTO public.shops (owner_id, shop_name, slug, phone_whatsapp)
  VALUES (v_wrong_user, 'CI Operator Mismatch Test', 'ci-operator-mismatch-test', '255700000012')
  RETURNING id INTO v_mismatch_shop;

  INSERT INTO private.inventory_locations (id, shop_id, name, location_type, is_active)
  VALUES
    (v_a, v_shop, 'CI Mutation Branch A', 'store', true),
    (v_b, v_shop, 'CI Mutation Branch B', 'store', true),
    (v_inactive, v_shop, 'CI Mutation Inactive Branch', 'store', false);

  INSERT INTO private.whatsapp_merchant_operators
    (shop_id, user_id, sender_hash, operator_role, status)
  VALUES
    (v_shop, v_user, repeat('a',64), 'owner', 'active'),
    (v_shop, NULL, repeat('b',64), 'manager', 'active'),
    (v_shop, NULL, repeat('c',64), 'staff', 'active'),
    (v_shop, NULL, repeat('d',64), 'staff', 'active'),
    (v_shop, NULL, repeat('e',64), 'staff', 'active'),
    (v_shop, NULL, repeat('f',64), 'staff', 'active'),
    (v_shop, NULL, repeat('7',64), 'manager', 'revoked'),
    (v_shop, NULL, repeat('8',64), 'manager', 'active'),
    (v_mismatch_shop, v_user, repeat('9',64), 'owner', 'active');

  UPDATE private.whatsapp_merchant_operators SET revoked_at=now()
  WHERE shop_id=v_shop AND sender_hash IN (repeat('7',64),repeat('8',64));

  INSERT INTO private.whatsapp_operator_location_access
    (shop_id, sender_hash, location_id, granted_by_sender_hash)
  VALUES
    (v_shop, repeat('c',64), v_a, repeat('a',64)),
    (v_shop, repeat('d',64), v_b, repeat('a',64)),
    (v_shop, repeat('f',64), v_inactive, repeat('a',64));

  INSERT INTO private.whatsapp_operator_invites
    (shop_id, created_by_user_id, created_by_sender_hash, invited_sender_hash,
     operator_role, code_hash, expires_at, display_name)
  VALUES
    (v_shop, v_user, repeat('a',64), repeat('7',64), 'staff', repeat('8',64),
     now()+interval '1 day', 'CI Wrong Sender Invite'),
    (v_shop, v_user, repeat('a',64), repeat('1',64), 'staff', repeat('9',64),
     now()-interval '1 minute', 'CI Stale Invite');

  INSERT INTO public.products (id, shop_id, name, price, is_available)
  VALUES (v_product, v_shop, 'CI Mutation Product', 100, true);

  PERFORM set_config('khan_ci.mutation_shop_id', v_shop::text, true);
  PERFORM set_config('khan_ci.mutation_branch_a', v_a::text, true);
  PERFORM set_config('khan_ci.mutation_branch_b', v_b::text, true);
  PERFORM set_config('khan_ci.mutation_inactive', v_inactive::text, true);
  PERFORM set_config('khan_ci.mutation_wrong_user', v_wrong_user::text, true);
  PERFORM set_config('khan_ci.mutation_mismatch_shop_id', v_mismatch_shop::text, true);
END;
$fixture$;

-- The production schema clone omits grants; recreate only the intended test-role access.
GRANT USAGE ON SCHEMA public, private TO service_role;
GRANT EXECUTE ON FUNCTION private.whatsapp_inventory_update_stock_at_location(text,text,text,text,bigint,uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_branch_purchase_request(uuid,text,text,text,text,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_stock_transfer(uuid,text,text,text,bigint,text,uuid,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_dispatch_stock_transfer(uuid,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_receive_stock_transfer(uuid,text,text,uuid,bigint,bigint,bigint,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_create_supplier(uuid,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_supplier(uuid,text,text,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_create_purchase_order(uuid,uuid,uuid,bigint,numeric,text,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_purchase_order(uuid,uuid,uuid,bigint,numeric,text,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_create_purchase_order_by_name(uuid,text,text,bigint,numeric,text,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_purchase_order_by_name(uuid,text,text,bigint,numeric,text,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_register_supplier_invoice(uuid,text,text,numeric,date,date,text,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_register_supplier_invoice(uuid,text,text,numeric,date,date,text,uuid,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_record_supplier_invoice_payment(uuid,text,numeric,text,text,text,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_record_supplier_invoice_payment(uuid,text,numeric,text,text,text,uuid,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_apply_supplier_credit_note(uuid,text,text,text,numeric,text,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_apply_supplier_credit_note(uuid,text,text,text,numeric,text,uuid,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_receive_purchase_order(uuid,text,text,bigint,text,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_receive_purchase_order(uuid,text,text,bigint,text,uuid,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_receive_purchase_order_inspected(uuid,text,text,bigint,bigint,text,text,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_receive_purchase_order_inspected(uuid,text,text,bigint,bigint,text,text,uuid,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_submit_purchase_order(uuid,text,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_submit_purchase_order(uuid,text,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_set_purchase_order_commitment(uuid,text,date,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_set_purchase_order_commitment(uuid,text,date,uuid) TO service_role;


-- pg_dump uses --no-privileges, so reconstruct the deployed RPC ACL boundary
-- on this disposable clone before asserting the service-role-only contract.
REVOKE ALL ON FUNCTION public.whatsapp_create_supplier_authorized(uuid,text,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_supplier_authorized(uuid,text,text,text,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_create_purchase_order_authorized(uuid,text,uuid,uuid,bigint,numeric,text,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_purchase_order_authorized(uuid,text,uuid,uuid,bigint,numeric,text,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_create_purchase_order_by_name_authorized(uuid,text,text,text,bigint,numeric,text,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_create_purchase_order_by_name_authorized(uuid,text,text,text,bigint,numeric,text,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_register_supplier_invoice_authorized(uuid,text,text,text,numeric,date,date,text,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_register_supplier_invoice_authorized(uuid,text,text,text,numeric,date,date,text,uuid,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_record_supplier_invoice_payment_authorized(uuid,text,text,numeric,text,text,text,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_record_supplier_invoice_payment_authorized(uuid,text,text,numeric,text,text,text,uuid,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_apply_supplier_credit_note_authorized(uuid,text,text,text,text,numeric,text,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_apply_supplier_credit_note_authorized(uuid,text,text,text,text,numeric,text,uuid,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_receive_purchase_order_authorized(uuid,text,text,text,bigint,text,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_receive_purchase_order_authorized(uuid,text,text,text,bigint,text,uuid,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_receive_purchase_order_inspected_authorized(uuid,text,text,text,bigint,bigint,text,text,uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_receive_purchase_order_inspected_authorized(uuid,text,text,text,bigint,bigint,text,text,uuid,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_submit_purchase_order_authorized(uuid,text,text,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_submit_purchase_order_authorized(uuid,text,text,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_set_purchase_order_commitment_authorized(uuid,text,text,date,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_set_purchase_order_commitment_authorized(uuid,text,text,date,uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_manager_context(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_context(text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_manager_create_operator_invite(text,text,text,text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_create_operator_invite(text,text,text,text,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_complete_operator_invite(text,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_complete_operator_invite(text,text) TO service_role;

SET LOCAL ROLE service_role;

DO $assertions$
DECLARE
  v_shop uuid := current_setting('khan_ci.mutation_shop_id')::uuid;
  v_branch_a uuid := current_setting('khan_ci.mutation_branch_a')::uuid;
  v_branch_b uuid := current_setting('khan_ci.mutation_branch_b')::uuid;
  v_inactive uuid := current_setting('khan_ci.mutation_inactive')::uuid;
  v_wrong_user uuid := current_setting('khan_ci.mutation_wrong_user')::uuid;
  v_mismatch_shop uuid := current_setting('khan_ci.mutation_mismatch_shop_id')::uuid;
  v_owner text := repeat('a',64);
  v_manager text := repeat('b',64);
  v_staff_a text := repeat('c',64);
  v_staff_b text := repeat('d',64);
  v_unassigned text := repeat('e',64);
  v_inactive_staff text := repeat('f',64);
  v_revoked_manager text := repeat('7',64);
  v_stale_revoked_manager text := repeat('8',64);
  v_mismatched_owner text := repeat('9',64);
  v_result jsonb;
  v_call text;
  v_fn text;
  v_message text;
  v_rejected boolean;
  v_other_shop uuid := gen_random_uuid();
  v_transfer_ref text;
  v_receipt_request uuid := gen_random_uuid();
  v_calls text[];
  v_new_signatures text[] := ARRAY[
    'public.whatsapp_create_supplier_authorized(uuid,text,text,text,text)',
    'public.whatsapp_create_purchase_order_authorized(uuid,text,uuid,uuid,bigint,numeric,text,uuid)',
    'public.whatsapp_create_purchase_order_by_name_authorized(uuid,text,text,text,bigint,numeric,text,uuid)',
    'public.whatsapp_register_supplier_invoice_authorized(uuid,text,text,text,numeric,date,date,text,uuid,uuid)',
    'public.whatsapp_record_supplier_invoice_payment_authorized(uuid,text,text,numeric,text,text,text,uuid,uuid)',
    'public.whatsapp_apply_supplier_credit_note_authorized(uuid,text,text,text,text,numeric,text,uuid,uuid)',
    'public.whatsapp_receive_purchase_order_authorized(uuid,text,text,text,bigint,text,uuid,uuid)',
    'public.whatsapp_receive_purchase_order_inspected_authorized(uuid,text,text,text,bigint,bigint,text,text,uuid,uuid)',
    'public.whatsapp_submit_purchase_order_authorized(uuid,text,text,uuid)',
    'public.whatsapp_set_purchase_order_commitment_authorized(uuid,text,text,date,uuid)'
  ];
  v_old_signatures text[] := ARRAY[
    'public.whatsapp_create_supplier(uuid,text,text,text)',
    'public.whatsapp_create_purchase_order(uuid,uuid,uuid,bigint,numeric,text,uuid)',
    'public.whatsapp_create_purchase_order_by_name(uuid,text,text,bigint,numeric,text,uuid)',
    'public.whatsapp_register_supplier_invoice(uuid,text,text,numeric,date,date,text,uuid,uuid)',
    'public.whatsapp_record_supplier_invoice_payment(uuid,text,numeric,text,text,text,uuid,uuid)',
    'public.whatsapp_apply_supplier_credit_note(uuid,text,text,text,numeric,text,uuid,uuid)',
    'public.whatsapp_receive_purchase_order(uuid,text,text,bigint,text,uuid,uuid)',
    'public.whatsapp_receive_purchase_order_inspected(uuid,text,text,bigint,bigint,text,text,uuid,uuid)',
    'public.whatsapp_submit_purchase_order(uuid,text,uuid)',
    'public.whatsapp_set_purchase_order_commitment(uuid,text,date,uuid)'
  ];
BEGIN
  IF current_user <> 'service_role' THEN
    RAISE EXCEPTION 'Mutation role-matrix tests must execute as service_role';
  END IF;

  FOREACH v_fn IN ARRAY v_new_signatures LOOP
    IF to_regprocedure(v_fn) IS NULL
       OR NOT has_function_privilege('service_role',v_fn,'EXECUTE')
       OR has_function_privilege('anon',v_fn,'EXECUTE')
       OR has_function_privilege('authenticated',v_fn,'EXECUTE') THEN
      RAISE EXCEPTION 'Unexpected grants or missing protected RPC: %',v_fn;
    END IF;
  END LOOP;

  FOREACH v_fn IN ARRAY v_old_signatures LOOP
    IF to_regprocedure(v_fn) IS NULL
       OR NOT has_function_privilege('service_role',v_fn,'EXECUTE')
       OR has_function_privilege('anon',v_fn,'EXECUTE')
       OR has_function_privilege('authenticated',v_fn,'EXECUTE') THEN
      RAISE EXCEPTION 'Legacy RPC compatibility path is not service-role-only: %',v_fn;
    END IF;
  END LOOP;

  -- Identity and invitation helpers are server-only; clients must never execute them.
  IF NOT has_function_privilege('service_role','public.whatsapp_manager_context(text)','EXECUTE')
     OR has_function_privilege('anon','public.whatsapp_manager_context(text)','EXECUTE')
     OR has_function_privilege('authenticated','public.whatsapp_manager_context(text)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.whatsapp_manager_create_operator_invite(text,text,text,text,text)','EXECUTE')
     OR has_function_privilege('anon','public.whatsapp_manager_create_operator_invite(text,text,text,text,text)','EXECUTE')
     OR has_function_privilege('authenticated','public.whatsapp_manager_create_operator_invite(text,text,text,text,text)','EXECUTE')
     OR NOT has_function_privilege('service_role','public.whatsapp_complete_operator_invite(text,text)','EXECUTE')
     OR has_function_privilege('anon','public.whatsapp_complete_operator_invite(text,text)','EXECUTE')
     OR has_function_privilege('authenticated','public.whatsapp_complete_operator_invite(text,text)','EXECUTE') THEN
    RAISE EXCEPTION 'Operator identity/invitation helpers are not service-role-only';
  END IF;

  -- Only the real owner can create invites; wrong sender, stale code, and replay fail closed.
  v_result := public.whatsapp_complete_operator_invite(repeat('8',64),repeat('9',64));
  IF v_result->>'linked' IS DISTINCT FROM 'false' OR v_result->>'reason' IS DISTINCT FROM 'wrong_sender' THEN
    RAISE EXCEPTION 'Invitation accepted from a sender other than the invited number: %',v_result;
  END IF;

  v_result := public.whatsapp_complete_operator_invite(repeat('9',64),repeat('1',64));
  IF v_result->>'linked' IS DISTINCT FROM 'false' OR v_result->>'reason' IS DISTINCT FROM 'expired_or_used' THEN
    RAISE EXCEPTION 'Expired operator invitation was accepted: %',v_result;
  END IF;

  v_rejected:=false;
  BEGIN
    PERFORM public.whatsapp_manager_create_operator_invite(
      v_manager,repeat('6',64),'CI Manager Invite Attempt','staff',repeat('5',64)
    );
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Only shop owner can invite operators' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Manager created an owner-only operator invitation'; END IF;

  v_result := public.whatsapp_manager_create_operator_invite(
    v_owner,repeat('6',64),'CI Reusable Invite','staff',repeat('5',64)
  );
  IF coalesce((v_result->>'success')::boolean,false) IS NOT TRUE THEN
    RAISE EXCEPTION 'Owner could not create the replay test invite: %',v_result;
  END IF;
  v_result := public.whatsapp_complete_operator_invite(repeat('5',64),repeat('6',64));
  IF v_result->>'linked' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'Valid operator invitation did not link: %',v_result;
  END IF;
  v_result := public.whatsapp_complete_operator_invite(repeat('5',64),repeat('6',64));
  IF v_result->>'linked' <> 'false' OR v_result->>'reason' <> 'expired_or_used' THEN
    RAISE EXCEPTION 'Reused invitation code was accepted: %',v_result;
  END IF;

  v_rejected:=false;
  BEGIN
    PERFORM public.whatsapp_manager_create_operator_invite(
      v_owner,repeat('6',64),'CI Duplicate Sender','staff',repeat('4',64)
    );
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='This number is already an active operator' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'An already-active sender hash was invited again'; END IF;

  -- Owner and manager can perform shop-wide supplier/PO actions.
  PERFORM public.whatsapp_create_supplier_authorized(v_shop,v_owner,'CI Owner Supplier',NULL,NULL);
  PERFORM public.whatsapp_create_supplier_authorized(v_shop,v_manager,'CI Manager Supplier',NULL,NULL);
  v_result := public.whatsapp_create_purchase_order_by_name_authorized(
    v_shop,v_manager,'CI Manager Supplier','CI Mutation Product',2,50,'TZS',NULL
  );
  IF v_result->>'order_reference' IS NULL OR v_result->>'status' IS DISTINCT FROM 'draft' THEN
    RAISE EXCEPTION 'Manager purchase-order creation did not succeed: %',v_result;
  END IF;

  -- Staff can change stock only at an active assigned branch.
  PERFORM private.whatsapp_inventory_update_stock_at_location(
    v_staff_a,'CI Mutation Product','CI Mutation Branch A','add',2,gen_random_uuid(),'CI branch A staff stock update'
  );
  PERFORM private.whatsapp_inventory_update_stock_at_location(
    v_manager,'CI Mutation Product','CI Mutation Branch B','add',2,gen_random_uuid(),'CI manager stock update'
  );
  PERFORM private.whatsapp_inventory_update_stock_at_location(
    v_owner,'CI Mutation Product','CI Mutation Branch B','add',2,gen_random_uuid(),'CI owner stock update'
  );

  v_rejected := false;
  BEGIN
    PERFORM private.whatsapp_inventory_update_stock_at_location(
      v_staff_a,'CI Mutation Product','CI Mutation Branch B','add',1,gen_random_uuid(),'cross-branch staff attempt'
    );
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Staff operator is not assigned to this location' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Branch A staff changed Branch B stock'; END IF;

  v_rejected := false;
  BEGIN
    PERFORM private.whatsapp_inventory_update_stock_at_location(
      v_unassigned,'CI Mutation Product','CI Mutation Branch A','add',1,gen_random_uuid(),'unassigned staff attempt'
    );
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Staff operator is not assigned to this location' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Unassigned staff changed branch stock'; END IF;

  v_rejected := false;
  BEGIN
    PERFORM private.whatsapp_inventory_update_stock_at_location(
      v_inactive_staff,'CI Mutation Product','CI Mutation Inactive Branch','add',1,gen_random_uuid(),'inactive branch staff attempt'
    );
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Active inventory location not found' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Staff changed stock at an inactive branch'; END IF;

  -- Staff can open a purchase request only for their assigned branch.
  PERFORM public.whatsapp_create_branch_purchase_request(
    v_shop,'CI Mutation Branch A','TZS','CI staff branch request',v_staff_a,gen_random_uuid()
  );
  v_rejected := false;
  BEGIN
    PERFORM public.whatsapp_create_branch_purchase_request(
      v_shop,'CI Mutation Branch B','TZS','CI cross-branch request',v_staff_a,gen_random_uuid()
    );
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Staff operator is not assigned to this branch' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Branch A staff created a request for Branch B'; END IF;

  -- Transfer create/dispatch is owner/manager-only; receipt is branch-assigned for staff.
  v_rejected:=false;
  BEGIN
    PERFORM public.whatsapp_create_stock_transfer(
      v_shop,'CI Mutation Branch B','CI Mutation Branch A','CI Mutation Product',1,
      v_staff_a,gen_random_uuid(),'staff must not create/dispatch transfer'
    );
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Active owner or manager required' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Staff created a stock transfer'; END IF;

  v_result := public.whatsapp_create_stock_transfer(
    v_shop,'CI Mutation Branch B','CI Mutation Branch A','CI Mutation Product',2,
    v_manager,gen_random_uuid(),'CI manager transfer'
  );
  IF v_result->>'reference' IS NULL OR v_result->>'status' IS DISTINCT FROM 'requested' THEN
    RAISE EXCEPTION 'Manager could not create stock transfer: %',v_result;
  END IF;
  v_transfer_ref := v_result->>'reference';

  v_rejected:=false;
  BEGIN
    PERFORM public.whatsapp_dispatch_stock_transfer(v_shop,v_transfer_ref,v_staff_a);
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Active owner or manager required' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Staff dispatched a stock transfer'; END IF;

  v_result := public.whatsapp_dispatch_stock_transfer(v_shop,v_transfer_ref,v_manager);
  IF v_result->>'status' IS DISTINCT FROM 'dispatched' THEN
    RAISE EXCEPTION 'Manager could not dispatch stock transfer: %',v_result;
  END IF;

  v_rejected:=false;
  BEGIN
    PERFORM public.whatsapp_receive_stock_transfer(
      v_shop,v_transfer_ref,v_staff_b,gen_random_uuid(),1,0,0,'wrong destination branch'
    );
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Staff is not assigned to destination branch' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Branch B staff received stock destined for Branch A'; END IF;

  v_rejected:=false;
  BEGIN
    PERFORM public.whatsapp_receive_stock_transfer(
      v_shop,v_transfer_ref,v_unassigned,gen_random_uuid(),1,0,0,'unassigned receiver'
    );
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Staff is not assigned to destination branch' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Unassigned staff received a stock transfer'; END IF;

  v_result := public.whatsapp_receive_stock_transfer(
    v_shop,v_transfer_ref,v_staff_a,v_receipt_request,1,0,1,'CI one good, one lost'
  );
  IF v_result->>'status' IS DISTINCT FROM 'received'
     OR v_result->>'good_units_total' IS DISTINCT FROM '1'
     OR v_result->>'lost_units_total' IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'Assigned destination staff could not record transfer receipt: %',v_result;
  END IF;
  v_result := public.whatsapp_receive_stock_transfer(
    v_shop,v_transfer_ref,v_staff_a,v_receipt_request,1,0,1,'CI one good, one lost'
  );
  IF v_result->>'duplicate' IS DISTINCT FROM 'true' THEN
    RAISE EXCEPTION 'Transfer receipt retry was not idempotent: %',v_result;
  END IF;

  -- A manager must pass the final authorization guard on every protected RPC.
  v_calls := ARRAY[
    format('SELECT public.whatsapp_create_supplier_authorized(%L::uuid,%L::text,NULL::text,NULL::text,NULL::text)',v_shop,v_manager),
    format('SELECT public.whatsapp_create_purchase_order_authorized(%L::uuid,%L::text,NULL::uuid,NULL::uuid,NULL::bigint,NULL::numeric,NULL::text,NULL::uuid)',v_shop,v_manager),
    format('SELECT public.whatsapp_create_purchase_order_by_name_authorized(%L::uuid,%L::text,NULL::text,NULL::text,NULL::bigint,NULL::numeric,NULL::text,NULL::uuid)',v_shop,v_manager),
    format('SELECT public.whatsapp_register_supplier_invoice_authorized(%L::uuid,%L::text,NULL::text,NULL::text,NULL::numeric,NULL::date,NULL::date,NULL::text,NULL::uuid,NULL::uuid)',v_shop,v_manager),
    format('SELECT public.whatsapp_record_supplier_invoice_payment_authorized(%L::uuid,%L::text,NULL::text,NULL::numeric,NULL::text,NULL::text,NULL::text,NULL::uuid,NULL::uuid)',v_shop,v_manager),
    format('SELECT public.whatsapp_apply_supplier_credit_note_authorized(%L::uuid,%L::text,NULL::text,NULL::text,NULL::text,NULL::numeric,NULL::text,NULL::uuid,NULL::uuid)',v_shop,v_manager),
    format('SELECT public.whatsapp_receive_purchase_order_authorized(%L::uuid,%L::text,NULL::text,NULL::text,NULL::bigint,NULL::text,NULL::uuid,NULL::uuid)',v_shop,v_manager),
    format('SELECT public.whatsapp_receive_purchase_order_inspected_authorized(%L::uuid,%L::text,NULL::text,NULL::text,NULL::bigint,NULL::bigint,NULL::text,NULL::text,NULL::uuid,NULL::uuid)',v_shop,v_manager),
    format('SELECT public.whatsapp_submit_purchase_order_authorized(%L::uuid,%L::text,NULL::text,NULL::uuid)',v_shop,v_manager),
    format('SELECT public.whatsapp_set_purchase_order_commitment_authorized(%L::uuid,%L::text,NULL::text,NULL::date,NULL::uuid)',v_shop,v_manager)
  ];
  FOREACH v_call IN ARRAY v_calls LOOP
    BEGIN
      EXECUTE v_call;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
      IF v_message='Active owner or manager required' THEN
        RAISE EXCEPTION 'Active manager failed final mutation guard: %',v_call;
      END IF;
    END;
  END LOOP;

  -- Staff must be rejected by every shop-wide supplier/PO mutation.
  v_calls := ARRAY[
    format('SELECT public.whatsapp_create_supplier_authorized(%L::uuid,%L::text,NULL::text,NULL::text,NULL::text)',v_shop,v_staff_a),
    format('SELECT public.whatsapp_create_purchase_order_authorized(%L::uuid,%L::text,NULL::uuid,NULL::uuid,NULL::bigint,NULL::numeric,NULL::text,NULL::uuid)',v_shop,v_staff_a),
    format('SELECT public.whatsapp_create_purchase_order_by_name_authorized(%L::uuid,%L::text,NULL::text,NULL::text,NULL::bigint,NULL::numeric,NULL::text,NULL::uuid)',v_shop,v_staff_a),
    format('SELECT public.whatsapp_register_supplier_invoice_authorized(%L::uuid,%L::text,NULL::text,NULL::text,NULL::numeric,NULL::date,NULL::date,NULL::text,NULL::uuid,NULL::uuid)',v_shop,v_staff_a),
    format('SELECT public.whatsapp_record_supplier_invoice_payment_authorized(%L::uuid,%L::text,NULL::text,NULL::numeric,NULL::text,NULL::text,NULL::text,NULL::uuid,NULL::uuid)',v_shop,v_staff_a),
    format('SELECT public.whatsapp_apply_supplier_credit_note_authorized(%L::uuid,%L::text,NULL::text,NULL::text,NULL::text,NULL::numeric,NULL::text,NULL::uuid,NULL::uuid)',v_shop,v_staff_a),
    format('SELECT public.whatsapp_receive_purchase_order_authorized(%L::uuid,%L::text,NULL::text,NULL::text,NULL::bigint,NULL::text,NULL::uuid,NULL::uuid)',v_shop,v_staff_a),
    format('SELECT public.whatsapp_receive_purchase_order_inspected_authorized(%L::uuid,%L::text,NULL::text,NULL::text,NULL::bigint,NULL::bigint,NULL::text,NULL::text,NULL::uuid,NULL::uuid)',v_shop,v_staff_a),
    format('SELECT public.whatsapp_submit_purchase_order_authorized(%L::uuid,%L::text,NULL::text,NULL::uuid)',v_shop,v_staff_a),
    format('SELECT public.whatsapp_set_purchase_order_commitment_authorized(%L::uuid,%L::text,NULL::text,NULL::date,NULL::uuid)',v_shop,v_staff_a)
  ];
  FOREACH v_call IN ARRAY v_calls LOOP
    v_rejected:=false;
    BEGIN
      EXECUTE v_call;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
      IF v_message='Active owner or manager required' THEN v_rejected:=true; ELSE RAISE; END IF;
    END;
    IF NOT v_rejected THEN RAISE EXCEPTION 'Staff reached protected mutation RPC: %',v_call; END IF;
  END LOOP;

  -- A valid sender from another shop cannot supply a foreign shop ID.
  v_rejected:=false;
  BEGIN
    PERFORM public.whatsapp_create_supplier_authorized(v_other_shop,v_owner,'Cross Shop Supplier',NULL,NULL);
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Active owner or manager required' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Owner sender hash mutated a different shop'; END IF;

  -- Revoked rows and inconsistent active+revoked_at rows fail closed.
  IF EXISTS(SELECT 1 FROM public.whatsapp_manager_context(v_revoked_manager)) THEN
    RAISE EXCEPTION 'Manager context accepted a revoked operator';
  END IF;
  IF EXISTS(SELECT 1 FROM public.whatsapp_manager_context(v_stale_revoked_manager)) THEN
    RAISE EXCEPTION 'Manager context accepted an operator with revoked_at set';
  END IF;

  v_rejected:=false;
  BEGIN
    PERFORM public.whatsapp_create_supplier_authorized(v_shop,v_revoked_manager,'Revoked Manager Supplier',NULL,NULL);
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Active owner or manager required' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Revoked manager performed a supplier mutation'; END IF;

  v_rejected:=false;
  BEGIN
    PERFORM public.whatsapp_create_supplier_authorized(v_shop,v_stale_revoked_manager,'Stale Revoked Manager Supplier',NULL,NULL);
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Active owner or manager required' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Operator with revoked_at performed a supplier mutation'; END IF;

  -- An owner-role row must still belong to shops.owner_id.
  IF EXISTS(SELECT 1 FROM public.whatsapp_manager_context(v_mismatched_owner)) THEN
    RAISE EXCEPTION 'Owner context accepted a WhatsApp owner link that does not match shops.owner_id';
  END IF;
  v_rejected:=false;
  BEGIN
    PERFORM public.whatsapp_create_supplier_authorized(v_mismatch_shop,v_mismatched_owner,'Mismatched Owner Supplier',NULL,NULL);
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_message = MESSAGE_TEXT;
    IF v_message='Active owner or manager required' THEN v_rejected:=true; ELSE RAISE; END IF;
  END;
  IF NOT v_rejected THEN RAISE EXCEPTION 'Mismatched owner link performed a supplier mutation'; END IF;

  RAISE NOTICE 'WhatsApp mutation role matrix passed: owner/manager supplier and PO actions, staff denial, branch-specific stock updates, branch purchase request scope, revoked operators, cross-shop rejection, owner-link integrity, legacy RPC compatibility, invite expiry/replay protection, helper ACLs, and RPC grants.';
END;
$assertions$;

ROLLBACK;
