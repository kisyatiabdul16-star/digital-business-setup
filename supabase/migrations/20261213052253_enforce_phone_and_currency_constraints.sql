alter table public.shops
  add constraint shops_phone_whatsapp_format_check
  check (phone_whatsapp ~ '^[0-9]{9,15}$');
alter table public.shops
  add constraint shops_currency_supported_check
  check (currency in ('TZS', 'USD'));
alter table public.orders
  add constraint orders_customer_phone_format_check
  check (
    char_length(btrim(customer_phone)) between 9 and 20
    and customer_phone ~ '^[+0-9() .-]{9,20}$'
    and char_length(pg_catalog.regexp_replace(customer_phone, '[^0-9]', '', 'g')) between 8 and 15
  );
alter table public.orders
  add constraint orders_currency_supported_check
  check (currency in ('TZS', 'USD'));
