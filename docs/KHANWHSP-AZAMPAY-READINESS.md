# KhanWHSP — AzamPay Integration Readiness

Status: **provider adapter pending official Tanzania API contract and KhanWHSP-specific sandbox credentials**.

This document applies only to the `digital-business-setup` / KhanWHSP Supabase project (`mrtfagryspzupulbutra`). It does not authorize or reuse credentials from Khan Market / Khan E-Commerce & Ecosystem.

## What can be built without credentials

- Keep the payment-intent lifecycle provider-neutral and idempotent.
- Keep one active payment intent per order.
- Keep payment confirmation server-only; never mark an order paid from a browser redirect, WhatsApp message, screenshot, or client-supplied status.
- Preserve append-only payment and refund audit events.
- Add a provider adapter only after its exact request, response, authentication, callback signature, and transaction-status contract are verified against AzamPay's official Tanzania documentation.
- Test adapter logic with mocked HTTP responses while credentials are absent.

## What cannot be fabricated

AzamPay must issue the application/merchant credentials and grant the appropriate sandbox or production access. KhanWHSP cannot generate a valid Client ID, Client Secret, API Key, merchant account, or production approval itself.

## Required onboarding inputs

Store these only as Supabase Edge Function secrets for this KhanWHSP project (never in Git, browser code, WhatsApp messages, or SQL rows):

- AzamPay environment (sandbox or production)
- Client ID
- Client Secret
- API Key, if required by the assigned API product
- App/merchant name or ID, if required by the assigned API product
- Callback verification secret or public-key material, only as specified by AzamPay
- Approved callback URL and any IP allowlist requirements

Do not set placeholder values as if they were real credentials. Do not enable checkout while required secrets or callback verification are absent.

## Required provider contract before live adapter implementation

Obtain the official Tanzania API specification for the selected AzamPay product and confirm:

1. Authentication URL, method, request fields, token expiry and refresh rules.
2. Checkout URL, method, exact JSON schema, phone-number format, provider identifiers and amount units.
3. Whether the API is push checkout or hosted checkout, and the authoritative response/reference fields.
4. Callback URL registration, HTTP method, exact payload schema, signature/HMAC/public-key verification, timestamp/replay rules and retry behavior.
5. Transaction status inquiry endpoint and its authoritative status mapping.
6. Refund/disbursement endpoint, refund reference, amount semantics, and reconciliation behavior.
7. Sandbox test numbers, test outcomes and expected callback examples.

Never infer callback authenticity from the callback body alone. Never accept a browser return URL as proof of payment.

## KhanWHSP payment invariants

- Create checkout only from a server-side payment intent already bound to the correct order, shop, customer, amount and currency.
- Use the internal external reference as a unique idempotency reference.
- Verify provider status server-to-server before calling the payment-result RPC.
- Require exact amount and currency equality.
- Reject stale/cancelled/non-payable orders and duplicate provider transaction IDs.
- A repeated identical verified callback must be idempotent; a conflicting replay must be rejected and audited.
- Refunds must be amount-bounded, reference-idempotent and ledgered; partial refunds must not incorrectly mark the entire order refunded.
- Cash-on-delivery collection remains a separate merchant-confirmed flow.

## Verified public references

- AzamPay developer overview: https://azampay.com/developers
- AzamPay Payment Gateway API overview: https://azampay.com/products/payment-gateway
- AzamPay Checkout product overview: https://azampay.com/products/checkout
- AzamPay contact for Tanzania onboarding and the official Tanzania API contract: https://azampay.com/contact

The public overview confirms REST APIs and sandbox availability, but it does not expose the full Tanzania request/callback contract on the page. Therefore no guessed endpoint or callback schema is implemented from marketing examples.

## Release gate

AzamPay remains **disabled** in KhanWHSP until the official contract is reviewed, KhanWHSP-specific sandbox credentials are stored securely, signature verification is implemented, and sandbox success/failure/duplicate/replay/refund tests pass. Production additionally requires AzamPay's merchant KYC/approval and production credentials.
