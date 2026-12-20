-- Harden supplier credit-note request idempotency without rewriting deployed history.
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
