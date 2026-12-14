# KhanWHSP — Master implementation status

Last reviewed: 14 December 2026.

This document distinguishes implemented code, database verification, live WhatsApp acceptance and external provider dependencies. "Implemented" does not mean a production WABA or payment provider has passed live testing.

## Product contract

KhanWHSP is the WhatsApp-first business operating system within Khan Digital. Customers browse and order in WhatsApp; merchants manage daily operations in WhatsApp. Web pages remain supporting surfaces for account creation and Meta connection setup until the WhatsApp-native onboarding path is complete.

## Implemented and deployed foundations

| Area | Current implementation |
|---|---|
| Customer commerce | Native WhatsApp catalogue message/cart order intake, server-calculated prices, availability checks and idempotent order creation |
| Customer follow-up | Delivery-location capture, recent order tracking and customer credit statement scoped to the sender and shop |
| Merchant commands | Interactive manager menu, summary, product list, order list, stock, order state changes and seven-day business report |
| Products | Add product, change price, hide/restore availability, product categories and WhatsApp image upload |
| Shop profile | Read/update shop name, description, public phone, address and currency with confirmation; currency is owner-only |
| Inventory | Location-aware balances, reservations, releases, movements and stock adjustments |
| Customer credit | Append-only credit ledger, debt creation against eligible unpaid orders, cash repayment recording and customer self-service |
| Delivery | Separate fulfillment lifecycle and append-only event ledger; manager changes require confirmation |
| Courier | Courier self-registration, assignment, acceptance, pickup, in-transit, delivered and failed states |
| Staff | Owner-issued manager/staff invitation codes bound to the invited WhatsApp sender; one-time acceptance and confirmed revocation |
| Payments | Payment intent ledger, amount/currency-bound verification, provider transaction uniqueness, idempotent callback handling, rejection of late callbacks and rejection of automatic verification for manual/COD payments |
| WhatsApp checkout Flow | Static Flow draft, expiring sender/shop/order-bound session tokens, one-time response persistence into the exact order, COD preference and post-checkout location request; webhook v83 deployed (14 December 2026). Sending requires a published Flow ID saved on that merchant's private WABA connection.
| Security | Private tables with RLS and direct API grants revoked; privileged RPCs execute only as service_role; shop and sender scoping |
| Operations | Rate limits, webhook signature verification, duplicate event handling, retry-safe catalog sync and CI contract checks |

## Verified in this implementation pass

- Supabase migrations for staff, shop profile, product availability, product photos, product categories, operator revocation confirmation, remaining foreign-key indexes and payment callback integrity were applied.
- Transactional SQL checks passed for staff invite creation, wrong-number rejection, single-use acceptance and revocation.
- Transactional SQL checks passed for shop-profile confirmation, product availability change, product category creation/assignment, product-image session creation and image metadata attachment.
- Payment integrity QA passed in rolled-back transactions: late callback against cancelled and completed orders was rejected; manual mobile-money verification was rejected; rejected callbacks were audited; duplicate provider transaction IDs were blocked.
- Payment QA transactions were rolled back; no payment intents or payment events remain from QA.
- Payment callback RPC is executable only by service_role; anon and authenticated execution are false.
- Supabase performance advisor currently reports no warning-level performance issues.
- New WhatsApp management RPCs are not executable by anon or authenticated; service_role is the only granted executor.
- GitHub DBS Quality Checks run #340 passed with the payment integrity contract check included.
- Historical checkout Flow draft checkpoint: the structural test was committed before its CI result was confirmed. This is superseded by the later quality-workflow checks recorded in the operational audit below.
- Historical webhook version 27 note is superseded: the current deployed WhatsApp webhook was verified ACTIVE at version 83 on 14 December 2026.
- Checkout Flow session, order-binding, per-WABA Flow-ID and separate order payment-preference migrations were applied. The three checkout RPCs are executable only by `service_role`; anon/authenticated execution is false. The private session table has RLS enabled and no direct API grants.

## Still incomplete / blocked by external setup

### Meta and WhatsApp
- No active merchant WABA connection is currently recorded.
- Meta App ID, App Secret and Embedded Signup Config ID must be configured in Supabase secrets.
- Meta Business Verification, Tech Provider review, App Review and required Advanced Access remain external approvals.
- The central Khan Digital WhatsApp number must be activated, subscribed to the webhook and tested.
- A controlled merchant must complete Embedded Signup and attach a Commerce Catalog before end-to-end acceptance can pass.
- The checkout Flow JSON draft exists at `whatsapp-flows/checkout-details.draft.json`; it collects name, delivery area/address/notes and payment preference, and warns against PIN/OTP submission.
- Private checkout sessions bind a random one-time flow token to shop, exact order, receiving WhatsApp number and sender hash; sessions expire after 20 minutes and a response can be applied only once. The webhook parses `nfm_reply`, validates fields and saves them to the exact order, including a separate checkout payment preference field; it then requests map location.
- The webhook sends the Flow only when the merchant-specific `checkout_flow_id` is configured on that private WABA connection. The Flow must first be created and published on that connected WABA. Mobile-money selection is recorded as a preference only; it does not initiate or verify payment while AzamPay is disabled. Cash-on-delivery is saved as the order payment method.
- WhatsApp Flows must be created/published on the WABA. Dynamic Flows additionally require a verified encrypted request/response endpoint, key provisioning and Meta Flow configuration. Flow publication cannot be completed without an active WABA and authorized Meta credentials.
- Native WhatsApp-only seller account/shop creation remains incomplete; current owner account/shop creation and Meta Embedded Signup still have transitional web steps.

### Payments
- Payment intent and provider verification foundations exist, with stricter callback integrity and replay protections now applied.
- AzamPay checkout is not enabled. Merchant credentials, the current Tanzania API contract and authenticated callback/signature details are required.
- The current database callback transition accepts automated verification only for the AzamPay provider identity; no live AzamPay callback endpoint or provider credentials are active yet.
- Cash received manually by a merchant is recorded as manual cash; customer claims or screenshots never mark an order as provider-paid.
- Live sandbox and production payment acceptance tests remain pending.

### Logistics and customer operations
- Courier dispatch is currently merchant-assigned; automatic matching by area, distance, capacity and price is not implemented.
- Live GPS tracking, courier proof-of-delivery media and courier payout settlement are not implemented.
- Automatic customer notifications outside the WhatsApp service window require approved templates and opt-in handling.
- Expense tracking, payroll, tax accounting, partial refunds and automated supplier replenishment remain future modules. Supplier purchase-order, receiving, supplier-claim and return-record workflows have foundational implementations; full refunds are ledgered only for previously verified AzamPay intents, and no live provider refund integration is active.

## Security findings still requiring attention

- Supabase Auth leaked-password protection is disabled. Enable it in the Supabase Dashboard under Authentication password security.
- Supabase flags `public.seller_update_order_status(uuid,text)` because it is a SECURITY DEFINER function callable by authenticated users. Its current body explicitly checks `auth.uid()`, locks the target order, verifies shop ownership and restricts allowed status transitions; anon execution is false. It is retained for the optional web order workflow and should remain under review rather than being blindly removed.
- Private schemas intentionally have RLS enabled with no direct API policies because direct table grants are revoked and narrow service-role RPCs provide access.

