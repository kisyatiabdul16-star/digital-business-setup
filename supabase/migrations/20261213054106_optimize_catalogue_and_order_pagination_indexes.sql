create index products_shop_created_id_idx
  on public.products (shop_id, created_at desc, id desc);

create index products_shop_category_idx
  on public.products (shop_id, category_id);

drop index if exists public.products_shop_id_idx;
drop index if exists public.products_category_id_idx;
drop index if exists public.shops_owner_id_idx;
drop index if exists public.orders_shop_id_created_idx;

create index orders_shop_created_id_idx
  on public.orders (shop_id, created_at desc, id desc);
