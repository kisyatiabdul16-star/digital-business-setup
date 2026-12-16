-- Variant-aware inter-location stock transfers.
-- Legacy parent-product transfer functions and rows remain supported.

alter table private.whatsapp_stock_transfers
  add column if not exists variant_id uuid,
  add column if not exists variant_name_snapshot text;

alter table private.whatsapp_stock_transfers
  add constraint whatsapp_stock_transfers_variant_fk
  foreign key (shop_id, product_id, variant_id)
  references private.product_variants(shop_id, product_id, id)
  on delete restrict;

alter table private.whatsapp_stock_transfer_receipts
  add column if not exists variant_id uuid;

alter table private.whatsapp_stock_transfer_receipts
  add constraint whatsapp_stock_transfer_receipts_variant_fk
  foreign key (variant_id) references private.product_variants(id)
  on delete restrict;

create or replace function public.whatsapp_create_variant_stock_transfer(
  p_shop_id uuid, p_source_location text, p_destination_location text,
  p_product_name text, p_variant_name text, p_quantity bigint,
  p_sender_hash text, p_request_id uuid, p_note text default null
) returns jsonb
language plpgsql security definer set search_path = ''
as $function$
declare
  v_role text; v_product_id uuid; v_product_label text;
  v_variant_id uuid; v_variant_label text; v_source uuid; v_dest uuid;
  v_available bigint; v_existing private.whatsapp_stock_transfers%rowtype;
  v_id uuid; v_ref text;
begin
  if p_shop_id is null or p_request_id is null
     or p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
     or p_quantity not between 1 and 1000000000
     or length(btrim(coalesce(p_product_name,''))) not between 1 and 150
     or length(btrim(coalesce(p_variant_name,''))) not between 1 and 150
     or length(btrim(coalesce(p_source_location,''))) not between 1 and 120
     or length(btrim(coalesce(p_destination_location,''))) not between 1 and 120
     or (p_note is not null and length(p_note)>500) then
    raise exception 'Invalid variant stock transfer request';
  end if;
  select o.operator_role into v_role
  from private.whatsapp_merchant_operators o
  where o.shop_id=p_shop_id and o.sender_hash=p_sender_hash
    and o.status='active' and o.revoked_at is null
    and o.operator_role in ('owner','manager') limit 1;
  if v_role is null then raise exception 'Active owner or manager required'; end if;

  select * into v_existing from private.whatsapp_stock_transfers t
  where t.shop_id=p_shop_id and t.request_id=p_request_id;
  if found then
    if v_existing.quantity<>p_quantity or v_existing.variant_id is null
       or lower(btrim(v_existing.product_name_snapshot))<>lower(btrim(p_product_name))
       or lower(btrim(v_existing.variant_name_snapshot))<>lower(btrim(p_variant_name)) then
      raise exception 'Request ID has already been used with different transfer details';
    end if;
    return jsonb_build_object('success',true,'duplicate',true,
      'transfer_id',v_existing.id,'reference',v_existing.transfer_reference,'status',v_existing.status);
  end if;

  select l.id into v_source from private.inventory_locations l
  where l.shop_id=p_shop_id and l.is_active and lower(btrim(l.name))=lower(btrim(p_source_location));
  select l.id into v_dest from private.inventory_locations l
  where l.shop_id=p_shop_id and l.is_active and lower(btrim(l.name))=lower(btrim(p_destination_location));
  if v_source is null or v_dest is null then raise exception 'Active source and destination locations required'; end if;
  if v_source=v_dest then raise exception 'Source and destination must differ'; end if;

  select p.id,p.name,v.id,v.name into v_product_id,v_product_label,v_variant_id,v_variant_label
  from public.products p
  join private.product_variants v on v.shop_id=p.shop_id and v.product_id=p.id
  where p.shop_id=p_shop_id and p.is_available and v.is_active
    and lower(btrim(p.name))=lower(btrim(p_product_name))
    and lower(btrim(v.name))=lower(btrim(p_variant_name)) limit 1;
  if v_variant_id is null then raise exception 'Active product variant not found'; end if;

  select b.available into v_available from private.inventory_variant_balances b
  where b.shop_id=p_shop_id and b.location_id=v_source
    and b.product_id=v_product_id and b.variant_id=v_variant_id for update;
  if coalesce(v_available,0)<p_quantity then raise exception 'Insufficient available variant stock at source'; end if;

  v_ref:='TR-'||upper(substr(replace(gen_random_uuid()::text,'-',''),1,10));
  insert into private.whatsapp_stock_transfers(
    shop_id,transfer_reference,request_id,product_id,product_name_snapshot,
    variant_id,variant_name_snapshot,source_location_id,destination_location_id,
    quantity,requested_by_sender_hash,note
  ) values (
    p_shop_id,v_ref,p_request_id,v_product_id,v_product_label,
    v_variant_id,v_variant_label,v_source,v_dest,p_quantity,p_sender_hash,nullif(btrim(p_note),'')
  ) returning id into v_id;

  insert into private.whatsapp_stock_transfer_events(
    shop_id,transfer_id,event_type,actor_sender_hash,actor_role,note
  ) values(p_shop_id,v_id,'requested',p_sender_hash,v_role,
    'variant='||v_variant_label||'; quantity='||p_quantity||coalesce('; '||p_note,''));
  return jsonb_build_object('success',true,'transfer_id',v_id,'reference',v_ref,
    'status','requested','quantity',p_quantity,'product',v_product_label,'variant',v_variant_label);
