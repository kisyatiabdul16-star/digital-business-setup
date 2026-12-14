-- Read-only operational health snapshot for KhanWHSP.
-- Exposes counts and boolean readiness only; never returns customer PII or secrets.
create or replace function public.whatsapp_operational_health_snapshot()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
with
shop_stats as (
  select count(*)::integer as shop_count from public.shops
),
order_stats as (
  select
    count(*)::integer as total_orders,
    count(*) filter (where status = 'pending')::integer as pending_orders,
    count(*) filter (where status = 'confirmed')::integer as confirmed_orders,
    count(*) filter (where status = 'completed')::integer as completed_orders,
    count(*) filter (where status = 'cancelled')::integer as cancelled_orders
  from public.orders
),
webhook_stats as (
  select
    count(*) filter (where processing_status = 'failed')::integer as failed_events,
    count(*) filter (
      where processing_status = 'received'
        and received_at < now() - interval '5 minutes'
    )::integer as stale_received_events,
    count(*) filter (where received_at >= now() - interval '24 hours')::integer as received_last_24h
  from private.whatsapp_webhook_events
),
connection_stats as (
  select
    count(*) filter (where connection_status = 'active')::integer as active_connections,
    count(*) filter (where connection_status in ('pending','error','paused'))::integer as attention_connections,
    count(*) filter (
      where connection_status = 'active'
        and order_update_template_approved_at is not null
        and nullif(order_update_template_name,'') is not null
        and nullif(order_update_template_language,'') is not null
    )::integer as active_connections_with_approved_template,
    count(*) filter (
      where connection_status = 'active'
        and token_expires_at is not null
        and token_expires_at <= now()
    )::integer as expired_active_tokens
  from private.whatsapp_shop_connections
),
notification_stats as (
  select
    count(*) filter (where delivery_policy_state = 'awaiting_meta_template_or_service_window')::integer as awaiting_policy,
    count(*) filter (where delivery_policy_state = 'ready_for_policy_check')::integer as ready_for_policy_check,
    count(*) filter (where delivery_policy_state = 'sent')::integer as sent_total,
    count(*) filter (where delivery_policy_state = 'failed')::integer as failed_total,
    count(*) filter (where delivery_policy_state = 'suppressed')::integer as suppressed_total,
    count(*) filter (
      where claim_token is not null
        and claimed_at < now() - interval '5 minutes'
        and send_started_at is null
    )::integer as stale_claims,
    count(*) filter (
      where send_started_at is not null
        and sent_at is null
        and delivery_policy_state not in ('sent','failed','suppressed')
    )::integer as ambiguous_send_reviews
  from private.whatsapp_customer_notification_outbox
),
inventory_stats as (
  select
    (select count(*)::integer from private.inventory_balances) as balance_rows,
    (select count(*)::integer from private.inventory_movements) as movement_rows
),
scheduler as (
  select public.whatsapp_notification_scheduler_snapshot() as value
)
select jsonb_build_object(
  'generated_at', now(),
  'shops', (select to_jsonb(shop_stats) from shop_stats),
  'orders', (select to_jsonb(order_stats) from order_stats),
  'webhooks', (select to_jsonb(webhook_stats) from webhook_stats),
  'whatsapp_connections', (select to_jsonb(connection_stats) from connection_stats),
  'notifications', (select to_jsonb(notification_stats) from notification_stats),
  'inventory', (select to_jsonb(inventory_stats) from inventory_stats),
  'scheduler', scheduler.value,
  'health_flags', jsonb_build_object(
    'webhook_failures_present', (select failed_events > 0 from webhook_stats),
    'webhook_backlog_present', (select stale_received_events > 0 from webhook_stats),
    'expired_whatsapp_tokens_present', (select expired_active_tokens > 0 from connection_stats),
    'notification_manual_review_required', (select ambiguous_send_reviews > 0 from notification_stats),
    'notification_claim_recovery_needed', (select stale_claims > 0 from notification_stats),
    'whatsapp_live_ready',
      (select active_connections > 0 from connection_stats)
      and (select active_connections_with_approved_template > 0 from connection_stats)
  )
)
from scheduler;
$$;

revoke all on function public.whatsapp_operational_health_snapshot() from public, anon, authenticated;
grant execute on function public.whatsapp_operational_health_snapshot() to service_role;