## Release rule

Do not label KhanWHSP production-ready until a real merchant WABA is connected and customer, merchant, courier and payment acceptance tests pass using real WhatsApp events and provider sandbox callbacks. Code deployment alone is not proof of a live working service.

### 2026-12-13 Meta connection preflight correction

- Fixed the `whatsapp-platform` Edge Function CORS allow-origin hostname to exactly match the deployed GitHub Pages origin: `https://kisyatiabdul16-star.github.io` (the previous value omitted `ul` from the account slug and did not match the actual page origin).
- Deployed `whatsapp-platform` version 4. The function remains `verify_jwt: false` because it performs its own Supabase bearer-token user authentication before processing actions.
- This correction removes a browser-origin mismatch; it does not configure Meta credentials, grant Meta permissions, or create a WABA connection. Those remain separate onboarding requirements.

## 2026-12-14 notification and loyalty release audit

- Notification worker hardening: the worker now counts a notification as sent only when the finish RPC returns an explicit successful result. A failed or unconfirmed finish is counted as failed; it is not reported as a successful delivery.
- Regression coverage for the finish-result contract was added to `scripts/check_whatsapp_notification_delivery_engine.mjs`.
- GitHub DBS Quality Checks run #636 passed on commit `ccba863cc937e3fed712c7c50f7bb1025702b98d`.
- The notification worker Edge Function v3 is deployed, but it is not scheduled. Do not enable recurring execution until the project URL, a dedicated worker authorization secret, secure secret storage and outbound invocation policy have been configured and reviewed.
- Loyalty points are reconciled idempotently when a customer requests their points statement. Automatic accrual at payment callback is not implemented. The webhook's customer HMAC uses `WHATSAPP_SENDER_HASH_SECRET`; no SQL trigger should attempt to reproduce this identity unless the same secret and canonicalization are securely provided to that execution path.
- The payment database transition remains restricted to `service_role` and accepts automatic verification only for the AzamPay provider identity. No live AzamPay callback Edge Function, provider credentials or sandbox acceptance test is active.
- No real WABA, WhatsApp message, payment, courier or notification acceptance test is implied by the code and CI results above.

## 2026-12-14 notification operations and security audit

- Live database scheduler snapshot reports `scheduler_ready=false`: pg_cron is enabled, but pg_net is not enabled; the project URL and dedicated worker authorization secret are absent; there are no notification jobs. The only active cron job is hourly public-order rate-limit cleanup. Notification delivery remains unscheduled.
- Live notification delivery snapshot returned zero queued, in-flight, retry-due, sent, failed, suppressed, stale-claim and ambiguous-send events. This means the notification pipeline has no real operational traffic yet; it is not evidence of successful live WhatsApp delivery.
- The notification outbox is empty. Its service access is restricted to `service_role` and the database owner; `anon` and `authenticated` have no direct table grants.
- Security advisor returned 51 informational `rls_enabled_no_policy` findings on private-schema tables. These tables intentionally have RLS enabled without client policies; `anon` and `authenticated` have no USAGE on schema `private`, and the notification outbox grants no direct client access. Do not add broad client policies to silence this informational finding.
- Security advisor also flags `public.seller_update_order_status(uuid,text)` because authenticated sellers can execute a SECURITY DEFINER RPC. Inspection confirms the function requires a non-null `auth.uid()`, joins the order to its shop owner, locks the target order, restricts status transitions to pending -> confirmed/cancelled and confirmed -> completed/cancelled, and uses an empty search_path. This is an intentional authenticated seller workflow, not an anonymous endpoint. Keep the warning documented and retain the ownership/transition tests; do not revoke seller execution without replacing the seller workflow.
- Leaked-password protection remains disabled and requires an Auth configuration change; it is a security warning to address before public launch.

## 2026-12-14 foreign-key performance remediation

- Supabase performance advisor identified nine foreign keys without covering indexes, including notification outbox, loyalty ledger, checkout sessions and procurement/receiving relations.
- Added migration `20261214162000_whatsapp_fk_performance_indexes.sql` to the repository and applied it to the active Supabase project.
- Verified all nine expected indexes exist with the intended single-column or composite key definitions.
- Re-ran the performance advisor: the `unindexed_foreign_keys` finding is cleared. Remaining findings are informational unused-index notices; many are expected before live production traffic exists. Do not drop indexes based solely on pre-launch usage counters.
- Migration version `20261214061933` is recorded in the live database. GitHub DBS Quality Checks run #639 passed for migration commit `e874fe40c606e6b473271adbdae6aa35834b94b0`.


## 2026-12-14 order and inventory lifecycle audit

- Payment reconciliation snapshot returned zero stale pending intents, verified-payment/order-state mismatches, rejected callbacks in the 24-hour window, refund/order-state mismatches and AzamPay-paid orders without a verified intent. Payment recovery queue returned zero candidates. These are database-state checks, not provider acceptance evidence.
- Current sample data contains two legacy/test orders: one completed with `payment_status='unpaid'` and no payment method, and one cancelled unpaid order. The completed-unpaid record is not treated as proof of cash collection. At the time of this initial audit, the seller status RPC still permitted `confirmed -> completed` without a payment check. This was subsequently corrected by the 2026-12-14 COD cash collection and payment-gated completion migration: seller and WhatsApp manager completion now require `payment_status='paid'`, and a COD order must first have an exact-amount, owner/manager-confirmed cash receipt recorded in the append-only payment event ledger. The legacy completed-unpaid test order remains an exception and must not be silently marked paid.
- Payment intent constraints enforce one verified intent per order, unique external references, unique order/request IDs and unique provider transaction IDs. The callback RPC remains service-role-only.
- Inventory audit found a lifecycle correctness edge case: the previous finalizer aggregated order-item quantities by product and selected one location with enough reserved stock. If order reservations for the same product were split across locations, this could leave some reservation stranded or skip the stock commit.
- Added and applied migration `20261214180000_order_inventory_finalize_by_reservation_ledger.sql`. The finalizer now reads outstanding reservation movements for the exact order, grouped by shop/location/product, locks each corresponding balance, validates reserved/on-hand quantities and records release or sale-commit movements per location. This uses the reservation ledger as the source of truth rather than re-deriving allocation from order items.
- Live verification confirms the new function definition is installed and migration version `20261214062641` is recorded. GitHub DBS Quality Checks run #642 passed for migration commit `f45dc6ea9be5cc3c0563c867f9b17c89e5d76f4d`.
- No inventory balances, movements, payment intents or payment events currently exist in this project, so multi-location reserve/commit/cancel acceptance still requires controlled transactional tests with seeded inventory. Do not infer runtime acceptance from an empty-table reconciliation.


## 2026-12-14 multi-location order reservation correction

