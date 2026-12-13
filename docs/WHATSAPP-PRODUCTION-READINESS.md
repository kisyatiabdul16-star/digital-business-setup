# KhanWHSP production readiness checklist

This checklist separates code that is already deployed from third-party onboarding and acceptance work that must happen before public launch.

## 1. Meta / WhatsApp activation

- [ ] Complete Meta Business Verification and the required Tech Provider / App Review process.
- [ ] Create or select the Khan Digital Meta app and configure WhatsApp Business Platform.
- [ ] Configure Embedded Signup and the required approved permissions.
- [ ] Add the real App ID, App Secret and Embedded Signup Config ID to Supabase Edge Function secrets. Never put these values in frontend code, GitHub commits or WhatsApp messages.
- [ ] Complete Embedded Signup for one controlled test merchant.
- [ ] Confirm the WABA and business phone number are active and subscribed to the `messages` webhook.
- [ ] Attach a Commerce Catalog and verify product sync.
- [ ] Run the customer and merchant acceptance tests in `WHATSAPP-STORE-MANAGER.md`.

## 2. WhatsApp Flows

- [ ] Create and publish a checkout/delivery Flow in WhatsApp Manager for the test WABA.
- [ ] Use the currently recommended Flow JSON and Data API versions from Meta's documentation; Data API 4.0 introduced additional endpoint security checks.
- [ ] If a dynamic data-exchange endpoint is used, implement Meta's encrypted request/response protocol, generate a dedicated key pair, upload the public key and keep the private key only in Supabase secrets.
- [ ] Test Flow launch, validation errors, submit response, webhook replay and unsupported-client fallback.
- [ ] Do not enable the Flow for production until the exact WABA Flow ID and endpoint are configured and verified.

## 3. Payments / AzamPay

- [ ] Open the official [AzamPay developer resources](https://azampay.com/developers) and create a merchant/developer account.
- [ ] Obtain sandbox credentials and the official Tanzania checkout/MNO API contract.
- [ ] Confirm the exact authentication process, required merchant identifiers, supported operators, amount/currency rules, callback URL contract and callback signature-verification procedure with AzamPay.
- [ ] Add credentials only through Supabase Edge Function secrets.
- [ ] Implement and test checkout initiation, provider callback authentication, exact amount/currency/reference matching, duplicate callback idempotency, failure, timeout and refund handling.
- [ ] Complete sandbox tests before enabling live collection.
- [ ] Never mark an order paid from a customer message, screenshot or unverified transaction reference. The current payment lifecycle deliberately requires trusted verification.

## 4. Courier / delivery operations

- [ ] Register a controlled test courier from the merchant's WhatsApp number using `COURIER JIUNGE | Jina | Eneo | Aina ya chombo`.
- [ ] Have the merchant assign a confirmed order to that courier using `DELIVERY REJEA | assigned | Jina | Simu`.
- [ ] Verify that only that courier can see and update the assigned job.
- [ ] Test acceptance, pickup, in-transit, delivered and failed transitions.
- [ ] Test re-assignment and customer tracking.
- [ ] Confirm delivery fees, courier payouts, dispute handling, proof-of-delivery and area-based automatic matching before enabling a multi-courier marketplace.
- [ ] Live GPS tracking and out-of-window automated customer notifications require separate consent, infrastructure and approved WhatsApp message templates.

## 5. Security and operational release

- [ ] Enable Supabase leaked-password protection in Auth settings.
- [ ] Review the existing `seller_update_order_status` SECURITY DEFINER warning and retain it only while its ownership checks and dashboard use remain valid.
- [ ] Keep private schema tables RLS-enabled with direct API grants revoked; expose only narrow service-role RPCs.
- [ ] Review Meta privacy policy, terms, opt-in/opt-out, data retention and Tanzania legal obligations.
- [ ] Configure monitoring/alerts for failed webhooks, catalogue sync, payment callbacks and stuck fulfillment jobs.
- [ ] Run load, retry, duplicate-event, permission-boundary and recovery tests against a staging WABA and sandbox payment account.

## Current verified boundary

The application code and database foundations for catalog ordering, inventory, debt ledger, business reports, delivery fulfillment, courier commands, staff invitations/revocation, shop profile changes, product availability, categories and WhatsApp product-photo upload are deployed. This does not mean live WhatsApp, Flows or payment-provider acceptance is complete: the project currently has zero active merchant WABA connections, and AzamPay credentials/callback specifications have not been supplied.