end;
$function$;

create or replace function public.whatsapp_dispatch_variant_stock_transfer(
  p_shop_id uuid,p_transfer_reference text,p_sender_hash text
) returns jsonb
language plpgsql security definer set search_path = ''
as $function$
declare
  v_t private.whatsapp_stock_transfers%rowtype; v_role text; v_user_id uuid;
  v_balance private.inventory_variant_balances%rowtype; v_req uuid;
begin
  select operator_role,user_id into v_role,v_user_id
  from private.whatsapp_merchant_operators
  where shop_id=p_shop_id and sender_hash=p_sender_hash and status='active'
    and revoked_at is null and operator_role in ('owner','manager') limit 1;
  if v_role is null then raise exception 'Active owner or manager required'; end if;

  select * into v_t from private.whatsapp_stock_transfers
  where shop_id=p_shop_id and transfer_reference=upper(btrim(p_transfer_reference)) for update;
  if not found or v_t.variant_id is null then raise exception 'Variant stock transfer not found'; end if;
  if v_t.status in ('dispatched','partially_received','received') then
    return jsonb_build_object('success',true,'duplicate',true,'reference',v_t.transfer_reference,'status',v_t.status);
  end if;
  if v_t.status<>'requested' then raise exception 'Transfer is not awaiting dispatch'; end if;

  select * into v_balance from private.inventory_variant_balances
  where shop_id=p_shop_id and location_id=v_t.source_location_id
    and product_id=v_t.product_id and variant_id=v_t.variant_id for update;
  if not found or v_balance.available<v_t.quantity then
    raise exception 'Source available variant stock changed; dispatch blocked';
  end if;

  update private.inventory_variant_balances set on_hand=on_hand-v_t.quantity,updated_at=now()
  where id=v_balance.id;
  v_req:=gen_random_uuid();
  insert into private.inventory_movements(
    shop_id,location_id,product_id,variant_id,movement_type,quantity,delta_on_hand,
    request_id,actor_user_id,reference_type,reference_id,note
  ) values(p_shop_id,v_t.source_location_id,v_t.product_id,v_t.variant_id,'transfer_out',
    v_t.quantity,-v_t.quantity,v_req,v_user_id,'stock_transfer',v_t.id,'Variant dispatched to destination');
  update private.whatsapp_stock_transfers
  set status='dispatched',dispatched_by_sender_hash=p_sender_hash,dispatched_at=now(),updated_at=now()
  where id=v_t.id;
  insert into private.whatsapp_stock_transfer_events(
    shop_id,transfer_id,event_type,actor_sender_hash,actor_role,note
  ) values(p_shop_id,v_t.id,'dispatched',p_sender_hash,v_role,'Variant stock deducted from source');
  return jsonb_build_object('success',true,'reference',v_t.transfer_reference,
    'status','dispatched','quantity',v_t.quantity,'variant',v_t.variant_name_snapshot);
