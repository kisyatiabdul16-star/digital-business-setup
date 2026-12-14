# KhanWHSP Production Audit — 2026-12-14

## Scope
This audit covers only the KhanWHSP application repository and its connected Supabase project:
- Repository: `kisyatiabdul16-star/digital-business-setup`, branch `main`
- Supabase project: `mrtfagryspzupulbutra`
- Public site: `https://kisyatiabdul16-star.github.io/digital-business-setup/`

## Executive result
The database and application foundation has substantial automated coverage, but KhanWHSP is **not production-launch ready**. External onboarding and live acceptance testing remain incomplete. No provider credentials or payment confirmations should be fabricated.

## Verified positive controls
- Supabase project is `ACTIVE_HEALTHY`, PostgreSQL 17.12.
- Five base tables exist in the exposed `public` schema; all five have RLS enabled. No public base table without RLS was found.
- All 52 listed `private` tables have RLS enabled. The `private` schema has no USAGE privilege for `anon`, `authenticated`, or `service_role`; the private tables are not directly exposed through the Data API.
- Public policies inspected are shop-owner scoped for private shop/order/product operations; public reads are limited to active shop catalogue information and available products.
- Product image storage bucket is public-read by design, limited to 5 MiB and JPEG/PNG/WebP. Upload/update/delete policies scope objects to the authenticated shop owner via the shop folder.
- The only SECURITY DEFINER function in the exposed `public` schema callable by `authenticated` is `seller_update_order_status(p_order_id uuid,p_new_status text)`. It uses an empty search_path, requires `auth.uid()`, scopes the order to the authenticated shop owner, validates status transitions, and blocks completion unless payment_status is `paid`. Supabase flags this because authenticated users can call a SECURITY DEFINER RPC; it is an intentional, owner-checked application RPC and remains a security-review item, not a reason to blindly revoke the seller workflow.
- Supabase security advisor findings: (a) 52 informational `rls_enabled_no_policy` lints on private tables, consistent with the private schema not being exposed and direct table policies intentionally absent; (b) the owner-checked seller status RPC warning; (c) leaked-password protection disabled.
- The repository README states the connected Supabase organization is on the Free plan and leaked-password protection is plan-gated. Therefore this feature cannot currently be enabled on this project; it is not a code defect. Keep the minimum password length at 8+, email confirmation enabled, and require strong passwords; reconsider the control if the plan changes.
- Supabase performance advisor returned unused-index informational findings (63); do not drop indexes without query/workload review. Health advisor returned no warnings.
- GitHub Actions quality run #682 completed successfully, including HTML/JavaScript checks and WhatsApp payment, refund, inventory, delivery, notification, procurement and other source-contract checks.

## Runtime state observed
- Active Edge Functions: `whatsapp-webhook` v67, `whatsapp-link` v2, `whatsapp-platform` v4, `public-order` v2, `whatsapp-notification-worker` v4, `whatsapp-catalog-sync` v2, and `whatsapp-notification-status` v2.
- `pg_cron` 1.6.4 is installed. The only active cron job found is public-order rate-limit cleanup. `pg_net` is not installed; the notification worker has no active scheduled invocation.
- WhatsApp shop connections: 0. Catalog sync queue rows: 0.
- Payment intents: 0; payment events: 0; refund ledger rows: 0; notification outbox rows: 0; WhatsApp webhook event rows: 0.
- Two existing sample orders remain: one `cancelled/unpaid` and one historical `completed/unpaid`. The latter is a legacy/test exception and must be reviewed; do not silently rewrite financial/order history.
- No AzamPay callback Edge Function exists. AzamPay is intentionally disabled until AzamPay supplies the official Tanzania API contract and KhanWHSP-specific sandbox credentials.
- Repository documentation explicitly states that the Meta developer app, App Secret, Embedded Signup configuration, business verification, App Review permissions, central assistant number and merchant WABA/catalog credentials have not been configured. No real WABA/catalogue has passed end-to-end testing.
- Repository documentation also identifies remaining product scope: published WhatsApp Flows/encrypted exchange endpoint, native WhatsApp-only seller onboarding, automated courier matching/GPS/proof-of-delivery/payout settlement, approved-template outbound notifications, returns/refunds workflow, supplier purchasing/expenses/payroll/tax accounting/multi-warehouse procurement, subscription billing and native mobile apps. These are not to be represented as completed.

## Remaining release blockers
1. Complete Meta developer/business onboarding, required App Review, connect a real WhatsApp Business number, approve required message templates, and run signed webhook plus inbound/outbound live tests.
2. Configure the notification worker's required secrets securely in Supabase, install/enable a supported HTTP scheduling mechanism, and add a monitored schedule only after a real WABA connection is available.
3. Obtain AzamPay's official Tanzania authentication, checkout, callback signature, transaction inquiry, refund/disbursement contract and KhanWHSP-specific sandbox credentials. Implement only against that contract, then pass sandbox success/failure/replay/refund tests.
4. Investigate the historical completed/unpaid sample order and document its disposition without falsifying payment history.
5. Run full live acceptance tests across merchant onboarding, catalogue sync, customer checkout, payment confirmation, COD, inventory reservation/release, fulfilment, customer notifications, refunds and reconciliation.
6. Review 63 unused-index lints against real query plans and workloads; retain indexes that support expected production queries.
7. Complete operational readiness: backup/restore verification, SMTP and Auth redirect/confirmation tests, CAPTCHA/WAF decision, privacy contact and data-retention policy, monitoring/alerting, and a tested incident/recovery procedure.

## Release decision
**Not ready for public production launch yet.** Core database guards and source-level CI checks are in place, but there are no connected WhatsApp shops, no live payment transactions, no notification delivery schedule, and no verified AzamPay sandbox integration. Keep payment checkout and outbound automation disabled until their relevant release gates pass.
