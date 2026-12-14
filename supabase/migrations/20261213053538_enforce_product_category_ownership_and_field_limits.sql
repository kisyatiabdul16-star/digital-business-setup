alter table public.shop_categories
  add constraint shop_categories_shop_id_id_unique unique (shop_id, id);

alter table public.products
  drop constraint if exists products_category_id_fkey;

alter table public.products
  add constraint products_shop_category_same_shop_fkey
  foreign key (shop_id, category_id)
  references public.shop_categories (shop_id, id)
  on delete set null (category_id);

alter table public.products
  drop constraint if exists products_price_check;

alter table public.products
  add constraint products_price_valid_check
  check (
    price > 0
    and price <= 999999999999.99
    and price = round(price, 2)
  );

alter table public.products
  add constraint products_description_length_check
  check (description is null or char_length(description) <= 2000);

alter table public.shops
  add constraint shops_description_length_check
  check (description is null or char_length(description) <= 1000);

alter table public.shops
  add constraint shops_address_length_check
  check (address is null or char_length(address) <= 250);

alter table public.orders
  add constraint orders_customer_name_length_check
  check (char_length(btrim(customer_name)) between 2 and 100);

alter table public.orders
  add constraint orders_delivery_note_length_check
  check (delivery_note is null or char_length(delivery_note) <= 500);
