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
  'pending_count',(SELECT count(*) FROM private.whatsapp_purchase_orders po WHERE po.shop_id=p_shop_id AND po.status='draft' AND po.approval_status='pending' AND EXISTS (SELECT 1 FROM private.whatsapp_purchase_approval_events e WHERE e.shop_id=po.shop_id AND e.purchase_order_id=po.id AND e.event_type='requested')),
  'pending',COALESCE((SELECT jsonb_agg(jsonb_build_object('reference',po.order_reference,'supplier',s.supplier_name,'amount',tot.amount,'currency',po.currency,
   'requested_at',po.approval_requested_at,'requester_role',(SELECT e.actor_role FROM private.whatsapp_purchase_approval_events e
    WHERE e.purchase_order_id=po.id AND e.shop_id=po.shop_id AND e.event_type='requested' ORDER BY e.created_at DESC,e.id DESC LIMIT 1))
   ORDER BY po.approval_requested_at NULLS LAST,po.created_at)
   FROM private.whatsapp_purchase_orders po JOIN private.whatsapp_suppliers s ON s.id=po.supplier_id AND s.shop_id=po.shop_id
   CROSS JOIN LATERAL (SELECT COALESCE(sum(i.quantity_ordered*i.unit_cost),0) amount FROM private.whatsapp_purchase_order_items i
    WHERE i.shop_id=po.shop_id AND i.purchase_order_id=po.id) tot
   WHERE po.shop_id=p_shop_id AND po.status='draft' AND po.approval_status='pending' AND EXISTS (SELECT 1 FROM private.whatsapp_purchase_approval_events e WHERE e.shop_id=po.shop_id AND e.purchase_order_id=po.id AND e.event_type='requested')),'[]'::jsonb),
  'recent_events',COALESCE((SELECT jsonb_agg(jsonb_build_object('reference',order_reference,'event',event_type,'role',actor_role,'amount',amount,'currency',currency,'note',note,'created_at',created_at)
   ORDER BY created_at DESC) FROM (SELECT * FROM private.whatsapp_purchase_approval_events WHERE shop_id=p_shop_id ORDER BY created_at DESC LIMIT 20) e),'[]'::jsonb)
 );
$function$;


REVOKE ALL ON FUNCTION public.whatsapp_purchase_approval_snapshot(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_purchase_approval_snapshot(uuid) TO service_role;