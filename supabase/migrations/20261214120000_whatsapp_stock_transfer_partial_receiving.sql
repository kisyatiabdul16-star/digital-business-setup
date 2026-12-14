alter table private.whatsapp_stock_transfers
  add column if not exists received_good_units bigint not null default 0,
  add column if not exists received_damaged_units bigint not null default 0,
  add column if not exists received_lost_units bigint not null default 0;

alter table private.whatsapp_stock_transfers drop constraint if exists whatsapp_stock_transfers_status_check;
alter table private.whatsapp_stock_transfers add constraint whatsapp_stock_transfers_status_check
  check (status = any (array['requested','dispatched','partially_received','received','cancelled']::text[]));
alter table private.whatsapp_stock_transfers drop constraint if exists whatsapp_stock_transfers_receipt_totals_check;
alter table private.whatsapp_stock_transfers add constraint whatsapp_stock_transfers_receipt_totals_check
  check (received_good_units >= 0 and received_damaged_units >= 0 and received_lost_units >= 0
    and received_good_units + received_damaged_units + received_lost_units <= quantity);

create table if not exists private.whatsapp_stock_transfer_receipts (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  transfer_id uuid not null references private.whatsapp_stock_transfers(id) on delete restrict,
  request_id uuid not null,
  good_units bigint not null default 0 check (good_units >= 0),
  damaged_units bigint not null default 0 check (damaged_units >= 0),
  lost_units bigint not null default 0 check (lost_units >= 0),
  note text check (note is null or char_length(note) <= 500),
  actor_sender_hash text not null,
  actor_role text not null check (actor_role in ('owner','manager','staff')),
  created_at timestamptz not null default now(),
  constraint whatsapp_stock_transfer_receipts_shop_request_key unique(shop_id,request_id),
  constraint whatsapp_stock_transfer_receipts_some_units_check check (good_units+damaged_units+lost_units>0)
);
alter table private.whatsapp_stock_transfer_receipts enable row level security;
revoke all on private.whatsapp_stock_transfer_receipts from public,anon,authenticated;
grant select,insert on private.whatsapp_stock_transfer_receipts to service_role;
revoke update,delete on private.whatsapp_stock_transfer_receipts from service_role;
create index if not exists whatsapp_stock_transfer_receipts_transfer_fk_idx on private.whatsapp_stock_transfer_receipts(transfer_id);
create index if not exists whatsapp_stock_transfer_receipts_shop_created_idx on private.whatsapp_stock_transfer_receipts(shop_id,created_at desc);

create or replace function public.whatsapp_receive_stock_transfer(
 p_shop_id uuid,p_transfer_reference text,p_sender_hash text,p_request_id uuid,
 p_good_units bigint,p_damaged_units bigint default 0,p_lost_units bigint default 0,p_note text default null
) returns jsonb language plpgsql security definer set search_path=''
as $function$
declare
 v_t private.whatsapp_stock_transfers%rowtype; v_role text; v_user_id uuid;
 v_balance private.inventory_balances%rowtype; v_receipt private.whatsapp_stock_transfer_receipts%rowtype;
 v_remaining bigint; v_accounted bigint; v_received_now bigint;