- The finalizer audit exposed a matching upstream limitation: `private.reserve_inventory_for_order_item()` selected only one active location with `LIMIT 1`. The previous finalizer could settle multiple reservations, but the reservation trigger itself could not create a split reservation from aggregate stock across warehouses.
- Added and applied migration `20261214190000_order_inventory_reserve_across_locations.sql` (live migration version `20261214063000`). The trigger now locks eligible location balances in stable priority order, reserves the requested quantity across as many active locations as required, and writes one append-only `reserve` movement per allocation.
- If total available stock is insufficient, the trigger raises an exception. PostgreSQL rolls back all partial balance updates and ledger inserts in the order-item transaction; no partial reservation is retained.
- Live function-definition verification confirms the migration is installed. A rollback-only database scenario exercised: 2+2 split reservation across two locations; cancellation releases both locations without reducing on-hand; completion commits both locations; repeating completion does not add movements; insufficient aggregate stock leaves no partial order item or reservation ledger. Follow-up read confirmed the test transaction left zero target balances, movements, temporary locations and test orders.
- Added `scripts/check_order_inventory_reservation_allocation.mjs` and wired it into DBS Quality Checks. This CI test is a static migration-contract regression; the rollback-only SQL scenario is the separate database runtime test.
- The inventory runtime test used the existing Khan Test Store and its existing product, with all fixture writes rolled back. It does not imply live customer order acceptance, Meta/WABA, payment provider, or production-traffic validation.


## 2026-12-14 COD cash collection and payment-gated completion

- Added migration `20261214200000_whatsapp_cod_cash_collection_and_completion_guard.sql` to the repository and applied it to the live Supabase project (migration version `20261214063229`).
- New service-role-only RPC `public.whatsapp_record_order_cash_collection` allows only an active WhatsApp shop owner/manager to record cash actually received for a cash-on-delivery order. It locks the order, requires the exact full order total, rejects non-COD orders and competing active payment intents, and records a verified `cash_on_delivery` intent plus an append-only `cash_collected` merchant event.
- The webhook now supports `POKEA TASLIMU oda-ref | kiasi | maelezo`. Its idempotency key is deterministic for the sender/order/amount, so a retry cannot create another cash receipt. The reply explicitly distinguishes merchant-confirmed physical cash from bank or Mobile Money verification.
- Both seller RPC and WhatsApp manager status preparation/confirmation now block `completed` while `payment_status` is not `paid`. The WhatsApp manager confirmation path rechecks payment under the order row lock, so a stale confirmation cannot bypass the payment gate.
- Deployed WhatsApp webhook Edge Function v65. Meta/WABA connections remain zero, so the command has not been accepted in a real WhatsApp session.
- A rollback-only database scenario tested: exact COD cash receipt; one payment intent and one cash-collected event; duplicate request idempotency; manager-only permission; wrong amount rejection without payment mutation; seller and WhatsApp completion guards; and successful completion only after COD cash collection. Follow-up read confirmed all temporary orders/operators/intents/events were rolled back.
- Added `scripts/check_whatsapp_cod_cash_collection.mjs` to DBS Quality Checks. CI run #651 exposed a mismatched assertion phrase in the new test (not an application failure); the assertion was corrected. CI run #652 passed, including the COD cash collection contract test.
- This is a controlled merchant cash-receipt workflow, not an automated payment gateway. AzamPay credentials/callback acceptance and Mobile Money provider integration remain pending.


## 2026-12-14 completed-unpaid exception visibility

- Added and applied migration `20261214210000_include_completed_unpaid_in_exception_queue.sql` (live migration version `20261214063528`).
- The read-only `public.whatsapp_order_exception_queue()` now includes `completed_order_unpaid` exceptions and recommends verifying actual cash receipt or provider confirmation before any manual reconciliation. It does not change order, payment, inventory or delivery state.
- Current live queue reports exactly one completed-unpaid legacy/test order (TZS 25,000). It remains unpaid and unchanged; no evidence was available to safely mark it paid.
- Added `scripts/check_whatsapp_completed_unpaid_exception.mjs` to DBS Quality Checks. The live exception queue was queried and returned the expected exception. CI run for the latest commit is pending.


## 2026-12-14 WhatsApp delivery lifecycle transactional audit

- CI run #659 passed the completed-unpaid exception queue contract after fixing a regex that expected a single-line SQL predicate; the live exception remains read-only.
- Ran a rollback-only Supabase transaction through manager preparation, ready-for-pickup, assignment to a registered courier, courier acceptance, pickup, in-transit and delivered.
- Negative checks passed: a different registered courier could not accept the assignment; courier could not report pickup before acceptance.
- Replayed the same courier status request ID; the RPC returned duplicate without adding a second event.
- Verified exactly 7 immutable fulfillment events and 7 deduplicated customer notification outbox rows for the scenario. All temporary orders, courier profiles, manager operator, events and outbox records were rolled back; follow-up counts are zero.
- Customer tracking webhook supplies the WhatsApp sender number (message.from) to the tracking RPC; it does not accept an arbitrary phone number typed into the message.
- Added scripts/check_whatsapp_delivery_lifecycle.mjs to DBS Quality Checks. CI run #661 passed, including the delivery lifecycle regression contract.
- Delivery tests are database-level rollback tests. No actual courier WhatsApp conversation, live customer notification, WABA delivery or physical delivery was performed; those remain blocked by Meta onboarding and live acceptance.


- Delivery RPC privilege review: all nine courier/manager/customer delivery RPCs checked are SECURITY DEFINER with an empty search_path; EXECUTE is denied to anon and authenticated and granted only to service_role. This matches the intended Edge Function mediation model.


## 2026-12-14 WhatsApp notification worker reliability correction

- Audited the customer notification outbox schema, uniqueness constraints, dispatch indexes, claim/finish RPCs and worker implementation.
- Confirmed event idempotency via unique `(source_table, source_event_id)`; claims use `FOR UPDATE SKIP LOCKED`; retries are bounded and use exponential backoff; sends require an active shop connection, approved template, unexpired token and explicit customer opt-in.
- Found a crash window: if the worker stopped after marking a send as started but before recording Meta's response, the event could remain claimed indefinitely. Automatic retry would be unsafe because Meta may already have accepted the message.
- Added and applied migration `20261214220000_whatsapp_notification_stale_send_reconciliation.sql`. The service-role-only reconciliation RPC closes sends whose external request had started and remained unresolved for at least 15 minutes, marking them failed with a manual-delivery-check reason. It deliberately does not resend them.
- Updated and deployed `whatsapp-notification-worker` v4. The worker runs stale-send reconciliation before claiming new events and fails closed if reconciliation fails.
- Verified the new RPC is SECURITY DEFINER with an empty search_path, EXECUTE denied to anon/authenticated and granted to service_role. Current reconciliation changed zero rows; the live notification outbox is empty and there are zero WhatsApp shop connections.
- No notification cron was enabled and no outbound WhatsApp message was sent. Meta/WABA onboarding and live delivery acceptance remain pending.


## 2026-12-14 WhatsApp customer journey and consent audit

