-- Variant-aware procurement and inspected receiving.
alter table private.whatsapp_purchase_order_items
  add column if not exists variant_id uuid,
  add column if not exists variant_name_snapshot text;

alter table private.whatsapp_purchase_order_items
  add constraint whatsapp_purchase_order_items_variant_fk
  foreign key (shop_id, product_id, variant_id)
  references private.product_variants(shop_id, product_id, id)
  on delete restrict;

alter table private.whatsapp_purchase_order_items
  drop constraint if exists whatsapp_purchase_order_items_purchase_order_id_product_id_key;

create unique index if not exists whatsapp_po_items_legacy_product_unique
  on private.whatsapp_purchase_order_items(purchase_order_id, product_id)
  where variant_id is null;

create unique index if not exists whatsapp_po_items_variant_unique
  on private.whatsapp_purchase_order_items(purchase_order_id, product_id, variant_id)
  where variant_id is not null;

alter table private.whatsapp_purchase_receipts
  add column if not exists variant_id uuid;

alter table private.whatsapp_purchase_receipts
  add constraint whatsapp_purchase_receipts_variant_fk
  foreign key (variant_id) references private.product_variants(id)
  on delete restrict;

-- The RPCs are service-role-only. Tenant and role are derived from the
-- verified WhatsApp sender hash inside the database, not from caller input.
create or replace function public.whatsapp_create_variant_purchase_order_by_name(
  p_sender_hash text,p_supplier_name text,p_product_name text,p_variant_name text,
  p_quantity bigint,p_unit_cost numeric,p_currency text default 'TZS'
) returns jsonb language plpgsql security definer set search_path=''
as $function$
declare
  v_shop_id uuid; v_user_id uuid; v_role text; v_supplier_id uuid;
  v_product_id uuid; v_product_label text; v_variant_id uuid; v_variant_label text;
  v_order_id uuid; v_item_id uuid; v_ref text;
begin
  if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
     or length(btrim(coalesce(p_supplier_name,''))) not between 2 and 120
     or length(btrim(coalesce(p_product_name,''))) not between 1 and 200
     or length(btrim(coalesce(p_variant_name,''))) not between 1 and 120
     or p_quantity is null or p_quantity not between 1 and 1000000000
     or p_unit_cost is null or p_unit_cost not between 0 and 1000000000000
     or p_currency is null or p_currency !~ '^[A-Z]{3}$' then
    raise exception 'Invalid variant purchase order request';
  end if;
  select c.shop_id,c.user_id,c.operator_role into v_shop_id,v_user_id,v_role
  from public.whatsapp_manager_context(p_sender_hash) c;
  if v_shop_id is null or v_role not in ('owner','manager') then raise exception 'Active owner or manager required'; end if;
  select s.id into v_supplier_id from private.whatsapp_suppliers s
  where s.shop_id=v_shop_id and s.is_active and lower(btrim(s.supplier_name))=lower(btrim(p_supplier_name))
  order by s.created_at limit 1;
  if v_supplier_id is null then raise exception 'Supplier not found'; end if;
  select p.id,p.name into v_product_id,v_product_label from public.products p
  where p.shop_id=v_shop_id and p.is_available and lower(btrim(p.name))=lower(btrim(p_product_name))
  order by p.created_at desc limit 1 for share;
  if v_product_id is null then raise exception 'Product not found'; end if;
  select v.id,v.name into v_variant_id,v_variant_label from private.product_variants v
  where v.shop_id=v_shop_id and v.product_id=v_product_id and v.is_active
    and lower(btrim(v.name))=lower(btrim(p_variant_name)) order by v.created_at limit 1;
  if v_variant_id is null then raise exception 'Active product variant not found'; end if;
  v_ref:='PO-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,10));
  insert into private.whatsapp_purchase_orders(shop_id,supplier_id,order_reference,currency,created_by)
  values(v_shop_id,v_supplier_id,v_ref,p_currency,v_user_id) returning id into v_order_id;
  insert into private.whatsapp_purchase_order_items(
    shop_id,purchase_order_id,product_id,product_name_snapshot,variant_id,
    variant_name_snapshot,quantity_ordered,unit_cost
  ) values(v_shop_id,v_order_id,v_product_id,v_product_label,v_variant_id,
    v_variant_label,p_quantity,p_unit_cost) returning id into v_item_id;
  return jsonb_build_object('success',true,'purchase_order_id',v_order_id,
    'purchase_order_item_id',v_item_id,'order_reference',v_ref,'supplier',p_supplier_name,
    'product_name',v_product_label,'variant_name',v_variant_label,'quantity',p_quantity,
    'unit_cost',p_unit_cost,'total_cost',p_quantity*p_unit_cost,'currency',p_currency,'status','draft');
