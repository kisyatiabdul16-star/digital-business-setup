-- WhatsApp-first delivery and fulfillment lifecycle.
create table if not exists private.whatsapp_order_fulfillments (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete restrict,
  order_id uuid not null references public.orders(id) on delete restrict,
  delivery_status text not null default 'not_started'
    check (delivery_status in ('not_started','preparing','ready_for_pickup','assigned','picked_up','in_transit','delivered','failed','returned')),
  courier_name text,
  courier_phone text,
  delivery_note text,
  assigned_at timestamptz,
  picked_up_at timestamptz,
  delivered_at timestamptz,
  updated_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  unique (shop_id, order_id),
  check (courier_name is null or char_length(btrim(courier_name)) between 2 and 100),
  check (courier_phone is null or courier_phone ~ '^[0-9+() .-]{8,20}$'),
  check (delivery_note is null or char_length(delivery_note) <= 500)
);
create index if not exists whatsapp_order_fulfillments_shop_status_updated_idx on private.whatsapp_order_fulfillments(shop_id,delivery_status,updated_at desc);
create index if not exists whatsapp_order_fulfillments_order_idx on private.whatsapp_order_fulfillments(order_id);

create table if not exists private.whatsapp_fulfillment_events (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete restrict,
  order_id uuid not null references public.orders(id) on delete restrict,
  fulfillment_id uuid not null references private.whatsapp_order_fulfillments(id) on delete restrict,
  event_type text not null check (event_type in ('status_changed','courier_assigned','courier_updated')),
  old_status text,
  new_status text not null,
  courier_name text,
  actor_user_id uuid references auth.users(id) on delete set null,
  request_id uuid not null unique,
  created_at timestamptz not null default now()
);
create index if not exists whatsapp_fulfillment_events_order_created_idx on private.whatsapp_fulfillment_events(shop_id,order_id,created_at desc);

alter table private.whatsapp_order_fulfillments enable row level security;
alter table private.whatsapp_fulfillment_events enable row level security;
revoke all on private.whatsapp_order_fulfillments from public,anon,authenticated,service_role;
revoke all on private.whatsapp_fulfillment_events from public,anon,authenticated,service_role;

create or replace function private.reject_fulfillment_event_mutation()
returns trigger language plpgsql security definer set search_path=''
as $$ begin raise exception 'Fulfillment events are append-only'; end; $$;
drop trigger if exists whatsapp_fulfillment_events_immutable on private.whatsapp_fulfillment_events;
create trigger whatsapp_fulfillment_events_immutable
before update or delete or truncate on private.whatsapp_fulfillment_events
for each statement execute function private.reject_fulfillment_event_mutation();

