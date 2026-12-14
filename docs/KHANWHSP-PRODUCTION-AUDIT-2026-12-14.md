# KhanWHSP Production Audit — 2026-12-14

Scope: `kisyatiabdul16-star/digital-business-setup` and Supabase project `mrtfagryspzupulbutra` only. This audit does not cover or reuse credentials from Khan Market / Khan E-Commerce & Ecosystem.

## Executive result

The database and application foundation has substantial automated coverage, but KhanWHSP is **not production-launch ready**. The remaining blockers are external onboarding and live operations, not permission to fabricate provider credentials or mark test orders paid.

## Verified positive controls

- All recorded database migrations through `20261214071950_whatsapp_full_refund_ledger_and_callback_validation` are present in the project migration history.
- Five base tables exist in the exposed `public` schema; all five have RLS enabled. No public base table without RLS was found.
- All 52 listed `private` tables have RLS enabled. The `private` schema has no USAGE privilege for `anon`, `authenticated`, or `service_role`, so private functions are not directly exposed through the Data API.
- Public policies inspected are shop-owner scoped for private shop/order/product operations; public reads are limited to active shops, available products, and active-shop categories.
- Product image storage bucket is public-read by design, limited to 5 MiB and JPEG/PNG/WebP. Upload/update/delete policies scope objects to the authenticated shop owner via the shop folder.
- The public `seller_update_order_status` SECURITY DEFINER function was inspected. It uses an empty search_path, requires `auth.uid()`, scopes the order to the authenticated shop owner, validates allowed status transitions, and blocks completion unless payment_status is `paid`. Supabase flags it because authenticated users can call a SECURITY DEFINER RPC; this is an intentional, owner-checked application RPC and should remain under review rather than being blindly revoked.
- Supabase security, performance, and health issue checks completed. No performance or health warnings were returned. Security warnings: leaked-password protection disabled; the owner-checked seller status RPC above.
- GitHub Actions quality run #682 completed successfully, including HTML/JavaScript checks and the WhatsApp payment, refund, inventory, delivery, notification, procurement, and other source-contract checks.

## Runtime state observed

- Active Edge Functions: `whatsapp-webhook` v67, `whatsapp-link` v2, `whatsapp-platform` v4, `public-order` v2, `whatsapp-notification-worker` v4, `whatsapp-catalog-sync` v2, and `whatsapp-notification-status` v2.
- `pg_cron` 1.6.4 is installed. The only active cron job found is public-order rate-limit cleanup. `pg_net` is not installed; the notification worker has no active scheduled invocation.
- WhatsApp shop connections: 0. Catalog sync queue rows: 0.
- Payment intents: 0; payment events: 0; refund ledger rows: 0; notification outbox rows: 0; WhatsApp webhook event rows: 0.
- Two existing sample orders remain: one `cancelled/unpaid` and one historical `completed/unpaid`. The latter is a legacy/test exception and must be reviewed; do not silently rewrite financial/order history.
- No AzamPay callback Edge Function exists. AzamPay is intentionally disabled until AzamPay supplies the official Tanzania API contract and KhanWHSP-specific sandbox credentials.

## Remaining release blockers

1. Enable Supabase Auth leaked-password protection in the project Auth security settings.
2. Complete Meta Business/WABA onboarding, connect a real WhatsApp Business number, approve required message templates, and run signed webhook + inbound/outbound live tests.
3. Configure the notification worker's required secrets securely in this Supabase project, install/enable the supported HTTP scheduling mechanism, and add a monitored schedule only after a real WABA connection is available.
4. Obtain AzamPay's official Tanzania authentication, checkout, callback signature, transaction inquiry, refund/disbursement contract and KhanWHSP-specific sandbox credentials. Implement only against that contract, then pass sandbox success/failure/replay/refund tests.
5. Investigate the historical completed/unpaid sample order and document its disposition without falsifying payment history.
6. Run full live acceptance tests across merchant onboarding, catalogue sync, customer checkout, payment confirmation, COD, inventory reservation/release, fulfilment, customer notifications, refund, and reconciliation.
7. Review the remaining informational database lints (private tables with RLS but no direct policies and unused indexes) in context. Do not add permissive policies or drop indexes solely to silence lints.

## Release decision

**Not ready for public production launch yet.** Core database guards and source-level CI checks are in place, but there are no connected WhatsApp shops, no live payment transactions, no notification delivery schedule, and no verified AzamPay sandbox integration. Keep digital payments and outbound automation disabled until the relevant release gates pass.
