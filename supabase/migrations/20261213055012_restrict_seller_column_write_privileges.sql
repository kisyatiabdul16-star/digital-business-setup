revoke insert, update on table public.shops from authenticated;
grant insert (owner_id, shop_name, slug, description, phone_whatsapp, address, logo_url, currency, updated_at)
  on table public.shops to authenticated;
grant update (shop_name, description, phone_whatsapp, address, logo_url, currency, updated_at)
  on table public.shops to authenticated;

revoke insert, update on table public.products from authenticated;
grant insert (shop_id, name, description, price, image_url, updated_at)
  on table public.products to authenticated;
grant update (name, description, price, image_url, is_available, updated_at)
  on table public.products to authenticated;

revoke insert, update on table public.shop_categories from authenticated;
grant insert (shop_id, name)
  on table public.shop_categories to authenticated;
grant update (name)
  on table public.shop_categories to authenticated;
