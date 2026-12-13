-- WhatsApp-native staff invitation and revocation, without requiring staff to create web accounts.
alter table private.whatsapp_merchant_operators
  alter column user_id drop not null;

create table if not exists private.whatsapp_operator_invites (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  created_by_user_id uuid not null references auth.users(id) on delete cascade,
  created_by_sender_hash text not null check (created_by_sender_hash ~ '^[0-9a-f]{64}$'),
  invited_sender_hash text not null check (invited_sender_hash ~ '^[0-9a-f]{64}$'),
  operator_role text not null check (operator_role in ('manager','staff')),
  code_hash text not null unique check (code_hash ~ '^[0-9a-f]{64}$'),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null default (now() + interval '15 minutes'),
  accepted_at timestamptz,
  revoked_at timestamptz
);
alter table private.whatsapp_operator_invites enable row level security;
revoke all on private.whatsapp_operator_invites from public,anon,authenticated,service_role;
create index if not exists whatsapp_operator_invites_shop_created_idx
 on private.whatsapp_operator_invites(shop_id,created_at desc);
create unique index if not exists whatsapp_operator_invites_one_pending_idx
 on private.whatsapp_operator_invites(shop_id,invited_sender_hash)
 where accepted_at is null and revoked_at is null;

create or replace function public.whatsapp_manager_create_operator_invite(
 p_sender_hash text,p_invited_sender_hash text,p_operator_role text,p_code_hash text
) returns jsonb
language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_user_id uuid; v_role text; v_shop_name text; v_id uuid; v_expires timestamptz;
begin
 if p_sender_hash !~ '^[0-9a-f]{64}$' or p_invited_sender_hash !~ '^[0-9a-f]{64}$'
  or p_code_hash !~ '^[0-9a-f]{64}$' or p_operator_role not in ('manager','staff') then
  raise exception 'Invalid operator invitation';
 end if;
 select c.shop_id,c.user_id,c.operator_role,c.shop_name
 into v_shop_id,v_user_id,v_role,v_shop_name
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role<>'owner' or v_user_id is null then
  raise exception 'Only shop owner can invite operators';
 end if;
 if p_sender_hash=p_invited_sender_hash then raise exception 'Owner cannot invite own number'; end if;
 if exists(select 1 from private.whatsapp_merchant_operators o
  where o.shop_id=v_shop_id and o.sender_hash=p_invited_sender_hash and o.status='active') then
  raise exception 'This number is already an active operator';
 end if;
 update private.whatsapp_operator_invites
 set revoked_at=now()
 where shop_id=v_shop_id and invited_sender_hash=p_invited_sender_hash
  and accepted_at is null and revoked_at is null;
 insert into private.whatsapp_operator_invites(
  shop_id,created_by_user_id,created_by_sender_hash,invited_sender_hash,operator_role,code_hash
 ) values(v_shop_id,v_user_id,p_sender_hash,p_invited_sender_hash,p_operator_role,p_code_hash)
 returning id,expires_at into v_id,v_expires;
 insert into private.whatsapp_command_audit(
  shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
 ) values(v_shop_id,v_user_id,p_sender_hash,v_id,'operator_invite','success',null,
  jsonb_build_object('operator_role',p_operator_role));
 return jsonb_build_object('success',true,'shop_name',v_shop_name,'operator_role',p_operator_role,'expires_at',v_expires);
end; $$;

