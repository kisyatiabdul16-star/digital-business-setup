-- Runtime tests for WhatsApp pending-command cancellation.
-- Runs only on the isolated schema-only CI clone. All fixtures are rolled back.
BEGIN;

DO $fixture$
DECLARE
  v_owner uuid := gen_random_uuid();
  v_revoked_user uuid := gen_random_uuid();
  v_other_owner uuid := gen_random_uuid();
  v_shop uuid;
  v_inactive_shop uuid;
  v_other_shop uuid;
BEGIN
  INSERT INTO auth.users (id) VALUES (v_owner), (v_revoked_user), (v_other_owner);

  INSERT INTO public.shops (owner_id, shop_name, slug, phone_whatsapp, status)
  VALUES (v_owner, 'CI Cancel Action Active', 'ci-cancel-active-'||gen_random_uuid()::text, '255700000021', 'active')
  RETURNING id INTO v_shop;

  INSERT INTO public.shops (owner_id, shop_name, slug, phone_whatsapp, status)
  VALUES (v_revoked_user, 'CI Cancel Action Inactive', 'ci-cancel-inactive-'||gen_random_uuid()::text, '255700000022', 'suspended')
  RETURNING id INTO v_inactive_shop;

  INSERT INTO public.shops (owner_id, shop_name, slug, phone_whatsapp, status)
  VALUES (v_other_owner, 'CI Cancel Action Other', 'ci-cancel-other-'||gen_random_uuid()::text, '255700000023', 'active')
  RETURNING id INTO v_other_shop;

  INSERT INTO private.whatsapp_merchant_operators
    (shop_id, user_id, sender_hash, operator_role, status)
  VALUES
    (v_shop, v_owner, repeat('a',64), 'owner', 'active'),
    (v_shop, v_revoked_user, repeat('b',64), 'manager', 'revoked'),
    (v_inactive_shop, v_revoked_user, repeat('c',64), 'owner', 'active'),
    (v_other_shop, v_other_owner, repeat('d',64), 'owner', 'active');

  INSERT INTO private.whatsapp_command_sessions
    (shop_id, sender_hash, action_type, action_payload, confirmation_hash, status, expires_at)
  VALUES
    (v_shop, repeat('a',64), 'ci_noop', '{"sentinel":"must_not_execute"}', 'ci-valid-'||gen_random_uuid()::text, 'pending', now()+interval '5 minutes'),
    (v_shop, repeat('a',64), 'ci_noop', '{"sentinel":"wrong_sender"}', 'ci-wrong-sender-'||gen_random_uuid()::text, 'pending', now()+interval '5 minutes'),
    (v_shop, repeat('a',64), 'ci_noop', '{"sentinel":"wrong_confirmation"}', 'ci-wrong-confirm-'||gen_random_uuid()::text, 'pending', now()+interval '5 minutes'),
    (v_shop, repeat('a',64), 'ci_noop', '{"sentinel":"expired"}', 'ci-expired-'||gen_random_uuid()::text, 'pending', now()-interval '1 minute'),
    (v_shop, repeat('b',64), 'ci_noop', '{"sentinel":"revoked"}', 'ci-revoked-'||gen_random_uuid()::text, 'pending', now()+interval '5 minutes'),
    (v_inactive_shop, repeat('c',64), 'ci_noop', '{"sentinel":"inactive_shop"}', 'ci-inactive-shop-'||gen_random_uuid()::text, 'pending', now()+interval '5 minutes'),
    (v_shop, repeat('d',64), 'ci_noop', '{"sentinel":"cross_shop"}', 'ci-cross-shop-'||gen_random_uuid()::text, 'pending', now()+interval '5 minutes');

  PERFORM set_config('khan_ci.cancel_shop_id',v_shop::text,true);
END;
$fixture$;

GRANT USAGE ON SCHEMA public, private TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_cancel_action(text,text) TO service_role;
GRANT SELECT ON TABLE private.whatsapp_command_sessions TO service_role;
SET LOCAL ROLE service_role;

