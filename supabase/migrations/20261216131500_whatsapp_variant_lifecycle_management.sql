-- WhatsApp-native product variant lifecycle management.
create or replace function public.whatsapp_manager_variant_save(
  p_sender_hash text,p_product_name text,p_existing_variant_name text,
  p_variant_name text,p_attributes jsonb default '{}'::jsonb,
  p_sku text default null,p_price_override numeric default null
) returns jsonb language plpgsql security definer set search_path=''
as $function$
declare v_shop_id uuid; v_product_id uuid; v_product_label text; v_role text; v_variant_id uuid; v_created boolean:=false;
begin
  if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
     or length(btrim(coalesce(p_product_name,''))) not between 1 and 150
     or length(btrim(coalesce(p_variant_name,''))) not between 1 and 120
     or (p_existing_variant_name is not null and length(btrim(p_existing_variant_name)) not between 1 and 120)
     or p_attributes is null or jsonb_typeof(p_attributes)<>'object'
     or (p_sku is not null and length(btrim(p_sku)) not between 1 and 80)
     or (p_price_override is not null and p_price_override<=0) then raise exception 'Invalid variant details'; end if;
  select c.shop_id,c.operator_role into v_shop_id,v_role from public.whatsapp_manager_context(p_sender_hash) c;
  if v_shop_id is null or v_role not in ('owner','manager') then raise exception 'Active owner or manager required'; end if;
  select p.id,p.name into v_product_id,v_product_label from public.products p
  where p.shop_id=v_shop_id and lower(btrim(p.name))=lower(btrim(p_product_name))
  order by p.id limit 1 for update;
  if v_product_id is null then raise exception 'Product not found in this shop'; end if;
  if p_existing_variant_name is not null then
    select v.id into v_variant_id from private.product_variants v
    where v.shop_id=v_shop_id and v.product_id=v_product_id
      and lower(btrim(v.name))=lower(btrim(p_existing_variant_name)) limit 1;
    if v_variant_id is null then raise exception 'Existing variant not found'; end if;
  end if;
  if exists(select 1 from private.product_variants v
    where v.shop_id=v_shop_id and v.product_id=v_product_id
      and lower(btrim(v.name))=lower(btrim(p_variant_name))
      and (v_variant_id is null or v.id<>v_variant_id)) then
    raise exception 'A variant with that name already exists';
  end if;
  if v_variant_id is null then
    insert into private.product_variants(shop_id,product_id,sku,name,attributes,price_override)
    values(v_shop_id,v_product_id,nullif(btrim(p_sku),''),btrim(p_variant_name),p_attributes,p_price_override)
    returning id into v_variant_id; v_created:=true;
  else
    update private.product_variants set sku=nullif(btrim(p_sku),''),name=btrim(p_variant_name),
      attributes=p_attributes,price_override=p_price_override,updated_at=now()
    where id=v_variant_id and shop_id=v_shop_id and product_id=v_product_id;
  end if;
  return jsonb_build_object('success',true,'created',v_created,'product_name',v_product_label,
    'variant_id',v_variant_id,'variant_name',p_variant_name);
end; $function$;

create or replace function public.whatsapp_manager_variant_set_active(
  p_sender_hash text,p_product_name text,p_variant_name text,p_is_active boolean
) returns jsonb language plpgsql security definer set search_path=''
as $function$
declare v_shop_id uuid; v_role text; v_product_id uuid; v_variant_id uuid;
begin
  if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
     or length(btrim(coalesce(p_product_name,''))) not between 1 and 150
     or length(btrim(coalesce(p_variant_name,''))) not between 1 and 120
     or p_is_active is null then raise exception 'Invalid variant status request'; end if;
  select c.shop_id,c.operator_role into v_shop_id,v_role from public.whatsapp_manager_context(p_sender_hash) c;
  if v_shop_id is null or v_role not in ('owner','manager') then raise exception 'Active owner or manager required'; end if;
  select p.id into v_product_id from public.products p
  where p.shop_id=v_shop_id and lower(btrim(p.name))=lower(btrim(p_product_name))
  order by p.id limit 1 for update;
  if v_product_id is null then raise exception 'Product not found in this shop'; end if;
  update private.product_variants v set is_active=p_is_active,updated_at=now()
  where v.shop_id=v_shop_id and v.product_id=v_product_id
    and lower(btrim(v.name))=lower(btrim(p_variant_name)) returning v.id into v_variant_id;
  if v_variant_id is null then raise exception 'Variant not found'; end if;
  return jsonb_build_object('success',true,'variant_id',v_variant_id,'product_name',p_product_name,
    'variant_name',p_variant_name,'is_active',p_is_active);
end; $function$;

create or replace function public.whatsapp_manager_variant_list(p_sender_hash text,p_product_name text)
returns jsonb language plpgsql security definer set search_path=''
as $function$
declare v_shop_id uuid; v_role text; v_product_id uuid; v_result jsonb;
begin
  if p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
     or length(btrim(coalesce(p_product_name,''))) not between 1 and 150 then raise exception 'Invalid variant list request'; end if;
  select c.shop_id,c.operator_role into v_shop_id,v_role from public.whatsapp_manager_context(p_sender_hash) c;
  if v_shop_id is null or v_role not in ('owner','manager','staff') then raise exception 'Active operator required'; end if;
  select p.id into v_product_id from public.products p
  where p.shop_id=v_shop_id and lower(btrim(p.name))=lower(btrim(p_product_name))
  order by p.id limit 1;
  if v_product_id is null then raise exception 'Product not found in this shop'; end if;
  select coalesce(jsonb_agg(jsonb_build_object('name',v.name,'sku',v.sku,'attributes',v.attributes,
    'price_override',v.price_override,'is_active',v.is_active) order by v.created_at,v.id),'[]'::jsonb)
  into v_result from private.product_variants v where v.shop_id=v_shop_id and v.product_id=v_product_id;
  return jsonb_build_object('product_name',p_product_name,'variants',v_result);
end; $function$;

revoke all on function public.whatsapp_manager_variant_save(text,text,text,text,jsonb,text,numeric) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_variant_set_active(text,text,text,boolean) from public,anon,authenticated;
revoke all on function public.whatsapp_manager_variant_list(text,text) from public,anon,authenticated;
grant execute on function public.whatsapp_manager_variant_save(text,text,text,text,jsonb,text,numeric) to service_role;
grant execute on function public.whatsapp_manager_variant_set_active(text,text,text,boolean) to service_role;
grant execute on function public.whatsapp_manager_variant_list(text,text) to service_role;