end;
$function$;

create or replace function public.whatsapp_receive_variant_stock_transfer(
  p_shop_id uuid,p_transfer_reference text,p_sender_hash text,p_request_id uuid,
  p_good_units bigint,p_damaged_units bigint default 0,p_lost_units bigint default 0,
  p_note text default null
) returns jsonb
language plpgsql security definer set search_path = ''
as $function$
declare
  v_t private.whatsapp_stock_transfers%rowtype; v_role text; v_user_id uuid;
  v_receipt private.whatsapp_stock_transfer_receipts%rowtype;
  v_balance private.inventory_variant_balances%rowtype;
  v_remaining bigint; v_received bigint; v_total bigint; v_status text;
begin
  if p_request_id is null or p_good_units is null or p_damaged_units is null or p_lost_units is null
     or p_good_units<0 or p_damaged_units<0 or p_lost_units<0
     or p_good_units+p_damaged_units+p_lost_units<=0
     or (p_note is not null and length(p_note)>500) then
    raise exception 'Invalid variant transfer receipt quantities';
  end if;

  select * into v_receipt from private.whatsapp_stock_transfer_receipts
  where shop_id=p_shop_id and request_id=p_request_id;
  if found then
    if v_receipt.good_units<>p_good_units or v_receipt.damaged_units<>p_damaged_units
       or v_receipt.lost_units<>p_lost_units or v_receipt.variant_id is null then
      raise exception 'Request ID has already been used with different receipt details';
    end if;
    return jsonb_build_object('success',true,'duplicate',true,
      'good_units',v_receipt.good_units,'damaged_units',v_receipt.damaged_units,'lost_units',v_receipt.lost_units);
  end if;

  select operator_role,user_id into v_role,v_user_id
  from private.whatsapp_merchant_operators
  where shop_id=p_shop_id and sender_hash=p_sender_hash and status='active'
    and revoked_at is null and operator_role in ('owner','manager','staff') limit 1;
  if v_role is null then raise exception 'Active operator required'; end if;

  select * into v_t from private.whatsapp_stock_transfers
  where shop_id=p_shop_id and transfer_reference=upper(btrim(p_transfer_reference)) for update;
  if not found or v_t.variant_id is null then raise exception 'Variant stock transfer not found'; end if;
  if v_t.status not in ('dispatched','partially_received') then
    raise exception 'Only dispatched or partially received variant transfers can be received';
  end if;
  if v_role='staff' and not exists(
    select 1 from private.whatsapp_operator_location_access
    where shop_id=p_shop_id and sender_hash=p_sender_hash and location_id=v_t.destination_location_id
  ) then raise exception 'Staff is not assigned to destination branch'; end if;

  v_remaining:=v_t.quantity-v_t.received_good_units-v_t.received_damaged_units-v_t.received_lost_units;
  v_received:=p_good_units+p_damaged_units+p_lost_units;
  if v_received>v_remaining then raise exception 'Receipt exceeds remaining in-transit variant quantity'; end if;

  if p_good_units+p_damaged_units>0 then
    insert into private.inventory_variant_balances(
      shop_id,location_id,product_id,variant_id,on_hand,reserved,blocked
    ) values(p_shop_id,v_t.destination_location_id,v_t.product_id,v_t.variant_id,0,0,0)
    on conflict(shop_id,location_id,variant_id) do nothing;
    select * into v_balance from private.inventory_variant_balances
    where shop_id=p_shop_id and location_id=v_t.destination_location_id
      and product_id=v_t.product_id and variant_id=v_t.variant_id for update;
    update private.inventory_variant_balances
    set on_hand=on_hand+p_good_units+p_damaged_units,
        blocked=blocked+p_damaged_units,updated_at=now() where id=v_balance.id;
    insert into private.inventory_movements(
      shop_id,location_id,product_id,variant_id,movement_type,quantity,delta_on_hand,
      delta_blocked,request_id,actor_user_id,reference_type,reference_id,note
    ) values(p_shop_id,v_t.destination_location_id,v_t.product_id,v_t.variant_id,'transfer_in',
      p_good_units+p_damaged_units,p_good_units+p_damaged_units,p_damaged_units,
      p_request_id,v_user_id,'stock_transfer',v_t.id,
      nullif(btrim(coalesce(p_note,'')||case when p_damaged_units>0 then ' | damaged='||p_damaged_units else '' end),''));
  end if;

  if p_lost_units>0 then
    insert into private.inventory_movements(
      shop_id,location_id,product_id,variant_id,movement_type,quantity,delta_on_hand,
      request_id,actor_user_id,reference_type,reference_id,note
    ) values(p_shop_id,v_t.destination_location_id,v_t.product_id,v_t.variant_id,'transfer_loss',
      p_lost_units,0,gen_random_uuid(),v_user_id,'stock_transfer',v_t.id,
      'Variant quantity declared lost in transit'||coalesce(': '||p_note,''));
  end if;

  insert into private.whatsapp_stock_transfer_receipts(
    shop_id,transfer_id,request_id,variant_id,good_units,damaged_units,lost_units,
    note,actor_sender_hash,actor_role
  ) values(p_shop_id,v_t.id,p_request_id,v_t.variant_id,p_good_units,p_damaged_units,p_lost_units,
    nullif(btrim(p_note),''),p_sender_hash,v_role);

  update private.whatsapp_stock_transfers
  set received_good_units=received_good_units+p_good_units,
      received_damaged_units=received_damaged_units+p_damaged_units,
      received_lost_units=received_lost_units+p_lost_units,
      status=case when received_good_units+received_damaged_units+received_lost_units+v_received=quantity
        then 'received' else 'partially_received' end,
      received_by_sender_hash=p_sender_hash,
      received_at=case when received_good_units+received_damaged_units+received_lost_units+v_received=quantity
        then now() else received_at end,
      updated_at=now()
  where id=v_t.id returning * into v_t;

  v_total:=v_t.received_good_units+v_t.received_damaged_units+v_t.received_lost_units;
  v_status:=v_t.status;
  insert into private.whatsapp_stock_transfer_events(
    shop_id,transfer_id,event_type,actor_sender_hash,actor_role,note
  ) values(p_shop_id,v_t.id,'receipt_recorded',p_sender_hash,v_role,
    'variant='||v_t.variant_name_snapshot||';good='||p_good_units||';damaged='||p_damaged_units||';lost='||p_lost_units);

  return jsonb_build_object('success',true,'reference',v_t.transfer_reference,'status',v_status,
    'variant',v_t.variant_name_snapshot,'good_units_now',p_good_units,
    'damaged_units_now',p_damaged_units,'lost_units_now',p_lost_units,
    'remaining_in_transit',v_t.quantity-v_total);
end;
$function$;

revoke all on function public.whatsapp_create_variant_stock_transfer(uuid,text,text,text,text,bigint,text,uuid,text) from public,anon,authenticated;
revoke all on function public.whatsapp_dispatch_variant_stock_transfer(uuid,text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_receive_variant_stock_transfer(uuid,text,text,uuid,bigint,bigint,bigint,text) from public,anon,authenticated;
grant execute on function public.whatsapp_create_variant_stock_transfer(uuid,text,text,text,text,bigint,text,uuid,text) to service_role;
grant execute on function public.whatsapp_dispatch_variant_stock_transfer(uuid,text,text) to service_role;
grant execute on function public.whatsapp_receive_variant_stock_transfer(uuid,text,text,uuid,bigint,bigint,bigint,text) to service_role;
