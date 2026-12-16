CREATE OR REPLACE FUNCTION private.whatsapp_product_catalog_snapshot(p_shop_id uuid, p_product_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select pg_catalog.jsonb_build_object(
    'product_id',p.id,
    'name',p.name,
    'description',coalesce(p.description,''),
    'price',p.price,
    'image_url',p.image_url,
    'is_available',(
      p.is_available
      and (
        exists (
          select 1 from private.product_variants av
          where av.shop_id=p.shop_id and av.product_id=p.id and av.is_active=true
        )
        or not coalesce(ps.tracking_enabled,false)
        or coalesce(inv.available_quantity,0)>0
      )
    ),
    'category',coalesce(sc.name,'General'),
    'currency',s.currency,
    'shop_slug',s.slug,
    'shop_name',s.shop_name,
    'variants',coalesce((
      select pg_catalog.jsonb_agg(
        pg_catalog.jsonb_build_object(
          'id',v.id,
          'name',v.name,
          'attributes',v.attributes,
          'price',coalesce(v.price_override,p.price),
          'stock_tracked',coalesce(ps.tracking_enabled,false),
          'available_stock',coalesce(variant_inv.available_quantity,0)
        ) order by v.created_at,v.id
      )
      from private.product_variants v
      left join lateral (
        select pg_catalog.sum(b.available)::bigint as available_quantity
        from private.inventory_variant_balances b
        join private.inventory_locations l
          on l.id=b.location_id and l.shop_id=b.shop_id
        where b.shop_id=v.shop_id and b.product_id=v.product_id
          and b.variant_id=v.id and l.is_active=true
      ) variant_inv on true
      where v.shop_id=p.shop_id and v.product_id=p.id and v.is_active=true
    ),'[]'::jsonb)
  )
  from public.products p
  join public.shops s on s.id=p.shop_id
  left join public.shop_categories sc on sc.id=p.category_id and sc.shop_id=p.shop_id
  left join private.inventory_product_settings ps
    on ps.shop_id=p.shop_id and ps.product_id=p.id
  left join lateral (
    select pg_catalog.sum(b.available)::bigint as available_quantity
    from private.inventory_balances b
    join private.inventory_locations l on l.id=b.location_id and l.shop_id=b.shop_id
    where b.shop_id=p.shop_id and b.product_id=p.id and l.is_active=true
  ) inv on true
  where p.shop_id=p_shop_id and p.id=p_product_id;
$function$
;
