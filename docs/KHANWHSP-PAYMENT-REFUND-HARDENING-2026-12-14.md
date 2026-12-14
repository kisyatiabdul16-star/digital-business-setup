# KhanWHSP — Full refund callback hardening (14 December 2026)

Project: `kisyatiabdul16-star/digital-business-setup` / Supabase project `mrtfagryspzupulbutra`.

This work applies only to KhanWHSP. It does not reuse or alter credentials, databases, migrations or integrations from Khan Market / Khan E-Commerce & Ecosystem.

## Implemented

- Applied migration `20261214071950_whatsapp_full_refund_ledger_and_callback_validation`.
- Added private append-only refund ledger `private.order_payment_refunds`.
- A refund is accepted only for an already verified AzamPay payment with an order currently marked paid.
- The refund must be a full refund: amount and currency must exactly match the original payment intent. Partial refunds are intentionally not supported by this callback contract.
- A non-empty provider refund transaction ID is required; provider refund IDs are unique and each payment intent can have only one full refund.
- An identical refund callback replay is idempotently accepted. A changed amount, currency or refund ID on replay is rejected and audited.
- A successful refund updates the intent and order to refunded and records the refund amount/currency in the payment event ledger.
- Direct table access and callback RPC execution remain denied to anon/authenticated; service_role is the only granted executor.

## Verification

A rollback-only database test passed:
1. Verified a synthetic AzamPay payment for TZS 12,500.
2. Rejected a refund with the wrong amount.
3. Rejected a refund with the wrong currency.
4. Accepted one matching full refund.
5. Accepted an identical callback replay without creating a second refund row.
6. Rejected a replay using a different refund ID.
7. Confirmed the order became refunded and exactly one refund ledger row existed.

The transaction was rolled back. Live follow-up counts remain zero payment intents, zero refund rows and zero paid orders. No real payment or refund was made.

## Still blocked

- KhanWHSP still has no AzamPay merchant credentials, sandbox contract or live callback endpoint.
- Callback authentication/signature verification must be implemented from the official AzamPay contract; no request fields or signature scheme have been guessed.
- Partial refunds are not supported; they require a separately designed cumulative refund ledger and order/payment state model.
- Sandbox and production provider acceptance tests remain pending.
- No credentials from Khan Market / Khan E-Commerce & Ecosystem were copied or used.
