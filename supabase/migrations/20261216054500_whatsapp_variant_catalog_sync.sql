create table if not exists private.whatsapp_catalog_variant_items (
  shop_id uuid not null references public.shops(id) on delete cascade,
  product_id uuid not null,
  variant_id uuid not null,
  catalog_id text not null,
  product_item_id text not null,
  retailer_id text not null,
  synced_hash text not null check (synced_hash ~ '^[0-9a-f]{64}$'),
  synced_at timestamptz not null default now(),
  primary key (shop_id,variant_id),
  unique (catalog_id,retailer_id),
  unique (product_item_id)
);
alter table private.whatsapp_catalog_variant_items enable row level security;
revoke all on private.whatsapp_catalog_variant_items from public,anon,authenticated;
grant select,insert,update,delete on private.whatsapp_catalog_variant_items to service_role;

CREATE OR REPLACE FUNCTION private.whatsapp_product_catalog_snapshot(p_shop_id uuid, p_product_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT pg_catalog.jsonb_build_object(
    'product_id',p.id,
    'name',p.name,
    'description',COALESCE(p.description,''),
    'price',p.price,
    'image_url',p.image_url,
    'is_available',(
      p.is_available
      AND (
        NOT COALESCE(ps.tracking_enabled,false)
        OR COALESCE(inv.available_quantity,0)>0
      )
    ),
    'category',COALESCE(sc.name,'General'),
    'currency',s.currency,
    'shop_slug',s.slug,
    'shop_name',s.shop_name,
    'variants',COALESCE((
      SELECT pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id',v.id,'name',v.name,'attributes',v.attributes,
          'price',COALESCE(v.price_override,p.price)
        ) ORDER BY v.created_at,v.id
      )
      FROM private.product_variants v
      WHERE v.shop_id=p.shop_id AND v.product_id=p.id AND v.is_active=true
    ),'[]'::jsonb)
  )
  FROM public.products p
  JOIN public.shops s ON s.id=p.shop_id
  LEFT JOIN public.shop_categories sc ON sc.id=p.category_id AND sc.shop_id=p.shop_id
  LEFT JOIN private.inventory_product_settings ps
    ON ps.shop_id=p.shop_id AND ps.product_id=p.id
  LEFT JOIN LATERAL (
    SELECT pg_catalog.sum(b.available)::bigint AS available_quantity
    FROM private.inventory_balances b
    JOIN private.inventory_locations l
      ON l.id=b.location_id AND l.shop_id=b.shop_id
    WHERE b.shop_id=p.shop_id
      AND b.product_id=p.id
      AND l.is_active=true
  ) inv ON true
  WHERE p.shop_id=p_shop_id AND p.id=p_product_id;
$function$
;

create or replace function private.queue_whatsapp_variant_catalog_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_shop_id uuid;
  v_product_id uuid;
begin
  if tg_op='DELETE' then
    v_shop_id:=old.shop_id;
    v_product_id:=old.product_id;
  else
    v_shop_id:=new.shop_id;
    v_product_id:=new.product_id;
  end if;
  perform private.queue_whatsapp_catalog_product(v_shop_id,v_product_id);
  return null;
end;
$function$;

drop trigger if exists product_variants_queue_whatsapp_catalog on private.product_variants;
create trigger product_variants_queue_whatsapp_catalog
after insert or update or delete on private.product_variants
for each row execute function private.queue_whatsapp_variant_catalog_change();