begin
 if p_request_id is null or p_good_units is null or p_damaged_units is null or p_lost_units is null
  or p_good_units<0 or p_damaged_units<0 or p_lost_units<0
  or p_good_units+p_damaged_units+p_lost_units<=0 or (p_note is not null and length(p_note)>500)
 then raise exception 'Invalid stock transfer receipt quantities'; end if;

 select * into v_receipt from private.whatsapp_stock_transfer_receipts
 where shop_id=p_shop_id and request_id=p_request_id;
 if found then
  return jsonb_build_object('success',true,'duplicate',true,
   'reference',(select transfer_reference from private.whatsapp_stock_transfers where id=v_receipt.transfer_id),
   'good_units',v_receipt.good_units,'damaged_units',v_receipt.damaged_units,'lost_units',v_receipt.lost_units);
 end if;

 select operator_role,user_id into v_role,v_user_id from private.whatsapp_merchant_operators
 where shop_id=p_shop_id and sender_hash=p_sender_hash and status='active' and revoked_at is null
 and operator_role in ('owner','manager','staff') limit 1;
 if v_role is null then raise exception 'Active operator required'; end if;

 select * into v_t from private.whatsapp_stock_transfers
 where shop_id=p_shop_id and transfer_reference=upper(btrim(p_transfer_reference)) for update;
 if not found then raise exception 'Stock transfer not found'; end if;
 if v_t.status not in ('dispatched','partially_received') then
  raise exception 'Only dispatched or partially received transfers can be received'; end if;
 if v_role='staff' and not exists(select 1 from private.whatsapp_operator_location_access
  where shop_id=p_shop_id and sender_hash=p_sender_hash and location_id=v_t.destination_location_id)
 then raise exception 'Staff is not assigned to destination branch'; end if;

 v_remaining:=v_t.quantity-v_t.received_good_units-v_t.received_damaged_units-v_t.received_lost_units;
 v_received_now:=p_good_units+p_damaged_units+p_lost_units;
 if v_received_now>v_remaining then raise exception 'Receipt exceeds remaining in-transit quantity'; end if;

 if p_good_units+p_damaged_units>0 then
  insert into private.inventory_balances(shop_id,location_id,product_id,on_hand,blocked)
  values(p_shop_id,v_t.destination_location_id,v_t.product_id,0,0)
  on conflict(location_id,product_id) do nothing;
  select * into v_balance from private.inventory_balances
  where shop_id=p_shop_id and location_id=v_t.destination_location_id and product_id=v_t.product_id for update;
  update private.inventory_balances set on_hand=on_hand+p_good_units+p_damaged_units,
   blocked=blocked+p_damaged_units,updated_at=now() where id=v_balance.id;
  insert into private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,
   delta_on_hand,delta_blocked,request_id,actor_user_id,reference_type,reference_id,note)
  values(p_shop_id,v_t.destination_location_id,v_t.product_id,'transfer_in',
   p_good_units+p_damaged_units,p_good_units+p_damaged_units,p_damaged_units,
   p_request_id,v_user_id,'stock_transfer',v_t.id,
   nullif(btrim(coalesce(p_note,'')||case when p_damaged_units>0 then ' | damaged='||p_damaged_units else '' end),''));
 end if;

 insert into private.whatsapp_stock_transfer_receipts(shop_id,transfer_id,request_id,good_units,
  damaged_units,lost_units,note,actor_sender_hash,actor_role)
 values(p_shop_id,v_t.id,p_request_id,p_good_units,p_damaged_units,p_lost_units,
  nullif(btrim(p_note),''),p_sender_hash,v_role);

 update private.whatsapp_stock_transfers set
  received_good_units=received_good_units+p_good_units,
  received_damaged_units=received_damaged_units+p_damaged_units,
  received_lost_units=received_lost_units+p_lost_units,
  status=case when received_good_units+received_damaged_units+received_lost_units+v_received_now=quantity
   then 'received' else 'partially_received' end,
  received_by_sender_hash=p_sender_hash,
  received_at=case when received_good_units+received_damaged_units+received_lost_units+v_received_now=quantity then now() else received_at end,
  updated_at=now() where id=v_t.id returning * into v_t;

 v_accounted:=v_t.received_good_units+v_t.received_damaged_units+v_t.received_lost_units;
 insert into private.whatsapp_stock_transfer_events(shop_id,transfer_id,event_type,actor_sender_hash,actor_role,note)
 values(p_shop_id,v_t.id,'receipt_recorded',p_sender_hash,v_role,
  'good='||p_good_units||';damaged='||p_damaged_units||';lost='||p_lost_units||
  case when p_note is not null then '; '||p_note else '' end);

 return jsonb_build_object('success',true,'reference',v_t.transfer_reference,'status',v_t.status,
  'good_units_now',p_good_units,'damaged_units_now',p_damaged_units,'lost_units_now',p_lost_units,
  'good_units_total',v_t.received_good_units,'damaged_units_total',v_t.received_damaged_units,
  'lost_units_total',v_t.received_lost_units,'remaining_in_transit',v_t.quantity-v_accounted,
  'quantity_dispatched',v_t.quantity,'product',v_t.product_name_snapshot);
end;$function$;

revoke all on function public.whatsapp_receive_stock_transfer(uuid,text,text,uuid,bigint,bigint,bigint,text) from public,anon,authenticated;
grant execute on function public.whatsapp_receive_stock_transfer(uuid,text,text,uuid,bigint,bigint,bigint,text) to service_role;
