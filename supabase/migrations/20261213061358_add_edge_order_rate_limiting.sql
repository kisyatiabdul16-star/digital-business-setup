create schema if not exists private;
revoke all on schema private from public, anon, authenticated, service_role;

create table if not exists private.public_order_rate_limits (
  shop_id uuid not null,
  ip_hash text not null check (ip_hash ~ '^[0-9a-f]{64}$'),
  window_seconds integer not null check (window_seconds in (600, 86400)),
  window_start timestamptz not null,
  request_count integer not null check (request_count > 0),
  primary key (shop_id, ip_hash, window_seconds, window_start)
);

alter table private.public_order_rate_limits enable row level security;
revoke all on table private.public_order_rate_limits from public, anon, authenticated, service_role;
create index if not exists public_order_rate_limits_window_start_idx
  on private.public_order_rate_limits (window_start);

create or replace function public.consume_public_order_rate_limit(
  p_shop_id uuid,
  p_ip_hash text
)
returns table (
  allowed boolean,
  retry_after_seconds integer,
  short_window_count integer,
  daily_window_count integer
)
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_now timestamptz := clock_timestamp();
  v_short_start timestamptz;
  v_daily_start timestamptz;
  v_short_count integer;
  v_daily_count integer;
  v_retry integer := 0;
begin
  if p_shop_id is null
     or p_ip_hash is null
     or p_ip_hash !~ '^[0-9a-f]{64}$' then
    raise exception 'Invalid rate-limit request';
  end if;

  v_short_start := to_timestamp(floor(extract(epoch from v_now) / 600) * 600);
  v_daily_start := to_timestamp(floor(extract(epoch from v_now) / 86400) * 86400);

  delete from private.public_order_rate_limits
  where window_start < v_now - interval '2 days';

  insert into private.public_order_rate_limits
    (shop_id, ip_hash, window_seconds, window_start, request_count)
  values (p_shop_id, p_ip_hash, 600, v_short_start, 1)
  on conflict (shop_id, ip_hash, window_seconds, window_start)
  do update set request_count = private.public_order_rate_limits.request_count + 1
  returning request_count into v_short_count;

  insert into private.public_order_rate_limits
    (shop_id, ip_hash, window_seconds, window_start, request_count)
  values (p_shop_id, p_ip_hash, 86400, v_daily_start, 1)
  on conflict (shop_id, ip_hash, window_seconds, window_start)
  do update set request_count = private.public_order_rate_limits.request_count + 1
  returning request_count into v_daily_count;

  if v_short_count > 10 then
    v_retry := greatest(v_retry,
      ceil(extract(epoch from (v_short_start + interval '10 minutes' - v_now)))::integer);
  end if;

  if v_daily_count > 60 then
    v_retry := greatest(v_retry,
      ceil(extract(epoch from (v_daily_start + interval '1 day' - v_now)))::integer);
  end if;

  return query select
    (v_short_count <= 10 and v_daily_count <= 60),
    greatest(v_retry, 0),
    v_short_count,
    v_daily_count;
end;
$function$;

revoke all on function public.consume_public_order_rate_limit(uuid, text) from public, anon, authenticated;
grant execute on function public.consume_public_order_rate_limit(uuid, text) to service_role;

revoke all on function public.create_public_order(uuid, text, text, text, jsonb, uuid)
  from public, anon, authenticated;
grant execute on function public.create_public_order(uuid, text, text, text, jsonb, uuid)
  to service_role;
