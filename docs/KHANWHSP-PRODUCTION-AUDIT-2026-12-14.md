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


## Follow-up verification — 2026-12-14 (live recheck)

The connected project and database were queried again after the initial report:
- Project remains `ACTIVE_HEALTHY`, PostgreSQL 17.12.
- The migration ledger includes the payment-intent idempotency/single-active-intent migration (`20261214070415`) and refund/callback-validation migration (`20261214071950`).
- Runtime counts remain: WhatsApp shop connections 0; catalog sync queue 0; payment intents 0; payment events 0; refund rows 0; notification outbox 0; webhook events 0; orders 2.
- Order status/payment summary remains one `cancelled/unpaid` and one `completed/unpaid`. The historical completed/unpaid record remains an exception for manual review; no financial history was changed.
- Active cron inventory contains only `dbs-public-order-rate-limit-cleanup` (hourly). There is still no notification-worker schedule.
- The current database privilege audit inspected 137 SECURITY DEFINER functions in the exposed `public` schema: 0 executable by `anon`, 1 executable by `authenticated` (the previously documented owner-checked `seller_update_order_status`), and 136 executable by `service_role`. All 137 have explicit empty `search_path` configuration. This is a positive privilege-boundary result; the authenticated seller RPC remains an intentional review item.
- Current Supabase issue checks completed for security, performance, and health. Findings remain: leaked-password protection warning (plan-gated per repository documentation), the intentional authenticated seller SECURITY DEFINER RPC warning, 52 informational private-schema RLS-without-policy notices, and 63 informational unused-index notices. Health checks returned no warnings.

## Updated interpretation

The core implementation and privilege boundaries are stronger than the live-integration status alone suggests. Build completeness for database, order, inventory, and delivery components can therefore be scored highly based on code and rollback-test evidence. However, live verification is still unproven because the project has no connected WABA, no real payment or notification events, and no full customer-to-merchant WhatsApp acceptance run. Do not equate empty runtime tables with broken code; they show that production-like external traffic has not yet exercised these paths.

No production data was changed during this follow-up audit.


## Corrective fix — WhatsApp catalogue sync origin

A source audit found that the deployed `whatsapp-catalog-sync` Edge Function had an incorrect GitHub Pages origin string (`kisyatiabd16-star.github.io`), which did not match the actual application origin (`kisyatiabdul16-star.github.io`). This would reject legitimate browser requests through its origin/CORS guard.

- Corrected the allowed origin to `https://kisyatiabdul16-star.github.io`.
- Deployed `whatsapp-catalog-sync` version 3 successfully.
- Updated the tracked source at `supabase/functions/whatsapp-catalog-sync/index.ts` on `main` (commit `9675d5ae2d5a0f2ba44db4fa479438867030adb0`).
- Retrieved the deployed function again and verified version 3 is ACTIVE and the corrected origin constant is present.
- This is a static/deployment verification only; a real browser-to-Meta catalogue sync still cannot be proven without a connected WABA and catalogue.

No customer, order, payment, or inventory records were changed by this fix.


## Follow-up verification — CI and runtime recheck (2026-12-14)

- GitHub Actions quality run #687 (run ID `49241325840`) completed with conclusion `success`. Its single quality job completed all 52 named checks successfully, including HTML/JavaScript, merchant/customer WhatsApp flows, payments/refunds, inventory, delivery, notifications, procurement, branch transfers, webhook leases/recovery, and operational-health source checks.
- This supersedes the earlier statement that run #687 was still in progress. The earlier reference to `whatsapp-catalog-sync` v2 is superseded by the corrective-fix section above: deployed version 3 is ACTIVE.
- Live `pg_cron` inventory was rechecked: the only active job is `dbs-public-order-rate-limit-cleanup` at `17 * * * *`. There is no scheduled notification-worker invocation.
- The actual private notification table is `private.whatsapp_customer_notification_outbox`; it currently has zero rows, so no live notification deliveries or retries have been exercised.
- Live order exception recheck found exactly one completed/unpaid order: reference `KM-20261212-D163A645`, total TZS 25,000, created 2026-12-12. There are two orders total: one completed/unpaid and one cancelled/unpaid. This record must remain unchanged until its test/business provenance is confirmed; do not mark it paid or rewrite its status during audit.

## Current release position

The automated repository quality gate is green. The production release remains blocked by external/live acceptance prerequisites: zero WABA shop connections, zero notification outbox events and no worker schedule, no real payment events/AzamPay sandbox, and the unresolved completed/unpaid sample order. No customer, order, payment, or inventory data was modified during this recheck.
