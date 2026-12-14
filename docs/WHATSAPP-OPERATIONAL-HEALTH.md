# KhanWHSP operational health

## Database snapshot

Run from a trusted server-side context using the service role:

```sql
select public.whatsapp_operational_health_snapshot();
```

This is a read-only, service-role-only RPC. It reports counts and readiness flags for shops, order lifecycle, webhook processing, WhatsApp connections, notification delivery, inventory, and the notification scheduler. It does not expose customer phone numbers, sender hashes, access tokens, or secret values. It does not send WhatsApp messages, mutate queues, or retry work.

## Operational signals

- Webhook failures and received events older than five minutes are surfaced separately.
- Active WhatsApp connections with approved order-update templates are counted separately from other connection states.
- Expired active connection tokens are flagged.
- Notification claims older than five minutes are flagged only when sending has not started.
- A notification with a send-start marker but no terminal outcome is surfaced for manual review. It is never blindly resent.
- Scheduler readiness is included from `whatsapp_notification_scheduler_snapshot()`.

## Production gate

The current production project snapshot shows:
- One shop and two historical/test orders.
- Zero WhatsApp webhook events recorded.
- Zero active WABA connections.
- Zero notification outbox events.
- Zero inventory balance/movement rows.
- `pg_cron` is enabled, but `pg_net` and required Vault scheduler secrets are absent; no notification schedule is active.

Therefore the operational snapshot correctly reports WhatsApp live readiness as false. This is not a claim that real WhatsApp traffic or stock has been tested. Complete Meta onboarding, connect a real WABA, approve the exact template, configure secrets in Supabase Vault, enable `pg_net`, and run controlled end-to-end tests before activating scheduled delivery.

## Security note

Supabase's security advisor reports that `seller_update_order_status` is a SECURITY DEFINER function callable by authenticated users. Its implementation requires a signed-in user, selects the order only when its shop owner matches `auth.uid()`, and restricts allowed transitions. Anonymous execution is revoked. The current owner-scoped behavior is intentional; do not remove it without replacing it with an equivalent tested authorization boundary.
