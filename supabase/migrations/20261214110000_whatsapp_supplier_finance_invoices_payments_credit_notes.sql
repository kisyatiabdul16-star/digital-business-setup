
CREATE TABLE IF NOT EXISTS private.whatsapp_supplier_invoices (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 supplier_id uuid NOT NULL REFERENCES private.whatsapp_suppliers(id) ON DELETE RESTRICT,
 purchase_order_id uuid NOT NULL REFERENCES private.whatsapp_purchase_orders(id) ON DELETE RESTRICT,
 invoice_reference text NOT NULL,
 supplier_invoice_number text NOT NULL,
 invoice_amount numeric(20,2) NOT NULL CHECK(invoice_amount>0),
 currency text NOT NULL CHECK(currency ~ '^[A-Z]{3}$'),
 invoice_date date NOT NULL,
 due_date date,
 invoice_note text,
 request_id uuid NOT NULL,
 actor_user_id uuid,
 created_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(shop_id,invoice_reference),
 UNIQUE(shop_id,supplier_id,supplier_invoice_number),
 UNIQUE(shop_id,request_id)
);
CREATE INDEX IF NOT EXISTS whatsapp_supplier_invoices_supplier_date_idx ON private.whatsapp_supplier_invoices(shop_id,supplier_id,invoice_date DESC);
CREATE INDEX IF NOT EXISTS whatsapp_supplier_invoices_po_fk_idx ON private.whatsapp_supplier_invoices(purchase_order_id);
CREATE INDEX IF NOT EXISTS whatsapp_supplier_invoices_due_idx ON private.whatsapp_supplier_invoices(shop_id,due_date) WHERE due_date IS NOT NULL;

CREATE TABLE IF NOT EXISTS private.whatsapp_supplier_invoice_payments (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 invoice_id uuid NOT NULL REFERENCES private.whatsapp_supplier_invoices(id) ON DELETE RESTRICT,
 amount numeric(20,2) NOT NULL CHECK(amount>0),
 currency text NOT NULL CHECK(currency ~ '^[A-Z]{3}$'),
 payment_method text NOT NULL CHECK(payment_method IN ('cash','bank_transfer','mobile_money','cheque','other')),
 payment_reference text,
 payment_note text,
 request_id uuid NOT NULL,
 actor_user_id uuid,
 recorded_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(shop_id,request_id)
);
CREATE INDEX IF NOT EXISTS whatsapp_supplier_invoice_payments_invoice_idx ON private.whatsapp_supplier_invoice_payments(shop_id,invoice_id,recorded_at DESC);

CREATE TABLE IF NOT EXISTS private.whatsapp_supplier_credit_notes (
 id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
 shop_id uuid NOT NULL REFERENCES public.shops(id) ON DELETE CASCADE,
 invoice_id uuid NOT NULL REFERENCES private.whatsapp_supplier_invoices(id) ON DELETE RESTRICT,
 claim_id uuid NOT NULL REFERENCES private.whatsapp_supplier_claims(id) ON DELETE RESTRICT,
 credit_note_number text NOT NULL,
 amount numeric(20,2) NOT NULL CHECK(amount>0),
 currency text NOT NULL CHECK(currency ~ '^[A-Z]{3}$'),
 note text NOT NULL CHECK(length(btrim(note)) BETWEEN 3 AND 500),
 request_id uuid NOT NULL,
 actor_user_id uuid,
 recorded_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(shop_id,request_id),
 UNIQUE(shop_id,credit_note_number)
);
CREATE INDEX IF NOT EXISTS whatsapp_supplier_credit_notes_invoice_idx ON private.whatsapp_supplier_credit_notes(shop_id,invoice_id,recorded_at DESC);
CREATE INDEX IF NOT EXISTS whatsapp_supplier_credit_notes_claim_fk_idx ON private.whatsapp_supplier_credit_notes(claim_id);

ALTER TABLE private.whatsapp_supplier_invoices ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_supplier_invoice_payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE private.whatsapp_supplier_credit_notes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON private.whatsapp_supplier_invoices,private.whatsapp_supplier_invoice_payments,private.whatsapp_supplier_credit_notes FROM PUBLIC,anon,authenticated;
GRANT SELECT,INSERT ON private.whatsapp_supplier_invoices TO service_role;
GRANT SELECT,INSERT ON private.whatsapp_supplier_invoice_payments TO service_role;
GRANT SELECT,INSERT ON private.whatsapp_supplier_credit_notes TO service_role;

