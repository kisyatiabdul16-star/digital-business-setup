alter table private.whatsapp_merchant_operators
 add column if not exists display_name text;
alter table private.whatsapp_operator_invites
 add column if not exists display_name text;

create or replace function public.whatsapp_manager_create_operator_invite(
 p_sender_hash text,p_invited_sender_hash text,p_display_name text,p_operator_role text,p_code_hash text
) returns jsonb
language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_user_id uuid; v_role text; v_shop_name text; v_id uuid; v_expires timestamptz;
begin
 if p_sender_hash !~ '^[0-9a-f]{64}$' or p_invited_sender_hash !~ '^[0-9a-f]{64}$'
  or p_code_hash !~ '^[0-9a-f]{64}$' or p_operator_role not in ('manager','staff')
  or p_display_name is null or char_length(btrim(p_display_name)) not between 2 and 100 then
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
  shop_id,created_by_user_id,created_by_sender_hash,invited_sender_hash,display_name,operator_role,code_hash
 ) values(v_shop_id,v_user_id,p_sender_hash,p_invited_sender_hash,btrim(p_display_name),p_operator_role,p_code_hash)
 returning id,expires_at into v_id,v_expires;
 insert into private.whatsapp_command_audit(
  shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
 ) values(v_shop_id,v_user_id,p_sender_hash,v_id,'operator_invite','success',null,
  jsonb_build_object('operator_role',p_operator_role,'display_name',btrim(p_display_name)));
 return jsonb_build_object('success',true,'shop_name',v_shop_name,'display_name',btrim(p_display_name),
  'operator_role',p_operator_role,'expires_at',v_expires);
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
 insert into private.whatsapp_merchant_operators(
  shop_id,user_id,sender_hash,operator_role,status,linked_at,revoked_at,display_name
 ) values(v_invite.shop_id,null,p_sender_hash,v_invite.operator_role,'active',now(),null,v_invite.display_name)
 on conflict(shop_id,sender_hash) do update
 set user_id=null,operator_role=excluded.operator_role,status='active',linked_at=now(),
  revoked_at=null,display_name=excluded.display_name
 where private.whatsapp_merchant_operators.operator_role<>'owner'
 returning id into v_operator_id;
 if v_operator_id is null then return jsonb_build_object('linked',false,'reason','operator_conflict'); end if;
 update private.whatsapp_operator_invites set accepted_at=now() where id=v_invite.id;
 insert into private.whatsapp_command_audit(
  shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
 ) values(v_invite.shop_id,null,p_sender_hash,gen_random_uuid(),'operator_join','success',v_operator_id,
  jsonb_build_object('operator_role',v_invite.operator_role,'display_name',v_invite.display_name));
 return jsonb_build_object('linked',true,'operator_role',v_invite.operator_role,
  'shop_id',v_invite.shop_id,'display_name',v_invite.display_name);
end; $$;

drop function if exists public.whatsapp_manager_list_operators(text);
create function public.whatsapp_manager_list_operators(p_sender_hash text)
returns table(display_name text,operator_role text,status text,linked_at timestamptz,sender_hint text)
language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_role text;
begin
 select c.shop_id,c.operator_role into v_shop_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role not in ('owner','manager') then raise exception 'Permission denied'; end if;
 return query select coalesce(o.display_name,case when o.operator_role='owner' then 'Mmiliki' else 'Mfanyakazi' end),
  o.operator_role,o.status,o.linked_at,right(o.sender_hash,6)
 from private.whatsapp_merchant_operators o
 where o.shop_id=v_shop_id order by o.linked_at desc limit 50;
end; $$;

revoke all on function public.whatsapp_manager_create_operator_invite(text,text,text,text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_complete_operator_invite(text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_list_operators(text) from public,anon,authenticated;
grant execute on function public.whatsapp_manager_create_operator_invite(text,text,text,text,text) to service_role;
grant execute on function public.whatsapp_complete_operator_invite(text,text) to service_role;
grant execute on function public.whatsapp_manager_list_operators(text) to service_role;
