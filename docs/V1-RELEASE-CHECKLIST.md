# KhanWHSP / Khan Digital — V1 Release Checklist

This checklist closes the first release. It is a release/verification plan, not a new feature roadmap. Do not add new major modules to V1 unless a release-blocking defect requires it.

## Product boundary

- Customers discover a connected shop, browse its WhatsApp catalogue, send an order, provide delivery details and follow order updates in WhatsApp.
- Merchants use WhatsApp for ordinary daily work: catalogue/product updates, orders, customers, stock, delivery and business summaries.
- The web pages are currently transitional support for seller account creation, shop setup and Meta Embedded Signup. They are not the intended day-to-day customer or merchant journey.
- A feature is not "live" merely because its database function or webhook command exists. Mark it live only after the complete path is tested with an actual connected WhatsApp Business Account.

## Current verified engineering state (2026-12-14)

- Supabase production project status: ACTIVE_HEALTHY.
- Database migrations for the current release, including branch transfer partial receiving, are applied.
- Edge Functions currently listed as ACTIVE: whatsapp-webhook v53, whatsapp-platform v4, whatsapp-catalog-sync v2, whatsapp-link v2, whatsapp-notification-worker v2, whatsapp-notification-status v1 and public-order v2.
- GitHub Actions quality run #600 passed, including static checks and the WhatsApp workflow contract checks.
- Database operational health snapshot currently reports 1 shop, 2 historical/test orders, 0 WhatsApp connections, 0 inventory balance rows, 0 inventory movement rows, 0 webhook events and 0 notifications.
- Notification worker/scheduler is not operationally ready: pg_net is disabled, project URL/worker secret are absent and no notification schedule is active.
- No live WABA merchant/customer acceptance test has been completed. No payment provider credentials or verified provider callback test are present.

## Release gates — no public launch until all required gates pass

### 1. Meta / WhatsApp connection
- [ ] Complete Meta Business Verification and required Tech Provider / App Review / Advanced Access for the intended multi-merchant onboarding.
- [ ] Configure Meta app ID, app secret and Embedded Signup config ID in Supabase Edge Function Secrets (never in GitHub, browser code or chat).
- [ ] Configure the central assistant WhatsApp number, access token, verify token and sender HMAC secret in Supabase Secrets.
- [ ] Register the webhook callback and subscribe the app to the required WhatsApp webhook fields.
- [ ] Connect one real test WABA and a verified phone number; confirm the stored connection is active and the token is valid.
- [ ] Connect a Commerce Catalog and test product create, update, availability change and removal.
- [ ] Test customer catalogue request, native catalogue display, cart/order intake, delivery details, order tracking and merchant commands on real WhatsApp devices.
- [ ] Test webhook retries and duplicate deliveries without creating duplicate orders or stock movements.

### 2. Payment safety
- [ ] Choose and contract a payment provider supported in Tanzania.
- [ ] Configure credentials only in Supabase Secrets.
- [ ] Verify signed provider callbacks, exact amount/currency/transaction reference, idempotency and rejected-callback audit.
- [ ] Prove that an order cannot become paid from a WhatsApp message, screenshot, manual command or unverified payment intent.
- [ ] Keep unsupported providers disabled. Cash-on-delivery is not a verified digital payment.

### 3. Security and account readiness
- [ ] If/when the Supabase project is upgraded to Pro or above, enable leaked-password protection in Auth settings (the current organization is on the Free plan, where this feature is unavailable). Until then, enforce strong password length, rate limits/CAPTCHA and account monitoring as compensating controls.
- [ ] Keep the seller order-status RPC's authenticated access only if required by the seller dashboard; it checks auth.uid() and shop ownership. Review the SECURITY DEFINER warning as an intentional, guarded seller action rather than blindly revoking it and breaking seller order management.
- [ ] Confirm all private schemas remain inaccessible directly to anon/authenticated; service-role-only RPCs remain narrowly scoped.
- [ ] Configure production SMTP and Auth CAPTCHA/rate controls before public acquisition.
- [ ] Confirm privacy policy, terms, support contact and data-retention practices are accurate for the operating business.
- [ ] Test backup/restore and document the recovery owner.

### 4. End-to-end acceptance
- [ ] New seller can register, create one shop and link an operator.
- [ ] Seller can add/update/disable a product and image.
- [ ] Customer can discover the shop and place an order without being sent to a separate storefront for the WhatsApp purchase journey.
- [ ] Seller can confirm, cancel and complete orders with correct inventory reservation/release/commit.
- [ ] Delivery, staff permissions, supplier and branch features fail safely when roles or stock are invalid.
- [ ] Reconciliation snapshots show no unexplained order, payment, inventory, transfer or webhook discrepancies.
- [ ] Test at least two independent shops and two independent seller/operator accounts to prove tenant isolation.
- [ ] Test on low-end Android devices and slower mobile data connections.
- [ ] Record defects, fix release blockers and rerun CI before tagging V1.

## Known intentional limitations for V1

- Meta onboarding is still initiated through the transitional web manager; fully native WhatsApp onboarding must not be claimed until supported and acceptance-tested.
- Notification automation is not enabled until secrets, pg_net, schedule, WABA and approved templates/policies are ready.
- AzamPay or any other provider is not live without credentials, contract and callback acceptance tests.
- The current database has no populated inventory or stock-transfer test records, so those workflows still need controlled end-to-end acceptance tests.
- Free-tier infrastructure is suitable for a controlled pilot only; monitor quotas, backups, latency and costs before scaling a campaign.

## Release decision

**Current decision: NOT READY FOR PUBLIC LAUNCH.** The engineering foundation and automated checks are in place, but the Meta connection, real WhatsApp acceptance tests, payment provider verification and production account hardening are external release gates. Do not advertise the platform as fully live until these boxes are evidenced as complete.

The V1 objective is a small, reliable WhatsApp commerce workflow that merchants can learn quickly—not more modules.
