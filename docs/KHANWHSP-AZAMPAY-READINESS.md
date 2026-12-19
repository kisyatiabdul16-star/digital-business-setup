# KhanWHSP — Customer Sale Payment Policy

Status: **out of scope; no customer-to-merchant sale payment integration is authorized for Khan Digital.**

This decision applies to the `digital-business-setup` / Khan Digital Supabase project (`mrtfagryspzupulbutra`). It does not change or authorize payment behavior in the separate Khan Market / Khan E-Commerce & Ecosystem project.

## Product boundary

Khan Digital is a WhatsApp-first business operating system. It may support catalogue discovery, order creation and tracking, stock, delivery coordination, suppliers, purchasing, operating expenses, internal business accounting and reporting.

Customer-to-merchant sale payments must be arranged and completed directly between the customer and the merchant, outside Khan Digital.

Khan Digital must not:

- collect, receive, hold, route, intermediate, settle, verify or confirm customer sale payments;
- integrate AzamPay or another payment gateway for customer checkout;
- collect or verify cash-on-delivery, mobile-money or bank-transfer payments;
- record customer sale payment receipts or customer debt/credit balances;
- initiate, process, approve or reconcile customer sale refunds.

## Engineering requirements

- Do not add provider credentials, checkout endpoints, payment callbacks, payment-intent flows or payment-result RPC calls for customer sales.
- Do not treat a WhatsApp message, screenshot, browser redirect or customer-supplied status as payment evidence.
- Order lifecycle and fulfillment must not depend on a Khan Digital payment-verification event.
- Keep any historical payment or customer-credit records intact. This policy does not authorize deletion or alteration of historical data.
- Merchant-to-supplier commitments, supplier invoices, procurement, business expenses and employee payroll are separate internal business workflows and may be supported.
- Do not confuse supplier finance with customer sale payment collection.

## Existing historical artifacts

Older payment-related migrations, functions, records or documentation may remain in the repository or database for audit and historical compatibility. Their presence is not approval to use them in new customer workflows. Any production database permission changes or historical data migration require a separate reviewed change plan.

## Release gate

AzamPay and every other customer-sale payment provider are **not launch dependencies and must remain unused** by Khan Digital. A future product-policy change would require explicit approval, a separate architecture/security review and a new decision recorded here before any implementation begins.