- Reviewed the webhook customer path for native WhatsApp catalogue orders, order creation, one-time checkout Flow sessions, delivery-location sessions, customer order lookup, tracking, and notification preferences.
- Confirmed inbound webhook payloads are HMAC-SHA256 verified against the raw request body before processing. Provider message IDs are deduplicated; failed events may be retried up to five attempts, while already processed duplicates are ignored. Webhook event RPCs are SECURITY DEFINER with an empty search_path and service-role-only execution.
- Confirmed customer order lookup RPCs are service-role-only and scope results to the active shop connected to the receiving WhatsApp phone number plus the sender's WhatsApp number. Checkout Flow completion binds a single-use, expiring token to the same phone-number ID and sender hash.
- Found a consent edge case: the generic `STOP` command disabled order notifications but did not revoke a separate marketing opt-in. Updated the webhook so `STOP` now disables both order updates and marketing consent for that shop. Rejoining marketing still requires the explicit `ANZA MATANGAZO` command; `ANZA` only re-enables service/order updates.
- Deployed WhatsApp webhook v66 and committed the correction to `main` (commit `de4cb3eef8ed28114698bebaf2664bbdc1bae41d`).
- Live database review confirms zero WhatsApp shop connections, zero catalog connections, zero marketing-consent rows and zero customer notification preference rows. Therefore these are code and database-policy reviews, not real customer acceptance tests. Meta/WABA onboarding is still required to test the journey with actual customers.


## 2026-12-14 WhatsApp catalogue stock availability correction

- Customer journey review found that catalogue snapshots used only `products.is_available`, which could show a tracked product as in stock even when all active inventory locations had zero available units.
- Added and applied migration `20261214230000_whatsapp_catalog_inventory_availability_sync.sql` (live migration version verified separately). Catalogue snapshots now require both the merchant availability flag and positive aggregate available stock whenever inventory tracking is enabled.
- Added queue triggers for inventory balance and per-product tracking-setting changes. Stock receipt, reservation, sale, release, blocking, and tracking-mode changes now refresh the product's WhatsApp catalogue snapshot through the existing idempotent upsert queue.
- A rollback-only database scenario verified: positive stock -> in stock; zero available stock -> out of stock; restock -> in stock; inventory changes enqueue an updated catalogue snapshot. Test locations and balances were rolled back; follow-up counts are zero.
- The catalog worker already maps the snapshot's availability flag to Meta's `availability` field. Official Meta Product Item documentation confirms its `price` value is expressed in minor units with two decimal places; the existing price conversion follows that format. No live Meta catalogue sync was possible because there are no active WhatsApp shop connections.


## 2026-12-14 WhatsApp webhook and notification-status regex correction

- A source audit found over-escaped regular expressions in the webhook's Graph API version check, long-message chunk splitter and business-intelligence command parser. The Graph API check could reject a normal version such as `v27.0`, preventing inbound webhook processing; the chunk splitter and optional command argument parser also had incorrect whitespace character classes.
- Corrected those patterns and deployed WhatsApp webhook v67.
- Found and corrected the same over-escaped whitespace pattern in the notification-status endpoint's Bearer-token parser; deployed `whatsapp-notification-status` v2.
- Re-fetched both deployed source files from GitHub and confirmed no remaining over-escaped regex lines in either file. Local checks passed for Graph version `v27.0`, arbitrary-character chunk matching, `AKILI 30` command parsing and Bearer-token extraction.
- These are source-level regression checks. A signed live Meta webhook request and authenticated live notification-status request still require Meta setup and live acceptance.


## 2026-12-14 payment intent concurrency hardening

- Payment checkout audit found that a client could create multiple simultaneous pending payment intents for one order using different request IDs. That could lead to multiple payment attempts for the same payable amount.
- Added and applied Supabase migration `whatsapp_payment_intent_idempotency_and_single_active_guard`: a partial unique index now permits at most one pending/processing/verified payment intent per order. The payment-intent RPC also rejects reuse of an idempotency request ID with a different method or payer phone, and blocks a new active attempt until the previous attempt is terminal.
- Rollback-only SQL test passed: a second active intent was rejected; after the first intent was marked failed, a new attempt was accepted. Follow-up counts confirmed zero test orders and zero test intents remained.
- The payment-intent RPC remains SECURITY DEFINER with an empty search_path and EXECUTE denied to anon/authenticated; service_role only.
- Current live project has zero payment intents, zero payment events and zero paid orders. There is no active WABA connection and no deployed AzamPay callback Edge Function, so no live provider payment acceptance is claimed.


## 2026-12-14 AzamPay refund ledger hardening

- Added and applied migration `20261214250000_whatsapp_full_refund_ledger_and_callback_validation.sql` (live migration version `20261214071950`).
- Added private refund ledger with a unique provider refund reference and at most one full refund per payment intent.
- The payment-result RPC now accepts a full refund only for a previously verified AzamPay intent and paid order, and only when amount/currency exactly match the original payment.
- Identical refund callback replays are idempotent; changed replay details and reused provider refund references are rejected and audited. Partial refunds are deliberately unsupported until a cumulative refund model is designed.
- Rollback-only database verification passed: valid payment verification, wrong amount rejection, wrong currency rejection, one full refund accepted, identical replay accepted without duplication, changed replay rejected, and order/refund ledger reconciliation. All fixtures were rolled back.
- Follow-up live counts show zero payment intents, zero refund rows and zero paid orders. No actual money was collected or refunded.
- GitHub DBS Quality Checks run #678 passed for the documentation commit. The new refund-ledger static contract test has now been added to the workflow; its CI result must be checked on the resulting commit.
- AzamPay checkout initiation and authenticated callback integration remain blocked pending the current official API contract, credentials issued specifically for KhanWHSP, and sandbox acceptance.
- The official AzamPay developer landing page advertises REST APIs and a sandbox, and the hosted Checkout product advertises webhook notifications. The detailed official developer reference could not be retrieved during this pass; community SDK material is not treated as sufficient authority to invent callback authentication or payment request fields.

## 2026-12-14 platform Super Admin security foundation

- Added and applied Supabase migration `platform_admin_foundation`.
- Created private `platform_admins` allowlist with explicit roles (`owner`, `super_admin`, `operations`, `support`, `finance`, `security`) and lifecycle states (`pending`, `active`, `suspended`, `revoked`). Active records require an approval timestamp.
- Created private `platform_admin_audit` with actor, role, action, target, outcome, request ID, source and JSON metadata. Added a database trigger that rejects UPDATE and DELETE to keep the audit trail append-only.
- Both tables have RLS enabled and no direct table grants to `anon`, `authenticated`, or `service_role`. Verification returned: 0 active admins, 0 total admin records, both RLS flags true, append-only trigger present, 0 exposed grants.
- No admin was seeded or activated. Owner identity binding must use a verified authenticated user and a verified WhatsApp sender identity; do not authorize by client-supplied phone number, user metadata, or an unverified message.
- This is the database security foundation only. The Super Admin dashboard/API, WhatsApp admin command router, step-up confirmation flow, and end-to-end authorization tests are not yet implemented. No claim of WhatsApp admin operation or production readiness is made.
- Supabase security advisor reports the expected informational `rls_enabled_no_policy` finding for private tables; the new tables intentionally have no client-facing policies or grants. Continue to keep them server-only.
## 2026-12-14 platform-admin endpoint deployed

