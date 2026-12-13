create or replace function public.whatsapp_manager_complete_product_image(
 p_sender_hash text,p_session_id uuid,p_storage_path text,p_public_url text,
 p_content_type text,p_file_size bigint
) returns jsonb language plpgsql security definer set search_path=''
as $$
declare v_session private.whatsapp_product_image_sessions%rowtype; v_role text; v_user_id uuid; v_product_name text;
begin
 select * into v_session from private.whatsapp_product_image_sessions
 where id=p_session_id and sender_hash=p_sender_hash and status='waiting'
 for update;
 if not found or v_session.expires_at<=now() then
  if found then update private.whatsapp_product_image_sessions set status='expired' where id=v_session.id; end if;
  return jsonb_build_object('success',false,'reason','image_session_expired');
 end if;
 select c.operator_role,c.user_id into v_role,v_user_id
 from public.whatsapp_manager_context(p_sender_hash) c where c.shop_id=v_session.shop_id;
 if not found or v_role not in ('owner','manager') then raise exception 'Permission denied'; end if;
 if p_storage_path is null or left(p_storage_path,37)<>v_session.shop_id::text||'/'
  or p_public_url is null or left(p_public_url,81)<>'https://mrtfagryspzupulbutra.supabase.co/storage/v1/object/public/product-images/'
  or p_content_type not in ('image/jpeg','image/png','image/webp')
  or p_file_size is null or p_file_size<1 or p_file_size>5242880 then
  raise exception 'Invalid product image metadata';
 end if;
 update public.products set image_url=p_public_url,updated_at=now()
 where id=v_session.product_id and shop_id=v_session.shop_id
 returning name into v_product_name;
 if not found then return jsonb_build_object('success',false,'reason','product_not_found'); end if;
 update private.whatsapp_product_image_sessions set status='uploaded',storage_path=p_storage_path,uploaded_at=now()
 where id=v_session.id;
 insert into private.whatsapp_command_audit(shop_id,actor_user_id,sender_hash,request_id,action_type,result,target_id,metadata)
 values(v_session.shop_id,v_user_id,p_sender_hash,gen_random_uuid(),'product_image_upload','success',v_session.product_id,
  jsonb_build_object('content_type',p_content_type,'file_size',p_file_size));
 return jsonb_build_object('success',true,'product_name',v_product_name);
end; $$;
