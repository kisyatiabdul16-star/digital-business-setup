# Khan Digital — Production Launch Checklist

**Last operational review:** 2026-12-15  
**Current deployment:** https://kisyatiabdul16-star.github.io/digital-business-setup/  
**Supabase project:** `mrtfagryspzupulbutra`  
**Current verified state:** application deployment and automated browser/uptime checks pass. This document separates code that is already verified from provider/account actions that still block a broad public launch.

## Verified in the current release

- GitHub Pages deployment succeeds.
- Static HTML/JavaScript quality checks succeed.
- Playwright tests pass for the public catalogue, cart controls, invalid-phone handling, product search, language switching, unknown-shop handling, auth recovery UI, password UX, protected seller routes, and 123-product seller pagination.
- Axe accessibility checks report no serious/critical WCAG 2.1/2.2 violations on the tested homepage, public storefront, privacy/terms pages and seller dashboard.
- Uptime monitor checks nine public routes plus the public-order Edge Function CORS preflight after successful deployments and every six hours.
- All five public application tables have RLS enabled. Current integrity checks report no orphaned shop/product/order records, duplicate shop owners, duplicate client request IDs, invalid order statuses, or anonymous execution of privileged order RPCs.
- Public order creation uses the Edge Function and database-backed per-shop/IP limits. Product image uploads are capped at 5 MB and restricted to JPEG, PNG and WebP.

## KhanWHSP V1 operations and admin metrics

- Platform Admin Console now shows aggregate registered accounts, accounts active in the last 30 days, merchant owners, customers with orders, unique WhatsApp customers, WhatsApp customers active in the last 30 days, total payment intents and pending payment intents. Counts are computed server-side and expose no names or phone numbers.
- Admin overview is restricted to an authenticated, active, approved Platform Admin. The aggregate snapshot RPC is executable only by `service_role`.
- WhatsApp customer and manager language preferences are persisted separately (Kiswahili/English).
- Manager command aliases for product, price, order and stock actions are covered by static contract tests; order status and delivery changes require one-time confirmation.
- Order completion remains blocked until payment is marked paid by a verified payment path. COD collection is explicitly recorded as a merchant cash receipt and is not represented as a bank/mobile-money confirmation.
- The current production Edge Functions are ACTIVE: `whatsapp-webhook` v92, `whatsapp-platform` v4, `whatsapp-catalog-sync` v4, `whatsapp-link` v2, `whatsapp-notification-worker` v4, `whatsapp-notification-status` v6, `public-order` v2 and `platform-admin` v11.
- The deployed `whatsapp-webhook` source was compared with the `main` branch file and matched exactly at the time of verification.
- Owner-only WhatsApp finance commands are deployed: `FEDHA`, `RIPOTI FEDHA` and `MATUMIZI`. Their service-role-only database wrappers were privilege-checked; expense recording uses the Meta message ID for retry-safe idempotency.
- The production database currently has 1 shop, 1 product, 2 orders, 0 connected WhatsApp shops and 0 received WhatsApp webhook events. No real WABA merchant/customer acceptance test has been completed.
- The latest verified workflows passed on revision `b093f48f802cbc5856ab16a1525604a2b04db88f`: Pages deployment, DBS quality checks, browser smoke tests and uptime monitoring. A later documentation-only release-checklist commit has one successful DBS Quality Checks run; do not assume all workflows reran for that docs-only commit.

### Remaining V1 / launch gates

- **Meta WhatsApp activation:** a real WABA/business phone connection, webhook subscription and approved message templates are still required for live end-to-end customer and merchant tests. Until a shop connection is active, WhatsApp customer usage metrics correctly remain zero.
- **Payment provider activation:** AzamPay onboarding/credentials and provider callback verification are not complete. Do not claim mobile-money payment is live; COD and payment-intent safeguards are implemented, but provider settlement needs real credentials and end-to-end reconciliation tests.
- **Migration source reconciliation:** the live database has applied migration records that are not all represented by matching SQL files in this repository. Reconcile the remaining historical migration files before relying on a fresh-project rebuild or declaring database infrastructure reproducible.
- **Public signup safeguards:** custom SMTP, Auth CAPTCHA, password policy verification and backup/restore remain external configuration tasks listed below.

## Required before broad public signup

### 1. Configure a real transactional email provider

The Supabase organization is currently on the Free plan. Supabase's default SMTP is for development: it restricts delivery to pre-authorized team addresses, has low/changeable rate limits and no delivery SLA. New public sellers must receive confirmation and password-recovery emails, so default SMTP is not suitable for launch.