- Deployed Supabase Edge Function `platform-admin` v1 (ACTIVE). The function performs server-side Supabase Auth token verification, checks the private platform-admin allowlist and active approval state, and records successful/denied dashboard status checks in the append-only admin audit table.
- Function is deployed with gateway JWT verification disabled only because it performs its own explicit bearer-token verification using `auth.getUser(token)`; unauthenticated requests are rejected in the handler.
- Added least-privilege grants: service_role SELECT on `private.platform_admins` and INSERT on `private.platform_admin_audit`; anon/authenticated retain no table grants.
- The only exposed action is read-only `status`; no write/financial/account-management capabilities are enabled. No platform admin identity exists yet, so all normal users remain denied.
- Source is tracked at `supabase/functions/platform-admin/index.ts`. Live integration tests with an authenticated approved admin account remain pending because no admin identity has been verified/provisioned.


## 2026-12-14 — Platform Admin Console checkpoint

- Added `platform-admin.html`, a noindex/no-follow read-only admin access console.
- Added a navigation link from `whatsapp-manager.html`.
- The console uses the authenticated Supabase browser session and invokes only the `platform-admin` Edge Function status action; it does not access private admin tables from the browser.
- Aligned the UI response parsing with the server contract: `authorized`, `admin.label`, `admin.approvedAt`, and the capabilities array.
- Fixed the server bearer-token whitespace parser and redeployed `platform-admin` as ACTIVE v2. The function continues to verify the user session itself (`verify_jwt=false` by design) and checks the active, approved admin record server-side.
- No admin has been provisioned or activated. No platform metrics or write actions are exposed yet.
- GitHub Actions run #695 is in progress for the latest source commit; do not mark the latest changes CI-passed until the run completes.


## 2026-12-14 — Platform overview metrics

- Inspected actual database columns before adding aggregate metrics. Confirmed the platform tables and fields used: `public.shops(status)`, `public.products`, `public.orders(created_at,payment_status)`, and `private.order_payment_intents`.
- Added `overview` action to the `platform-admin` Edge Function and deployed ACTIVE v3.
- Overview returns aggregate counts only: shops total/active, products, orders total, orders created in the last 30 days, orders marked paid, and payment intents. No customer names, phone numbers, order line items, or payment identifiers are returned.
- Every successful overview read is recorded in the append-only admin audit table; denied access now fails closed if the denial audit cannot be written.
- Updated `platform-admin.html` to request the overview action and display these server-returned metrics only after server-side admin authorization.
- SQL validation snapshot at implementation time: 1 shop (1 active), 1 product, 2 orders (both within 30 days), 0 orders marked paid, 0 payment intents. These are live database counts at that time, not production performance claims.
- Admin account remains unprovisioned; dashboard metrics remain inaccessible to non-admin users. Write actions remain disabled.
- CI run #696 completed successfully for the prior admin-auth checkpoint. The latest overview/UI changes require their own successful CI run before being marked CI-verified.


## 2026-12-14 — Platform audit history and CI verification

- Added the read-only `audit` action to the `platform-admin` Edge Function and deployed ACTIVE v4.
- The endpoint returns at most the 25 newest audit events, limited to action, actor role, outcome, source, target type and timestamp. It does not return actor user IDs, target IDs, request IDs or metadata.
- Added SELECT on `private.platform_admin_audit` to `service_role` only. Live grants verification confirms `service_role` has INSERT and SELECT; `anon` and `authenticated` have no direct grants.
- Updated `platform-admin.html` to render audit events using DOM text nodes (not HTML injection) after the server authorizes the session. Audit history failure does not expose private data or disable the aggregate overview.
- Audit table remains append-only; no mutation or admin write actions were enabled.
- GitHub DBS Quality Checks run #699 passed for the overview checkpoint. Run #701 passed for the audit-history UI commit `3444a3c5c4d94d639094fa82119a4d056f22563b`.
- No active platform admin has been provisioned, so authorized live dashboard and audit-feed acceptance remains pending. The code, deployment, least-privilege grants and CI are verified; live authorized-user acceptance is not.


## 2026-12-14 — Platform system health monitoring

- Added the server-authorized read-only `health` action to `platform-admin` and deployed ACTIVE v5.
- The endpoint calls the existing stable `public.whatsapp_operational_health_snapshot()` RPC using the server-only service role. Live privilege inspection confirms EXECUTE is granted to service_role and denied to anon/authenticated.
- The response is a sanitized aggregate projection: order-state counts, webhook failure/backlog counts, WhatsApp connection readiness counts, notification delivery/recovery counts, inventory ledger row counts, and scheduler readiness booleans. It does not return webhook payloads, sender identities, access tokens, secrets, order identifiers or customer details.
- Every successful health read is recorded in the append-only platform admin audit log. If the audit write fails, the endpoint fails closed.
- Added a read-only System Health section to the admin console. The page renders returned values as DOM text nodes. No order, payment, stock, webhook, notification or scheduler state is changed by viewing the panel.
- Direct SQL invocation of the existing STABLE health snapshot was used as a read-only validation. At the time of inspection: 1 shop; 2 orders (1 completed, 1 cancelled); 0 webhook failures/backlog; 0 active WhatsApp connections; 0 notification sends/failures/stale claims; 0 inventory balance/movement rows; scheduler not ready because pg_net, project URL and worker authorization secret are not configured; no notification schedule is active.
- Supabase health advisor returned no lints. Security advisor still reports the documented leaked-password-protection warning and the existing authenticated seller status SECURITY DEFINER RPC warning; neither was changed in this pass. The private-schema RLS-without-policy informational findings remain intentional and must not be “fixed” with broad client access.
- GitHub DBS Quality Checks run #704 passed, including HTML/JavaScript validation and the operational health snapshot contract test.
- No active platform admin identity exists yet, so authenticated dashboard health endpoint acceptance remains pending. The database snapshot itself was read-only and did not mutate business data.


## 2026-12-14 — KhanWHSP V1 current release checkpoint

This section supersedes older version numbers and admin-console capability notes above where they conflict.

