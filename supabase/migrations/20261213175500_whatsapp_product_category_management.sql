create unique index if not exists shop_categories_shop_name_ci_unique_idx
 on public.shop_categories(shop_id,lower(btrim(name)));

alter table private.whatsapp_command_sessions
 drop constraint if exists whatsapp_command_sessions_action_type_check;
alter table private.whatsapp_command_sessions
 add constraint whatsapp_command_sessions_action_type_check
 check (action_type = any (array[
  'add_product'::text,'update_price'::text,'update_order_status'::text,
  'update_fulfillment'::text,'update_shop_profile'::text,
  'update_product_availability'::text,'revoke_operator'::text,'update_product_category'::text
 ]));

create or replace function public.whatsapp_manager_categories(p_sender_hash text)
returns table(category_name text,product_count bigint)
language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_role text;
begin
 select c.shop_id,c.operator_role into v_shop_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role not in ('owner','manager','staff') then raise exception 'Permission denied'; end if;
 return query
 select c.name,count(p.id)
 from public.shop_categories c left join public.products p on p.category_id=c.id and p.shop_id=c.shop_id
 where c.shop_id=v_shop_id group by c.id,c.name order by lower(c.name);
end; $$;

create or replace function public.whatsapp_manager_create_category(
 p_sender_hash text,p_name text,p_request_id uuid
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_user_id uuid; v_role text; v_id uuid; v_name text;
begin
 select c.shop_id,c.user_id,c.operator_role into v_shop_id,v_user_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role not in ('owner','manager') then raise exception 'Permission denied'; end if;
 if p_name is null or char_length(btrim(p_name)) not between 2 and 60 or p_request_id is null then
  raise exception 'Invalid category name';
 end if;
 insert into public.shop_categories(shop_id,name)
 values(v_shop_id,btrim(p_name))
 on conflict do nothing returning id,name into v_id,v_name;
 if v_id is null then
  select c.id,c.name into v_id,v_name from public.shop_categories c
  where c.shop_id=v_shop_id and lower(btrim(c.name))=lower(btrim(p_name)) limit 1;
  return jsonb_build_object('success',false,'reason','category_exists','category_id',v_id,'category_name',v_name);
 end if;
 insert into private.whatsapp_command_audit(shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata)
 values(v_shop_id,v_user_id,p_sender_hash,p_request_id,'create_category','success',v_id,
  jsonb_build_object('category_name',v_name));
 return jsonb_build_object('success',true,'category_id',v_id,'category_name',v_name);
end; $$;

create or replace function public.whatsapp_manager_prepare_product_category(
 p_sender_hash text,p_product_name text,p_category_name text,p_confirmation_hash text
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_role text; v_product public.products%rowtype; v_category_id uuid; v_category_name text;
 v_session uuid; v_expires timestamptz;
begin
 select c.shop_id,c.operator_role into v_shop_id,v_role
 from public.whatsapp_manager_context(p_sender_hash) c;
 if not found or v_role not in ('owner','manager') then raise exception 'Permission denied'; end if;
 if p_product_name is null or char_length(btrim(p_product_name)) not between 1 and 150
  or p_category_name is null or char_length(btrim(p_category_name)) not between 1 and 60
  or p_confirmation_hash is null or p_confirmation_hash !~ '^[0-9a-f]{64}$' then
  raise exception 'Invalid product category request';
 end if;
 select * into v_product from public.products p
 where p.shop_id=v_shop_id and lower(btrim(p.name))=lower(btrim(p_product_name))
 for update;
 if not found then raise exception 'Product not found'; end if;
 select c.id,c.name into v_category_id,v_category_name from public.shop_categories c
 where c.shop_id=v_shop_id and lower(btrim(c.name))=lower(btrim(p_category_name));
 if not found then raise exception 'Category not found'; end if;
 if v_product.category_id=v_category_id then
  return jsonb_build_object('success',true,'unchanged',true,'product_name',v_product.name,'category_name',v_category_name);
 end if;
 insert into private.whatsapp_command_sessions(shop_id,sender_hash,action_type,action_payload,confirmation_hash)
 values(v_shop_id,p_sender_hash,'update_product_category',
  jsonb_build_object('product_id',v_product.id,'product_name',v_product.name,
   'old_category_id',v_product.category_id,'new_category_id',v_category_id,'category_name',v_category_name),
  p_confirmation_hash)
 returning id,expires_at into v_session,v_expires;
 return jsonb_build_object('session_id',v_session,'product_name',v_product.name,
  'category_name',v_category_name,'expires_at',v_expires,'requires_confirmation',true);
end; $$;

create or replace function public.whatsapp_manager_confirm_product_category(
 p_sender_hash text,p_confirmation_hash text
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_session private.whatsapp_command_sessions%rowtype; v_role text; v_product public.products%rowtype;
 v_new_category uuid; v_category_name text; v_user_id uuid;
begin
 select * into v_session from private.whatsapp_command_sessions
 where sender_hash=p_sender_hash and confirmation_hash=p_confirmation_hash
  and action_type='update_product_category' and status='pending'
 for update;
 if not found then return jsonb_build_object('success',false,'reason','confirmation_not_found'); end if;
 if v_session.expires_at<=now() then
  update private.whatsapp_command_sessions set status='expired' where id=v_session.id;
  return jsonb_build_object('success',false,'reason','confirmation_expired');
 end if;
 select c.operator_role,c.user_id into v_role,v_user_id
 from public.whatsapp_manager_context(p_sender_hash) c where c.shop_id=v_session.shop_id;
 if not found or v_role not in ('owner','manager') then
  update private.whatsapp_command_sessions set status='failed' where id=v_session.id;
  return jsonb_build_object('success',false,'reason','permission_denied');
 end if;
 select * into v_product from public.products p
 where p.id=(v_session.action_payload->>'product_id')::uuid and p.shop_id=v_session.shop_id
 for update;
 if not found then return jsonb_build_object('success',false,'reason','product_not_found'); end if;
 if v_product.category_id is distinct from nullif(v_session.action_payload->>'old_category_id','')::uuid then
  return jsonb_build_object('success',false,'reason','product_changed');
 end if;
 v_new_category:=(v_session.action_payload->>'new_category_id')::uuid;
 select c.name into v_category_name from public.shop_categories c
 where c.id=v_new_category and c.shop_id=v_session.shop_id;
 if not found then return jsonb_build_object('success',false,'reason','category_changed'); end if;
 update public.products set category_id=v_new_category,updated_at=now() where id=v_product.id;
 update private.whatsapp_command_sessions set status='executed',executed_at=now() where id=v_session.id;
 insert into private.whatsapp_command_audit(shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata)
 values(v_session.shop_id,v_user_id,p_sender_hash,v_session.id,'update_product_category','success',v_product.id,
  jsonb_build_object('old_category_id',v_product.category_id,'new_category_id',v_new_category,'category_name',v_category_name));
 return jsonb_build_object('success',true,'product_name',v_product.name,'category_name',v_category_name);
end; $$;

revoke all on function public.whatsapp_manager_categories(text) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_create_category(text,text,uuid) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_prepare_product_category(text,text,text,text) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_confirm_product_category(text,text) from public,anon,authenticated;
grant execute on function public.whatsapp_manager_categories(text) to service_role;
grant execute on function public.whatsapp_manager_create_category(text,text,uuid) to service_role;
grant execute on function public.whatsapp_manager_prepare_product_category(text,text,text,text) to service_role;
grant execute on function public.whatsapp_manager_confirm_product_category(text,text) to service_role;
