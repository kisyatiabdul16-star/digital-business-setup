-- Courier network foundation: self-registration, scoped assignment and courier-controlled delivery updates.
alter table private.whatsapp_order_fulfillments
  add column if not exists courier_sender_hash text,
  add column if not exists courier_accepted_at timestamptz;

alter table private.whatsapp_order_fulfillments
  drop constraint if exists whatsapp_order_fulfillments_courier_sender_hash_check;
alter table private.whatsapp_order_fulfillments
  add constraint whatsapp_order_fulfillments_courier_sender_hash_check
  check (courier_sender_hash is null or courier_sender_hash ~ '^[0-9a-f]{64}$');

create table if not exists private.whatsapp_courier_profiles (
  sender_hash text primary key check (sender_hash ~ '^[0-9a-f]{64}$'),
  display_name text not null check (char_length(btrim(display_name)) between 2 and 100),
  service_area text not null check (char_length(btrim(service_area)) between 2 and 120),
  vehicle_type text not null check (vehicle_type in ('bicycle','motorcycle','car','van','truck','other')),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table private.whatsapp_courier_profiles enable row level security;
revoke all on private.whatsapp_courier_profiles from public,anon,authenticated,service_role;

create index if not exists whatsapp_fulfillments_courier_status_idx
  on private.whatsapp_order_fulfillments(courier_sender_hash,delivery_status,updated_at desc)
  where courier_sender_hash is not null;

create or replace function public.whatsapp_courier_register(
 p_sender_hash text,p_display_name text,p_service_area text,p_vehicle_type text
) returns jsonb
language plpgsql security definer set search_path=''
as $$
declare v_profile private.whatsapp_courier_profiles%rowtype;
begin
 if p_sender_hash !~ '^[0-9a-f]{64}$'
  or p_display_name is null or char_length(btrim(p_display_name)) not between 2 and 100
  or p_service_area is null or char_length(btrim(p_service_area)) not between 2 and 120
  or p_vehicle_type not in ('bicycle','motorcycle','car','van','truck','other') then
  raise exception 'Invalid courier registration';
 end if;
 insert into private.whatsapp_courier_profiles(sender_hash,display_name,service_area,vehicle_type,active,updated_at)
 values(p_sender_hash,btrim(p_display_name),btrim(p_service_area),p_vehicle_type,true,now())
 on conflict(sender_hash) do update set display_name=excluded.display_name,service_area=excluded.service_area,
  vehicle_type=excluded.vehicle_type,active=true,updated_at=now()
 returning * into v_profile;
 return jsonb_build_object('registered',true,'display_name',v_profile.display_name,
  'service_area',v_profile.service_area,'vehicle_type',v_profile.vehicle_type);
end; $$;

create or replace function public.whatsapp_courier_get_profile(p_sender_hash text)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_profile private.whatsapp_courier_profiles%rowtype;
begin
 if p_sender_hash !~ '^[0-9a-f]{64}$' then return null; end if;
 select * into v_profile from private.whatsapp_courier_profiles
 where sender_hash=p_sender_hash and active=true;
 if not found then return null; end if;
 return jsonb_build_object('display_name',v_profile.display_name,
  'service_area',v_profile.service_area,'vehicle_type',v_profile.vehicle_type);
end; $$;

create or replace function public.whatsapp_courier_jobs(p_sender_hash text)
returns table(order_reference text,delivery_status text,delivery_location_name text,
 delivery_location_address text,delivery_note text,courier_accepted_at timestamptz,
 assigned_at timestamptz,updated_at timestamptz)
language plpgsql security definer set search_path=''
as $$
begin
 if not exists(select 1 from private.whatsapp_courier_profiles p where p.sender_hash=p_sender_hash and p.active=true) then
  raise exception 'Courier not registered';
 end if;
 return query
 select o.order_reference,f.delivery_status,o.delivery_location_name,o.delivery_location_address,
  o.delivery_note,f.courier_accepted_at,f.assigned_at,f.updated_at
 from private.whatsapp_order_fulfillments f
 join public.orders o on o.id=f.order_id and o.shop_id=f.shop_id
 where f.courier_sender_hash=p_sender_hash
  and f.delivery_status in ('assigned','picked_up','in_transit','failed')
 order by f.updated_at desc limit 20;
end; $$;

create or replace function public.whatsapp_courier_accept_job(
 p_sender_hash text,p_order_reference text,p_request_id uuid
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_f private.whatsapp_order_fulfillments%rowtype;
begin
 if not exists(select 1 from private.whatsapp_courier_profiles p where p.sender_hash=p_sender_hash and p.active=true) then
  raise exception 'Courier not registered';
 end if;
 select f.* into v_f from private.whatsapp_order_fulfillments f
 join public.orders o on o.id=f.order_id and o.shop_id=f.shop_id
 where f.courier_sender_hash=p_sender_hash and upper(o.order_reference)=upper(btrim(p_order_reference))
 for update of f;
 if not found then raise exception 'Assigned delivery not found'; end if;
 if v_f.delivery_status<>'assigned' then raise exception 'Delivery is no longer awaiting courier acceptance'; end if;
 if v_f.courier_accepted_at is null then
  update private.whatsapp_order_fulfillments set courier_accepted_at=now(),updated_at=now() where id=v_f.id;
  insert into private.whatsapp_fulfillment_events(shop_id,order_id,fulfillment_id,event_type,old_status,new_status,courier_name,actor_user_id,request_id)
  select v_f.shop_id,v_f.order_id,v_f.id,'courier_updated','assigned','assigned',p.display_name,null,p_request_id
  from private.whatsapp_courier_profiles p where p.sender_hash=p_sender_hash
  on conflict(request_id) do nothing;
 end if;
 return jsonb_build_object('success',true,'order_reference',p_order_reference,'accepted',true);
end; $$;

create or replace function public.whatsapp_courier_update_status(
 p_sender_hash text,p_order_reference text,p_new_status text,p_request_id uuid
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_f private.whatsapp_order_fulfillments%rowtype; v_name text; v_allowed boolean:=false;
begin
 select p.display_name into v_name from private.whatsapp_courier_profiles p
 where p.sender_hash=p_sender_hash and p.active=true;
 if not found then raise exception 'Courier not registered'; end if;
 select f.* into v_f from private.whatsapp_order_fulfillments f
 join public.orders o on o.id=f.order_id and o.shop_id=f.shop_id
 where f.courier_sender_hash=p_sender_hash and upper(o.order_reference)=upper(btrim(p_order_reference))
 for update of f;
 if not found then raise exception 'Assigned delivery not found'; end if;
 if exists(select 1 from private.whatsapp_fulfillment_events e where e.request_id=p_request_id) then
  return jsonb_build_object('success',true,'duplicate',true,'order_reference',p_order_reference,'delivery_status',v_f.delivery_status);
 end if;
 v_allowed := (v_f.delivery_status='assigned' and p_new_status='picked_up' and v_f.courier_accepted_at is not null)
  or (v_f.delivery_status='picked_up' and p_new_status='in_transit')
  or (v_f.delivery_status='in_transit' and p_new_status='delivered')
  or (v_f.delivery_status in ('assigned','picked_up','in_transit') and p_new_status='failed');
 if not v_allowed then raise exception 'Courier delivery transition not allowed'; end if;
 update private.whatsapp_order_fulfillments set
  delivery_status=p_new_status,
  picked_up_at=case when p_new_status='picked_up' then now() else picked_up_at end,
  delivered_at=case when p_new_status='delivered' then now() else delivered_at end,
  updated_at=now()
 where id=v_f.id;
 insert into private.whatsapp_fulfillment_events(shop_id,order_id,fulfillment_id,event_type,old_status,new_status,courier_name,actor_user_id,request_id)
 values(v_f.shop_id,v_f.order_id,v_f.id,'courier_updated',v_f.delivery_status,p_new_status,v_name,null,p_request_id);
 return jsonb_build_object('success',true,'order_reference',p_order_reference,
  'old_status',v_f.delivery_status,'new_status',p_new_status);
end; $$;

-- Wrapper stores the registered courier identity in the pending confirmation payload.
create or replace function public.whatsapp_manager_prepare_fulfillment_v2(
 p_sender_hash text,p_order_reference text,p_new_status text,p_courier_name text,
 p_courier_phone text,p_courier_sender_hash text,p_confirmation_hash text
) returns jsonb
language plpgsql security definer set search_path=''
as $$
declare v_result jsonb;
begin
 if p_new_status='assigned' then
  if p_courier_sender_hash is null or p_courier_sender_hash !~ '^[0-9a-f]{64}$'
   or not exists(select 1 from private.whatsapp_courier_profiles p where p.sender_hash=p_courier_sender_hash and p.active=true) then
   raise exception 'Courier must register on this WhatsApp number before assignment';
  end if;
 end if;
 v_result:=public.whatsapp_manager_prepare_fulfillment(
  p_sender_hash,p_order_reference,p_new_status,p_courier_name,p_courier_phone,p_confirmation_hash
 );
 update private.whatsapp_command_sessions s
 set action_payload=s.action_payload || jsonb_build_object('courier_sender_hash',p_courier_sender_hash)
 where s.sender_hash=p_sender_hash and s.confirmation_hash=p_confirmation_hash
  and s.action_type='update_fulfillment' and s.status='pending';
 if not found then raise exception 'Fulfillment confirmation session not found'; end if;
 return v_result;
end; $$;

create or replace function private.sync_fulfillment_courier_identity()
returns trigger language plpgsql security definer set search_path=''
as $$
begin
 if new.action_type='update_fulfillment' and new.status='executed' and old.status is distinct from new.status then
  update private.whatsapp_order_fulfillments f
  set courier_sender_hash=nullif(new.action_payload->>'courier_sender_hash','')
  where f.shop_id=new.shop_id and f.order_id=(new.action_payload->>'order_id')::uuid;
 end if;
 return new;
end; $$;
drop trigger if exists whatsapp_sync_fulfillment_courier_identity on private.whatsapp_command_sessions;
create trigger whatsapp_sync_fulfillment_courier_identity
after update of status on private.whatsapp_command_sessions
for each row execute function private.sync_fulfillment_courier_identity();

revoke all on function private.sync_fulfillment_courier_identity() from public,anon,authenticated,service_role;
revoke all on function public.whatsapp_courier_register(text,text,text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_courier_get_profile(text) from public,anon,authenticated;
revoke all on function public.whatsapp_courier_jobs(text) from public,anon,authenticated;
revoke all on function public.whatsapp_courier_accept_job(text,text,uuid) from public,anon,authenticated;
revoke all on function public.whatsapp_courier_update_status(text,text,text,uuid) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_prepare_fulfillment_v2(text,text,text,text,text,text,text) from public,anon,authenticated;
grant execute on function public.whatsapp_courier_register(text,text,text,text) to service_role;
grant execute on function public.whatsapp_courier_get_profile(text) to service_role;
grant execute on function public.whatsapp_courier_jobs(text) to service_role;
grant execute on function public.whatsapp_courier_accept_job(text,text,uuid) to service_role;
grant execute on function public.whatsapp_courier_update_status(text,text,text,uuid) to service_role;
grant execute on function public.whatsapp_manager_prepare_fulfillment_v2(text,text,text,text,text,text,text) to service_role;
