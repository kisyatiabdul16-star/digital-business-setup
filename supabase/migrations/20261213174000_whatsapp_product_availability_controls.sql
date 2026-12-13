alter table private.whatsapp_command_sessions
 drop constraint if exists whatsapp_command_sessions_action_type_check;
alter table private.whatsapp_command_sessions
 add constraint whatsapp_command_sessions_action_type_check
 check (action_type = any (array[
  'add_product'::text,'update_price'::text,'update_order_status'::text,
  'update_fulfillment'::text,'update_shop_profile'::text,'update_product_availability'::text
 ]));

create or replace function public.whatsapp_manager_prepare_product_availability(
 p_sender_hash text,p_product_name text,p_new_available boolean,p_confirmation_hash text
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_role text; v_product public.products%rowtype; v_session uuid; v_expires timestamptz;
begin
 select c.shop_id,c.operator_role into v_shop_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role not in ('owner','manager') then raise exception 'Permission denied'; end if;
 if p_product_name is null or char_length(btrim(p_product_name)) not between 1 and 150
  or p_new_available is null or p_confirmation_hash !~ '^[0-9a-f]{64}$' then
  raise exception 'Invalid product availability request';
 end if;
 select * into v_product from public.products p
 where p.shop_id=v_shop_id and lower(btrim(p.name))=lower(btrim(p_product_name))
 for update;
 if not found then raise exception 'Product not found'; end if;
 if v_product.is_available=p_new_available then
  return jsonb_build_object('success',true,'unchanged',true,'product_name',v_product.name,'is_available',v_product.is_available);
 end if;
 insert into private.whatsapp_command_sessions(shop_id,sender_hash,action_type,action_payload,confirmation_hash)
 values(v_shop_id,p_sender_hash,'update_product_availability',
  jsonb_build_object('product_id',v_product.id,'product_name',v_product.name,
   'old_available',v_product.is_available,'new_available',p_new_available),p_confirmation_hash)
 returning id,expires_at into v_session,v_expires;
 return jsonb_build_object('session_id',v_session,'product_name',v_product.name,
  'old_available',v_product.is_available,'new_available',p_new_available,'expires_at',v_expires,
  'requires_confirmation',true);
end; $$;

create or replace function public.whatsapp_manager_confirm_product_availability(
 p_sender_hash text,p_confirmation_hash text
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_session private.whatsapp_command_sessions%rowtype; v_role text; v_product public.products%rowtype; v_new boolean;
begin
 select * into v_session from private.whatsapp_command_sessions
 where sender_hash=p_sender_hash and confirmation_hash=p_confirmation_hash
  and action_type='update_product_availability' and status='pending'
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
 select * into v_product from public.products p
 where p.id=(v_session.action_payload->>'product_id')::uuid and p.shop_id=v_session.shop_id
 for update;
 if not found then return jsonb_build_object('success',false,'reason','product_not_found'); end if;
 if v_product.is_available is distinct from (v_session.action_payload->>'old_available')::boolean then
  return jsonb_build_object('success',false,'reason','product_changed');
 end if;
 v_new:=(v_session.action_payload->>'new_available')::boolean;
 update public.products set is_available=v_new,updated_at=now() where id=v_product.id;
 update private.whatsapp_command_sessions set status='executed',executed_at=now() where id=v_session.id;
 insert into private.whatsapp_command_audit(
  shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata
 ) values(v_session.shop_id,(select c.user_id from public.whatsapp_manager_context(p_sender_hash) c
  where c.shop_id=v_session.shop_id limit 1),p_sender_hash,v_session.id,'update_product_availability','success',v_product.id,
  jsonb_build_object('old_available',v_product.is_available,'new_available',v_new));
 return jsonb_build_object('success',true,'product_name',v_product.name,'old_available',v_product.is_available,'new_available',v_new);
end; $$;

revoke all on function public.whatsapp_manager_prepare_product_availability(text,text,boolean,text) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_confirm_product_availability(text,text) from public,anon,authenticated;
grant execute on function public.whatsapp_manager_prepare_product_availability(text,text,boolean,text) to service_role;
grant execute on function public.whatsapp_manager_confirm_product_availability(text,text) to service_role;
