ALTER TABLE private.whatsapp_purchase_orders
 ADD COLUMN IF NOT EXISTS approval_status text NOT NULL DEFAULT 'pending',
 ADD COLUMN IF NOT EXISTS approval_requested_at timestamptz,
 ADD COLUMN IF NOT EXISTS approval_approved_at timestamptz,
 ADD COLUMN IF NOT EXISTS approval_rejected_at timestamptz,
 ADD COLUMN IF NOT EXISTS approval_approved_by_sender_hash text,
 ADD COLUMN IF NOT EXISTS approval_rejected_by_sender_hash text;

UPDATE private.whatsapp_purchase_orders
 SET approval_status='approved',approval_approved_at=COALESCE(approval_approved_at,submitted_at,created_at)
 WHERE status IN ('submitted','partially_received','received') AND approval_status='pending';

ALTER TABLE private.whatsapp_purchase_orders
 ADD CONSTRAINT whatsapp_purchase_orders_approval_status_check
 CHECK (approval_status IN ('pending','approved','rejected'));

CREATE TABLE IF NOT EXISTS private.whatsapp_purchase_approval_policies (
 shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 currency text NOT NULL CHECK(currency ~ '^[A-Z]{3}$'),
 manager_approval_limit numeric(20,2) NOT NULL DEFAULT 0 CHECK(manager_approval_limit>=0),
 updated_by_sender_hash text NOT NULL,
 updated_at timestamptz NOT NULL DEFAULT now(),
 PRIMARY KEY(shop_id,currency)
);
ALTER TABLE private.whatsapp_purchase_approval_policies ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.whatsapp_purchase_approval_policies FROM PUBLIC,anon,authenticated,service_role;

