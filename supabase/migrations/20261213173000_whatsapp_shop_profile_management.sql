alter table private.whatsapp_command_sessions
 drop constraint if exists whatsapp_command_sessions_action_type_check;
alter table private.whatsapp_command_sessions
 add constraint whatsapp_command_sessions_action_type_check
 check (action_type = any (array[
  'add_product'::text,'update_price'::text,'update_order_status'::text,
  'update_fulfillment'::text,'update_shop_profile'::text
 ]));

create or replace function public.whatsapp_manager_shop_profile(p_sender_hash text)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_role text; v_profile jsonb;
begin
 select c.shop_id,c.operator_role into v_shop_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role not in ('owner','manager') then raise exception 'Permission denied'; end if;
 select jsonb_build_object(
  'shop_name',s.shop_name,'description',s.description,'phone_whatsapp',s.phone_whatsapp,
  'address',s.address,'currency',s.currency,'slug',s.slug,'status',s.status
 ) into v_profile from public.shops s where s.id=v_shop_id and s.status='active';
 return v_profile;
end; $$;

create or replace function public.whatsapp_manager_prepare_shop_profile(
 p_sender_hash text,p_field text,p_value text,p_confirmation_hash text
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_role text; v_old text; v_value text; v_session_id uuid; v_expires timestamptz;
begin
 select c.shop_id,c.operator_role into v_shop_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role not in ('owner','manager') then raise exception 'Permission denied'; end if;
 if p_confirmation_hash is null or p_confirmation_hash !~ '^[0-9a-f]{64}$' then raise exception 'Invalid confirmation'; end if;
 v_value:=btrim(coalesce(p_value,''));
 if p_field='shop_name' then
  if char_length(v_value) not between 2 and 100 then raise exception 'Invalid shop name'; end if;
  select shop_name into v_old from public.shops where id=v_shop_id;
 elsif p_field='description' then
  if char_length(v_value)>1000 then raise exception 'Description too long'; end if;
  select coalesce(description,'') into v_old from public.shops where id=v_shop_id;
 elsif p_field='address' then
  if char_length(v_value)>250 then raise exception 'Address too long'; end if;
  select coalesce(address,'') into v_old from public.shops where id=v_shop_id;
 elsif p_field='phone_whatsapp' then
  if char_length(v_value) not between 9 and 20 or v_value !~ '^[+0-9() .-]{9,20}$'
   or char_length(regexp_replace(v_value,'[^0-9]','','g'))<8
   or char_length(regexp_replace(v_value,'[^0-9]','','g'))>15 then
   raise exception 'Invalid WhatsApp phone';
  end if;
  select phone_whatsapp into v_old from public.shops where id=v_shop_id;
 elsif p_field='currency' then
  v_value:=upper(v_value);
  if v_value not in ('TZS','USD') then raise exception 'Unsupported currency'; end if;
  select currency into v_old from public.shops where id=v_shop_id;
 else raise exception 'Unsupported shop profile field';
 end if;
 insert into private.whatsapp_command_sessions(shop_id,sender_hash,action_type,action_payload,confirmation_hash)
 values(v_shop_id,p_sender_hash,'update_shop_profile',
  jsonb_build_object('field',p_field,'value',v_value,'old_value',v_old),p_confirmation_hash)
 returning id,expires_at into v_session_id,v_expires;
 return jsonb_build_object('session_id',v_session_id,'field',p_field,'old_value',v_old,
  'new_value',v_value,'expires_at',v_expires,'requires_confirmation',true);
end; $$;

create or replace function public.whatsapp_manager_confirm_shop_profile(
 p_sender_hash text,p_confirmation_hash text
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_session private.whatsapp_command_sessions%rowtype; v_role text; v_field text; v_value text;
begin
 select * into v_session from private.whatsapp_command_sessions
 where sender_hash=p_sender_hash and confirmation_hash=p_confirmation_hash
  and action_type='update_shop_profile' and status='pending'
 for update;
 if not found then return jsonb_build_object('success',false,'reason','confirmation_not_found'); end if;
 if v_session.expires_at<=now() then
  update private.whatsapp_command_sessions set status='expired' where id=v_session.id;
  return jsonb_build_object('success',false,'reason','confirmation_expired');
 end if;
 select c.operator_role into v_role from public.whatsapp_manager_context(p_sender_hash) c
 where c.shop_id=v_session.shop_id;
 if not found or v_role not in ('owner','manager') then
  update private.whatsapp_command_sessions set status='failed' where id=v_session.id;
  return jsonb_build_object('success',false,'reason','permission_denied');
 end if;
 v_field:=v_session.action_payload->>'field';
 v_value:=v_session.action_payload->>'value';
 update public.shops set
  shop_name=case when v_field='shop_name' then v_value else shop_name end,
  description=case when v_field='description' then nullif(v_value,'') else description end,
  address=case when v_field='address' then nullif(v_value,'') else address end,
  phone_whatsapp=case when v_field='phone_whatsapp' then v_value else phone_whatsapp end,
  currency=case when v_field='currency' then v_value else currency end,
  updated_at=now()
 where id=v_session.shop_id;
 update private.whatsapp_command_sessions set status='executed',executed_at=now() where id=v_session.id;
 insert into private.whatsapp_command_audit(
  shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
 ) values(v_session.shop_id,(select c.user_id from public.whatsapp_manager_context(p_sender_hash) c
  where c.shop_id=v_session.shop_id limit 1),p_sender_hash,v_session.id,'update_shop_profile','success',v_session.shop_id,
  jsonb_build_object('field',v_field,'old_value',v_session.action_payload->>'old_value','new_value',v_value));
 return jsonb_build_object('success',true,'field',v_field,'old_value',v_session.action_payload->>'old_value','new_value',v_value);
end; $$;

revoke all on function public.whatsapp_manager_shop_profile(text) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_prepare_shop_profile(text,text,text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_confirm_shop_profile(text,text) from public,anon,authenticated;
grant execute on function public.whatsapp_manager_shop_profile(text) to service_role;
grant execute on function public.whatsapp_manager_prepare_shop_profile(text,text,text,text) to service_role;
grant execute on function public.whatsapp_manager_confirm_shop_profile(text,text) to service_role;
