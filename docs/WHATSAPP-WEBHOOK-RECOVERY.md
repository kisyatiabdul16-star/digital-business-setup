# KhanWHSP webhook recovery

## Read-only recovery queue

Trusted server-side operators can inspect the queue with:

```sql
select public.whatsapp_webhook_recovery_snapshot();
```

The service-role-only RPC returns aggregate counts and up to all currently failed/stale event summaries, with provider message IDs replaced by short SHA-256 references. It does not return sender hashes, phone numbers, tokens, or payload content.

## Classification

- `received`: accepted for processing.
- `stale_received_count`: received for more than five minutes.
- `failed`: processing failed.
- `dead_letter_count`: failed after five or more attempts.
- `retry_eligible_count`: failed before the five-attempt ceiling.

## Replay safety limitation

The webhook event table stores a payload hash; the original provider payload is not retained. Consequently, this release deliberately does not replay events or reset their state. Replaying without the original verified payload risks losing message context, creating duplicate orders, or accepting forged data.

A future replay feature must first introduce encrypted, short-retention payload storage with strict service-role access, signature-verification provenance, sender/receiver binding, provider-message idempotency, and audited operator approval. No replay should be enabled before those controls are implemented and tested.

## Current production snapshot

The production project currently reports zero webhook events, zero failed events, zero stale events and zero dead-letter events. This reflects an unconnected WABA and no real WhatsApp webhook traffic, not a successful live delivery test.
