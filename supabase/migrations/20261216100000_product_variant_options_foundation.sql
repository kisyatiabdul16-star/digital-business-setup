-- Khan Digital product option/variant definitions.
-- Stock remains owned by the parent product inventory until variant-aware
-- order reservation and movement flows are implemented in a later migration.
create table if not exists private.product_variants (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.shops(id) on delete cascade,
  product_id uuid not null references public.products(id) on delete cascade,
  sku text,
  name text not null,
  attributes jsonb not null default '{}'::jsonb,
  price_override numeric(14,2),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint product_variants_name_nonempty check (length(btrim(name)) between 1 and 120),
  constraint product_variants_attributes_object check (jsonb_typeof(attributes) = 'object'),
  constraint product_variants_price_positive check (price_override is null or price_override > 0),
  constraint product_variants_sku_nonempty check (sku is null or length(btrim(sku)) between 1 and 80)
);

create unique index if not exists product_variants_product_name_unique
  on private.product_variants(product_id, lower(name));
create unique index if not exists product_variants_shop_sku_unique
  on private.product_variants(shop_id, lower(sku)) where sku is not null;
create index if not exists product_variants_shop_product_active_idx
  on private.product_variants(shop_id, product_id, is_active);

alter table private.product_variants enable row level security;
revoke all on private.product_variants from public, anon, authenticated;
grant select, insert, update on private.product_variants to service_role;

create or replace function public.whatsapp_product_variants_list(p_product_id uuid)
returns table (id uuid, product_id uuid, sku text, name text, attributes jsonb, price_override numeric, is_active boolean)
language plpgsql security definer set search_path = ''
as $$
declare v_shop_id uuid;
begin
  if auth.uid() is null then raise exception 'authentication_required' using errcode = '42501'; end if;
  select p.shop_id into v_shop_id from public.products p join public.shops s on s.id=p.shop_id
  where p.id=p_product_id and s.owner_id=auth.uid() and s.status='active';
  if v_shop_id is null then raise exception 'product_not_found_or_access_denied' using errcode='42501'; end if;
  return query select v.id,v.product_id,v.sku,v.name,v.attributes,v.price_override,v.is_active
  from private.product_variants v where v.shop_id=v_shop_id and v.product_id=p_product_id
  order by v.created_at,v.id;
end; $$;

create or replace function public.whatsapp_product_variant_save(
 p_product_id uuid,p_variant_id uuid,p_name text,p_attributes jsonb default '{}'::jsonb,
 p_sku text default null,p_price_override numeric default null
) returns uuid language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_variant_id uuid;
begin
 if auth.uid() is null then raise exception 'authentication_required' using errcode='42501'; end if;
 if p_name is null or length(btrim(p_name)) not between 1 and 120 then raise exception 'invalid_variant_name' using errcode='22023'; end if;
 if p_attributes is null or jsonb_typeof(p_attributes)<>'object' then raise exception 'variant_attributes_must_be_object' using errcode='22023'; end if;
 if p_price_override is not null and p_price_override<=0 then raise exception 'invalid_variant_price' using errcode='22023'; end if;
 if p_sku is not null and length(btrim(p_sku)) not between 1 and 80 then raise exception 'invalid_variant_sku' using errcode='22023'; end if;
 select p.shop_id into v_shop_id from public.products p join public.shops s on s.id=p.shop_id
 where p.id=p_product_id and s.owner_id=auth.uid() and s.status='active' for update of p;
 if v_shop_id is null then raise exception 'product_not_found_or_access_denied' using errcode='42501'; end if;
 if p_variant_id is null then
  insert into private.product_variants(shop_id,product_id,sku,name,attributes,price_override)
  values(v_shop_id,p_product_id,nullif(btrim(p_sku),''),btrim(p_name),p_attributes,p_price_override) returning id into v_variant_id;
 else
  update private.product_variants set sku=nullif(btrim(p_sku),''),name=btrim(p_name),attributes=p_attributes,
  price_override=p_price_override,updated_at=now()
  where id=p_variant_id and shop_id=v_shop_id and product_id=p_product_id returning id into v_variant_id;
  if v_variant_id is null then raise exception 'variant_not_found_or_access_denied' using errcode='42501'; end if;
 end if;
 return v_variant_id;
end; $$;

create or replace function public.whatsapp_product_variant_set_active(p_product_id uuid,p_variant_id uuid,p_is_active boolean)
returns boolean language plpgsql security definer set search_path=''
as $$
declare v_shop_id uuid; v_updated integer;
begin
 if auth.uid() is null then raise exception 'authentication_required' using errcode='42501'; end if;
 select p.shop_id into v_shop_id from public.products p join public.shops s on s.id=p.shop_id
 where p.id=p_product_id and s.owner_id=auth.uid() and s.status='active';
 if v_shop_id is null then raise exception 'product_not_found_or_access_denied' using errcode='42501'; end if;
 update private.product_variants set is_active=p_is_active,updated_at=now()
 where id=p_variant_id and product_id=p_product_id and shop_id=v_shop_id;
 get diagnostics v_updated=row_count; return v_updated=1;
end; $$;

revoke all on function public.whatsapp_product_variants_list(uuid) from public,anon;
revoke all on function public.whatsapp_product_variant_save(uuid,uuid,text,jsonb,text,numeric) from public,anon;
revoke all on function public.whatsapp_product_variant_set_active(uuid,uuid,boolean) from public,anon;
grant execute on function public.whatsapp_product_variants_list(uuid) to authenticated,service_role;
grant execute on function public.whatsapp_product_variant_save(uuid,uuid,text,jsonb,text,numeric) to authenticated,service_role;
grant execute on function public.whatsapp_product_variant_set_active(uuid,uuid,boolean) to authenticated,service_role;
