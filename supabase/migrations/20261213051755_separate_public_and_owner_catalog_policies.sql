drop policy if exists "Public can view available products" on public.products;
create policy "Public can view available products"
  on public.products
  for select
  to anon
  using (
    is_available = true
    and exists (
      select 1 from public.shops s
      where s.id = products.shop_id
        and s.status = 'active'
    )
  );
drop policy if exists "Public can view active shop categories" on public.shop_categories;
create policy "Public can view active shop categories"
  on public.shop_categories
  for select
  to anon
  using (
    exists (
      select 1 from public.shops s
      where s.id = shop_categories.shop_id
        and s.status = 'active'
    )
  );
grant select on table public.shop_categories to anon;
grant select, insert, update, delete on table public.shop_categories to authenticated;
