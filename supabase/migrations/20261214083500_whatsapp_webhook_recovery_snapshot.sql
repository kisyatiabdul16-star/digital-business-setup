-- Read-only webhook recovery queue. Payloads are intentionally not retained.
create or replace function public.whatsapp_webhook_recovery_snapshot()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
with events as (
  select
    count(*) filter (where processing_status='received')::integer as received_count,
    count(*) filter (where processing_status='received' and received_at < now() - interval '5 minutes')::integer as stale_received_count,
    count(*) filter (where processing_status='failed')::integer as failed_count,
    count(*) filter (where processing_status='failed' and attempt_count >= 5)::integer as dead_letter_count,
    count(*) filter (where processing_status='failed' and attempt_count < 5)::integer as retry_eligible_count,
    count(*) filter (where processing_status in ('processed','ignored'))::integer as completed_count,
    count(*) filter (where received_at >= now() - interval '24 hours')::integer as received_last_24h,
    coalesce(
      jsonb_agg(
        jsonb_build_object(
          'event_ref', left(encode(sha256(convert_to(provider_message_id,'UTF8')),'hex'),12),
          'message_type', message_type,
          'status', processing_status,
          'attempt_count', attempt_count,
          'error_code', error_code,
          'received_at', received_at,
          'age_seconds', greatest(0,extract(epoch from (now()-received_at))::integer)
        ) order by received_at asc
      ) filter (
        where processing_status='failed'
           or (processing_status='received' and received_at < now()-interval '5 minutes')
      ),
      '[]'::jsonb
    ) as exceptions
  from private.whatsapp_webhook_events
)
select jsonb_build_object(
  'generated_at', now(),
  'received_count', received_count,
  'stale_received_count', stale_received_count,
  'failed_count', failed_count,
  'dead_letter_count', dead_letter_count,
  'retry_eligible_count', retry_eligible_count,
  'completed_count', completed_count,
  'received_last_24h', received_last_24h,
  'exceptions', exceptions,
  'automatic_replay_enabled', false,
  'replay_block_reason', 'Original webhook payload is not retained; replay must wait for a separately validated secure payload store.',
  'safe_recovery_policy', 'Inspect event reference and error code; do not replay a provider event without its original verified payload and idempotency checks.'
)
from events;
$$;
revoke all on function public.whatsapp_webhook_recovery_snapshot() from public, anon, authenticated;
grant execute on function public.whatsapp_webhook_recovery_snapshot() to service_role;