DO $assertions$
DECLARE
  v_valid text;
  v_wrong_sender text;
  v_wrong_confirmation text;
  v_expired text;
  v_revoked text;
  v_inactive_shop text;
  v_cross_shop text;
BEGIN
  SELECT confirmation_hash INTO v_valid
  FROM private.whatsapp_command_sessions
  WHERE sender_hash=repeat('a',64) AND action_payload->>'sentinel'='must_not_execute';

  SELECT confirmation_hash INTO v_wrong_sender
  FROM private.whatsapp_command_sessions
  WHERE sender_hash=repeat('a',64) AND action_payload->>'sentinel'='wrong_sender';

  SELECT confirmation_hash INTO v_wrong_confirmation
  FROM private.whatsapp_command_sessions
  WHERE sender_hash=repeat('a',64) AND action_payload->>'sentinel'='wrong_confirmation';

  SELECT confirmation_hash INTO v_expired
  FROM private.whatsapp_command_sessions WHERE action_payload->>'sentinel'='expired';

  SELECT confirmation_hash INTO v_revoked
  FROM private.whatsapp_command_sessions WHERE action_payload->>'sentinel'='revoked';

  SELECT confirmation_hash INTO v_inactive_shop
  FROM private.whatsapp_command_sessions WHERE action_payload->>'sentinel'='inactive_shop';

  SELECT confirmation_hash INTO v_cross_shop
  FROM private.whatsapp_command_sessions WHERE action_payload->>'sentinel'='cross_shop';

  IF public.whatsapp_manager_cancel_action(repeat('a',64),v_valid) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'Active operator could not cancel its own pending session';
  END IF;
  IF public.whatsapp_manager_cancel_action(repeat('a',64),v_valid) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Repeated cancellation did not fail closed';
  END IF;
  IF public.whatsapp_manager_cancel_action(repeat('b',64),v_wrong_sender) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Different sender cancelled another sender session';
  END IF;
  IF public.whatsapp_manager_cancel_action(repeat('a',64),'not-the-confirmation-hash') IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Wrong confirmation hash cancelled a session';
  END IF;
  IF public.whatsapp_manager_cancel_action(repeat('a',64),v_expired) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Expired session was cancelled';
  END IF;
  IF public.whatsapp_manager_cancel_action(repeat('b',64),v_revoked) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Revoked operator cancelled a session';
  END IF;
  IF public.whatsapp_manager_cancel_action(repeat('c',64),v_inactive_shop) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Operator cancelled a session for an inactive shop';
  END IF;
  IF public.whatsapp_manager_cancel_action(repeat('d',64),v_cross_shop) IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'Operator from another shop cancelled this session';
  END IF;
END;
$assertions$;

RESET ROLE;

DO $postconditions$
DECLARE
  v_valid_count integer;
  v_pending_invalid_count integer;
  v_executed_count integer;
BEGIN
  SELECT count(*) INTO v_valid_count
  FROM private.whatsapp_command_sessions
  WHERE action_payload->>'sentinel'='must_not_execute'
    AND status='cancelled' AND executed_at IS NULL;

  IF v_valid_count <> 1 THEN
    RAISE EXCEPTION 'Valid cancellation did not only mark the exact session cancelled';
  END IF;

  SELECT count(*) INTO v_pending_invalid_count
  FROM private.whatsapp_command_sessions
  WHERE action_payload->>'sentinel' IN ('wrong_sender','wrong_confirmation','expired','revoked','inactive_shop','cross_shop')
    AND status='pending';

  IF v_pending_invalid_count <> 6 THEN
    RAISE EXCEPTION 'A rejected cancellation changed a protected session';
  END IF;

  SELECT count(*) INTO v_executed_count
  FROM private.whatsapp_command_sessions
  WHERE action_payload->>'sentinel'='must_not_execute' AND executed_at IS NOT NULL;

  IF v_executed_count <> 0 THEN
    RAISE EXCEPTION 'Cancellation unexpectedly marked the underlying command as executed';
  END IF;
END;
$postconditions$;

ROLLBACK;
