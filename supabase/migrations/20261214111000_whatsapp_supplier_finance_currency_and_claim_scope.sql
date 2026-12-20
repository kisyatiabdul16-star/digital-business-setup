CREATE OR REPLACE FUNCTION public.whatsapp_apply_supplier_credit_note(p_shop_id uuid, p_invoice_reference text, p_claim_reference text, p_credit_note_number text, p_amount numeric, p_note text, p_request_id uuid, p_actor_user_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
 v_invoice private.whatsapp_supplier_invoices%rowtype;
 v_claim private.whatsapp_supplier_claims%rowtype;
 v_item private.whatsapp_purchase_order_items%rowtype;
 v_existing private.whatsapp_supplier_credit_notes%rowtype;
 v_existing_invoice_reference text;
 v_existing_claim_reference text;
 v_paid numeric(20,2);
 v_credits numeric(20,2);
 v_outstanding numeric(20,2);
 v_claim_credit_total numeric(20,2);
 v_claim_limit numeric(20,2);
 v_id uuid;
begin
 if p_shop_id is null or p_request_id is null or p_invoice_reference is null or p_claim_reference is null
 or p_credit_note_number is null or length(btrim(p_credit_note_number)) not between 1 and 100
 or p_amount is null or p_amount<=0 or p_note is null or length(btrim(p_note)) not between 3 and 500
 then raise exception 'Invalid supplier credit note details'; end if;

 perform pg_advisory_xact_lock(hashtextextended(p_shop_id::text||':supplier-credit-note:'||p_request_id::text,0));

 select * into v_existing
 from private.whatsapp_supplier_credit_notes
 where shop_id=p_shop_id and request_id=p_request_id;

 if found then
  select invoice_reference into v_existing_invoice_reference
  from private.whatsapp_supplier_invoices where id=v_existing.invoice_id and shop_id=p_shop_id;
  select claim_reference into v_existing_claim_reference
  from private.whatsapp_supplier_claims where id=v_existing.claim_id and shop_id=p_shop_id;

  if v_existing_invoice_reference is distinct from upper(btrim(p_invoice_reference))
     or v_existing_claim_reference is distinct from upper(btrim(p_claim_reference))
     or v_existing.credit_note_number is distinct from btrim(p_credit_note_number)
     or v_existing.amount is distinct from p_amount
     or v_existing.note is distinct from btrim(p_note) then
    raise exception 'Request ID already used with different supplier credit note details';
  end if;

  return jsonb_build_object('success',true,'duplicate',true,
    'credit_note_number',v_existing.credit_note_number,'amount',v_existing.amount);
 end if;

 select * into v_invoice from private.whatsapp_supplier_invoices
 where shop_id=p_shop_id and invoice_reference=upper(btrim(p_invoice_reference)) for update;
 if not found then raise exception 'Supplier invoice not found'; end if;

 select * into v_claim from private.whatsapp_supplier_claims
 where shop_id=p_shop_id and claim_reference=upper(btrim(p_claim_reference)) for update;
 if not found or v_claim.supplier_id<>v_invoice.supplier_id
 or v_claim.purchase_order_id<>v_invoice.purchase_order_id
 or v_claim.expected_resolution<>'credit_note' or v_claim.status<>'supplier_accepted' then
  raise exception 'An accepted credit-note claim from the same supplier is required';
 end if;

 select * into v_item from private.whatsapp_purchase_order_items
 where id=v_claim.purchase_order_item_id and shop_id=p_shop_id;
 v_claim_limit:=v_claim.quantity_claimed*v_item.unit_cost;

 select coalesce(sum(amount),0) into v_claim_credit_total
 from private.whatsapp_supplier_credit_notes where shop_id=p_shop_id and claim_id=v_claim.id;
 if p_amount+v_claim_credit_total>v_claim_limit then raise exception 'Credit note exceeds the claimed goods value'; end if;

 select coalesce(sum(amount),0) into v_paid
 from private.whatsapp_supplier_invoice_payments where shop_id=p_shop_id and invoice_id=v_invoice.id;
 select coalesce(sum(amount),0) into v_credits
 from private.whatsapp_supplier_credit_notes where shop_id=p_shop_id and invoice_id=v_invoice.id;
 v_outstanding:=v_invoice.invoice_amount-v_paid-v_credits;
 if p_amount>v_outstanding then raise exception 'Credit note exceeds invoice outstanding balance'; end if;

 insert into private.whatsapp_supplier_credit_notes(
  shop_id,invoice_id,claim_id,credit_note_number,amount,currency,note,request_id,actor_user_id
 ) values (
  p_shop_id,v_invoice.id,v_claim.id,btrim(p_credit_note_number),p_amount,v_invoice.currency,btrim(p_note),p_request_id,p_actor_user_id
 ) returning id into v_id;

 update private.whatsapp_supplier_claims
 set status='settled',settlement_note='Credit note '||btrim(p_credit_note_number)||' recorded: '||btrim(p_note),
     settled_at=now(),updated_at=now()
 where id=v_claim.id;

 insert into private.whatsapp_supplier_claim_events(
  shop_id,claim_id,event_type,from_status,to_status,resolution_method,note,actor_user_id,request_id
 ) values (
  p_shop_id,v_claim.id,'settled','supplier_accepted','settled','credit_note',
  'Credit note '||btrim(p_credit_note_number)||' recorded: '||btrim(p_note),p_actor_user_id,p_request_id
 );

 return jsonb_build_object('success',true,'credit_note_number',btrim(p_credit_note_number),
  'amount',p_amount,'currency',v_invoice.currency,'invoice_reference',v_invoice.invoice_reference,
  'claim_reference',v_claim.claim_reference,'outstanding_after',v_outstanding-p_amount);
end;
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
