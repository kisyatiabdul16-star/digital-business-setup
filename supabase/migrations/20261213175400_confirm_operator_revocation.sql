alter table private.whatsapp_command_sessions
 drop constraint if exists whatsapp_command_sessions_action_type_check;
alter table private.whatsapp_command_sessions
 add constraint whatsapp_command_sessions_action_type_check
 check (action_type = any (array[
  'add_product'::text,'update_price'::text,'update_order_status'::text,
  'update_fulfillment'::text,'update_shop_profile'::text,
  'update_product_availability'::text,'revoke_operator'::text
 ]));

create or replace function public.whatsapp_manager_prepare_operator_revoke(
 p_sender_hash text,p_target_sender_hash text,p_confirmation_hash text
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_user_id uuid; v_role text; v_target private.whatsapp_merchant_operators%rowtype;
 v_session uuid; v_expires timestamptz;
begin
 if p_sender_hash !~ '^[0-9a-f]{64}$' or p_target_sender_hash !~ '^[0-9a-f]{64}$'
  or p_confirmation_hash !~ '^[0-9a-f]{64}$' then raise exception 'Invalid operator revocation'; end if;
 select c.shop_id,c.user_id,c.operator_role into v_shop_id,v_user_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role<>'owner' or v_user_id is null then raise exception 'Only shop owner can revoke operators'; end if;
 select * into v_target from private.whatsapp_merchant_operators o
 where o.shop_id=v_shop_id and o.sender_hash=p_target_sender_hash and o.status='active'
 for update;
 if not found or v_target.operator_role='owner' then raise exception 'Active non-owner operator not found'; end if;
 insert into private.whatsapp_command_sessions(shop_id,sender_hash,action_type,action_payload,confirmation_hash)
 values(v_shop_id,p_sender_hash,'revoke_operator',
  jsonb_build_object('target_sender_hash',p_target_sender_hash,'display_name',v_target.display_name,
   'operator_role',v_target.operator_role),p_confirmation_hash)
 returning id,expires_at into v_session,v_expires;
 return jsonb_build_object('session_id',v_session,'display_name',v_target.display_name,
  'operator_role',v_target.operator_role,'expires_at',v_expires,'requires_confirmation',true);
end; $$;

create or replace function public.whatsapp_manager_confirm_operator_revoke(
 p_sender_hash text,p_confirmation_hash text
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_session private.whatsapp_command_sessions%rowtype; v_role text; v_user_id uuid; v_operator_id uuid;
begin
 select * into v_session from private.whatsapp_command_sessions
 where sender_hash=p_sender_hash and confirmation_hash=p_confirmation_hash
  and action_type='revoke_operator' and status='pending'
 for update;
 if not found then return jsonb_build_object('success',false,'reason','confirmation_not_found'); end if;
 if v_session.expires_at<=now() then
  update private.whatsapp_command_sessions set status='expired' where id=v_session.id;
  return jsonb_build_object('success',false,'reason','confirmation_expired');
 end if;
 select c.operator_role,c.user_id into v_role,v_user_id
 from public.whatsapp_manager_context(p_sender_hash) c where c.shop_id=v_session.shop_id;
 if not found or v_role<>'owner' or v_user_id is null then
  update private.whatsapp_command_sessions set status='failed' where id=v_session.id;
  return jsonb_build_object('success',false,'reason','permission_denied');
 end if;
 update private.whatsapp_merchant_operators o
 set status='revoked',revoked_at=now()
 where o.shop_id=v_session.shop_id
  and o.sender_hash=v_session.action_payload->>'target_sender_hash'
  and o.status='active' and o.operator_role<>'owner'
 returning o.id into v_operator_id;
 if v_operator_id is null then
  update private.whatsapp_command_sessions set status='failed' where id=v_session.id;
  return jsonb_build_object('success',false,'reason','operator_changed');
 end if;
 update private.whatsapp_command_sessions set status='executed',executed_at=now() where id=v_session.id;
 insert into private.whatsapp_command_audit(
  shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
 ) values(v_session.shop_id,v_user_id,p_sender_hash,v_session.id,'operator_revoke','success',v_operator_id,
  jsonb_build_object('operator_role',v_session.action_payload->>'operator_role',
   'display_name',v_session.action_payload->>'display_name'));
 return jsonb_build_object('success',true,'display_name',v_session.action_payload->>'display_name');
end; $$;

drop function if exists public.whatsapp_manager_revoke_operator(text,text,uuid);
revoke all on function public.whatsapp_manager_prepare_operator_revoke(text,text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_confirm_operator_revoke(text,text) from public,anon,authenticated;
grant execute on function public.whatsapp_manager_prepare_operator_revoke(text,text,text) to service_role;
grant execute on function public.whatsapp_manager_confirm_operator_revoke(text,text) to service_role;
