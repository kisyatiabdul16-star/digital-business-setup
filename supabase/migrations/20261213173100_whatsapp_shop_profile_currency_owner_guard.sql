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
 if p_field='currency' and v_role<>'owner' then raise exception 'Only shop owner can change currency'; end if;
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
