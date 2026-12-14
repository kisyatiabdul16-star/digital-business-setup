# KhanWHSP notification automation readiness

## Current implementation state

The notification worker is deployed as a private server-side Edge Function. The database scheduler readiness check is available through:

```sql
select public.whatsapp_notification_scheduler_snapshot();
```

The RPC is read-only and executable only by `service_role`. It returns booleans and the configured schedule metadata only; it never returns secret values, customer details, phone numbers or access tokens.

It checks:
- `pg_cron` availability;
- `pg_net` availability;
- presence of the project URL and worker secret in Supabase Vault;
- whether the named `khanwhsp-notification-worker` schedule exists and is active.

## Important safety gate

At the time of this release, the project has `pg_cron` enabled, but `pg_net` is not enabled, Vault contains no scheduler secrets, and no notification schedule exists. Therefore the scheduler correctly reports `scheduler_ready = false`. No schedule was created and no automatic WhatsApp messages are being sent.

Do not create the cron job until all of the following are true:
1. Supabase Edge Function secrets are configured securely: `WHATSAPP_NOTIFICATION_WORKER_SECRET`, `WHATSAPP_SENDER_HASH_SECRET`, and the service-role credential required by the worker.
2. A strong matching worker secret is stored in Supabase Vault under `whatsapp_notification_worker_secret`; only its presence is checked by the readiness RPC.
3. The project URL is stored in Vault under `project_url`.
4. `pg_net` is enabled and a test HTTP request to a non-sending health path has been verified.
5. The active WABA, customer opt-in, approved template and per-shop template configuration are all verified before real message delivery.

When the schedule is eventually enabled, invoke the worker with the private `x-whatsapp-worker-secret` header and a small bounded batch. Never put the secret in SQL source, GitHub, browser code, job names, logs or chat. Do not use a publishable key as a substitute for the worker secret.

The worker already enforces customer opt-in and approved-template eligibility. Ambiguous send outcomes must remain in manual review; never blindly retry them because Meta may already have accepted the original message.

## Supabase platform reference

Supabase documents scheduling Edge Functions with `pg_cron` + `pg_net` and recommends storing credentials in Vault: https://supabase.com/docs/guides/functions/schedule-functions