1. Choose a provider such as Resend or Brevo and create a sender identity on a domain you control.
2. Verify the domain and publish the provider's SPF/DKIM records.
3. In [Supabase Auth SMTP settings](https://supabase.com/dashboard/project/mrtfagryspzupulbutra/auth/smtp), enable custom SMTP and enter the provider's host, port, username, password and verified From address.
4. Send and receive real signup-confirmation and password-recovery emails using non-team test mailboxes.

**Never put SMTP passwords in this repository or frontend code. Enter them directly in the Supabase Dashboard.**

### 2. Enable Auth CAPTCHA and wire its public site key into the frontend

1. Create a Cloudflare Turnstile widget for `kisyatiabdul16-star.github.io` (or the final custom domain).
2. Save its secret key in [Supabase Auth Bot and Abuse Protection](https://supabase.com/dashboard/project/mrtfagryspzupulbutra/auth/protection).
3. Provide the public site key so the frontend can render the widget and send its token to Supabase on sign-up, sign-in and password-recovery requests.
4. Verify that requests without a valid CAPTCHA token are rejected.

The current app has order rate limiting, but Auth CAPTCHA is not yet enabled or wired. Do not treat CORS or a browser Origin check as a substitute for CAPTCHA.

### 3. Review Auth policy settings

In [Supabase Auth Providers](https://supabase.com/dashboard/project/mrtfagryspzupulbutra/auth/providers) and [Auth URL Configuration](https://supabase.com/dashboard/project/mrtfagryspzupulbutra/auth/url-configuration):

- Confirm email sign-up is enabled only when the SMTP and CAPTCHA gates are complete.
- Require email confirmation.
- Set the server-side minimum password length to at least 8 characters.
- Confirm the production site URL and allowed redirect URLs.
- Test sign-up, confirmation, sign-in, sign-out, recovery and password update using real non-team mailboxes.

### 4. Decide the password and backup posture for the Free plan

The connected Supabase organization is on the Free plan. Supabase documents leaked-password protection as available on Pro and above, so the current warning cannot be cleared on Free. The frontend enforces an 8-character minimum for new passwords, but this is not equivalent to checking passwords against known breaches.

Supabase also documents that downloadable database backups are not available for Free projects. Before broad launch, either upgrade to a plan with managed backups or implement and verify an encrypted external backup/restore process. A backup that has never been restored is not a proven recovery plan.

### 5. Complete real seller acceptance testing

Use a dedicated test seller account and verify:

- Create a shop and update its profile.
- Add, edit, mark unavailable and delete a product.
- Upload, replace and remove a product image.
- Confirm the seller cannot see another seller's shop, products or orders.
- Place a customer order from a separate browser/device.
- Confirm the saved server-calculated order total, reference and WhatsApp destination.
- Confirm valid status transitions and reject invalid/unauthorized transitions.

The current CI smoke test verifies protected routes and the public storefront, but it does not sign in as a real seller or perform live seller CRUD. Do not put personal passwords into source control; use dedicated test credentials stored as GitHub Actions secrets if automated authenticated tests are added.

### 6. Operations and legal readiness

- Restore-test the database backup and document who is responsible for recovery.
- Run a measured load test against a staging copy before advertising to many businesses.
- Measure page and API latency from Tanzania. The current Supabase region is Sydney (`ap-southeast-2`); region migration requires a new project and a planned data migration.
- Publish a real privacy contact channel and a concrete data-retention/deletion schedule.
- Have the Privacy Policy and Terms reviewed against applicable Tanzanian requirements.
- Consider a custom domain for trust and email alignment. GitHub Pages remains the current host.

## Launch decision

**Current status: technical pilot candidate — not yet cleared for broad public production launch.**

The remaining gates above require a real SMTP provider/domain, Turnstile keys, Supabase Dashboard configuration, a verified backup/restore path, and a real authenticated seller acceptance test. Do not claim these are complete until each is performed and evidenced.

## Operational audit evidence (2026-12-15)

A read-only production audit was performed after the previous checklist update:

- PostgreSQL 17.12 is healthy; `pg_cron` is installed.
- The only active cron job is `dbs-public-order-rate-limit-cleanup` (hourly). Its five most recent recorded executions succeeded. There is currently **no WhatsApp notification worker cron job**.
- `pg_net` is available in the Supabase extension catalogue but is **not installed** in this project. Therefore the planned database-to-Edge-Function scheduled HTTP invocation is not ready.
- The notification worker Edge Function is ACTIVE (v4) and requires `WHATSAPP_NOTIFICATION_WORKER_SECRET` and `WHATSAPP_SENDER_HASH_SECRET` at runtime. The worker also requires an active merchant connection and customer opt-in before sending. Edge Function secret values are not exposed by the read-only database audit, so their presence/value must be checked in the Supabase Edge Function Secrets dashboard without copying secrets into chat or GitHub.
- No matching WhatsApp/Meta/worker secret names were found in Vault. This does not establish whether Edge Function environment secrets exist; those are managed separately.
- Private-schema audit: `anon` has no USAGE on schema `private`; neither `anon` nor `authenticated` has direct table privileges on private tables. `authenticated` currently has schema USAGE. The PostgREST exposed-schema setting was not readable through the database session, so API exposure of `private` remains to be confirmed in the Supabase API settings; do not assume it is excluded based on this SQL check. A set of private SECURITY DEFINER implementation/trigger functions has EXECUTE grants; these must remain unreachable through exposed API schemas and continue to be called only through intended guarded wrappers/triggers.
- The Auth leaked-password-protection warning remains. No database or Edge Function changes were made during this audit.

### Operational actions still required

1. Enable `pg_net` only when ready to configure the worker invocation securely.
2. Add/verify the worker and sender-hash secrets in Supabase Edge Function Secrets (never disclose their values).
3. Create and verify one narrowly scoped scheduled invocation for `whatsapp-notification-worker`, using the documented secret header and a safe schedule; verify successful cron history and worker outcomes.
4. Confirm `private` is not included in the API exposed schemas, and preserve the wrapper-only access model.
5. Keep notifications disabled until a real WABA is connected, approved templates exist, and customer opt-in/service-window rules have been acceptance-tested.

## Customer notification flow audit (2026-12-15)

A focused read-only inspection of the deployed webhook v92, notification worker v4 and production database confirmed the following:

- Customers can explicitly enable order updates with `ANZA` / `START`, check their preference with `TAARIFA`, and disable order updates with `STOP` / `ACHA` / `ZIMA TAARIFA`. A general STOP also disables that shop's marketing consent; order placement and tracking remain available.
- Marketing opt-in and order-update opt-in are separate. Promotional messages require the separate marketing opt-in; opting out of order updates also disables marketing in the general STOP path.
- The order-update preference lookup, preference update and marketing-consent RPCs are executable only by `service_role`; the customer-facing webhook uses the server-side service client. `anon` and `authenticated` cannot execute those RPCs directly.
- The private notification outbox and preference tables have no direct SELECT privilege for `anon` or `authenticated`; `service_role` has the required access.
- The worker checks the customer's order-update opt-in again at send time, checks the merchant's active WhatsApp connection and approved order-update template, and uses a claim token to fence concurrent sends. A worker interruption after starting a Meta send is marked for manual delivery review rather than blindly re-sent.
- The current production scheduler snapshot reports: `pg_cron=true`, `pg_net=false`, project URL secret absent in Vault, worker secret absent in Vault, notification schedule inactive, and scheduler not ready. This does not prove whether Edge Function secrets exist; check those separately in the Dashboard.
- The live notification outbox and customer preference tables currently contain zero rows; the delivery snapshot reports zero queued/sent/failed events and zero active merchant connections with approved templates. This is expected while no WABA is connected and no real customers have opted in.

**Conclusion:** opt-in/opt-out and worker-side consent enforcement are implemented in code and privilege-checked. Automated customer notifications are **not live** until the scheduler, secrets, WABA connection and approved template prerequisites are configured and a real end-to-end acceptance test passes.

## Payment lifecycle audit (2026-12-15)

A read-only inspection of the production payment RPCs confirmed:

- Creating an AzamPay intent is currently rejected with an explicit `AzamPay credentials and merchant onboarding are not configured` response. This prevents the app from pretending that an unconfigured provider can accept payment.
- Manual mobile-money payment intents can be recorded as pending, but they do not mark an order paid.
- The provider-result RPC is executable only by `service_role`. It accepts only the AzamPay provider, locks the payment intent and order, checks exact amount and currency, requires a provider transaction reference, rejects replay with a different transaction, and prevents a second verified payment for the same order.
- Refund handling requires a previously verified/paid intent, checks exact amount and currency, and records a unique provider refund reference. Verified/refunded payments cannot be downgraded by a later failed/cancelled result.
- These database guards are not proof of a live provider integration: the project currently has no payment intents or provider events, and no provider credentials or verified callback acceptance test are present.

**Conclusion:** the database is designed to reject unverified or mismatched payment results, but AzamPay/mobile-money settlement is not live. Keep digital payment options disabled until provider onboarding, signed callback verification, secrets and end-to-end reconciliation tests are complete.

## Order, payment and inventory reconciliation audit (2026-12-15)

A read-only production audit was performed against the live Supabase database and deployed `whatsapp-webhook` v92. No production rows were changed.

- Current test data: 2 orders and 2 order-item lines. Each order's stored total matches its item-line total (TZS 25,000 each).
- Historical exception: `KM-20261212-D163A645` is `completed` while its payment status remains `unpaid`. This is a pre-existing test record and was not silently edited. The second test order is `cancelled` / `unpaid`, which is consistent.
- Current order-status guards are in place: the WhatsApp prepare/confirm path and authenticated seller status path both reject completion unless `payment_status='paid'`; transitions are restricted to pending → confirmed/cancelled and confirmed → completed/cancelled. The WhatsApp path requires a one-time confirmation code and writes an audit record.
- COD collection is a separate owner/manager operation. It requires the exact order total, a cash-on-delivery order and a confirmed/completed order; it records a verified `cash_on_delivery` payment and labels the evidence as merchant-confirmed cash, not a bank or mobile-money callback.
- Payment reconciliation snapshot: 0 payment intents, 0 payment events and 0 refunds. No real provider transaction or callback has been tested. AzamPay activation remains blocked pending merchant onboarding, credentials and signed callback verification.
- Inventory reconciliation snapshot: 1 active inventory location, but 0 inventory-product tracking settings, 0 inventory balances and 0 inventory movements. The order-item insert trigger reserves stock only for products explicitly configured with inventory tracking. Therefore the current test product has not yet exercised tracked-stock reservation, release or sale-commit end to end.
- Stock transfer snapshot: 0 transfers and 0 receipts. The transfer workflow's real production lifecycle has not yet been exercised in this project.

### Reconciliation actions still required

1. Preserve the historical completed/unpaid test order as an audit exception unless the owner explicitly authorizes a documented correction; do not fabricate a payment event to make it appear paid.
2. Configure inventory tracking and opening balances for a dedicated test product/location, then run a controlled end-to-end test for reservation, cancellation release, paid completion sale-commit, insufficient stock and idempotent retries.
3. Run a controlled stock-transfer test covering dispatch, partial receipt, damaged/lost units, final reconciliation and ledger/balance equality.
4. Complete a real COD acceptance test and a provider-backed Mobile Money acceptance test only after the respective live merchant/provider setup exists.
5. Keep the broad launch decision unchanged: no live WABA acceptance, no verified mobile-money provider callback, and no completed tracked-inventory/transfer acceptance evidence yet.

## Inventory and inter-branch transfer rollback acceptance tests (2026-12-15)

The live database workflows were exercised in isolated SQL transactions and then rolled back. No production inventory, order, operator, location, transfer, receipt or movement rows were retained.

- **Order inventory reservation: PASS (rollback-only).** Enabling tracking for a dedicated test product and creating a 2-unit order reserved 2 units without reducing on-hand stock. Cancelling the order released the exact 2 reserved units and wrote one matching `release` ledger movement.
- **Paid order completion: PASS (rollback-only).** A 3-unit order reserved 3 units. After the test order was marked paid and confirmed, completion reduced on-hand from 10 to 7, cleared the reservation and wrote one matching `sale_commit` movement with both on-hand and reserved deltas of -3.
- **Insufficient stock: PASS (rollback-only).** An 8-unit order against the remaining 7 units was rejected by the reservation trigger; the failed order-item insert did not persist.
- **Transfer creation, dispatch and receiving: PASS (rollback-only after fixes).** A 6-unit transfer deducted 6 from source stock; a partial receipt (2 good, 1 damaged) left 3 in transit; a final receipt (1 good, 2 lost) closed the transfer. Destination stock increased by 4 total, with 1 damaged unit blocked. The ledger contained one matching `transfer_out` (-6) and one `transfer_in` (+3 good plus 1 damaged; blocked +1).
- **Transfer retry and safety guards: PASS (rollback-only).** Repeating the same receipt request returned a duplicate result without adding stock; a second transfer-creation request with the same request ID returned the existing transfer; repeating dispatch did not deduct source stock twice; over-receipt and a sender without an active owner/manager operator record were rejected.
- **Production cleanup verification:** counts for inventory settings, balances, movements, transfers, receipts and synthetic operator/location records were all zero after rollback.
- **Transfer RPC privilege check:** all three transfer RPCs are SECURITY DEFINER with an empty search_path; `anon` and `authenticated` cannot execute them directly, while `service_role` can.

### Transfer creation defect found and corrected

The first rollback test exposed a defect in `whatsapp_create_stock_transfer`: the same PL/pgSQL variable held the operator role and the status returned by a duplicate-request lookup. When no duplicate row existed, `SELECT INTO` nulled that variable, so the first transfer event attempted to write a null actor role. The function now keeps `v_operator_role` and `v_existing_status` separate. A follow-up compatibility correction leaves `GREATEST(...)` unqualified because PostgreSQL treats it as a special SQL expression, not a schema-qualified function.

Production migrations applied and recorded:

- `20261215182429_fix_stock_transfer_request_operator_role_scope`
- `20261215182459_fix_stock_transfer_greatest_expression`

Matching SQL files are committed under `supabase/migrations/` in this repository. The test transactions were deliberately rolled back; these are not live stock acceptance records.

### Remaining evidence gaps

- The current shop still has no configured production inventory-tracking settings or opening balances. The tests validate the workflow logic with synthetic rows, not the merchant's real stock records.
- No live WhatsApp merchant connection or provider-backed payment acceptance test has been completed.
- The Supabase Security Advisor still reports the known Auth leaked-password-protection warning. Its private-schema RLS/no-policy INFO findings are not treated as public exposure; continue to verify that `private` is excluded from PostgREST exposed schemas.

**Additional multi-location acceptance test (rollback-only):** a 6-unit order was split across two active locations with 4 and 5 available units. Reservation allocated 4 + 2; cancellation released both exact allocations. A second 6-unit paid/completed test order committed the 4 units from the primary location and 2 from the secondary location, with two per-location `sale_commit` ledger entries. The post-test audit again confirmed zero retained synthetic settings, balances, movements, orders, operators, locations, transfers or receipts.

**WhatsApp command wiring review:** the deployed `whatsapp-webhook` v92 contains the manager command handlers and help entries for `UGAVI ANZA`, `UGAVI TUMA`, `UGAVI POKEA` and `OMBI UGAVI`. Database-side role checks require an active owner/manager for transfer creation and dispatch; receipt accepts an active operator and additionally checks staff assignment to the destination location. This confirms code-path wiring, not live WhatsApp acceptance: the production shop-connection and inbound-webhook counts remain zero.
## WhatsApp stock adjustment guard fix (2026-12-15)

A focused review of the live WhatsApp inventory RPC found that whatsapp_inventory_adjust_stock checked reserved stock but did not include blocked stock (for example, damaged units) in its guard or returned available quantity.

- The RPC now locks and reads on_hand, reserved and blocked together.
- A reduction is rejected if the resulting on-hand quantity would fall below reserved + blocked.
- The response now reports available = on_hand - reserved - blocked, consistent with the inventory balance model.
- Existing owner/manager authorization, request-ID idempotency, append-only movement ledger, SECURITY DEFINER setting and empty search_path are preserved.
- anon and authenticated cannot execute the RPC; service_role retains execution access.

Production migration applied and recorded: 20261215183031_fix_whatsapp_inventory_blocked_stock_adjustment.

**Rollback-only acceptance test: PASS.** With synthetic values (on-hand 10, reserved 2, blocked 3), reducing by 6 was rejected; reducing by 5 succeeded and reported available 0; adding 2 succeeded and reported available 2; replaying the same request ID was recognized as a duplicate. The transaction was rolled back, and the post-test audit confirmed zero inventory settings, balances, movements and synthetic operator rows remain.

This validates the RPC logic, not live WhatsApp operation. The production shop still has no connected WABA and no real stock opening balances.
## WhatsApp multi-location inventory commands (2026-12-15)

Added explicit location selection to WhatsApp inventory management. Merchants can list active locations, inspect one location, and set/add/reduce stock only after naming the intended branch or warehouse.

- MAENEO STOCK / STOCK LOCATIONS lists only locations the operator is allowed to see, including on-hand, reserved, blocked and available totals.
- STOCK ENEO <location> / STOCK AT <location> returns tracked product balances for that location only.
- WEKA STOCK <product> | <quantity> | <location>, ONGEZA STOCK ... and PUNGUZA STOCK ... route adjustments to the named location.
- Legacy two-field stock write commands are no longer silently routed to the first active location; the merchant is prompted to specify a location.
- Owners and managers can operate across their shop's active locations. Staff can list, inspect and update only locations explicitly assigned in whatsapp_operator_location_access.
- All writes lock the product and balance rows, enforce reserved + blocked stock floors, use request-ID idempotency and append an inventory movement.
- New RPCs are SECURITY DEFINER with empty search_path; direct execution is revoked from PUBLIC, anon and authenticated and granted only to service_role.

Applied migrations: 20261215184036_whatsapp_multi_location_inventory_commands and 20261215184138_guard_null_action_in_multi_location_stock. Matching SQL migration files are committed under supabase/migrations/.

**Rollback-only acceptance test: PASS.** The test created a temporary second warehouse, owner and staff operators, then checked set/add, duplicate request replay, reserved+blocked floor enforcement, staff access to the assigned warehouse, denial for an unassigned warehouse, scoped location listing and scoped stock view. All synthetic rows were rolled back; post-test counts for inventory settings, balances, movements, temporary location, test operators and test access rows were zero.

WhatsApp webhook deployment: version 93 ACTIVE. This confirms deployment/compilation, not live Meta message acceptance. No connected WABA or production opening stock exists yet; no real inventory values were changed.
### Multi-location Meta catalogue availability cross-check

Verified the existing private.whatsapp_product_catalog_snapshot function: when inventory tracking is enabled, catalogue availability is derived from the sum of available units across all active locations, not from the first location. Because available excludes reserved and blocked stock, the product remains in stock while any active location has sellable units and becomes out of stock only when all active locations have zero available units.

**Rollback-only test: PASS.** A temporary two-location stock setup showed the product as in stock while one location had available units, then out of stock after the last available units were removed. The inventory_balances trigger queued the corresponding out-of-stock catalogue snapshot. All test rows were rolled back; inventory settings, balances, movements and temporary location counts returned to zero.

This confirms the database-to-catalogue availability snapshot path. Actual Meta catalogue delivery still requires an onboarded WhatsApp Business Account and a successful live sync.

## Native WhatsApp product gallery and cart handoff (2026-12-16)

- The customer command `BIDHAA` / `PRODUCTS` now prefers Meta WhatsApp Cloud API's native `interactive.product_list` message when the connected shop has synced retailer IDs in `private.whatsapp_catalog_items`.
- The lookup is scoped by both the exact `shop_id` and `catalog_id`; at most 30 mapped retailer IDs are included in one product-list message. The customer sees Meta Catalog product cards with product photos and can add items to the WhatsApp cart.
- If there are no mapped items, the mapping lookup fails, or Meta rejects the product-list send, the webhook falls back to the existing `catalog_message`, which opens the connected catalogue inside WhatsApp.
- The existing inbound WhatsApp `order` handler accepts `product_retailer_id` + quantity, validates each retailer ID as a UUID, aggregates duplicate lines, and calls `create_public_order` with a deterministic request ID derived from the Meta message ID. This preserves retry-safe order creation and server-side product/availability checks.
- Webhook deployment: `whatsapp-webhook` v95 ACTIVE, `verify_jwt=false`; the handler verifies Meta's HMAC signature and applies sender rate limits.
- GitHub source commit for the initial native product-list flow: `a75c958a64ab687adbd63154f1325ac0e6ef1be6`.
- Meta's official commerce guide documents `product_list` messages with up to 30 catalog products, product images/details, customer cart selection and cart submission; product/catalog messages are customer-initiated conversation messages, not proactive notifications.
- **Not live-accepted yet:** production currently has 0 connected WhatsApp shops and 0 catalogue item mappings. No WABA credentials/catalog are connected, so no real customer has received this product list. Complete Meta onboarding, connect each merchant's own catalogue to their WABA, sync real products with valid HTTPS images, then test product-list delivery and cart webhook receipt on a dedicated test shop.

## Product variants, Meta catalogue and WhatsApp cart (2026-12-16)

- Product definition foundation remains in `private.product_variants`, with SKU, option name, JSON attributes (colour/size/model), optional price override and active flag. Owner-authenticated RPCs list/save/activate variants.
- Extended `public.order_items` with `variant_id`, `variant_name_snapshot` and `variant_attributes_snapshot`. Extended `create_public_order` to accept optional `variant_id`, validate that it belongs to the selected parent product and shop and is active, apply variant price override, and persist immutable variant snapshots. Existing non-variant order payloads retain their original idempotency shape.
- Rollback-only SQL tests passed for variant price calculation, snapshot persistence, variant-aware idempotent replay and rejection of a changed payload. Legacy no-variant order creation and replay also passed. Test rows were rolled back.
- Added private `whatsapp_catalog_variant_items` mapping table and catalogue snapshot data containing active variants. Variant changes queue a parent-product catalogue sync.
- `whatsapp-catalog-sync` now upserts each active variant into the connected Meta catalogue as a separate retailer SKU, using the parent product UUID as the product-group identifier and passing size/colour/model attributes. It removes stale inactive variant catalogue items and saves the mapping only after the full active-variant batch is sent successfully.
- `whatsapp-webhook` now includes synced variant SKUs in the native WhatsApp product list. When a customer submits the WhatsApp cart, the webhook resolves each retailer SKU to the correct parent `product_id` and optional `variant_id`, then sends the mapped lines to `create_public_order`. Unknown/stale SKUs are rejected.
- Initial deployments for this phase were `whatsapp-webhook` v95 and `whatsapp-catalog-sync` v7; see the independent variant inventory section below for current versions.
- Rollback-only tests passed for variant catalogue snapshot and queue trigger; order variant pricing/snapshots/idempotency; no synthetic variant rows or mapping rows remain.
- **Initial limitation, now superseded:** at the time this section was first implemented, variants inherited parent-product stock. The independent variant inventory engine below now supplies separate stock balances and reservation/release/commit per variant.
- **Not live-accepted yet:** production currently has 0 connected WhatsApp shops, 0 catalogue item mappings and 0 configured variants. Meta onboarding and WABA connection are still required before actual customer-facing catalogue sync, image rendering, product-list/cart delivery and end-to-end checkout can be verified.

## Independent variant inventory engine (2026-12-16)

- Added private `inventory_variant_balances`, keyed by shop, location and variant, with on-hand, reserved, blocked and generated available quantities. Existing parent-product balances and rows were left intact.
- Added a composite foreign key to ensure every variant balance and variant movement belongs to the same shop and parent product. Variant inventory movements share the append-only `inventory_movements` ledger through nullable `variant_id`.
- Updated order-item reservation so a tracked variant order reserves only that exact variant across active inventory locations. Legacy order items without `variant_id` continue reserving parent-product inventory.
- Updated order finalization so cancellation releases the exact variant reservation and completion commits it (decrements on-hand). Ledger rows preserve variant identity for reconciliation.
- Added service-role-only WhatsApp RPCs to set/add/subtract stock for a named variant at an authorized location and to report per-variant stock. Staff location restrictions, shop scoping, request idempotency, and reserved/blocked quantity guards are enforced server-side.
- WhatsApp manager commands: `WEKA VARIANT STOCK bidhaa | variant | kiasi | eneo`, `ONGEZA VARIANT STOCK ...`, `PUNGUZA VARIANT STOCK ...`, `STOCK VARIANTS`, and `STOCK VARIANTS ENEO jina`.
- Catalogue snapshots now include whether stock tracking is enabled and the available stock for each variant. Meta catalogue sync marks each variant in-stock only when the parent product is available and (if tracking is enabled) that variant has available stock. Variant balance changes enqueue catalogue refresh.
- Rollback-only SQL tests passed: variant reservation, cancellation release, completion sale-commit, exact ledger deltas, insufficient-stock rejection without residual stock or ledger changes, and legacy parent-product reservation/release compatibility. Catalogue snapshot test confirmed variant stock, variant price, and availability fields. All QA rows were rolled back.
- Security checks: variant balance table has RLS enabled; anon/authenticated have no direct table access; stock mutation/report RPCs are executable by service_role only. Existing private-schema RLS-without-policy advisor notices are consistent with the project's private-table access pattern.
- Active deployments: `whatsapp-webhook` v96 and `whatsapp-catalog-sync` v8. The GitHub quality workflow passed for the webhook command update.
- **Not live-accepted yet:** no connected WABA/catalogue or real variants exist in the production shop. A real WhatsApp stock command, Meta stock sync, native catalogue delivery and customer cart-to-order acceptance test still require Meta onboarding and a connected test WABA.

- Checkout guard: `create_public_order` now rejects a line for a product that has active variants unless the customer selects one exact variant. Products with no active variants retain the legacy no-variant order path. Product-row locking is acquired before checking active variants, and the variant activation/deactivation RPC also locks the parent product to serialize concurrent catalogue changes. Rollback-only tests passed for legacy no-variant orders, required-variant rejection and valid variant order snapshots.


## Variant-aware procurement and inspected goods receiving (2026-12-16)

- Extended `private.whatsapp_purchase_order_items` with `variant_id` and immutable `variant_name_snapshot`; variant rows reference the same shop/product/variant composite key.
- Replaced the former one-product-per-PO uniqueness rule with separate partial unique indexes: one legacy product line per PO and one line per distinct variant. A PO can now contain multiple variants of the same parent product without changing existing non-variant PO lines.
- Extended `private.whatsapp_purchase_receipts` with `variant_id`. Supplier receipts retain exact variant identity while legacy receipts remain nullable and unchanged.
- Added `whatsapp_create_variant_purchase_order_by_name`, which derives shop and operator role from the verified WhatsApp sender hash, requires an active owner/manager, and creates a draft PO line for an active product variant.
- Added `whatsapp_receive_variant_purchase_order_inspected`, which requires a submitted PO, matches the exact product + variant line, locks the PO/item/balance, prevents over-receipt, and records partial/final receipts. Good units enter the exact variant's on-hand stock; damaged units are added to blocked stock. Each receipt creates an append-only variant-aware inventory movement.
- Purchase-order snapshots now include the variant name. Existing PO approval, supplier invoice, payment-record and legacy receiving workflows remain in place.
- WhatsApp commands:
  - `PO ANZA VARIANT supplier | bidhaa | variant | kiasi | gharama ya kipande`
  - `PO POKEA VARIANT KAGUZI PO-REF | bidhaa | variant | zilizofika | zilizoharibika | eneo | maelezo`
  - Both commands use the existing PO approval and supplier lifecycle. English aliases: `CREATE VARIANT PO ...` and `RECEIVE VARIANT PO ...`.
- Rollback-only QA passed: variant PO creation; partial receipt; damaged-unit blocking; idempotent receipt replay; rejection of reused request IDs with changed payload; final receipt; exact on-hand/blocked/available reconciliation; two ledger movements with matching deltas; and three PO lines for the same parent product (two distinct variants plus one legacy line). All synthetic QA rows were rolled back and verified absent.
- Security verification: both new RPCs are executable by `service_role` only; `anon` and `authenticated` cannot execute them. Shop and owner/manager role are resolved inside the database from the sender hash. Existing dashboard variant RPCs still require `auth.uid()` and verify shop ownership.
- Active deployment: `whatsapp-webhook` v101 (`verify_jwt=false`; Meta signature and internal sender/role checks remain in the handler). GitHub quality checks passed for webhook command/help commit `78d4eba80404c358b06318364950123ab85765f1` (run #929), procurement migration commit `3dc9fbe31556f36d7618d414a3ed71b986452b6a` (run #925), and PO snapshot commit `530d4c044f0738c948717902ce699db8b8872125` (run #927).
- **Not live-accepted yet:** production currently has zero active WhatsApp merchant operators and zero connected WABA shops. The RPC flow was tested through rollback-only database QA, but actual WhatsApp message handling, Meta WABA delivery, supplier workflows and live stock acceptance still require merchant onboarding and a connected test WABA.


## Variant-aware supplier claims, returns and replacements (2026-12-16)

- Extended supplier claims, claim replacement receipts and claim returns with `variant_id`; claims also retain `variant_name_snapshot`. Existing non-variant claims remain nullable and supported.
- The legacy `CLAIM FUNGUA PO | bidhaa | kiasi | sababu` command now selects only a non-variant PO line. If the PO line is a variant, the database refuses to guess and requires the exact variant-specific command.
- Added `whatsapp_open_variant_supplier_claim`. It resolves the merchant shop and owner/manager role from the linked WhatsApp sender hash, selects the exact PO product + variant line, and limits claim quantities to damaged units from the exact inspected receipt after earlier claims.
- Supplier replacement receipt now adds good/damaged quantities to the exact variant balance when the claim is variant-based; damaged replacements enter blocked stock. Legacy replacement claims continue using parent-product inventory.
- Supplier return now removes blocked units from the exact variant balance and writes a variant-aware `adjustment_out` ledger entry. Legacy returns continue using parent-product inventory.
- Claim snapshots now include variant name; WhatsApp `CLAIMS` lists product and variant separately. New command: `CLAIM FUNGUA VARIANT PO-REF | bidhaa | variant | kiasi | sababu`. Existing `CLAIM JIBU`, `CLAIM BADILISHA` and `CLAIM RUDISHA` commands automatically use the exact variant attached to the claim.
- Rollback-only QA passed: open variant claim from inspected damaged receipt; reject over-claim by exact damaged quantity; return damaged variant units; receive replacement units with good/damaged split; replacement settlement after all good units arrive; exact variant stock and ledger reconciliation; idempotent replay; and legacy non-variant claim/replacement compatibility. All synthetic QA rows were rolled back and verified absent.
- Security: variant claim creation resolves the shop and role inside the database and is service-role-only. Claim, replacement and return mutation RPCs are not executable by `anon` or `authenticated`. Private tables retain RLS with no direct public policies.
- Active deployment: `whatsapp-webhook` v102 (`verify_jwt=false`; Meta HMAC signature verification, sender linking, role checks and rate limits remain in place). The webhook change is committed as `dc53cc113f293330f289c7806090aa79b1891e0b`; the migration file is committed as `3bbb9eb94c47901d5121712e438bd5b33e79e636`. GitHub did not return a workflow run/status for these latest commits, so do not treat this particular code change as CI-verified yet.
- **Not live-accepted yet:** no active WhatsApp merchant operators and no connected WABA shop are present. Actual WhatsApp claim commands and supplier replacement delivery still require a connected test WABA and live acceptance testing.