- WhatsApp webhook is ACTIVE at v83. Customer and merchant Kiswahili/English preferences are stored separately and menu/response localization plus English command aliases are deployed. This is source/deployment verification only; live Meta acceptance is still blocked by the absence of an active WABA connection.
- Platform Admin Edge Function is ACTIVE at v11. The read-only Platform Admin Console now includes aggregate account and usage metrics: registered accounts, accounts active in 30 days, merchant accounts, customers with orders, WhatsApp customer profiles, WhatsApp customers active in 30 days, total payment intents and pending payment intents.
- Admin metrics are calculated server-side. The snapshot exposes aggregate counts only; it does not return customer names, phone numbers, order IDs or payment identifiers. The Edge Function checks the authenticated Supabase user against an active, approved private admin record and writes audit events. The snapshot RPC is granted only to service_role.
- Live SQL verification at 14 December 2026: 1 active/approved Platform Admin record; 2 registered non-anonymous accounts; 1 account active in the last 30 days; 1 merchant account; 1 customer with orders; 1 shop, 1 active shop, 1 product and 2 orders; 0 active WhatsApp shop connections; 0 WhatsApp customer profiles/activity; 0 payment intents. Counts will change as real users and WhatsApp connections are onboarded.
- GitHub workflows on the verified release commit completed successfully: Quality Checks #783, Pages deployment #820, Browser Smoke Tests #717 and Uptime Monitor #585.
- The latest security advisor still reports the expected private-table RLS-without-policy informational findings, the documented authenticated seller status SECURITY DEFINER warning (its body enforces auth.uid(), shop ownership, row locking, allowed transitions and payment-gated completion), and leaked-password protection disabled. Do not misrepresent these as cleared.
- Performance advisor currently reports informational unused-index notices; these are not grounds for dropping pre-launch indexes. Earlier unindexed-foreign-key warnings were remediated.
- The launch checklist remains authoritative for external blockers: live Meta/WABA onboarding and approved templates, AzamPay credentials and sandbox/provider callback acceptance, SMTP/domain and CAPTCHA configuration, backup/restore evidence, real authenticated seller acceptance, load testing and legal/privacy review. The platform is a technical pilot candidate, not cleared for broad public production launch.

## 2026-12-14 — Admin accessibility and release verification

- A new unauthenticated Admin Console browser test initially exposed low footer text contrast. The footer color was darkened; the test was rerun against the corrected deployed revision.
- Verified on commit `06355223c2f188563d1a6b6dae824f5a884fb090`: Quality Checks #787 PASS, Pages deployment #824 PASS, Browser Smoke Tests #721 PASS, Uptime Monitor #589 PASS.
- SQL permission audit found no direct table grants to `anon` or `authenticated` on tables in the `private` schema. Private-schema RLS-without-policy advisor findings are informational defense-in-depth notices, not evidence of public access.
- The public shop catalogue view is marked `security_barrier=true` and `security_invoker=true`; an anonymous-role read test returned only the active public catalogue row.
- No broad-production launch claim: live Meta/WABA, AzamPay provider credentials/callback acceptance, backups/restore, SMTP/CAPTCHA, load test and legal/privacy review remain external launch gates.


## Operational reconciliation audit — 14 December 2026

The latest read-only audit was run against the active test shop, `Khan Test Store`. It confirms schema and reporting snapshots are deployed, but this shop has not yet generated operational data for inventory, procurement, supplier finance, delivery or automated payments.

- Inventory reconciliation snapshot: 0 balances, 0 movements, 0 tracked order/product pairs and 0 anomalies. This is an empty baseline, not evidence of a completed stock-movement acceptance test.
- Payment reconciliation snapshot: 0 payment intents and 0 verified payment events in the reporting window; all six exception counters are 0. No live provider settlement was exercised.
- Purchase approvals: 0 pending requests, 0 approval policies and 0 recent approval events.
- Supplier claims: 0 claims (0 open, accepted, rejected or settled).
- Supplier finance: 0 supplier invoices and no currency totals.
- Supplier performance: 0 suppliers; no real delivery/quality history is available to score.
- Purchase orders, purchase receipts, supplier invoices/payments, claims and delivery fulfillments are all empty for this shop.
- The public orders table contains 2 historical orders. Both currently show `unpaid`; one is a historical `completed` + `unpaid` exception. It must remain visible for reconciliation and must not be silently changed to paid.

