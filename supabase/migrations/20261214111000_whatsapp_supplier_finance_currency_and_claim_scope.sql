CREATE OR REPLACE FUNCTION public.whatsapp_apply_supplier_credit_note(p_shop_id uuid, p_invoice_reference text, p_claim_reference text, p_credit_note_number text, p_amount numeric, p_note text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE v_invoice private.whatsapp_supplier_invoices%ROWTYPE; v_claim private.whatsapp_supplier_claims%ROWTYPE;
 v_item private.whatsapp_purchase_order_items%ROWTYPE; v_paid numeric(20,2); v_credits numeric(20,2);
 v_outstanding numeric(20,2); v_claim_credit_total numeric(20,2); v_claim_limit numeric(20,2); v_id uuid;
BEGIN
 IF p_shop_id IS NULL OR p_request_id IS NULL OR p_invoice_reference IS NULL OR p_claim_reference IS NULL
 OR p_credit_note_number IS NULL OR length(btrim(p_credit_note_number)) NOT BETWEEN 1 AND 100
 OR p_amount IS NULL OR p_amount<=0 OR p_note IS NULL OR length(btrim(p_note)) NOT BETWEEN 3 AND 500
 THEN RAISE EXCEPTION 'Invalid supplier credit note details'; END IF;
 IF EXISTS(SELECT 1 FROM private.whatsapp_supplier_credit_notes WHERE shop_id=p_shop_id AND request_id=p_request_id) THEN
  RETURN (SELECT jsonb_build_object('success',true,'duplicate',true,'credit_note_number',credit_note_number,'amount',amount)
   FROM private.whatsapp_supplier_credit_notes WHERE shop_id=p_shop_id AND request_id=p_request_id);
 END IF;
 SELECT * INTO v_invoice FROM private.whatsapp_supplier_invoices
 WHERE shop_id=p_shop_id AND invoice_reference=upper(btrim(p_invoice_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Supplier invoice not found'; END IF;
 SELECT * INTO v_claim FROM private.whatsapp_supplier_claims
 WHERE shop_id=p_shop_id AND claim_reference=upper(btrim(p_claim_reference)) FOR UPDATE;
 IF NOT FOUND OR v_claim.supplier_id<>v_invoice.supplier_id OR v_claim.purchase_order_id<>v_invoice.purchase_order_id OR v_claim.expected_resolution<>'credit_note'
 OR v_claim.status<>'supplier_accepted' THEN
  RAISE EXCEPTION 'An accepted credit-note claim from the same supplier is required';
 END IF;
 SELECT * INTO v_item FROM private.whatsapp_purchase_order_items WHERE id=v_claim.purchase_order_item_id AND shop_id=p_shop_id;
 v_claim_limit:=v_claim.quantity_claimed*v_item.unit_cost;
 SELECT COALESCE(sum(amount),0) INTO v_claim_credit_total FROM private.whatsapp_supplier_credit_notes WHERE shop_id=p_shop_id AND claim_id=v_claim.id;
 IF p_amount+v_claim_credit_total>v_claim_limit THEN RAISE EXCEPTION 'Credit note exceeds the claimed goods value'; END IF;
 SELECT COALESCE(sum(amount),0) INTO v_paid FROM private.whatsapp_supplier_invoice_payments WHERE shop_id=p_shop_id AND invoice_id=v_invoice.id;
 SELECT COALESCE(sum(amount),0) INTO v_credits FROM private.whatsapp_supplier_credit_notes WHERE shop_id=p_shop_id AND invoice_id=v_invoice.id;
 v_outstanding:=v_invoice.invoice_amount-v_paid-v_credits;
 IF p_amount>v_outstanding THEN RAISE EXCEPTION 'Credit note exceeds invoice outstanding balance'; END IF;
 INSERT INTO private.whatsapp_supplier_credit_notes(shop_id,invoice_id,claim_id,credit_note_number,amount,currency,note,request_id,actor_user_id)
 VALUES(p_shop_id,v_invoice.id,v_claim.id,btrim(p_credit_note_number),p_amount,v_invoice.currency,btrim(p_note),p_request_id,p_actor_user_id)
 RETURNING id INTO v_id;
 UPDATE private.whatsapp_supplier_claims SET status='settled',settlement_note='Credit note '||btrim(p_credit_note_number)||' recorded: '||btrim(p_note),
 settled_at=now(),updated_at=now() WHERE id=v_claim.id;
 INSERT INTO private.whatsapp_supplier_claim_events(shop_id,claim_id,event_type,from_status,to_status,resolution_method,note,actor_user_id,request_id)
 VALUES(p_shop_id,v_claim.id,'settled','supplier_accepted','settled','credit_note','Credit note '||btrim(p_credit_note_number)||' recorded: '||btrim(p_note),p_actor_user_id,p_request_id);
 RETURN jsonb_build_object('success',true,'credit_note_number',btrim(p_credit_note_number),'amount',p_amount,'currency',v_invoice.currency,
 'invoice_reference',v_invoice.invoice_reference,'claim_reference',v_claim.claim_reference,'outstanding_after',v_outstanding-p_amount);
END;
$function$

CREATE OR REPLACE FUNCTION public.whatsapp_supplier_finance_snapshot(p_shop_id uuid)
RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_result jsonb;
BEGIN
 IF p_shop_id IS NULL OR NOT EXISTS(SELECT 1 FROM public.shops WHERE id=p_shop_id) THEN RAISE EXCEPTION 'A valid shop is required'; END IF;
 WITH payment_totals AS (
  SELECT invoice_id,sum(amount) amount FROM private.whatsapp_supplier_invoice_payments WHERE shop_id=p_shop_id GROUP BY invoice_id
 ), credit_totals AS (
  SELECT invoice_id,sum(amount) amount FROM private.whatsapp_supplier_credit_notes WHERE shop_id=p_shop_id GROUP BY invoice_id
 ), invoice_rows AS (
  SELECT i.*,s.supplier_name,COALESCE(p.amount,0) paid,COALESCE(c.amount,0) credits,
   i.invoice_amount-COALESCE(p.amount,0)-COALESCE(c.amount,0) outstanding
  FROM private.whatsapp_supplier_invoices i JOIN private.whatsapp_suppliers s ON s.id=i.supplier_id AND s.shop_id=i.shop_id
  LEFT JOIN payment_totals p ON p.invoice_id=i.id LEFT JOIN credit_totals c ON c.invoice_id=i.id
  WHERE i.shop_id=p_shop_id
 ), currency_totals AS (
  SELECT currency,count(*) invoice_count,sum(invoice_amount) invoiced,sum(paid) paid,
   sum(credits) credit_notes,sum(outstanding) outstanding,
   sum(outstanding) FILTER(WHERE due_date<current_date AND outstanding>0) overdue
  FROM invoice_rows GROUP BY currency
 )
 SELECT jsonb_build_object('generated_at',now(),'invoice_count',(SELECT count(*) FROM invoice_rows),
  'totals_by_currency',COALESCE((SELECT jsonb_agg(jsonb_build_object('currency',currency,'invoice_count',invoice_count,
   'invoiced',invoiced,'paid',paid,'credit_notes',credit_notes,'outstanding',outstanding,'overdue_outstanding',COALESCE(overdue,0))
   ORDER BY currency) FROM currency_totals),'[]'::jsonb),
  'invoices',COALESCE((SELECT jsonb_agg(jsonb_build_object('reference',invoice_reference,'invoice_number',supplier_invoice_number,
   'supplier',supplier_name,'purchase_order',(SELECT order_reference FROM private.whatsapp_purchase_orders WHERE id=purchase_order_id),
   'amount',invoice_amount,'paid',paid,'credit_notes',credits,'outstanding',outstanding,'currency',currency,
   'invoice_date',invoice_date,'due_date',due_date,'status',CASE WHEN outstanding<=0 THEN 'settled' WHEN paid+credits>0 THEN 'part_paid' ELSE 'unpaid' END)
   ORDER BY due_date NULLS LAST,invoice_date DESC) FROM invoice_rows),'[]'::jsonb))
 INTO v_result;
 RETURN v_result;
END;
$function$;