CREATE OR REPLACE FUNCTION public.whatsapp_register_supplier_invoice(
 p_shop_id uuid,p_order_reference text,p_supplier_invoice_number text,p_amount numeric,
 p_invoice_date date,p_due_date date,p_note text,p_request_id uuid,p_actor_user_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_po private.whatsapp_purchase_orders%ROWTYPE; v_id uuid; v_ref text; v_currency text;
BEGIN
 IF p_shop_id IS NULL OR p_request_id IS NULL OR p_order_reference IS NULL
 OR p_supplier_invoice_number IS NULL OR length(btrim(p_supplier_invoice_number)) NOT BETWEEN 1 AND 100
 OR p_amount IS NULL OR p_amount<=0 OR p_amount>9999999999999999
 OR p_invoice_date IS NULL OR (p_due_date IS NOT NULL AND p_due_date<p_invoice_date)
 OR (p_note IS NOT NULL AND length(btrim(p_note))>500) THEN RAISE EXCEPTION 'Invalid supplier invoice details'; END IF;
 IF EXISTS(SELECT 1 FROM private.whatsapp_supplier_invoices WHERE shop_id=p_shop_id AND request_id=p_request_id) THEN
  RETURN (SELECT jsonb_build_object('success',true,'duplicate',true,'reference',invoice_reference,'invoice_number',supplier_invoice_number)
   FROM private.whatsapp_supplier_invoices WHERE shop_id=p_shop_id AND request_id=p_request_id);
 END IF;
 SELECT * INTO v_po FROM private.whatsapp_purchase_orders
 WHERE shop_id=p_shop_id AND upper(order_reference)=upper(btrim(p_order_reference)) FOR UPDATE;
 IF NOT FOUND OR v_po.status NOT IN ('submitted','partially_received','received') THEN
  RAISE EXCEPTION 'A submitted purchase order is required before registering its invoice';
 END IF;
 IF EXISTS(SELECT 1 FROM private.whatsapp_supplier_invoices WHERE shop_id=p_shop_id AND supplier_id=v_po.supplier_id AND lower(supplier_invoice_number)=lower(btrim(p_supplier_invoice_number))) THEN
  RAISE EXCEPTION 'Supplier invoice number already exists for this supplier';
 END IF;
 v_id:=gen_random_uuid(); v_ref:='SI-'||substr(upper(replace(v_id::text,'-','')),1,8);
 INSERT INTO private.whatsapp_supplier_invoices(id,shop_id,supplier_id,purchase_order_id,invoice_reference,supplier_invoice_number,
 invoice_amount,currency,invoice_date,due_date,invoice_note,request_id,actor_user_id)
 VALUES(v_id,p_shop_id,v_po.supplier_id,v_po.id,v_ref,btrim(p_supplier_invoice_number),p_amount,v_po.currency,p_invoice_date,p_due_date,nullif(btrim(p_note),''),p_request_id,p_actor_user_id);
 RETURN jsonb_build_object('success',true,'reference',v_ref,'supplier_invoice_number',btrim(p_supplier_invoice_number),
 'amount',p_amount,'currency',v_po.currency,'due_date',p_due_date,'status','unpaid');
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_record_supplier_invoice_payment(
 p_shop_id uuid,p_invoice_reference text,p_amount numeric,p_payment_method text,p_payment_reference text,
 p_note text,p_request_id uuid,p_actor_user_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
AS $function$
DECLARE v_invoice private.whatsapp_supplier_invoices%ROWTYPE; v_paid numeric(20,2); v_credits numeric(20,2); v_outstanding numeric(20,2);
 v_payment_id uuid;
BEGIN
 IF p_shop_id IS NULL OR p_request_id IS NULL OR p_invoice_reference IS NULL OR p_amount IS NULL OR p_amount<=0
 OR p_amount>9999999999999999 OR p_payment_method NOT IN ('cash','bank_transfer','mobile_money','cheque','other')
 OR (p_note IS NOT NULL AND length(btrim(p_note))>500)
 OR (p_payment_method<>'cash' AND (p_payment_reference IS NULL OR length(btrim(p_payment_reference)) NOT BETWEEN 3 AND 120))
 THEN RAISE EXCEPTION 'Invalid supplier payment record'; END IF;
 IF EXISTS(SELECT 1 FROM private.whatsapp_supplier_invoice_payments WHERE shop_id=p_shop_id AND request_id=p_request_id) THEN
  RETURN (SELECT jsonb_build_object('success',true,'duplicate',true,'invoice_reference',i.invoice_reference,'amount',p.amount,'currency',p.currency)
   FROM private.whatsapp_supplier_invoice_payments p JOIN private.whatsapp_supplier_invoices i ON i.id=p.invoice_id
   WHERE p.shop_id=p_shop_id AND p.request_id=p_request_id);
 END IF;
 SELECT * INTO v_invoice FROM private.whatsapp_supplier_invoices
 WHERE shop_id=p_shop_id AND invoice_reference=upper(btrim(p_invoice_reference)) FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Supplier invoice not found'; END IF;
 SELECT COALESCE(sum(amount),0) INTO v_paid FROM private.whatsapp_supplier_invoice_payments WHERE shop_id=p_shop_id AND invoice_id=v_invoice.id;
 SELECT COALESCE(sum(amount),0) INTO v_credits FROM private.whatsapp_supplier_credit_notes WHERE shop_id=p_shop_id AND invoice_id=v_invoice.id;
 v_outstanding:=v_invoice.invoice_amount-v_paid-v_credits;
 IF p_amount>v_outstanding THEN RAISE EXCEPTION 'Payment exceeds invoice outstanding balance'; END IF;
 INSERT INTO private.whatsapp_supplier_invoice_payments(shop_id,invoice_id,amount,currency,payment_method,payment_reference,payment_note,request_id,actor_user_id)
 VALUES(p_shop_id,v_invoice.id,p_amount,v_invoice.currency,p_payment_method,nullif(btrim(p_payment_reference),''),nullif(btrim(p_note),''),p_request_id,p_actor_user_id)
 RETURNING id INTO v_payment_id;
 RETURN jsonb_build_object('success',true,'invoice_reference',v_invoice.invoice_reference,'payment_id',v_payment_id,
 'payment_recorded',p_amount,'currency',v_invoice.currency,'paid_total',v_paid+p_amount,'credit_notes_total',v_credits,
 'outstanding',v_outstanding-p_amount,'payment_method',p_payment_method,'recording_only',true);
END;
$function$;

CREATE OR REPLACE FUNCTION public.whatsapp_apply_supplier_credit_note(
 p_shop_id uuid,p_invoice_reference text,p_claim_reference text,p_credit_note_number text,p_amount numeric,
 p_note text,p_request_id uuid,p_actor_user_id uuid DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path=''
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
 IF NOT FOUND OR v_claim.supplier_id<>v_invoice.supplier_id OR v_claim.expected_resolution<>'credit_note'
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
$function$;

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
 )
 SELECT jsonb_build_object('generated_at',now(),'invoice_count',count(*),
  'total_invoiced',COALESCE(sum(invoice_amount),0),'total_paid',COALESCE(sum(paid),0),
  'total_credit_notes',COALESCE(sum(credits),0),'total_outstanding',COALESCE(sum(outstanding),0),
  'overdue_outstanding',COALESCE(sum(outstanding) FILTER(WHERE due_date<current_date AND outstanding>0),0),
  'invoices',COALESCE(jsonb_agg(jsonb_build_object('reference',invoice_reference,'invoice_number',supplier_invoice_number,
   'supplier',supplier_name,'purchase_order',(SELECT order_reference FROM private.whatsapp_purchase_orders WHERE id=purchase_order_id),
   'amount',invoice_amount,'paid',paid,'credit_notes',credits,'outstanding',outstanding,'currency',currency,
   'invoice_date',invoice_date,'due_date',due_date,'status',CASE WHEN outstanding<=0 THEN 'settled' WHEN paid+credits>0 THEN 'part_paid' ELSE 'unpaid' END)
   ORDER BY due_date NULLS LAST,invoice_date DESC),'[]'::jsonb))
 INTO v_result FROM invoice_rows;
 RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.whatsapp_register_supplier_invoice(uuid,text,text,numeric,date,date,text,uuid,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_record_supplier_invoice_payment(uuid,text,numeric,text,text,text,uuid,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_apply_supplier_credit_note(uuid,text,text,text,numeric,text,uuid,uuid) FROM PUBLIC,anon,authenticated;
REVOKE ALL ON FUNCTION public.whatsapp_supplier_finance_snapshot(uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.whatsapp_register_supplier_invoice(uuid,text,text,numeric,date,date,text,uuid,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_record_supplier_invoice_payment(uuid,text,numeric,text,text,text,uuid,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_apply_supplier_credit_note(uuid,text,text,text,numeric,text,uuid,uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.whatsapp_supplier_finance_snapshot(uuid) TO service_role;