create or replace function public.whatsapp_complete_operator_invite(
 p_code_hash text,p_sender_hash text
) returns jsonb
language plpgsql security definer set search_path=''
as $$
declare v_invite private.whatsapp_operator_invites%rowtype; v_operator_id uuid;
begin
 if p_code_hash !~ '^[0-9a-f]{64}$' or p_sender_hash !~ '^[0-9a-f]{64}$' then
  raise exception 'Invalid invitation';
 end if;
 select * into v_invite from private.whatsapp_operator_invites
 where code_hash=p_code_hash for update;
 if not found or v_invite.revoked_at is not null or v_invite.accepted_at is not null
  or v_invite.expires_at<=now() then
  return jsonb_build_object('linked',false,'reason','expired_or_used');
 end if;
 if v_invite.invited_sender_hash<>p_sender_hash then
  return jsonb_build_object('linked',false,'reason','wrong_sender');
 end if;
 if exists(select 1 from private.whatsapp_merchant_operators o
  where o.shop_id=v_invite.shop_id and o.sender_hash=p_sender_hash
   and o.status='active' and o.operator_role='owner') then
  return jsonb_build_object('linked',false,'reason','owner_number');
 end if;
 insert into private.whatsapp_merchant_operators(shop_id,user_id,sender_hash,operator_role,status,linked_at,revoked_at)
 values(v_invite.shop_id,null,p_sender_hash,v_invite.operator_role,'active',now(),null)
 on conflict(shop_id,sender_hash) do update
 set user_id=null,operator_role=excluded.operator_role,status='active',linked_at=now(),revoked_at=null
 where private.whatsapp_merchant_operators.operator_role<>'owner'
 returning id into v_operator_id;
 if v_operator_id is null then return jsonb_build_object('linked',false,'reason','operator_conflict'); end if;
 update private.whatsapp_operator_invites set accepted_at=now() where id=v_invite.id;
 insert into private.whatsapp_command_audit(
  shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
 ) values(v_invite.shop_id,null,p_sender_hash,v_invite.id,'operator_join','success',v_operator_id,
  jsonb_build_object('operator_role',v_invite.operator_role));
 return jsonb_build_object('linked',true,'operator_role',v_invite.operator_role);
end; $$;

create or replace function public.whatsapp_manager_revoke_operator(
 p_sender_hash text,p_target_sender_hash text,p_request_id uuid
) returns boolean
language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_user_id uuid; v_role text; v_target_role text; v_operator_id uuid;
begin
 if p_sender_hash !~ '^[0-9a-f]{64}$' or p_target_sender_hash !~ '^[0-9a-f]{64}$'
  or p_request_id is null then raise exception 'Invalid operator revocation'; end if;
 select c.shop_id,c.user_id,c.operator_role into v_shop_id,v_user_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role<>'owner' or v_user_id is null then raise exception 'Only shop owner can revoke operators'; end if;
 select o.id,o.operator_role into v_operator_id,v_target_role
 from private.whatsapp_merchant_operators o
 where o.shop_id=v_shop_id and o.sender_hash=p_target_sender_hash and o.status='active'
 for update;
 if not found or v_target_role='owner' then return false; end if;
 update private.whatsapp_merchant_operators set status='revoked',revoked_at=now()
 where id=v_operator_id;
 insert into private.whatsapp_command_audit(
  shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
 ) values(v_shop_id,v_user_id,p_sender_hash,p_request_id,'operator_revoke','success',v_operator_id,
  jsonb_build_object('operator_role',v_target_role));
 return true;
end; $$;

create or replace function public.whatsapp_manager_list_operators(p_sender_hash text)
returns table(operator_role text,status text,linked_at timestamptz,sender_hint text)
language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_role text;
begin
 select c.shop_id,c.operator_role into v_shop_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role not in ('owner','manager') then raise exception 'Permission denied'; end if;
 return query select o.operator_role,o.status,o.linked_at,right(o.sender_hash,6)
 from private.whatsapp_merchant_operators o
 where o.shop_id=v_shop_id order by o.linked_at desc limit 50;
end; $$;

revoke all on function public.whatsapp_manager_create_operator_invite(text,text,text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_complete_operator_invite(text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_revoke_operator(text,text,uuid) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_list_operators(text) from public,anon,authenticated;
grant execute on function public.whatsapp_manager_create_operator_invite(text,text,text,text) to service_role;
grant execute on function public.whatsapp_complete_operator_invite(text,text) to service_role;
grant execute on function public.whatsapp_manager_revoke_operator(text,text,uuid) to service_role;
grant execute on function public.whatsapp_manager_list_operators(text) to service_role;
