-- Atomic damaged/lost fulfillment exceptions.
-- These consume outstanding order reservations as inventory write-offs, not sale commits.
-- Customer-to-merchant payment flows remain outside Khan Digital.

CREATE TABLE IF NOT EXISTS private.order_fulfillment_exception_requests (
  shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE RESTRICT,
  request_id uuid NOT NULL,
  order_id uuid NOT NULL REFERENCES public.orders(id) ON DELETE RESTRICT,
  order_item_id uuid NOT NULL REFERENCES public.order_items(id) ON DELETE RESTRICT,
  request_payload jsonb NOT NULL,
  response_payload jsonb NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (shop_id, request_id)
);
REVOKE ALL ON private.order_fulfillment_exception_requests FROM PUBLIC, anon, authenticated, service_role;

-- A fulfillment exception must never silently reduce stock without FIFO valuation.
DO $patch$
DECLARE v_def text; v_new text;
BEGIN
  SELECT pg_get_functiondef('private.capture_inventory_adjustment_out_cost_writeoff()'::regprocedure) INTO v_def;
  v_new := replace(v_def,
    'IF coalesce(v_currency_count,0)<>1 OR v_has_unvalued
     OR coalesce(v_covered,0)<NEW.quantity THEN
    RETURN NEW;
  END IF;',
    'IF coalesce(v_currency_count,0)<>1 OR v_has_unvalued
     OR coalesce(v_covered,0)<NEW.quantity THEN
    IF NEW.reference_type=''order_fulfillment_exception'' THEN
      RAISE EXCEPTION ''Fulfillment exception requires full single-currency confirmed FIFO cost coverage'';
    END IF;
    RETURN NEW;
  END IF;');
  IF v_new=v_def THEN RAISE EXCEPTION 'Could not harden FIFO writeoff coverage guard'; END IF;
  EXECUTE v_new;
END
$patch$;

CREATE OR REPLACE FUNCTION private.apply_order_fulfillment_exception(
  p_shop_id uuid,
  p_order_id uuid,
  p_order_item_id uuid,
  p_request_id uuid,
  p_quantity_damaged bigint,
  p_quantity_lost bigint,
  p_note text,
  p_actor_user_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $function$
DECLARE
  v_payload jsonb;
  v_saved private.order_fulfillment_exception_requests%ROWTYPE;
  v_order_status text;
  v_item_quantity bigint;
  v_dispatched bigint;
  v_prior_exception bigint;
  v_reserved bigint;
  v_exception_qty bigint;
  v_remaining bigint;
  v_take bigint;
  v_balance record;
  v_movement_ids uuid[] := ARRAY[]::uuid[];
  v_movement_id uuid;
  v_valued_qty bigint;
  v_valued_cost numeric(24,6);
  v_journal_count bigint;
  v_journal_debit numeric(24,6);
  v_journal_credit numeric(24,6);
  v_result jsonb;
BEGIN
  IF p_shop_id IS NULL OR p_order_id IS NULL OR p_order_item_id IS NULL OR p_request_id IS NULL
     OR p_quantity_damaged IS NULL OR p_quantity_lost IS NULL
     OR p_quantity_damaged<0 OR p_quantity_lost<0
     OR p_quantity_damaged+p_quantity_lost<=0
     OR p_quantity_damaged+p_quantity_lost>1000000000
     OR (p_note IS NOT NULL AND char_length(p_note)>500) THEN
    RAISE EXCEPTION 'Invalid fulfillment exception request' USING ERRCODE='22023';
  END IF;
  v_exception_qty:=p_quantity_damaged+p_quantity_lost;
  v_payload:=jsonb_build_object(
    'order_id',p_order_id,'order_item_id',p_order_item_id,
    'quantity_damaged',p_quantity_damaged,'quantity_lost',p_quantity_lost,
    'note',nullif(btrim(p_note),'')
  );

  PERFORM pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended('fulfillment-exception:'||p_shop_id::text||':'||p_request_id::text,0)
  );
  SELECT * INTO v_saved
  FROM private.order_fulfillment_exception_requests
  WHERE shop_id=p_shop_id AND request_id=p_request_id
  FOR UPDATE;
  IF FOUND THEN
    IF v_saved.order_id IS DISTINCT FROM p_order_id
       OR v_saved.order_item_id IS DISTINCT FROM p_order_item_id
       OR v_saved.request_payload IS DISTINCT FROM v_payload THEN
      RAISE EXCEPTION 'Request ID already used with different fulfillment exception details';
    END IF;
    RETURN v_saved.response_payload || jsonb_build_object('duplicate',true);
  END IF;

  SELECT o.status INTO v_order_status
  FROM public.orders o
  WHERE o.id=p_order_id AND o.shop_id=p_shop_id
  FOR UPDATE;
  IF NOT FOUND OR v_order_status<>'confirmed' THEN
    RAISE EXCEPTION 'Confirmed order not found or access denied';
  END IF;

  SELECT oi.quantity INTO v_item_quantity
  FROM public.order_items oi
  WHERE oi.id=p_order_item_id AND oi.order_id=p_order_id
    AND oi.inventory_tracking_enabled_at_creation=true
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Tracked order item not found'; END IF;

  SELECT
    coalesce(sum(e.quantity_dispatched) FILTER (WHERE e.event_type='dispatch'),0)::bigint,
    coalesce(sum(e.quantity_damaged+e.quantity_lost),0)::bigint
  INTO v_dispatched,v_prior_exception
  FROM private.order_fulfillment_item_events e
  WHERE e.shop_id=p_shop_id AND e.order_id=p_order_id AND e.order_item_id=p_order_item_id;
  IF v_dispatched+v_prior_exception+v_exception_qty>v_item_quantity THEN
    RAISE EXCEPTION 'Fulfillment exception exceeds the remaining ordered quantity';
  END IF;

  SELECT coalesce(sum(m.delta_reserved),0)::bigint INTO v_reserved
  FROM private.inventory_movements m
  WHERE m.shop_id=p_shop_id AND m.reference_id=p_order_id
    AND m.order_item_id=p_order_item_id
    AND m.reference_type IN ('order','order_fulfillment_exception')
    AND m.movement_type IN ('reserve','release','sale_commit','adjustment_out');
  IF v_exception_qty>v_reserved THEN
    RAISE EXCEPTION 'Exception quantity exceeds outstanding reserved dispatch context';
  END IF;

  v_remaining:=v_exception_qty;
  FOR v_balance IN
    SELECT m.location_id,m.product_id,m.variant_id,sum(m.delta_reserved)::bigint AS outstanding
    FROM private.inventory_movements m
    JOIN private.inventory_locations l
      ON l.id=m.location_id AND l.shop_id=m.shop_id AND l.is_active=true
    WHERE m.shop_id=p_shop_id AND m.reference_id=p_order_id
      AND m.order_item_id=p_order_item_id AND m.reference_type='order'
      AND m.movement_type IN ('reserve','release','sale_commit')
    GROUP BY m.location_id,m.product_id,m.variant_id
    HAVING sum(m.delta_reserved)>0
    ORDER BY m.location_id,m.product_id,m.variant_id NULLS FIRST
  LOOP
    EXIT WHEN v_remaining=0;
    v_take:=least(v_remaining,v_balance.outstanding);
    IF v_balance.variant_id IS NOT NULL THEN
      UPDATE private.inventory_variant_balances
      SET on_hand=on_hand-v_take,reserved=reserved-v_take,updated_at=now()
      WHERE shop_id=p_shop_id AND location_id=v_balance.location_id
        AND product_id=v_balance.product_id AND variant_id=v_balance.variant_id
        AND on_hand>=v_take AND reserved>=v_take;
    ELSE
      UPDATE private.inventory_balances
      SET on_hand=on_hand-v_take,reserved=reserved-v_take,updated_at=now()
      WHERE shop_id=p_shop_id AND location_id=v_balance.location_id
        AND product_id=v_balance.product_id AND on_hand>=v_take AND reserved>=v_take;
    END IF;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Inventory balance does not cover reserved exception quantity';
    END IF;

    v_movement_id:=gen_random_uuid();
    INSERT INTO private.inventory_movements(
      shop_id,location_id,product_id,variant_id,movement_type,quantity,
      delta_on_hand,delta_reserved,reference_type,reference_id,request_id,
      note,order_item_id,actor_user_id
    ) VALUES (
      p_shop_id,v_balance.location_id,v_balance.product_id,v_balance.variant_id,
      'adjustment_out',v_take,-v_take,-v_take,'order_fulfillment_exception',
      p_order_id,v_movement_id,
      coalesce(nullif(btrim(p_note),''),'Damaged/lost fulfillment exception'),
      p_order_item_id,p_actor_user_id
    );
    v_movement_ids:=array_append(v_movement_ids,v_movement_id);
    v_remaining:=v_remaining-v_take;
  END LOOP;
  IF v_remaining<>0 THEN
    RAISE EXCEPTION 'Reserved stock allocation is incomplete for fulfillment exception';
  END IF;

  INSERT INTO private.order_fulfillment_item_events(
    shop_id,order_id,order_item_id,request_id,event_type,
    quantity_dispatched,quantity_damaged,quantity_lost,note,actor_user_id
  ) VALUES (
    p_shop_id,p_order_id,p_order_item_id,p_request_id,'delivery_exception',
    v_exception_qty,p_quantity_damaged,p_quantity_lost,
    nullif(btrim(p_note),''),p_actor_user_id
  );

  -- Force the deferred writeoff bridge now, then prove complete valuation and journal coverage.
  SET CONSTRAINTS inventory_cost_events_post_adjustment_writeoff_journal IMMEDIATE;
  SELECT coalesce(sum(e.quantity_affected),0)::bigint,
         coalesce(sum(-e.total_cost_delta),0)::numeric(24,6)
  INTO v_valued_qty,v_valued_cost
  FROM private.inventory_cost_source_valuation_events e
  WHERE e.shop_id=p_shop_id AND e.event_type='cost_writeoff'
    AND e.source_table='inventory_movements' AND e.source_id=ANY(v_movement_ids);

  SELECT count(DISTINCT j.id)::bigint,
         coalesce(sum(l.debit),0)::numeric(24,6),
         coalesce(sum(l.credit),0)::numeric(24,6)
  INTO v_journal_count,v_journal_debit,v_journal_credit
  FROM private.finance_journal_entries j
  JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id
  WHERE j.shop_id=p_shop_id AND j.source_type='inventory_writeoff'
    AND j.source_id=ANY(v_movement_ids) AND j.status='posted';

  IF v_valued_qty<>v_exception_qty OR v_valued_cost<=0
     OR v_journal_count<>cardinality(v_movement_ids)
     OR v_journal_debit<>v_valued_cost OR v_journal_credit<>v_valued_cost THEN
    RAISE EXCEPTION 'Fulfillment exception valuation or balanced writeoff journal is incomplete';
  END IF;
  SET CONSTRAINTS inventory_cost_events_post_adjustment_writeoff_journal DEFERRED;

  v_result:=jsonb_build_object(
    'status','applied','order_id',p_order_id,'order_item_id',p_order_item_id,
    'quantity_damaged',p_quantity_damaged,'quantity_lost',p_quantity_lost,
    'quantity_written_off',v_exception_qty,'writeoff_cost',v_valued_cost,
    'currency',(SELECT s.currency FROM public.shops s WHERE s.id=p_shop_id),
    'movement_ids',to_jsonb(v_movement_ids),
    'note','Damaged/lost reserved stock written off; no customer sale payment handled.'
  );
  INSERT INTO private.order_fulfillment_exception_requests(
    shop_id,request_id,order_id,order_item_id,request_payload,response_payload
  ) VALUES(p_shop_id,p_request_id,p_order_id,p_order_item_id,v_payload,v_result);
  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION private.apply_order_fulfillment_exception(uuid,uuid,uuid,uuid,bigint,bigint,text,uuid)
  FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.seller_record_order_fulfillment_exception(
  p_order_id uuid,p_order_item_id uuid,p_request_id uuid,
  p_quantity_damaged bigint,p_quantity_lost bigint,p_note text DEFAULT NULL
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE v_shop_id uuid;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Authentication required' USING ERRCODE='42501'; END IF;
  SELECT o.shop_id INTO v_shop_id
  FROM public.orders o JOIN public.shops s ON s.id=o.shop_id
  WHERE o.id=p_order_id AND s.owner_id=auth.uid();
  IF NOT FOUND THEN RAISE EXCEPTION 'Order not found or access denied' USING ERRCODE='42501'; END IF;
  RETURN private.apply_order_fulfillment_exception(
    v_shop_id,p_order_id,p_order_item_id,p_request_id,
    p_quantity_damaged,p_quantity_lost,p_note,auth.uid()
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_apply_fulfillment_exception(
  p_sender_hash text,p_order_id uuid,p_order_item_id uuid,p_request_id uuid,
  p_quantity_damaged bigint,p_quantity_lost bigint,p_note text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE v_shop_id uuid; v_actor_user_id uuid;
BEGIN
  IF coalesce(current_setting('request.jwt.claim.role',true),'')<>'service_role' THEN
    RAISE EXCEPTION 'Service role required' USING ERRCODE='42501';
  END IF;
  SELECT c.shop_id,c.user_id INTO v_shop_id,v_actor_user_id
  FROM public.whatsapp_manager_context(p_sender_hash) c
  WHERE c.operator_role IN ('owner','manager')
  LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'Permission denied' USING ERRCODE='42501'; END IF;
  IF NOT EXISTS(SELECT 1 FROM public.orders o WHERE o.id=p_order_id AND o.shop_id=v_shop_id) THEN
    RAISE EXCEPTION 'Order not found or access denied' USING ERRCODE='42501';
  END IF;
  RETURN private.apply_order_fulfillment_exception(
    v_shop_id,p_order_id,p_order_item_id,p_request_id,
    p_quantity_damaged,p_quantity_lost,p_note,v_actor_user_id
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_prepare_fulfillment_exception(
  p_sender_hash text,p_order_reference text,p_order_item_id uuid,
  p_quantity_damaged bigint,p_quantity_lost bigint,p_note text,p_confirmation_hash text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE
  v_shop_id uuid; v_order_id uuid; v_reference text; v_item_quantity bigint;
  v_dispatched bigint; v_prior_exception bigint; v_reserved bigint;
  v_exception_qty bigint; v_payload jsonb; v_expires_at timestamptz;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$'
     OR p_confirmation_hash IS NULL OR p_confirmation_hash !~ '^[0-9a-f]{64}$'
     OR p_order_reference IS NULL OR char_length(btrim(p_order_reference)) NOT BETWEEN 3 AND 80
     OR p_order_item_id IS NULL OR p_quantity_damaged IS NULL OR p_quantity_lost IS NULL
     OR p_quantity_damaged<0 OR p_quantity_lost<0 OR p_quantity_damaged+p_quantity_lost<=0
     OR p_quantity_damaged+p_quantity_lost>1000000000
     OR (p_note IS NOT NULL AND char_length(p_note)>500) THEN
    RAISE EXCEPTION 'Invalid fulfillment exception request' USING ERRCODE='22023';
  END IF;
  SELECT c.shop_id INTO v_shop_id
  FROM public.whatsapp_manager_context(p_sender_hash) c
  WHERE c.operator_role IN ('owner','manager') LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'Permission denied' USING ERRCODE='42501'; END IF;

  SELECT o.id,o.order_reference INTO v_order_id,v_reference
  FROM public.orders o
  WHERE o.shop_id=v_shop_id AND upper(o.order_reference)=upper(btrim(p_order_reference))
    AND o.status='confirmed'
  FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Confirmed order not found'; END IF;

  SELECT oi.quantity INTO v_item_quantity
  FROM public.order_items oi
  WHERE oi.id=p_order_item_id AND oi.order_id=v_order_id
    AND oi.inventory_tracking_enabled_at_creation=true;
  IF NOT FOUND THEN RAISE EXCEPTION 'Tracked order item not found'; END IF;

  SELECT coalesce(sum(e.quantity_dispatched) FILTER(WHERE e.event_type='dispatch'),0)::bigint,
         coalesce(sum(e.quantity_damaged+e.quantity_lost),0)::bigint
  INTO v_dispatched,v_prior_exception
  FROM private.order_fulfillment_item_events e
  WHERE e.shop_id=v_shop_id AND e.order_id=v_order_id AND e.order_item_id=p_order_item_id;
  v_exception_qty:=p_quantity_damaged+p_quantity_lost;
  IF v_dispatched+v_prior_exception+v_exception_qty>v_item_quantity THEN
    RAISE EXCEPTION 'Exception exceeds remaining ordered quantity';
  END IF;

  SELECT coalesce(sum(m.delta_reserved),0)::bigint INTO v_reserved
  FROM private.inventory_movements m
  WHERE m.shop_id=v_shop_id AND m.reference_id=v_order_id
    AND m.order_item_id=p_order_item_id AND m.reference_type='order'
    AND m.movement_type IN ('reserve','release','sale_commit');
  IF v_exception_qty>v_reserved THEN
    RAISE EXCEPTION 'Exception quantity exceeds outstanding reserved stock';
  END IF;

  v_payload:=jsonb_build_object(
    'action_kind','fulfillment_exception','order_id',v_order_id,
    'order_reference',v_reference,'order_item_id',p_order_item_id,
    'quantity_damaged',p_quantity_damaged,'quantity_lost',p_quantity_lost,
    'note',left(coalesce(p_note,''),500)
  );
  INSERT INTO private.whatsapp_command_sessions(
    shop_id,sender_hash,action_type,action_payload,confirmation_hash
  ) VALUES(v_shop_id,p_sender_hash,'update_fulfillment',v_payload,p_confirmation_hash)
  RETURNING expires_at INTO v_expires_at;

  RETURN jsonb_build_object(
    'order_reference',v_reference,'quantity_damaged',p_quantity_damaged,
    'quantity_lost',p_quantity_lost,'expires_at',v_expires_at,
    'requires_confirmation',true,
    'note','This consumes reserved stock and posts a FIFO inventory writeoff; no customer payment is handled.'
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_manager_confirm_fulfillment_exception(
  p_sender_hash text,p_confirmation_hash text
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE
  v_session private.whatsapp_command_sessions%ROWTYPE;
  v_user_id uuid; v_result jsonb; v_order_id uuid; v_request_id uuid;
BEGIN
  IF p_sender_hash IS NULL OR p_sender_hash !~ '^[0-9a-f]{64}$'
     OR p_confirmation_hash IS NULL OR p_confirmation_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid fulfillment exception confirmation' USING ERRCODE='22023';
  END IF;
  SELECT s.* INTO v_session
  FROM private.whatsapp_command_sessions s
  WHERE s.sender_hash=p_sender_hash AND s.confirmation_hash=p_confirmation_hash
    AND s.action_type='update_fulfillment'
    AND s.action_payload->>'action_kind'='fulfillment_exception'
    AND s.status='pending'
  FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('success',false,'reason','confirmation_not_found'); END IF;
  IF v_session.expires_at<=now() THEN
    UPDATE private.whatsapp_command_sessions SET status='expired' WHERE id=v_session.id;
    RETURN jsonb_build_object('success',false,'reason','confirmation_expired');
  END IF;
  SELECT c.user_id INTO v_user_id
  FROM public.whatsapp_manager_context(p_sender_hash) c
  WHERE c.shop_id=v_session.shop_id AND c.operator_role IN ('owner','manager') LIMIT 1;
  IF NOT FOUND THEN
    UPDATE private.whatsapp_command_sessions SET status='failed' WHERE id=v_session.id;
    RETURN jsonb_build_object('success',false,'reason','permission_denied');
  END IF;
  v_order_id:=(v_session.action_payload->>'order_id')::uuid;
  v_request_id:=v_session.id;
  v_result:=public.whatsapp_manager_apply_fulfillment_exception(
    p_sender_hash,v_order_id,
    (v_session.action_payload->>'order_item_id')::uuid,v_request_id,
    (v_session.action_payload->>'quantity_damaged')::bigint,
    (v_session.action_payload->>'quantity_lost')::bigint,
    v_session.action_payload->>'note'
  );
  UPDATE private.whatsapp_command_sessions
  SET status='executed',executed_at=now() WHERE id=v_session.id;
  INSERT INTO private.whatsapp_command_audit(
    shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
  ) VALUES(
    v_session.shop_id,v_user_id,p_sender_hash,v_session.id,
    'fulfillment_exception','success',v_order_id,
    jsonb_build_object('order_item_id',v_session.action_payload->>'order_item_id',
      'quantity_damaged',v_session.action_payload->>'quantity_damaged',
      'quantity_lost',v_session.action_payload->>'quantity_lost')
  );
  RETURN jsonb_build_object(
    'success',true,'order_reference',v_session.action_payload->>'order_reference',
    'exception',v_result
  );
EXCEPTION WHEN OTHERS THEN
  IF v_session.id IS NOT NULL THEN
    UPDATE private.whatsapp_command_sessions SET status='failed'
    WHERE id=v_session.id AND status='pending';
  END IF;
  RAISE;
END;
$function$;

REVOKE ALL ON FUNCTION public.seller_record_order_fulfillment_exception(uuid,uuid,uuid,bigint,bigint,text)
  FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.seller_record_order_fulfillment_exception(uuid,uuid,uuid,bigint,bigint,text)
  TO authenticated,service_role;
REVOKE ALL ON FUNCTION public.whatsapp_manager_prepare_fulfillment_exception(text,text,uuid,bigint,bigint,text,text)
  FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_confirm_fulfillment_exception(text,text)
  FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_manager_apply_fulfillment_exception(text,uuid,uuid,uuid,bigint,bigint,text)
  FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_prepare_fulfillment_exception(text,text,uuid,bigint,bigint,text,text)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_confirm_fulfillment_exception(text,text)
  TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_manager_apply_fulfillment_exception(text,uuid,uuid,uuid,bigint,bigint,text)
  TO service_role;

-- Exception events consume reserved stock, but are not good dispatches.
DO $patch$
DECLARE v_def text; v_new text;
BEGIN
  SELECT pg_get_functiondef('public.seller_record_order_fulfillment_dispatch(uuid,uuid,jsonb,text)'::regprocedure) INTO v_def;
  v_new:=replace(v_def,
    'IF v_order_item_id IS NULL OR v_qty IS NULL OR v_qty<=0 OR v_damaged<0 OR v_lost<0 OR v_damaged+v_lost>v_qty THEN RAISE EXCEPTION ''Invalid fulfillment quantities''; END IF;',
    'IF v_order_item_id IS NULL OR v_qty IS NULL OR v_qty<=0 OR v_damaged<0 OR v_lost<0 OR v_damaged+v_lost>v_qty THEN RAISE EXCEPTION ''Invalid fulfillment quantities''; END IF;
  IF v_damaged<>0 OR v_lost<>0 THEN RAISE EXCEPTION ''Partial dispatch accepts good units only; damaged/lost stock requires a separate exception workflow''; END IF;');
  IF v_new=v_def THEN RAISE EXCEPTION 'Could not harden seller dispatch exception boundary'; END IF;
  EXECUTE v_new;
END
$patch$;

DO $patch$
DECLARE v_def text; v_new text;
BEGIN
  SELECT pg_get_functiondef('public.seller_order_fulfillment_progress(uuid)'::regprocedure) INTO v_def;
  v_new:=replace(v_def,
    'SELECT order_item_id,sum(quantity_dispatched)::bigint quantity_dispatched,
          sum(quantity_damaged)::bigint quantity_damaged,
          sum(quantity_lost)::bigint quantity_lost
   FROM private.order_fulfillment_item_events',
    'SELECT order_item_id,
          sum(quantity_dispatched) FILTER (WHERE event_type=''dispatch'')::bigint quantity_dispatched,
          sum(quantity_damaged)::bigint quantity_damaged,
          sum(quantity_lost)::bigint quantity_lost,
          sum(quantity_damaged+quantity_lost) FILTER (WHERE event_type=''delivery_exception'')::bigint exception_qty
   FROM private.order_fulfillment_item_events');
  v_new:=replace(v_new,
    '''quantity_remaining'',greatest(0,oi.quantity-coalesce(e.quantity_dispatched,0)),',
    '''quantity_remaining'',greatest(0,oi.quantity-coalesce(e.quantity_dispatched,0)-coalesce(e.exception_qty,0)),');
  v_new:=replace(v_new,
    'WHERE shop_id=v_shop_id AND order_id=p_order_id),',
    'WHERE shop_id=v_shop_id AND order_id=p_order_id AND event_type=''dispatch''),');
  IF v_new=v_def THEN RAISE EXCEPTION 'Could not patch seller fulfillment progress'; END IF;
  IF position('exception_qty' in v_new)=0 THEN RAISE EXCEPTION 'Seller fulfillment progress exception quantity missing'; END IF;
  EXECUTE v_new;
END
$patch$;

DO $patch$
DECLARE v_def text; v_new text;
BEGIN
  SELECT pg_get_functiondef('public.whatsapp_manager_fulfillment_progress(text,text)'::regprocedure) INTO v_def;
  v_new:=replace(v_def,
    'select ev.order_item_id,
      sum(ev.quantity_dispatched)::bigint quantity_dispatched,
      sum(ev.quantity_damaged)::bigint quantity_damaged,
      sum(ev.quantity_lost)::bigint quantity_lost
    from private.order_fulfillment_item_events ev',
    'select ev.order_item_id,
      sum(ev.quantity_dispatched) FILTER (WHERE ev.event_type=''dispatch'')::bigint quantity_dispatched,
      sum(ev.quantity_damaged)::bigint quantity_damaged,
      sum(ev.quantity_lost)::bigint quantity_lost,
      sum(ev.quantity_damaged+ev.quantity_lost) FILTER (WHERE ev.event_type=''delivery_exception'')::bigint exception_qty
    from private.order_fulfillment_item_events ev');
  v_new:=replace(v_new,
    '''quantity_remaining'',greatest(0,oi.quantity-coalesce(e.quantity_dispatched,0)),',
    '''quantity_remaining'',greatest(0,oi.quantity-coalesce(e.quantity_dispatched,0)-coalesce(e.exception_qty,0)),');
  v_new:=replace(v_new,
    'where ev.shop_id=v_shop_id and ev.order_id=v_order_id),',
    'where ev.shop_id=v_shop_id and ev.order_id=v_order_id and ev.event_type=''dispatch''),');
  IF v_new=v_def THEN RAISE EXCEPTION 'Could not patch WhatsApp fulfillment progress'; END IF;
  IF position('exception_qty' in v_new)=0 THEN RAISE EXCEPTION 'WhatsApp fulfillment progress exception quantity missing'; END IF;
  EXECUTE v_new;
END
$patch$;

CREATE OR REPLACE VIEW private.order_fulfillment_reconciliation
WITH (security_invoker=true)
AS
WITH event_totals AS (
  SELECT e.shop_id,e.order_id,e.order_item_id,
    coalesce(sum(e.quantity_dispatched) FILTER(WHERE e.event_type='dispatch'),0)::bigint dispatched_qty,
    coalesce(sum(e.quantity_damaged),0)::bigint damaged_qty,
    coalesce(sum(e.quantity_lost),0)::bigint lost_qty,
    coalesce(sum(e.quantity_damaged) FILTER(WHERE e.event_type='dispatch'),0)::bigint legacy_dispatch_damaged_qty,
    coalesce(sum(e.quantity_lost) FILTER(WHERE e.event_type='dispatch'),0)::bigint legacy_dispatch_lost_qty
  FROM private.order_fulfillment_item_events e
  GROUP BY e.shop_id,e.order_id,e.order_item_id
),
movement_totals AS (
  SELECT m.shop_id,m.reference_id order_id,m.order_item_id,
    coalesce(sum(m.quantity) FILTER(WHERE m.movement_type='sale_commit' AND m.reference_type='order'),0)::bigint sale_commit_qty,
    coalesce(sum(m.quantity) FILTER(WHERE m.movement_type='adjustment_out' AND m.reference_type='order_fulfillment_exception'),0)::bigint exception_writeoff_qty,
    coalesce(sum(m.delta_reserved) FILTER(WHERE m.movement_type IN ('reserve','release','sale_commit','adjustment_out')),0)::bigint current_reserved_ledger_qty,
    count(*) FILTER(WHERE m.movement_type='adjustment_out' AND m.reference_type='order_fulfillment_exception')::bigint exception_movement_count
  FROM private.inventory_movements m
  WHERE m.reference_type IN ('order','order_fulfillment_exception')
  GROUP BY m.shop_id,m.reference_id,m.order_item_id
),
cost_totals AS (
  SELECT a.shop_id,a.order_id,a.order_item_id,
    sum(a.quantity_allocated)::bigint cogs_allocated_qty,
    sum(a.total_cost)::numeric(24,6) cogs_allocated_cost
  FROM private.inventory_cost_source_sale_allocations a
  GROUP BY a.shop_id,a.order_id,a.order_item_id
),
exception_cost_totals AS (
  SELECT m.shop_id,m.reference_id order_id,m.order_item_id,
    coalesce(sum(e.quantity_affected),0)::bigint valued_qty,
    coalesce(sum(-e.total_cost_delta),0)::numeric(24,6) writeoff_cost
  FROM private.inventory_movements m
  LEFT JOIN private.inventory_cost_source_valuation_events e
    ON e.shop_id=m.shop_id AND e.source_table='inventory_movements'
    AND e.source_id=m.id AND e.event_type='cost_writeoff'
  WHERE m.reference_type='order_fulfillment_exception' AND m.movement_type='adjustment_out'
  GROUP BY m.shop_id,m.reference_id,m.order_item_id
),
exception_journal_totals AS (
  SELECT m.shop_id,m.reference_id order_id,m.order_item_id,
    count(DISTINCT j.id)::bigint journal_count,
    coalesce(sum(l.debit),0)::numeric(24,6) journal_debit,
    coalesce(sum(l.credit),0)::numeric(24,6) journal_credit
  FROM private.inventory_movements m
  LEFT JOIN private.finance_journal_entries j
    ON j.shop_id=m.shop_id AND j.source_type='inventory_writeoff'
    AND j.source_id=m.id AND j.status='posted'
  LEFT JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id
  WHERE m.reference_type='order_fulfillment_exception' AND m.movement_type='adjustment_out'
  GROUP BY m.shop_id,m.reference_id,m.order_item_id
)
SELECT o.shop_id,o.id order_id,o.order_reference,o.status order_status,
  oi.id order_item_id,oi.product_name_snapshot,oi.variant_name_snapshot,
  oi.quantity quantity_ordered,
  coalesce(e.dispatched_qty,0)::bigint quantity_dispatched,
  coalesce(e.damaged_qty,0)::bigint quantity_damaged,
  coalesce(e.lost_qty,0)::bigint quantity_lost,
  greatest(0,coalesce(e.dispatched_qty,0)-coalesce(e.legacy_dispatch_damaged_qty,0)-coalesce(e.legacy_dispatch_lost_qty,0))::bigint quantity_good_dispatched,
  coalesce(m.sale_commit_qty,0)::bigint sale_commit_qty,
  coalesce(m.exception_writeoff_qty,0)::bigint exception_writeoff_qty,
  coalesce(m.current_reserved_ledger_qty,0)::bigint reservation_ledger_balance,
  coalesce(c.cogs_allocated_qty,0)::bigint cogs_allocated_qty,
  coalesce(c.cogs_allocated_cost,0)::numeric(24,6) cogs_allocated_cost,
  CASE
    WHEN NOT oi.inventory_tracking_enabled_at_creation THEN 'not_tracked'
    WHEN coalesce(e.dispatched_qty,0)>oi.quantity THEN 'dispatch_over_ordered'
    WHEN coalesce(e.damaged_qty,0)+coalesce(e.lost_qty,0)>coalesce(e.dispatched_qty,0)+coalesce(m.exception_writeoff_qty,0) THEN 'exception_over_dispatch'
    WHEN coalesce(m.sale_commit_qty,0)<>greatest(0,coalesce(e.dispatched_qty,0)-coalesce(e.legacy_dispatch_damaged_qty,0)-coalesce(e.legacy_dispatch_lost_qty,0)) THEN 'sale_commit_mismatch'
    WHEN coalesce(m.exception_writeoff_qty,0)<>coalesce(e.damaged_qty,0)+coalesce(e.lost_qty,0) THEN 'exception_writeoff_mismatch'
    WHEN coalesce(m.current_reserved_ledger_qty,0)<0 THEN 'negative_reservation_ledger'
    WHEN o.status='completed' AND coalesce(m.current_reserved_ledger_qty,0)<>0 THEN 'completed_with_reserved_balance'
    WHEN coalesce(c.cogs_allocated_qty,0) NOT IN (0,coalesce(m.sale_commit_qty,0)) THEN 'cogs_allocation_mismatch'
    WHEN coalesce(ec.valued_qty,0)<>coalesce(m.exception_writeoff_qty,0) THEN 'exception_valuation_mismatch'
    WHEN coalesce(e.damaged_qty,0)+coalesce(e.lost_qty,0)>0
      AND (coalesce(ej.journal_count,0)<>coalesce(m.exception_movement_count,0)
        OR coalesce(ej.journal_debit,0)<>coalesce(ec.writeoff_cost,0)
        OR coalesce(ej.journal_credit,0)<>coalesce(ec.writeoff_cost,0)) THEN 'exception_journal_mismatch'
    ELSE 'reconciled'
  END reconciliation_status,
  coalesce(ec.valued_qty,0)::bigint exception_valued_qty,
  coalesce(ec.writeoff_cost,0)::numeric(24,6) exception_writeoff_cost,
  coalesce(m.exception_movement_count,0)::bigint exception_movement_count,
  coalesce(ej.journal_count,0)::bigint exception_journal_count,
  coalesce(ej.journal_debit,0)::numeric(24,6) exception_journal_debit,
  coalesce(ej.journal_credit,0)::numeric(24,6) exception_journal_credit
FROM public.orders o
JOIN public.order_items oi ON oi.order_id=o.id
LEFT JOIN event_totals e ON e.shop_id=o.shop_id AND e.order_id=o.id AND e.order_item_id=oi.id
LEFT JOIN movement_totals m ON m.shop_id=o.shop_id AND m.order_id=o.id AND m.order_item_id=oi.id
LEFT JOIN cost_totals c ON c.shop_id=o.shop_id AND c.order_id=o.id AND c.order_item_id=oi.id
LEFT JOIN exception_cost_totals ec ON ec.shop_id=o.shop_id AND ec.order_id=o.id AND ec.order_item_id=oi.id
LEFT JOIN exception_journal_totals ej ON ej.shop_id=o.shop_id AND ej.order_id=o.id AND ej.order_item_id=oi.id;

REVOKE ALL ON private.order_fulfillment_reconciliation FROM PUBLIC,anon,authenticated;
GRANT SELECT ON private.order_fulfillment_reconciliation TO service_role;
