
create table private.whatsapp_customer_language_preferences (
  phone_number_id text not null,
  sender_hash text not null,
  language text not null default 'sw' check (language in ('sw','en')),
  updated_at timestamptz not null default now(),
  primary key (phone_number_id, sender_hash),
  constraint whatsapp_customer_language_phone_check check (phone_number_id ~ '^[0-9]{5,30}$'),
  constraint whatsapp_customer_language_hash_check check (sender_hash ~ '^[0-9a-f]{64}$')
);

alter table private.whatsapp_customer_language_preferences enable row level security;
revoke all on private.whatsapp_customer_language_preferences from public, anon, authenticated;
grant select, insert, update on private.whatsapp_customer_language_preferences to service_role;
grant usage on schema private to service_role;

create or replace function private.whatsapp_set_customer_language(
  p_phone_number_id text,
  p_sender_hash text,
  p_language text
) returns boolean
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_phone_number_id is null or p_phone_number_id !~ '^[0-9]{5,30}$'
     or p_sender_hash is null or p_sender_hash !~ '^[0-9a-f]{64}$'
     or p_language not in ('sw','en') then
    raise exception 'Invalid WhatsApp language preference input';
  end if;

  insert into private.whatsapp_customer_language_preferences
    (phone_number_id, sender_hash, language, updated_at)
  values
    (p_phone_number_id, p_sender_hash, p_language, now())
  on conflict (phone_number_id, sender_hash)
  do update set language = excluded.language, updated_at = now();

  return true;
end;
$$;

create or replace function private.whatsapp_get_customer_language(
  p_phone_number_id text,
  p_sender_hash text
) returns text
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(
    (select pref.language
     from private.whatsapp_customer_language_preferences pref
     where pref.phone_number_id = p_phone_number_id
       and pref.sender_hash = p_sender_hash),
    'sw'
  );
$$;

revoke all on function private.whatsapp_set_customer_language(text,text,text) from public, anon, authenticated;
revoke all on function private.whatsapp_get_customer_language(text,text) from public, anon, authenticated;
grant execute on function private.whatsapp_set_customer_language(text,text,text) to service_role;
grant execute on function private.whatsapp_get_customer_language(text,text) to service_role;