CREATE TABLE IF NOT EXISTS private.whatsapp_purchase_approval_events (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 purchase_order_id uuid NOT NULL REFERENCES private.whatsapp_purchase_orders(id) ON DELETE RESTRICT,
 order_reference text NOT NULL,
 event_type text NOT NULL CHECK(event_type IN ('requested','approved','rejected')),
 actor_role text NOT NULL CHECK(actor_role IN ('owner','manager')),
 actor_sender_hash text NOT NULL,
 amount numeric(20,2) NOT NULL CHECK(amount>=0),
 currency text NOT NULL CHECK(currency ~ '^[A-Z]{3}$'),
 note text,
 created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS whatsapp_purchase_approval_events_order_idx ON private.whatsapp_purchase_approval_events(shop_id,purchase_order_id,created_at DESC);
CREATE INDEX IF NOT EXISTS whatsapp_purchase_approval_events_actor_idx ON private.whatsapp_purchase_approval_events(shop_id,actor_sender_hash,created_at DESC);
ALTER TABLE private.whatsapp_purchase_approval_events ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.whatsapp_purchase_approval_events FROM PUBLIC,anon,authenticated,service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_request_purchase_approval(
 p_shop_id uuid,p_order_reference text,p_sender_hash text,p_note text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_po private.whatsapp_purchase_orders%ROWTYPE; v_role text; v_amount numeric(20,2); v_last private.whatsapp_purchase_approval_events%ROWTYPE;
BEGIN
 IF p_shop_id IS NULL OR p_sender_hash IS NULL OR length(p_sender_hash)<32 THEN RAISE EXCEPTION 'Invalid approval requester'; END IF;
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators
 WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL
 AND operator_role IN ('owner','manager') LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 SELECT * INTO v_po FROM private.whatsapp_purchase_orders
 WHERE shop_id=p_shop_id AND order_reference=upper(btrim(p_order_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
 IF v_po.status<>'draft' THEN RAISE EXCEPTION 'Only draft purchase orders can request approval'; END IF;
 SELECT COALESCE(sum(quantity_ordered*unit_cost),0) INTO v_amount FROM private.whatsapp_purchase_order_items
 WHERE shop_id=p_shop_id AND purchase_order_id=v_po.id;
 SELECT * INTO v_last FROM private.whatsapp_purchase_approval_events
 WHERE shop_id=p_shop_id AND purchase_order_id=v_po.id ORDER BY created_at DESC,id DESC LIMIT 1;
 IF v_po.approval_status='approved' THEN
  RETURN jsonb_build_object('success',true,'status','approved','reference',v_po.order_reference,'amount',v_amount,'currency',v_po.currency,'message','Already approved');
 END IF;
 IF v_po.approval_status='pending' AND v_last.event_type='requested' THEN
  RETURN jsonb_build_object('success',true,'status','pending','reference',v_po.order_reference,'amount',v_amount,'currency',v_po.currency,'message','Approval already requested');
 END IF;
 UPDATE private.whatsapp_purchase_orders SET approval_status='pending',approval_requested_at=now(),
  approval_approved_at=NULL,approval_rejected_at=NULL,approval_approved_by_sender_hash=NULL,approval_rejected_by_sender_hash=NULL,
  updated_at=now() WHERE id=v_po.id;
 INSERT INTO private.whatsapp_purchase_approval_events(shop_id,purchase_order_id,order_reference,event_type,actor_role,actor_sender_hash,amount,currency,note)
 VALUES(p_shop_id,v_po.id,v_po.order_reference,'requested',v_role,p_sender_hash,v_amount,v_po.currency,NULLIF(btrim(p_note),''));
 RETURN jsonb_build_object('success',true,'status','pending','reference',v_po.order_reference,'amount',v_amount,'currency',v_po.currency,'requester_role',v_role);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_approve_purchase_order(
 p_shop_id uuid,p_order_reference text,p_sender_hash text,p_note text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_po private.whatsapp_purchase_orders%ROWTYPE; v_role text; v_amount numeric(20,2); v_limit numeric(20,2):=0; v_request private.whatsapp_purchase_approval_events%ROWTYPE;
BEGIN
 IF p_shop_id IS NULL OR p_sender_hash IS NULL OR length(p_sender_hash)<32 THEN RAISE EXCEPTION 'Invalid approver'; END IF;
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators
 WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL
 AND operator_role IN ('owner','manager') LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active owner or manager required'; END IF;
 SELECT * INTO v_po FROM private.whatsapp_purchase_orders
 WHERE shop_id=p_shop_id AND order_reference=upper(btrim(p_order_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
 IF v_po.status<>'draft' THEN RAISE EXCEPTION 'Only draft purchase orders can be approved'; END IF;
 IF v_po.approval_status='approved' THEN RETURN jsonb_build_object('success',true,'status','approved','reference',v_po.order_reference,'message','Already approved'); END IF;
 IF v_po.approval_status<>'pending' THEN RAISE EXCEPTION 'Purchase order has no pending approval request'; END IF;
 SELECT * INTO v_request FROM private.whatsapp_purchase_approval_events
 WHERE shop_id=p_shop_id AND purchase_order_id=v_po.id AND event_type='requested'
 ORDER BY created_at DESC,id DESC LIMIT 1;
 IF NOT FOUND THEN RAISE EXCEPTION 'Approval request event not found'; END IF;
 SELECT COALESCE(sum(quantity_ordered*unit_cost),0) INTO v_amount FROM private.whatsapp_purchase_order_items
 WHERE shop_id=p_shop_id AND purchase_order_id=v_po.id;
 IF v_role='manager' THEN
  IF v_request.actor_role<>'manager' THEN RAISE EXCEPTION 'Owner-requested purchase requires owner approval'; END IF;
  IF v_request.actor_sender_hash=p_sender_hash THEN RAISE EXCEPTION 'Requester cannot approve own purchase'; END IF;
  SELECT manager_approval_limit INTO v_limit FROM private.whatsapp_purchase_approval_policies
  WHERE shop_id=p_shop_id AND currency=v_po.currency;
  v_limit:=COALESCE(v_limit,0);
  IF v_amount>v_limit THEN RAISE EXCEPTION 'Purchase exceeds manager approval limit'; END IF;
 END IF;
 UPDATE private.whatsapp_purchase_orders SET approval_status='approved',approval_approved_at=now(),
  approval_approved_by_sender_hash=p_sender_hash,approval_rejected_at=NULL,updated_at=now() WHERE id=v_po.id;
 INSERT INTO private.whatsapp_purchase_approval_events(shop_id,purchase_order_id,order_reference,event_type,actor_role,actor_sender_hash,amount,currency,note)
 VALUES(p_shop_id,v_po.id,v_po.order_reference,'approved',v_role,p_sender_hash,v_amount,v_po.currency,NULLIF(btrim(p_note),''));
 RETURN jsonb_build_object('success',true,'status','approved','reference',v_po.order_reference,'amount',v_amount,'currency',v_po.currency,'approver_role',v_role);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_reject_purchase_order(
 p_shop_id uuid,p_order_reference text,p_sender_hash text,p_note text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_po private.whatsapp_purchase_orders%ROWTYPE; v_role text; v_amount numeric(20,2);
BEGIN
 IF p_shop_id IS NULL OR p_sender_hash IS NULL OR length(p_sender_hash)<32 OR NULLIF(btrim(p_note),'') IS NULL THEN RAISE EXCEPTION 'A rejection reason is required'; END IF;
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators
 WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL AND operator_role='owner' LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active owner required to reject purchase'; END IF;
 SELECT * INTO v_po FROM private.whatsapp_purchase_orders
 WHERE shop_id=p_shop_id AND order_reference=upper(btrim(p_order_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
 IF v_po.status<>'draft' OR v_po.approval_status<>'pending' THEN RAISE EXCEPTION 'Purchase order has no pending approval'; END IF;
 SELECT COALESCE(sum(quantity_ordered*unit_cost),0) INTO v_amount FROM private.whatsapp_purchase_order_items
 WHERE shop_id=p_shop_id AND purchase_order_id=v_po.id;
 UPDATE private.whatsapp_purchase_orders SET approval_status='rejected',approval_rejected_at=now(),
  approval_rejected_by_sender_hash=p_sender_hash,updated_at=now() WHERE id=v_po.id;
 INSERT INTO private.whatsapp_purchase_approval_events(shop_id,purchase_order_id,order_reference,event_type,actor_role,actor_sender_hash,amount,currency,note)
 VALUES(p_shop_id,v_po.id,v_po.order_reference,'rejected','owner',p_sender_hash,v_amount,v_po.currency,btrim(p_note));
 RETURN jsonb_build_object('success',true,'status','rejected','reference',v_po.order_reference,'amount',v_amount,'currency',v_po.currency);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_set_purchase_approval_policy(
 p_shop_id uuid,p_currency text,p_manager_approval_limit numeric,p_sender_hash text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_role text;
BEGIN
 IF p_shop_id IS NULL OR p_currency IS NULL OR p_currency !~ '^[A-Z]{3}$' OR p_manager_approval_limit IS NULL OR p_manager_approval_limit<0
 OR p_sender_hash IS NULL OR length(p_sender_hash)<32 THEN RAISE EXCEPTION 'Invalid approval policy'; END IF;
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators
 WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL AND operator_role='owner' LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active owner required to change approval policy'; END IF;
 INSERT INTO private.whatsapp_purchase_approval_policies(shop_id,currency,manager_approval_limit,updated_by_sender_hash,updated_at)
 VALUES(p_shop_id,p_currency,p_manager_approval_limit,p_sender_hash,now())
 ON CONFLICT(shop_id,currency) DO UPDATE SET manager_approval_limit=EXCLUDED.manager_approval_limit,
 updated_by_sender_hash=EXCLUDED.updated_by_sender_hash,updated_at=now();
 RETURN jsonb_build_object('success',true,'currency',p_currency,'manager_approval_limit',p_manager_approval_limit);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_purchase_approval_snapshot(p_shop_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
 SELECT jsonb_build_object(
  'policies',COALESCE((SELECT jsonb_agg(jsonb_build_object('currency',currency,'manager_approval_limit',manager_approval_limit) ORDER BY currency)
   FROM private.whatsapp_purchase_approval_policies WHERE shop_id=p_shop_id),'[]'::jsonb),
  'pending_count',(SELECT count(*) FROM private.whatsapp_purchase_orders WHERE shop_id=p_shop_id AND status='draft' AND approval_status='pending'),
  'pending',COALESCE((SELECT jsonb_agg(jsonb_build_object('reference',po.order_reference,'supplier',s.supplier_name,'amount',tot.amount,'currency',po.currency,
   'requested_at',po.approval_requested_at,'requester_role',(SELECT e.actor_role FROM private.whatsapp_purchase_approval_events e
    WHERE e.purchase_order_id=po.id AND e.shop_id=po.shop_id AND e.event_type='requested' ORDER BY e.created_at DESC,e.id DESC LIMIT 1))
   ORDER BY po.approval_requested_at NULLS LAST,po.created_at)
   FROM private.whatsapp_purchase_orders po JOIN private.whatsapp_suppliers s ON s.id=po.supplier_id AND s.shop_id=po.shop_id
   CROSS JOIN LATERAL (SELECT COALESCE(sum(i.quantity_ordered*i.unit_cost),0) amount FROM private.whatsapp_purchase_order_items i
    WHERE i.shop_id=po.shop_id AND i.purchase_order_id=po.id) tot
   WHERE po.shop_id=p_shop_id AND po.status='draft' AND po.approval_status='pending'),'[]'::jsonb),
  'recent_events',COALESCE((SELECT jsonb_agg(jsonb_build_object('reference',order_reference,'event',event_type,'role',actor_role,'amount',amount,'currency',currency,'note',note,'created_at',created_at)
   ORDER BY created_at DESC) FROM (SELECT * FROM private.whatsapp_purchase_approval_events WHERE shop_id=p_shop_id ORDER BY created_at DESC LIMIT 20) e),'[]'::jsonb)
 );
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_submit_purchase_order(p_shop_id uuid,p_order_reference text,p_actor_user_id uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_po private.whatsapp_purchase_orders%ROWTYPE;
BEGIN
 SELECT * INTO v_po FROM private.whatsapp_purchase_orders WHERE shop_id=p_shop_id AND order_reference=upper(btrim(p_order_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Purchase order not found'; END IF;
 IF v_po.status<>'draft' THEN RAISE EXCEPTION 'Only draft purchase orders can be submitted'; END IF;
 IF v_po.approval_status<>'approved' THEN RAISE EXCEPTION 'Purchase order approval required before submission'; END IF;
 UPDATE private.whatsapp_purchase_orders SET status='submitted',submitted_at=now(),updated_at=now() WHERE id=v_po.id;
 RETURN jsonb_build_object('success',true,'reference',v_po.order_reference,'status','submitted','approval_status',v_po.approval_status);
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_request_purchase_approval(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_approve_purchase_order(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_reject_purchase_order(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_set_purchase_approval_policy(uuid,text,numeric,text) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_purchase_approval_snapshot(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_request_purchase_approval(uuid,text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_approve_purchase_order(uuid,text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_reject_purchase_order(uuid,text,text,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_set_purchase_approval_policy(uuid,text,numeric,text) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_purchase_approval_snapshot(uuid) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_submit_purchase_order(uuid,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_submit_purchase_order(uuid,text,uuid) TO service_role;