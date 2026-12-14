ALTER TABLE private.whatsapp_purchase_approval_policies
 ADD COLUMN IF NOT EXISTS monthly_budget_limit numeric(20,2) CHECK(monthly_budget_limit IS NULL OR monthly_budget_limit>=0);

CREATE OR REPLACE FUNCTION public.whatsapp_set_purchase_monthly_budget(
 p_shop_id uuid,p_currency text,p_monthly_budget_limit numeric,p_sender_hash text
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_role text;
BEGIN
 IF p_shop_id IS NULL OR p_currency IS NULL OR p_currency !~ '^[A-Z]{3}$'
 OR (p_monthly_budget_limit IS NOT NULL AND p_monthly_budget_limit<0)
 OR p_sender_hash IS NULL OR length(p_sender_hash)<32 THEN RAISE EXCEPTION 'Invalid monthly purchase budget'; END IF;
 SELECT operator_role INTO v_role FROM private.whatsapp_merchant_operators
 WHERE shop_id=p_shop_id AND sender_hash=p_sender_hash AND status='active' AND revoked_at IS NULL AND operator_role='owner' LIMIT 1;
 IF v_role IS NULL THEN RAISE EXCEPTION 'Active owner required to change monthly budget'; END IF;
 INSERT INTO private.whatsapp_purchase_approval_policies(shop_id,currency,manager_approval_limit,monthly_budget_limit,updated_by_sender_hash,updated_at)
 VALUES(p_shop_id,p_currency,0,p_monthly_budget_limit,p_sender_hash,now())
 ON CONFLICT(shop_id,currency) DO UPDATE SET monthly_budget_limit=EXCLUDED.monthly_budget_limit,
 updated_by_sender_hash=EXCLUDED.updated_by_sender_hash,updated_at=now();
 RETURN jsonb_build_object('success',true,'currency',p_currency,'monthly_budget_limit',p_monthly_budget_limit);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_approve_purchase_order(
 p_shop_id uuid,p_order_reference text,p_sender_hash text,p_note text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_po private.whatsapp_purchase_orders%ROWTYPE; v_role text; v_amount numeric(20,2); v_limit numeric(20,2):=0;
 v_budget numeric(20,2); v_month_spend numeric(20,2):=0; v_request private.whatsapp_purchase_approval_events%ROWTYPE;
 v_budget_override boolean:=false;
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
 SELECT monthly_budget_limit INTO v_budget FROM private.whatsapp_purchase_approval_policies
 WHERE shop_id=p_shop_id AND currency=v_po.currency;
 IF v_budget IS NOT NULL THEN
  SELECT COALESCE(sum(i.quantity_ordered*i.unit_cost),0) INTO v_month_spend
  FROM private.whatsapp_purchase_orders po JOIN private.whatsapp_purchase_order_items i
   ON i.purchase_order_id=po.id AND i.shop_id=po.shop_id
  WHERE po.shop_id=p_shop_id AND po.currency=v_po.currency AND po.id<>v_po.id
   AND po.approval_status='approved' AND po.status<>'cancelled'
   AND po.created_at>=date_trunc('month',now()) AND po.created_at<date_trunc('month',now())+interval '1 month';
  IF v_month_spend+v_amount>v_budget THEN
   v_budget_override:=v_role='owner' AND upper(COALESCE(p_note,'')) LIKE '%OVERRIDE BAJETI%';
   IF NOT v_budget_override THEN RAISE EXCEPTION 'Monthly purchase budget exceeded; owner override note required'; END IF;
  END IF;
 END IF;
 UPDATE private.whatsapp_purchase_orders SET approval_status='approved',approval_approved_at=now(),
  approval_approved_by_sender_hash=p_sender_hash,approval_rejected_at=NULL,updated_at=now() WHERE id=v_po.id;
 INSERT INTO private.whatsapp_purchase_approval_events(shop_id,purchase_order_id,order_reference,event_type,actor_role,actor_sender_hash,amount,currency,note)
 VALUES(p_shop_id,v_po.id,v_po.order_reference,'approved',v_role,p_sender_hash,v_amount,v_po.currency,
  CASE WHEN v_budget_override THEN 'OVERRIDE BAJETI: '||COALESCE(NULLIF(btrim(p_note),''),'') ELSE NULLIF(btrim(p_note),'') END);
 RETURN jsonb_build_object('success',true,'status','approved','reference',v_po.order_reference,'amount',v_amount,'currency',v_po.currency,
  'approver_role',v_role,'monthly_spend_before',v_month_spend,'monthly_budget',v_budget,'budget_override',v_budget_override);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_purchase_approval_snapshot(p_shop_id uuid)
RETURNS jsonb LANGUAGE sql STABLE SECURITY DEFINER SET search_path=''
AS $function$
 SELECT jsonb_build_object(
  'policies',COALESCE((SELECT jsonb_agg(jsonb_build_object('currency',currency,'manager_approval_limit',manager_approval_limit,
   'monthly_budget_limit',monthly_budget_limit) ORDER BY currency)
   FROM private.whatsapp_purchase_approval_policies WHERE shop_id=p_shop_id),'[]'::jsonb),
  'month_spend',COALESCE((SELECT jsonb_agg(jsonb_build_object('currency',m.currency,'amount',m.amount) ORDER BY m.currency)
   FROM (SELECT po.currency,sum(i.quantity_ordered*i.unit_cost) amount
    FROM private.whatsapp_purchase_orders po JOIN private.whatsapp_purchase_order_items i
     ON i.purchase_order_id=po.id AND i.shop_id=po.shop_id
    WHERE po.shop_id=p_shop_id AND po.approval_status='approved' AND po.status<>'cancelled'
     AND po.created_at>=date_trunc('month',now()) AND po.created_at<date_trunc('month',now())+interval '1 month'
    GROUP BY po.currency) m),'[]'::jsonb),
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

REVOKE ALL ON FUNCTION public.whatsapp_set_purchase_monthly_budget(uuid,text,numeric,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_set_purchase_monthly_budget(uuid,text,numeric,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_approve_purchase_order(uuid,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_approve_purchase_order(uuid,text,text,text) TO service_role;
REVOKE ALL ON FUNCTION public.whatsapp_purchase_approval_snapshot(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_purchase_approval_snapshot(uuid) TO service_role;