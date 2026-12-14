revoke select on table public.shops from anon;
grant select (id, shop_name, slug, description, phone_whatsapp, address, logo_url, currency, status)
  on table public.shops to anon;
drop policy if exists "Public catalog can view active shops" on public.shops;
create policy "Public catalog can view active shops"
  on public.shops
  for select
  to anon
  using (status = 'active');
alter view public.public_shop_catalog set (security_invoker = true);
revoke execute on function public.create_public_order(uuid,text,text,text,jsonb,uuid) from authenticated;
create index if not exists order_items_product_id_idx on public.order_items(product_id);