create or replace function public.whatsapp_manager_prepare_fulfillment(
 p_sender_hash text,p_order_reference text,p_new_status text,p_courier_name text,p_courier_phone text,p_confirmation_hash text
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_role text; v_order_id uuid; v_old_status text; v_expires_at timestamptz;
begin
 select c.shop_id,c.operator_role into v_shop_id,v_role from public.whatsapp_manager_context(p_sender_hash)c;
 if not found or v_role not in ('owner','manager') then raise exception 'Permission denied'; end if;
 if p_order_reference is null or char_length(btrim(p_order_reference)) not between 3 and 80
  or p_new_status not in ('preparing','ready_for_pickup','assigned','picked_up','in_transit','delivered','failed','returned')
  or p_confirmation_hash !~ '^[0-9a-f]{64}$'
  or (p_courier_name is not null and char_length(btrim(p_courier_name)) not between 2 and 100)
  or (p_courier_phone is not null and p_courier_phone !~ '^[0-9+() .-]{8,20}$') then raise exception 'Invalid fulfillment request'; end if;
 select o.id into v_order_id from public.orders o where o.shop_id=v_shop_id and upper(o.order_reference)=upper(btrim(p_order_reference));
 if not found then raise exception 'Order not found'; end if;
 select f.delivery_status into v_old_status from private.whatsapp_order_fulfillments f where f.shop_id=v_shop_id and f.order_id=v_order_id for update;
 if not found then v_old_status:='not_started'; end if;
 if not ((v_old_status='not_started' and p_new_status='preparing')
  or (v_old_status='preparing' and p_new_status='ready_for_pickup')
  or (v_old_status='ready_for_pickup' and p_new_status='assigned')
  or (v_old_status='assigned' and p_new_status in ('picked_up','failed'))
  or (v_old_status='picked_up' and p_new_status in ('in_transit','failed'))
  or (v_old_status='in_transit' and p_new_status in ('delivered','failed'))
  or (v_old_status='failed' and p_new_status='assigned')
  or (v_old_status='delivered' and p_new_status='returned')) then raise exception 'Fulfillment transition not allowed'; end if;
 if p_new_status in ('assigned','picked_up','in_transit','delivered') and coalesce(nullif(btrim(p_courier_name),''),'')='' then
  select f.courier_name into p_courier_name from private.whatsapp_order_fulfillments f where f.shop_id=v_shop_id and f.order_id=v_order_id;
  if p_courier_name is null then raise exception 'Courier name required'; end if;
 end if;
 insert into private.whatsapp_command_sessions(shop_id,sender_hash,action_type,action_payload,confirmation_hash)
 values(v_shop_id,p_sender_hash,'update_fulfillment',jsonb_build_object('order_id',v_order_id,'order_reference',btrim(p_order_reference),'old_status',v_old_status,'new_status',p_new_status,'courier_name',nullif(btrim(p_courier_name),''),'courier_phone',nullif(btrim(p_courier_phone),'')),p_confirmation_hash)
 returning expires_at into v_expires_at;
 return jsonb_build_object('order_reference',p_order_reference,'old_status',v_old_status,'new_status',p_new_status,'courier_name',p_courier_name,'expires_at',v_expires_at,'requires_confirmation',true);
end; $$;

create or replace function public.whatsapp_manager_confirm_fulfillment(p_sender_hash text,p_confirmation_hash text)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_session private.whatsapp_command_sessions%rowtype; v_user_id uuid; v_role text; v_order_id uuid; v_reference text;
 v_old_status text; v_new_status text; v_current_status text; v_fulfillment_id uuid; v_courier_name text; v_courier_phone text; v_event_type text;
begin
 select s.* into v_session from private.whatsapp_command_sessions s where s.sender_hash=p_sender_hash and s.confirmation_hash=p_confirmation_hash and s.action_type='update_fulfillment' and s.status='pending' for update;
 if not found then return jsonb_build_object('success',false,'reason','confirmation_not_found'); end if;
 if v_session.expires_at<=now() then update private.whatsapp_command_sessions set status='expired' where id=v_session.id; return jsonb_build_object('success',false,'reason','confirmation_expired'); end if;
 select c.user_id,c.operator_role into v_user_id,v_role from public.whatsapp_manager_context(p_sender_hash)c where c.shop_id=v_session.shop_id;
 if not found or v_role not in ('owner','manager') then update private.whatsapp_command_sessions set status='failed' where id=v_session.id; return jsonb_build_object('success',false,'reason','permission_denied'); end if;
 v_order_id:=(v_session.action_payload->>'order_id')::uuid; v_reference:=v_session.action_payload->>'order_reference';
 v_old_status:=v_session.action_payload->>'old_status'; v_new_status:=v_session.action_payload->>'new_status';
 v_courier_name:=v_session.action_payload->>'courier_name'; v_courier_phone:=v_session.action_payload->>'courier_phone';
 perform 1 from public.orders o where o.id=v_order_id and o.shop_id=v_session.shop_id and o.status in ('confirmed','completed') for update;
 if not found then update private.whatsapp_command_sessions set status='failed' where id=v_session.id; return jsonb_build_object('success',false,'reason','order_not_fulfillable'); end if;
 select f.delivery_status into v_current_status from private.whatsapp_order_fulfillments f where f.shop_id=v_session.shop_id and f.order_id=v_order_id for update;
 if not found then v_current_status:='not_started'; end if;
 if v_current_status is distinct from v_old_status then update private.whatsapp_command_sessions set status='failed' where id=v_session.id; return jsonb_build_object('success',false,'reason','fulfillment_changed'); end if;
 insert into private.whatsapp_order_fulfillments(shop_id,order_id,delivery_status,courier_name,courier_phone,assigned_at,picked_up_at,delivered_at,updated_at)
 values(v_session.shop_id,v_order_id,v_new_status,v_courier_name,v_courier_phone,case when v_new_status='assigned' then now() end,case when v_new_status='picked_up' then now() end,case when v_new_status='delivered' then now() end,now())
 on conflict(shop_id,order_id) do update set delivery_status=excluded.delivery_status,
 courier_name=coalesce(excluded.courier_name,private.whatsapp_order_fulfillments.courier_name),
 courier_phone=coalesce(excluded.courier_phone,private.whatsapp_order_fulfillments.courier_phone),
 assigned_at=case when excluded.delivery_status='assigned' then coalesce(private.whatsapp_order_fulfillments.assigned_at,now()) else private.whatsapp_order_fulfillments.assigned_at end,
 picked_up_at=case when excluded.delivery_status='picked_up' then now() else private.whatsapp_order_fulfillments.picked_up_at end,
 delivered_at=case when excluded.delivery_status='delivered' then now() else private.whatsapp_order_fulfillments.delivered_at end,updated_at=now()
 returning id into v_fulfillment_id;
 v_event_type:=case when v_new_status='assigned' then 'courier_assigned' else 'status_changed' end;
 insert into private.whatsapp_fulfillment_events(shop_id,order_id,fulfillment_id,event_type,old_status,new_status,courier_name,actor_user_id,request_id)
 values(v_session.shop_id,v_order_id,v_fulfillment_id,v_event_type,v_old_status,v_new_status,v_courier_name,v_user_id,v_session.id);
 update private.whatsapp_command_sessions set status='executed',executed_at=now() where id=v_session.id;
 insert into private.whatsapp_command_audit(shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata)
 values(v_session.shop_id,v_user_id,p_sender_hash,v_session.id,'update_fulfillment','success',v_order_id,jsonb_build_object('order_reference',v_reference,'old_status',v_old_status,'new_status',v_new_status,'courier_name',v_courier_name));
 return jsonb_build_object('success',true,'order_reference',v_reference,'old_status',v_old_status,'new_status',v_new_status,'courier_name',v_courier_name);
end; $$;

revoke all on function public.whatsapp_manager_prepare_fulfillment(text,text,text,text,text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_confirm_fulfillment(text,text) from public,anon,authenticated;
grant execute on function public.whatsapp_manager_prepare_fulfillment(text,text,text,text,text,text) to service_role;
grant execute on function public.whatsapp_manager_confirm_fulfillment(text,text) to service_role;