end;
$function$;

create or replace function public.whatsapp_receive_variant_purchase_order_inspected(
  p_sender_hash text,p_order_reference text,p_product_name text,p_variant_name text,
  p_quantity_received bigint,p_quantity_damaged bigint,p_location_name text,
  p_quality_note text,p_request_id uuid
) returns jsonb language plpgsql security definer set search_path=''
as $function$
declare
  v_shop_id uuid; v_user_id uuid; v_role text; v_po private.whatsapp_purchase_orders%rowtype;
  v_item private.whatsapp_purchase_order_items%rowtype; v_receipt private.whatsapp_purchase_receipts%rowtype;
  v_location_id uuid; v_balance private.inventory_variant_balances%rowtype;
  v_good bigint; v_remaining bigint; v_total bigint; v_ordered_total bigint;
  v_new_received bigint; v_status text; v_quality text; v_receipt_id uuid;
begin
  if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
     or p_request_id is null or length(btrim(coalesce(p_order_reference,''))) not between 3 and 40
     or length(btrim(coalesce(p_product_name,''))) not between 1 and 200
     or length(btrim(coalesce(p_variant_name,''))) not between 1 and 120
     or p_quantity_received is null or p_quantity_received not between 1 and 1000000000
     or p_quantity_damaged is null or p_quantity_damaged<0 or p_quantity_damaged>p_quantity_received
     or length(btrim(coalesce(p_location_name,''))) not between 1 and 120
     or (p_quality_note is not null and length(p_quality_note)>500) then
    raise exception 'Invalid inspected variant purchase receipt request';
  end if;
  select c.shop_id,c.user_id,c.operator_role into v_shop_id,v_user_id,v_role
  from public.whatsapp_manager_context(p_sender_hash) c;
  if v_shop_id is null or v_role not in ('owner','manager') then raise exception 'Active owner or manager required'; end if;
  select * into v_receipt from private.whatsapp_purchase_receipts r
  where r.shop_id=v_shop_id and r.request_id=p_request_id;
  if found then
    if v_receipt.variant_id is null or v_receipt.quantity_received<>p_quantity_received
       or v_receipt.quantity_damaged<>p_quantity_damaged
       or v_receipt.quality_note is distinct from nullif(btrim(p_quality_note),'') then
      raise exception 'Request ID already used with different receipt details';
    end if;
    return jsonb_build_object('success',true,'duplicate',true,'receipt_id',v_receipt.id,
      'reference',upper(btrim(p_order_reference)),'quantity_received_now',v_receipt.quantity_received,
      'quantity_good_now',v_receipt.quantity_received-v_receipt.quantity_damaged,
      'quantity_damaged_now',v_receipt.quantity_damaged);
  end if;
  select * into v_po from private.whatsapp_purchase_orders po
  where po.shop_id=v_shop_id and po.order_reference=upper(btrim(p_order_reference)) for update;
  if not found then raise exception 'Purchase order not found'; end if;
  if v_po.status not in ('submitted','partially_received') then raise exception 'Purchase order must be submitted before receiving goods'; end if;
  select * into v_item from private.whatsapp_purchase_order_items i
  where i.shop_id=v_shop_id and i.purchase_order_id=v_po.id
    and lower(btrim(i.product_name_snapshot))=lower(btrim(p_product_name))
    and lower(btrim(coalesce(i.variant_name_snapshot,'')))=lower(btrim(p_variant_name))
    and i.variant_id is not null for update;
  if not found then raise exception 'Product variant not found in purchase order'; end if;
  v_remaining:=v_item.quantity_ordered-v_item.quantity_received;
  if p_quantity_received>v_remaining then raise exception 'Received quantity exceeds outstanding variant quantity'; end if;
  select l.id into v_location_id from private.inventory_locations l
  where l.shop_id=v_shop_id and l.is_active and lower(btrim(l.name))=lower(btrim(p_location_name)) for update;
  if v_location_id is null then raise exception 'Active inventory location not found'; end if;
  v_good:=p_quantity_received-p_quantity_damaged;
  v_quality:=case when p_quantity_damaged=0 then 'good' when v_good=0 then 'damaged' else 'partially_damaged' end;
  insert into private.inventory_variant_balances(shop_id,location_id,product_id,variant_id,on_hand,reserved,blocked)
  values(v_shop_id,v_location_id,v_item.product_id,v_item.variant_id,0,0,0)
  on conflict(shop_id,location_id,variant_id) do nothing;
  select * into v_balance from private.inventory_variant_balances b
  where b.shop_id=v_shop_id and b.location_id=v_location_id
    and b.product_id=v_item.product_id and b.variant_id=v_item.variant_id for update;
  if not found then raise exception 'Variant inventory balance could not be created'; end if;
  update private.inventory_variant_balances set on_hand=on_hand+p_quantity_received,
    blocked=blocked+p_quantity_damaged,updated_at=now() where id=v_balance.id;
  insert into private.whatsapp_purchase_receipts(
    shop_id,purchase_order_id,purchase_order_item_id,location_id,quantity_received,
    quantity_damaged,quality_status,quality_note,request_id,actor_user_id,variant_id
  ) values(v_shop_id,v_po.id,v_item.id,v_location_id,p_quantity_received,p_quantity_damaged,
    v_quality,nullif(btrim(p_quality_note),''),p_request_id,v_user_id,v_item.variant_id)
  returning id into v_receipt_id;
  insert into private.inventory_movements(
    shop_id,location_id,product_id,variant_id,movement_type,quantity,delta_on_hand,
    delta_blocked,reference_type,reference_id,request_id,actor_user_id,note
  ) values(v_shop_id,v_location_id,v_item.product_id,v_item.variant_id,'receive',
    p_quantity_received,p_quantity_received,p_quantity_damaged,'purchase_order',v_po.id,
    p_request_id,v_user_id,'Variant inspected receipt against PO '||v_po.order_reference||
    '; receipt '||v_receipt_id::text||'; variant='||v_item.variant_name_snapshot||
    '; good='||v_good::text||'; damaged='||p_quantity_damaged::text);
  v_new_received:=v_item.quantity_received+p_quantity_received;
  update private.whatsapp_purchase_order_items set quantity_received=v_new_received where id=v_item.id;
  select coalesce(sum(i.quantity_received),0),coalesce(sum(i.quantity_ordered),0)
  into v_total,v_ordered_total from private.whatsapp_purchase_order_items i
  where i.shop_id=v_shop_id and i.purchase_order_id=v_po.id;
  v_status:=case when v_total=v_ordered_total then 'received' else 'partially_received' end;
  update private.whatsapp_purchase_orders set status=v_status,
    received_at=case when v_status='received' then now() else received_at end,
    updated_at=now() where id=v_po.id;
  return jsonb_build_object('success',true,'duplicate',false,'receipt_id',v_receipt_id,
    'reference',v_po.order_reference,'product',v_item.product_name_snapshot,
    'variant',v_item.variant_name_snapshot,'quantity_received_now',p_quantity_received,
    'quantity_good_now',v_good,'quantity_damaged_now',p_quantity_damaged,
    'quantity_received_total',v_new_received,'quantity_ordered',v_item.quantity_ordered,
    'remaining',v_item.quantity_ordered-v_new_received,'location',p_location_name,
    'on_hand',(select b.on_hand from private.inventory_variant_balances b
      where b.shop_id=v_shop_id and b.location_id=v_location_id and b.variant_id=v_item.variant_id),
    'available_after_receipt',(select b.available from private.inventory_variant_balances b
      where b.shop_id=v_shop_id and b.location_id=v_location_id and b.variant_id=v_item.variant_id),
    'blocked_added',p_quantity_damaged,'status',v_status);
end;
$function$;

revoke all on function public.whatsapp_create_variant_purchase_order_by_name(text,text,text,text,bigint,numeric,text) from public,anon,authenticated;
revoke all on function public.whatsapp_receive_variant_purchase_order_inspected(text,text,text,text,bigint,bigint,text,text,uuid) from public,anon,authenticated;
grant execute on function public.whatsapp_create_variant_purchase_order_by_name(text,text,text,text,bigint,numeric,text) to service_role;
grant execute on function public.whatsapp_receive_variant_purchase_order_inspected(text,text,text,text,bigint,bigint,text,text,uuid) to service_role;
