-- Variant-aware supplier invoice line foundation.
-- Keeps purchase-order cost history intact and records invoice unit costs separately.

create table if not exists private.whatsapp_supplier_invoice_items (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null,
  invoice_id uuid not null references private.whatsapp_supplier_invoices(id) on delete restrict,
  purchase_order_item_id uuid not null references private.whatsapp_purchase_order_items(id) on delete restrict,
  product_id uuid not null,
  variant_id uuid,
  product_name_snapshot text not null,
  variant_name_snapshot text,
  quantity_invoiced bigint not null check (quantity_invoiced > 0),
  invoice_unit_cost numeric(20,4) not null check (invoice_unit_cost >= 0),
  line_amount numeric(20,2) generated always as (round(quantity_invoiced::numeric * invoice_unit_cost, 2)) stored,
  allocation_weight numeric(20,6) not null default 1 check (allocation_weight > 0),
  landed_cost_allocated numeric(20,2) not null default 0 check (landed_cost_allocated >= 0),
  landed_unit_cost numeric(20,4),
  request_id uuid not null,
  created_at timestamptz not null default now(),
  constraint whatsapp_supplier_invoice_items_shop_request_uq unique(shop_id, request_id),
  constraint whatsapp_supplier_invoice_items_invoice_po_item_uq unique(invoice_id, purchase_order_item_id)
);

create index if not exists whatsapp_supplier_invoice_items_shop_invoice_idx
  on private.whatsapp_supplier_invoice_items(shop_id, invoice_id);
create index if not exists whatsapp_supplier_invoice_items_po_item_idx
  on private.whatsapp_supplier_invoice_items(shop_id, purchase_order_item_id);
alter table private.whatsapp_supplier_invoice_items enable row level security;

create or replace function public.whatsapp_add_supplier_invoice_item(
  p_sender_hash text,
  p_invoice_reference text,
  p_product_name text,
  p_variant_name text,
  p_quantity bigint,
  p_invoice_unit_cost numeric,
  p_allocation_weight numeric,
  p_request_id uuid
) returns jsonb
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_shop_id uuid;
  v_user_id uuid;
  v_role text;
  v_invoice private.whatsapp_supplier_invoices%rowtype;
  v_po_item private.whatsapp_purchase_order_items%rowtype;
  v_existing private.whatsapp_supplier_invoice_items%rowtype;
  v_already_invoiced bigint;
  v_remaining bigint;
  v_id uuid;
  v_line_amount numeric(20,2);
begin
  if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
     or p_request_id is null
     or length(btrim(coalesce(p_invoice_reference,''))) not between 3 and 40
     or length(btrim(coalesce(p_product_name,''))) not between 1 and 200
     or (p_variant_name is not null and length(btrim(p_variant_name)) > 120)
     or p_quantity is null or p_quantity not between 1 and 1000000000
     or p_invoice_unit_cost is null or p_invoice_unit_cost < 0 or p_invoice_unit_cost > 999999999999
     or p_allocation_weight is null or p_allocation_weight <= 0 or p_allocation_weight > 999999999999
  then raise exception 'Invalid supplier invoice item details'; end if;

  select c.shop_id,c.user_id,c.operator_role
    into v_shop_id,v_user_id,v_role
  from public.whatsapp_manager_context(p_sender_hash) c;
  if v_shop_id is null or v_role not in ('owner','manager') then
    raise exception 'Active owner or manager required';
  end if;

  select * into v_existing
  from private.whatsapp_supplier_invoice_items
  where shop_id=v_shop_id and request_id=p_request_id;
  if found then
    if v_existing.invoice_id is distinct from (
      select i.id from private.whatsapp_supplier_invoices i
      where i.shop_id=v_shop_id and i.invoice_reference=upper(btrim(p_invoice_reference))
    ) or v_existing.product_name_snapshot is distinct from btrim(p_product_name)
      or v_existing.variant_name_snapshot is distinct from nullif(btrim(coalesce(p_variant_name,'')),'')
      or v_existing.quantity_invoiced<>p_quantity
      or v_existing.invoice_unit_cost<>p_invoice_unit_cost
      or v_existing.allocation_weight<>p_allocation_weight then
      raise exception 'Request ID already used with different invoice line details';
    end if;
    return jsonb_build_object('success',true,'duplicate',true,'line_id',v_existing.id,
      'line_amount',v_existing.line_amount,'currency',(select currency from private.whatsapp_supplier_invoices where id=v_existing.invoice_id));
  end if;

  select * into v_invoice
  from private.whatsapp_supplier_invoices i
  where i.shop_id=v_shop_id and i.invoice_reference=upper(btrim(p_invoice_reference))
  for update;
  if not found then raise exception 'Supplier invoice not found'; end if;

  if exists (
    select 1 from private.whatsapp_supplier_invoice_items li
    where li.shop_id=v_shop_id and li.invoice_id=v_invoice.id
  ) then
    raise exception 'Invoice line set is already started; add only new PO lines';
  end if;

  select * into v_po_item
  from private.whatsapp_purchase_order_items poi
  where poi.shop_id=v_shop_id
    and poi.purchase_order_id=v_invoice.purchase_order_id
    and lower(btrim(poi.product_name_snapshot))=lower(btrim(p_product_name))
    and (
      (poi.variant_id is null and nullif(btrim(coalesce(p_variant_name,'')),'') is null)
      or (poi.variant_id is not null and lower(btrim(coalesce(poi.variant_name_snapshot,'')))=lower(btrim(coalesce(p_variant_name,''))))
    )
  for update;
  if not found then raise exception 'Exact product or variant line not found on linked purchase order'; end if;

  select coalesce(sum(li.quantity_invoiced),0)::bigint
    into v_already_invoiced
  from private.whatsapp_supplier_invoice_items li
  where li.shop_id=v_shop_id and li.purchase_order_item_id=v_po_item.id;
  v_remaining:=v_po_item.quantity_received-v_already_invoiced;
  if p_quantity>v_remaining then
    raise exception 'Invoice quantity exceeds received quantity not yet invoiced';
  end if;

  insert into private.whatsapp_supplier_invoice_items(
    shop_id,invoice_id,purchase_order_item_id,product_id,variant_id,
    product_name_snapshot,variant_name_snapshot,quantity_invoiced,
    invoice_unit_cost,allocation_weight,request_id
  ) values (
    v_shop_id,v_invoice.id,v_po_item.id,v_po_item.product_id,v_po_item.variant_id,
    v_po_item.product_name_snapshot,v_po_item.variant_name_snapshot,p_quantity,
    p_invoice_unit_cost,p_allocation_weight,p_request_id
  ) returning id,line_amount into v_id,v_line_amount;

  return jsonb_build_object(
    'success',true,'duplicate',false,'line_id',v_id,
    'invoice_reference',v_invoice.invoice_reference,
    'product',v_po_item.product_name_snapshot,
    'variant',v_po_item.variant_name_snapshot,
    'quantity',p_quantity,'invoice_unit_cost',p_invoice_unit_cost,
    'line_amount',v_line_amount,'currency',v_invoice.currency,
    'po_unit_cost',v_po_item.unit_cost,
    'unit_cost_variance',p_invoice_unit_cost-v_po_item.unit_cost,
    'unbilled_received_quantity',v_remaining-p_quantity
  );
end;
$function$;

revoke all on function public.whatsapp_add_supplier_invoice_item(text,text,text,text,bigint,numeric,numeric,uuid) from public, anon, authenticated;
grant execute on function public.whatsapp_add_supplier_invoice_item(text,text,text,text,bigint,numeric,numeric,uuid) to service_role;