The following contract tests are included in the quality workflow: inventory reconciliation, reservation allocation, COD cash collection, completed-unpaid exception queue, delivery lifecycle, purchase-order receiving, supplier claims/returns, supplier finance, procurement approval, branch procurement, inter-branch stock transfer and payment reconciliation. The latest main-branch runs for Quality Checks (#788), Pages deployment (#825), Browser Smoke Tests (#722) and Uptime Monitor (#590) all completed successfully on commit `48976713965a59b892282d6b89e290d115437a91`.

**Acceptance still required before calling these modules production-proven:** create controlled test supplier, purchase order, receipt (including damaged quantity), claim/return/replacement, stock reservation/fulfillment and payment callback records in an isolated test shop; assert their ledger movements and final balances; then remove or roll back only the controlled test data. Do not create fake live payment confirmations or alter the historical completed-unpaid order.

This audit verifies the deployed read-only reconciliation snapshots and empty test-shop baseline. It does not certify live WABA messaging, courier dispatch, supplier settlement or AzamPay payments; those remain subject to external setup and controlled end-to-end acceptance.


### Controlled operational acceptance — inspected goods receipt

A controlled database transaction was executed against the existing test shop and rolled back after assertions. The inspected goods-receipt RPC accepted a five-unit receipt (three good, two damaged), returned on-hand 5 / blocked 2 / available 3, and the inventory reconciliation snapshot reported one balance, one movement and zero anomalies inside the transaction. The transaction was rolled back; a follow-up query confirmed zero QA suppliers, zero QA purchase orders, zero shop inventory balances and zero shop inventory movements remain. This validates the inspected-receipt and stock reconciliation path without leaving test data. Supplier claim acceptance/return/replacement and payment settlement still require their own isolated acceptance tests.

A second rolled-back acceptance transaction replayed the exact same inspected-receipt `request_id`. The first call created the receipt; the replay returned `duplicate=true`; the reconciliation snapshot remained at one balance, one movement and zero anomalies. Follow-up checks confirmed the fixture was rolled back. This validates receipt idempotency for the same request key.


### Controlled supplier claim lifecycle acceptance — 14 December 2026

A single rolled-back transaction exercised the end-to-end supplier damage-claim path against the test shop:
1. Created a temporary supplier and purchase order for five units.
2. Received five units with two inspected as damaged.
3. Opened a supplier claim for the two damaged units.
4. Recorded the supplier accepting a replacement resolution.
5. Returned the two damaged units; the return RPC reduced both on-hand and blocked stock.
6. Received and inspected two good replacement units; the replacement RPC added them to inventory and settled the claim.

Assertions passed: claim transitioned open → supplier_accepted → settled; returned quantity was 2; replacement good quantity was 2; final balance was on_hand 5 / blocked 0 / available 5; inventory snapshot reported three movements and zero anomalies. The transaction was rolled back. Follow-up checks confirmed zero QA supplier, purchase-order, claim, claim-event, return, replacement, inventory-balance or inventory-movement rows remain.

This validates the database lifecycle for a replacement claim and the stock ledger path in a controlled transaction. It does not yet validate live supplier messaging, an actual supplier credit/refund transfer, or production operations with a real supplier.


A further rolled-back supplier-claim guard test confirmed that replaying the same claim `request_id` returns a duplicate result and that a second claim exceeding the remaining damaged quantity is rejected with `Claim quantity exceeds unclaimed damaged units`. The transaction was rolled back and no QA data was retained.

### Delivery acceptance status

Delivery RPC definitions and transitions were reviewed. A courier lifecycle E2E attempt was not completed because the SQL execution role does not have direct INSERT privileges on the private courier profile table; no privilege grants were made and no production courier profile or order was altered. The courier registration RPC exists, but a safe end-to-end delivery test still requires an isolated order and a controlled courier registration/assignment flow. Do not treat delivery as newly acceptance-tested from this checkpoint.


### Payment reconciliation controlled acceptance — 14 December 2026

Read-only baseline for Khan Test Store: 0 payment intents, 0 payment events, 0 paid orders; the existing completed-but-unpaid historical order remains present and unchanged. The snapshot currently reports zero stale pending intents, verified-intent/order mismatches, refunded-intent/order mismatches, terminal-intent/paid mismatches, AzamPay-paid-without-verified-intent cases, rejected callbacks in 24h and verified payment events in 24h.

A controlled transaction then inserted a synthetic manual-mobile-money intent against the existing historical order and exercised three deliberately inconsistent states. All three reconciliation assertions passed:
- Pending intent older than 15 minutes → `stale_pending_intents_15m=1`.
- Verified intent while the order remains unpaid → `verified_intent_order_not_paid=1`.
- Failed intent while the order is marked paid → `terminal_intent_order_paid=1`.

The transaction was rolled back. Follow-up verification found zero QA payment intents; the historical completed/unpaid order remains completed/unpaid; all payment reconciliation counters returned to zero. No real payment was initiated or marked paid by this test.

Important scope: this proves the reconciliation detector catches these three database mismatch patterns. It does not prove live provider callback verification, real AzamPay settlement/refunds, or cash collection authorization E2E. AzamPay onboarding/credentials remain an external blocker.


A controlled provider-result RPC acceptance test was also run in a rolled-back transaction using a synthetic AzamPay intent:
- Wrong amount was rejected; intent remained pending and order remained unpaid.
- Exact amount/currency plus a transaction reference transitioned intent to verified and order to paid.
- Replaying the same transaction returned success idempotently.
- Replaying with a different transaction reference was rejected.
- Rollback verification confirmed zero QA intents, restored the historical order to completed/unpaid, and returned every reconciliation counter to zero.

Privilege inspection confirmed `whatsapp_record_order_payment_result` and `whatsapp_record_order_cash_collection` are executable by `service_role`, not by `anon` or `authenticated`. This is an internal RPC contract test only: it does not simulate a signed provider webhook or prove live AzamPay connectivity. No AzamPay webhook Edge Function is currently deployed in the project's Edge Function inventory; provider onboarding/credentials and a verified callback endpoint remain launch blockers.


### COD cash collection + delivery lifecycle controlled acceptance — 14 December 2026

A combined rollback-only acceptance transaction used a synthetic active manager operator and courier profile against the controlled test order:
- COD: exact order amount was accepted only after manager context resolved to an active owner; the order changed to paid and a verified cash-on-delivery intent/event was recorded.
- COD replay: a second collection attempt against the already-paid COD order returned duplicate=true; exactly one cash_collected payment event existed.
- Courier: registration → assignment fixture → courier acceptance → picked_up → in_transit → delivered passed.
- Pickup replay with the original request_id returned duplicate=true; no extra fulfillment event was created.
- Final delivery status was delivered and delivered_at was populated; expected four fulfillment events were present (acceptance plus three status transitions).

The entire test transaction was rolled back. Follow-up checks confirmed no QA manager operator, courier profile, fulfillment, or COD payment intent remained. The historical order was restored to completed/unpaid. This validates the database RPC workflows under controlled transaction conditions; it does not prove a live WhatsApp manager/courier conversation, real cash handover, courier location tracking, or external delivery partner integration.

### Security and performance audit — 14 December 2026

Fresh Supabase advisor review:
- Health advisor: no findings.
- Security advisor: 56 INFO notices for RLS-enabled private tables without policies. These are private-schema tables; direct checks confirmed anon and authenticated have no USAGE on schema `private` and no SELECT on sensitive payment/operator tables.
- One WARN: `seller_update_order_status(uuid,text)` is SECURITY DEFINER and executable by authenticated. Source review confirmed it requires `auth.uid()`, restricts updates to the owning shop, locks the order row, validates allowed transitions, and blocks completion unless payment_status is paid. It remains exposed intentionally for the authenticated seller workflow; monitor and retain this authorization logic.
- One WARN: Supabase Auth leaked-password protection is disabled. This is an Auth project setting and was not changed by this database audit; it must be enabled in Auth settings before launch.
- Performance advisor: 61 INFO unused-index notices. No indexes were dropped: current test data is too small to infer production workload, and several indexes support expected future query patterns.
- No load/stress test was run. Production capacity and p95 latency remain unverified; run a staged load test after live integrations and representative data are available.

### Financial modules scope checkpoint

Schema inventory found no expense, payroll, tax-accounting, or general journal tables in the current project. The only refund table is `private.order_payment_refunds`; there is no confirmed end-to-end partial-refund provider flow. These modules are therefore NOT marked complete. Before adding production accounting behavior, define the chart of accounts, expense approval roles, employee/payroll fields and statutory deduction rules, tax jurisdiction/rates/effective dates, and refund authorization/provider settlement contract. Do not invent tax rates, payroll deductions, or mark a refund paid without provider confirmation.


## 2026-12-14 — Finance foundation and security/performance follow-up

- Applied migration `20261214123421_khan_finance_foundation_and_journal_controls` to the live Supabase project. Added ten private finance tables: chart of accounts, journal headers/lines, expense categories/expenses, employees, payroll runs/items, tax profiles and refund requests.
- All ten tables have RLS enabled; direct table privileges for `anon` and `authenticated` are revoked; `service_role` has the required table access. They remain in the private schema and are not a public Data API surface.
- Journal lines enforce one-sided positive debit/credit values. A deferred journal validation trigger requires posted entries to have equal positive debit and credit totals and matching shop scope. Posted/reversed journal lines are protected from mutation; corrections must use reversing entries.
- The first rollback-only journal smoke test exposed a generic-trigger record-field bug. It was corrected in migration `20261214123558_fix_finance_journal_balance_trigger_record_fields` (actual migration version recorded in schema_migrations); a balanced TZS 1,000 debit/credit entry then passed the deferred validation and the complete QA transaction was rolled back. No finance test rows remain.
- Applied migration `20261214123623_index_finance_foreign_keys` (actual migration version recorded in schema_migrations) adding covering indexes for finance foreign keys. The latest performance advisor no longer reports unindexed foreign keys. It reports 78 INFO unused-index notices; these are expected on an almost-empty pre-launch database and are not grounds to drop indexes.
- Latest Supabase health advisor: no findings. Latest security advisor: 66 INFO private-table RLS-without-policy notices (expected because the tables are private and direct client grants are revoked), plus the existing two WARN findings: authenticated access to the ownership-checked seller status SECURITY DEFINER RPC, and leaked-password protection disabled.
- Rechecked grants/RLS on each of the ten finance tables: RLS enabled; `anon_any=false`; `authenticated_any=false`; `service_role` SELECT access true.
- Finance implementation scope at this checkpoint is **database foundation only**. Expense/payroll/tax/refund workflows, journal-posting APIs, authorization/approval routes, financial reports, statutory tax configuration and provider-confirmed partial refund settlement are not yet complete. No tax rates or payroll deductions were invented. Do not mark a refund successful until a provider confirms it.
- No concurrent load/stress test or p95 latency benchmark was run. The environment currently has too little representative traffic; production capacity remains unverified. Leaked-password protection remains a Supabase Auth dashboard setting and was not enabled by these database migrations.


- The three SQL migration source files for the finance foundation, journal-trigger correction and finance FK indexes have now also been committed to `main` under `supabase/migrations/` (versions `20261214123421`, `20261214123558`, `20261214123623`) so the applied database changes are represented in the repository.


## 2026-12-14 — Finance workflows implemented (database/RPC layer)

- Added authenticated owner-checked RPCs: `finance_record_expense`, `finance_add_employee`, `finance_create_payroll_run`, `finance_approve_payroll_run`, `finance_mark_payroll_paid`, `finance_upsert_tax_profile`, `finance_record_tax_assessment`, `finance_request_refund`, `finance_approve_refund`, and `finance_report_snapshot`.
- Every RPC checks `auth.uid()` and verifies `public.shops.owner_id = auth.uid()` for the supplied shop. Public execute is revoked; authenticated execute is granted only to the business RPCs; anonymous execute is false. Private tables remain RLS-enabled and direct client grants remain revoked.
- Expense recording posts a balanced debit to expense and credit to cash/bank in the same transaction and is idempotent by request UUID.
- Payroll runs calculate gross, deductions and net from explicitly supplied values; each employee must be active and belong to the same shop. Runs progress draft → approved → paid. Marking paid requires a payment reference and posts gross payroll expense against net cash paid and deductions payable. Payroll tax/deductions are not automatically inferred.
- Tax profiles accept shop-configured rate_percent values with effective dates. Tax assessments compute from that configured rate and post a balanced tax expense/tax payable journal entry. These are configurable calculations, not confirmation of statutory TRA compliance; the shop must enter reviewed rates and identifiers.
- Refund requests are restricted to verified payment intents, matching currency, and remaining captured value; requests are idempotent and approval does not mark a refund as paid. Provider submission/settlement remains blocked until a verified provider refund integration confirms it.
- Financial reporting groups figures by currency to avoid mixing TZS with other currencies.
- Rollback-only QA exercised balanced journal posting, rejection of an unbalanced journal, immutability of posted journal lines, generated payroll net (TZS 300,000 gross less TZS 25,000 deductions = TZS 275,000), and tax liability journal balance. QA transactions were rolled back; no QA business rows persist.
- RPC privilege check: all listed finance RPCs deny anon; business RPCs grant authenticated; the internal owner-check helper denies direct execute. A positive authenticated-owner API invocation was not simulated in this SQL-admin context, so owner workflow E2E still requires a signed-in seller session/browser test.
- Finance modules are now implemented at database/RPC level, not yet integrated into seller dashboard or WhatsApp Manager UI.
- Refund provider callback, actual payroll transfer provider, TRA statutory rules/configuration review, live user acceptance, and finance UI remain external/integration acceptance work.
- Security/performance status unchanged: no load/stress benchmark; leaked-password protection remains disabled pending Auth settings action; security advisor still reports existing seller status SECURITY DEFINER warning and informational private RLS notices. No claim of production load readiness.
- Source migrations committed to main: `20261214124257`, `20261214124340`, `20261214124441`.


- Follow-up security hardening migration `20261214124755_finance_private_definer_implementations_public_invoker_wrappers): moved all ten finance SECURITY DEFINER implementations into the non-exposed `private` schema and replaced public RPCs with SECURITY INVOKER wrappers. The security advisor no longer flags any finance RPCs; the only remaining SECURITY DEFINER warning is the pre-existing owner-checked `seller_update_order_status`.
- Controlled owner-claim rollback acceptance called the public RPCs for expense creation (including idempotent replay), employee creation, payroll draft/approval/payment and journal posting, configurable tax profile and tax assessment (5% test profile → TZS 50,000 on TZS 1,000,000), and multi-currency report shape. All QA work rolled back.
- Controlled refund rollback acceptance created a synthetic verified TZS 25,000 intent, requested/approved a TZS 10,000 partial refund, verified idempotent replay, and confirmed a further TZS 16,000 request was rejected as exceeding the remaining captured amount. Entire test transaction rolled back. This validates request/approval controls only, not provider refund settlement.
- Latest security advisor: no finance SECURITY DEFINER warning; remaining warnings are leaked-password protection disabled and the existing seller status RPC. Private RLS-without-policy notices remain informational and direct client table grants are revoked. Health advisor remains clear. Performance advisor unused-index INFO notices remain due low workload.
- Delivery E2E remains blocked by absence of an active WhatsApp Business connection/manager context and courier test registration path; do not mark the delivery lifecycle as fully E2E accepted. COD cash collection RPC contract was separately tested previously.
- Migration `20261214124755` committed to main with the public-invoker/private-definer wrapper hardening.


## 2026-12-14 — Seller finance workspace UI
- Added authenticated seller page `finance.html`, linked from the main seller dashboard navigation as “Fedha na hesabu”.
- The page resolves the signed-in user with Supabase Auth, loads only the shop owned by that user, and uses owner-checked finance RPCs rather than direct reads/writes to private finance tables.
- UI workflows: record business expenses; add employees; create one-employee payroll drafts; approve payroll; mark payroll paid only with a real payment reference; configure a shop tax rate and record an assessment; request partial refunds against verified payment intents; approve refund requests; view multi-currency reports.
- Added `public.finance_workspace_snapshot(p_shop_id)` as a SECURITY INVOKER read endpoint backed by a private SECURITY DEFINER implementation with the same owner assertion. It returns shop-scoped employees, recent expenses, payroll runs, active tax profiles, verified payment intents and refund requests. Anonymous EXECUTE is false; authenticated EXECUTE is true.
- Snapshot migration committed: `20261214131500_finance_workspace_snapshot_for_seller_ui.sql`. Seller page committed as `finance.html`; dashboard navigation updated.
- Limitations remain explicit: tax rate is manually configured and not TRA-validated; payroll is manually entered and no bank/mobile-money salary disbursement is integrated; refund approval is not provider settlement; finance UI still requires signed-in seller browser acceptance. The UI does not claim these external actions are complete.


- Follow-up order-status hardening: moved the existing owner-checked order transition implementation into `private.seller_update_order_status_impl` (SECURITY DEFINER, fixed search_path) and replaced the exposed public function with a SECURITY INVOKER wrapper. The implementation still requires an authenticated user who owns the order's shop, preserves allowed status transitions, and blocks completion unless payment is verified as paid. Public RPC execution remains authenticated-only. This removes the exposed-schema SECURITY DEFINER warning without changing the seller-facing RPC name.
