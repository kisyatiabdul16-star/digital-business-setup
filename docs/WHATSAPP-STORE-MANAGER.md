# Khan Digital WhatsApp Store Manager and Commerce Integration

## What is implemented in this engineering release

### Merchant management through the central Khan Digital Assistant
- Current transitional implementation: a seller links a personal operator WhatsApp number using a hashed 10-digit one-time code generated from the authenticated seller account. This dashboard-issued code is a temporary onboarding bridge; the target is native WhatsApp-first merchant registration, identity verification and store setup so a seller does not need the website for ordinary onboarding.
- Operator messages are mapped to one shop by a keyed HMAC of the WhatsApp sender ID.
- Supported commands: `MENYU`, `MUHTASARI`, `RIPOTI`, `BIDHAA`, `ODA`, `DENI`, `DENI ONGEZA`, `DENI LIPA`, `ONGEZA jina | bei`, `BEI jina | bei mpya`, `THIBITISHA ODA reference`, `KAMILISHA ODA reference`, `GHAIRI ODA reference`, `THIBITISHA code`, `GHAIRI code`.
- Price changes, product creation and order-status changes require a one-time confirmation code that expires after five minutes.
- Existing product and order tables and validation RPCs remain the only source of truth. The WhatsApp command router does not execute arbitrary SQL or AI-generated mutations.

### Tap-based merchant menu in WhatsApp
- A linked shop operator can send `MENYU` and receive a native WhatsApp interactive list with nine choices: business summary, products, recent orders, add product, change price, confirm order, complete order, cancel order and help.
- Selecting a choice routes to the existing manager RPCs and command validation; add/edit/order actions still use the existing one-time confirmation flow and permission checks.
- Add-product, price-change and order-reference actions return a short prompt showing the exact input format instead of forcing the seller to memorize every command.
- The interactive list is sent only after the sender is resolved as a linked shop operator. Unlinked senders continue to receive the normal secure onboarding instructions.
- Meta interactive list messages are service-window messages: the operator must have messaged the assistant within the preceding 24 hours. No unapproved marketing template is sent.

### Per-shop WhatsApp Business Platform onboarding
- Current transitional implementation: Meta Embedded Signup is initiated from the authenticated web manager. The target is to launch and complete supported onboarding from a WhatsApp-led guided journey, using Meta's approved Embedded Signup/Flow capabilities where available; no unsupported in-chat provisioning is assumed.
- Embedded Signup is launched using Meta configuration ID and the current v5 session format (`extras: { version: "v5" }`).
- The signup handler accepts the v5 `messaging_account_ids` session field and retains compatibility with legacy `waba_id` responses. It stores the WhatsApp Business app coexistence flag where provided.
- The backend exchanges the short-lived signup code server-side, verifies the phone number belongs to the returned WABA, checks granted permissions, subscribes the Meta app to the WABA webhook and stores the per-shop access token in Supabase Vault.
- A seller can select or attach an existing Commerce Catalog to the WABA. The business number and the seller's personal operator number are deliberately separate connections.

### Printable customer QR code
- The manager generates a QR code in the browser from the same verified Meta display phone number used for the store's wa.me link.
- The QR contains only the customer WhatsApp link and its pre-filled catalogue request. No phone number or link is sent to a QR-generation API.
- Shop operators can download a PNG or print a clean QR sheet from the manager page.
- The QR remains hidden unless the linked connection returns a valid public display phone number. The implementation never treats Meta's phone_number_id as a public telephone number.
- QRCode.js 1.0.0 is pinned to a fixed CDN URL with Subresource Integrity; its MIT license is retained by the upstream project.

### Shareable customer entry link
- After a shop connects its WhatsApp Business number, the manager page builds a customer-facing wa.me link from Meta's verified display phone number.
- The link pre-fills a short Kiswahili request for the product catalogue. The customer still chooses to send the message; this does not send unsolicited messages or add customers to a marketing list.
- The page supports copying the link and the device's native share sheet. If the browser does not permit clipboard access, the link remains selectable in a read-only field.
- The page does not infer a phone number from the Meta phone_number_id. If Meta does not return a valid display number, the share link stays hidden.

### Catalogue sync and customer ordering
- The existing Khan Digital `products` table remains the source of truth.
- Product insert, price/name/image/availability/category changes and deletion enqueue a durable private catalogue-sync job.
- The worker uses the local product UUID as Meta `retailer_id`, converts decimal prices to Meta's integer minor units, and uses Meta's `allow_upsert` behavior for updates.
- The worker processes a small batch concurrently, retries failed jobs with exponential backoff, and the claim RPC reclaims stale processing leases after ten minutes.
- When a customer messages a connected shop number, the webhook replies with a WhatsApp Catalog Message when the WABA catalogue is ready; otherwise it sends an in-WhatsApp unavailable/help menu. It does not send the customer to a public storefront as a substitute for the WhatsApp purchase journey.
- A WhatsApp catalogue `order` message is translated to the existing `create_public_order(...)` RPC. Prices and totals are recalculated from the Khan Digital database; the amount sent by WhatsApp is not trusted. The WhatsApp message ID creates a deterministic request ID to make retries idempotent.

## Meta and Supabase setup required before a live merchant pilot

The software and database endpoints are deployed, but **Meta credentials and access approval have not been configured in this project yet**. Do not call the integration live until the steps below have been completed.

### Create the Meta app and Embedded Signup v5 configuration
1. Create a Meta developer app for the Khan Digital business, add WhatsApp and Facebook Login for Business.
2. Complete Meta Business Verification and the Tech Provider / app verification path applicable to onboarding other businesses.
3. Create a Facebook Login for Business configuration whose login variation is WhatsApp Embedded Signup. Select WhatsApp Cloud API and WhatsApp Business App coexistence where available. For a new launch, choose the v5 session version; the browser launch sends `extras: { version: "v5" }`.
4. Configure the allowed website domain `kisyatiabdul16-star.github.io`, valid OAuth redirect/domain settings required by the Meta configuration, and the correct app roles for test merchants.
5. Submit the app for Advanced Access / App Review for the permissions required by the approved solution. Core WhatsApp onboarding uses `whatsapp_business_management` and `whatsapp_business_messaging`. Catalogue connection and item sync additionally need `catalog_management`; request that access separately if it is not available in the Embedded Signup token.
6. Save the app ID and Embedded Signup configuration ID. The app secret must remain server-side.

Meta's Embedded Signup v5 session data can include `messaging_account_ids`, `is_on_biz_app` and `primary_waac_ids`; the integration accepts v5 and the prior `waba_id` field for compatibility. Recheck Meta's versions page when releasing because Embedded Signup changes independently of Graph API versions.

### Supabase Edge Function secrets

Set secrets in **Supabase Dashboard → Edge Functions → Secrets**. Never put these in GitHub, HTML, JavaScript or chat.

**Meta platform app (needed for each merchant's signup):**
- `META_APP_ID`
- `META_APP_SECRET`
- `META_EMBEDDED_SIGNUP_CONFIG_ID`
- `META_GRAPH_API_VERSION` — currently set `v27.0`; recheck the Meta changelog before future deployments.

**Central Khan Digital Assistant number (needed for owners who manage their shop by messaging Khan Digital):**
- `WHATSAPP_PHONE_NUMBER_ID`
- `WHATSAPP_ACCESS_TOKEN`
- `WHATSAPP_VERIFY_TOKEN`
- `WHATSAPP_SENDER_HASH_SECRET`
- `WHATSAPP_ASSISTANT_DISPLAY_NUMBER` (optional display value)

The same `META_APP_SECRET` validates Meta webhook signatures. The per-shop business access tokens exchanged during Embedded Signup are stored in Vault by the backend; do not copy them into frontend settings.

Webhook callback URL:

`https://mrtfagryspzupulbutra.supabase.co/functions/v1/whatsapp-webhook`

Subscribe the Meta app to the WhatsApp Business Account `messages` webhook field, and use the verify token above. The webhook supports the central Assistant number and mapped customer-facing shop numbers.

### Commerce Catalog preparation
- Every shop needs a Commerce Catalog connected to its WABA.
- If Embedded Signup returns one existing WABA catalogue, the integration can select it automatically. If more than one is returned, the seller chooses one. If none exists, create one in Meta Commerce Manager and attach its Catalog ID from the Khan Digital dashboard.
- Only products with a valid public HTTPS image can be uploaded to Meta. The seller can upload a product image in the existing dashboard and the queue will retry.
- Test at least one product create, update, unavailable/available change and delete on a Meta test catalog before enabling real stores.

## Security and operational safeguards

- Private WhatsApp tables have RLS enabled and deny direct access to `anon`, `authenticated` and `service_role`. Narrow RPCs use `SECURITY DEFINER` with `search_path = ''` and service-role-only EXECUTE.
- Seller link codes are stored as SHA-256 hashes and expire after ten minutes.
- WhatsApp sender IDs are stored as keyed HMAC hashes, not raw numbers.
- Webhook signatures use `X-Hub-Signature-256`; provider message IDs are deduplicated.
- Catalogue sync jobs are private, idempotent and retried; stale processing jobs are reclaimed.
- Per-shop Meta tokens are stored in Supabase Vault and removed when the seller disconnects the account.
- Customer order payload prices are never trusted; the existing order function recalculates from Khan Digital products and enforces product availability and idempotency.
- Outbound customer messages are limited to user-initiated conversations / the allowed service window unless Meta-approved templates and any required opt-in exist. Do not send unsolicited bulk marketing messages.


## WhatsApp checkout Flow — static form and secure response binding

- The checkout Flow draft is `whatsapp-flows/checkout-details.draft.json`. Create it in the connected WABA's WhatsApp Manager / Flows tooling, validate and publish it, then save the returned Flow ID to that merchant's private connection record through the service-role-only `whatsapp_set_shop_checkout_flow_id(phone_number_id, flow_id)` RPC. Never use one global Flow ID for all merchants; Flow IDs belong to individual WABAs.
- When a catalogue order is created and that merchant's private connection has a Flow ID configured, the webhook creates/reuses a 20-minute session token bound to that shop, order, business phone-number ID and HMAC sender identity, then sends the Flow message. If the Flow ID is not configured or sending fails, the existing WhatsApp location-request path remains the fallback.
- Completed Flow replies arrive as `interactive.type = nfm_reply`; the webhook parses `response_json`, validates the submitted fields and calls the service-role-only completion RPC. The token is one-time, expires after 20 minutes and cannot be replayed or used from another sender or business number.
- The database updates only the order bound to the token. It stores customer name and delivery details in the order; cash-on-delivery is saved as the payment method. The customer's selection is stored separately on the order as `checkout_payment_preference`; it does not itself create a payment or mark the order paid. Selecting Mobile Money records the preference only while AzamPay is disabled; cash-on-delivery is also stored as `payment_method`.
- After successful completion, the customer is asked to share a map location. This is still handled by the existing scoped delivery-location session.
- The Flow is not live until it is created and published on the relevant WABA and its Flow ID is configured. Live customer acceptance remains blocked by the missing active WABA and Meta approvals.

## What is not yet complete

- No Meta App ID, App Secret or Embedded Signup Config ID has been configured in Supabase. No real merchant has completed Embedded Signup through this page.
- Meta Business Verification / Tech Provider review and App Review / Advanced Access are external approvals and cannot be completed by a code deployment.
- There are currently zero active WABA connections. No real business phone number, Commerce Catalog or Meta system-user token is linked for end-to-end testing.
- WhatsApp stock quantities, reservations, releases and stock movements are implemented; live WABA acceptance tests remain pending.
- Native WhatsApp-first merchant registration/store creation is not yet complete; the existing dashboard-issued link code remains a transitional dependency.
- Customer credit statements, merchant debt ledger and seven-day reports are implemented in code; provider-verified mobile-money debt reconciliation remains pending.
- Courier registration, merchant assignment, courier acceptance and courier status updates are implemented. Area and vehicle are recorded, but automatic courier matching/dispatch by geography is not yet implemented.
- Customer delivery-stage lookup is implemented. Automatic customer push notifications outside the WhatsApp service window and live courier GPS tracking remain pending.
- The payment lifecycle and strict provider-result verification foundation are implemented. AzamPay checkout remains deliberately disabled until the merchant account, sandbox/live credentials and authoritative callback/signature contract are supplied and tested. See [AzamPay developer resources](https://azampay.com/developers).
- The static checkout Flow has not yet been created/published on any merchant WABA, and no merchant-specific Flow ID is configured. The existing customer path therefore still uses native WhatsApp catalog/cart messages and location sharing. Dynamic data-exchange Flows remain future work and require Meta's encrypted endpoint protocol and key provisioning.
- This does not inject a shop into someone's private WhatsApp Chats simply because they saved a number. Customers find a shop by opening the business profile/catalogue or by initiating a chat, a shared store link or an allowed discovery surface.
- Subscriptions, broad marketing campaigns and automatic multi-provider courier dispatch remain follow-up work.

## Acceptance tests before public launch

1. Meta GET webhook challenge succeeds with the configured verification token.
2. Invalid webhook signatures are rejected.
3. Replayed provider message IDs are ignored.
4. Unknown senders cannot read shop data.
5. A seller links their operator number and can revoke it.
6. A real merchant completes Embedded Signup v5, and only the selected WABA/phone is connected.
7. The WABA webhook subscription is successful and a customer message maps to the correct shop.
8. A Commerce Catalog is attached and the initial catalogue sync succeeds.
9. A seller create/edit/delete/availability update appears correctly in the connected Meta catalog.
10. A customer catalogue order arrives through the webhook and creates one Khan Digital order with a trusted recalculated total.
11. Duplicate/retried order events do not create duplicate orders.
12. Revoking the business connection removes its Vault access token and stops further sync.
13. Privacy notice, Meta terms, message opt-in/out and Tanzanian legal obligations are reviewed.


## Customer credit and debt ledger

- Customer identity is scoped to each shop using a keyed HMAC of the normalized WhatsApp phone number; the credit ledger does not store raw customer phone numbers.
- Debt can only be created against an existing, non-cancelled, unpaid order in the same shop. The supplied phone must match the phone on that order, and debt cannot exceed the order total.
- Only linked shop owners and managers can create debt or record cash repayments. Staff cannot post financial entries.
- Credit entries are append-only; direct table access is revoked and private tables have RLS enabled.
- DENI LIPA records only cash received directly and confirmed by the merchant. Customer WhatsApp claims are not provider verification. Mobile-money repayments need a verified provider callback and are not enabled by this command.
- Customer names and balances are shown only to the linked merchant in merchant summaries. A customer can send `DENI LANGU` or tap `Deni langu` to read only the account matching their own WhatsApp sender number and the shop number they contacted; raw phone numbers are not stored in the credit ledger.


## WhatsApp delivery and fulfillment

- Merchant owners and managers can advance delivery separately from the commercial order status using `DELIVERY`.
- The command format is `DELIVERY ORDER_REFERENCE | STATUS | COURIER_NAME | COURIER_PHONE`; courier fields are required when assigning a courier. For the initial preparation step, use `DELIVERY ORDER_REFERENCE | preparing`.
- Supported transitions are guarded server-side: `not_started → preparing → ready_for_pickup → assigned → picked_up → in_transit → delivered`. A delivery can enter `failed` from assigned/picked_up/in_transit, be reassigned from failed, or be marked returned after delivery.
- Each proposed change requires a one-time confirmation code expiring in five minutes. The server rechecks operator role, order eligibility, prior delivery state and transition before committing.
- Delivery state is stored separately from `orders.status`, so delivery progress does not falsely complete or cancel the order and does not interfere with inventory reservation/commit logic.
- Private fulfillment records are RLS-enabled with direct table access revoked. Fulfillment events are append-only and retain the actor, order, prior/new state and courier name. Courier phone numbers are stored only in the private fulfillment table.
- Customers can tap `Fuatilia oda` / send `FUATILIA_ODA` to see their recent order state and delivery stage (including courier name when assigned), scoped to the WhatsApp number and active shop they contacted. Courier phone numbers and internal delivery records are never returned.\n- Customer-facing automatic courier notifications and live courier GPS tracking are not claimed in this release; those require an approved WhatsApp service-window/template design and courier location-consent workflow.



## WhatsApp courier network

- A courier registers from the merchant's WhatsApp number by sending `COURIER JIUNGE | Jina | Eneo | Aina ya chombo`. Supported vehicle types: `bicycle`, `motorcycle`, `car`, `van`, `truck`, `other`.
- A registered courier can send `KAZI` to view only their assigned jobs, `KUBALI REJEA` to accept, `NIMECHUKUA REJEA` after pickup, `NIKO NJIANI REJEA` after starting the trip, `NIMEFIKISHA REJEA` after handover, or `IMESHINDIKANA REJEA` to report a problem.
- Courier identity is stored as a keyed HMAC of the WhatsApp sender, not as a searchable raw phone number. Assignment links the registered courier identity to the delivery and checks that identity on every courier action.
- Couriers see the delivery location/address and merchant delivery note for their assigned jobs only. Customer phone numbers and order financial details are not returned to courier job lists.
- Owners/managers retain control over assigning/reassigning couriers and the commercial order lifecycle. Courier updates affect only the separate fulfillment state.
- Courier registration and job actions are implemented in code; real WhatsApp acceptance testing still requires an active merchant WABA.


## WhatsApp business reporting

- Owners and managers can send \`RIPOTI\` to receive a seven-day rolling report in WhatsApp.
- The report includes order counts by status, value of confirmed/completed orders, verified paid total, order value not yet verified as paid, and total outstanding customer credit.
- Financial reporting is restricted to linked active shop owners/managers. It does not expose customer phone numbers or individual customer account histories.
- Paid totals come only from the verified payment lifecycle; a customer's WhatsApp message is not accepted as payment proof.
- The seven-day period is rolling (\`now() - 7 days\`) so it does not depend on an assumed merchant timezone. Daily/monthly timezone-aware reporting can be added once each shop's timezone setting is established.


## WhatsApp staff and role management

- The shop owner can invite a manager or staff member from the central Khan Digital WhatsApp assistant using `ONGEZA MFANYAKAZI Jina | Simu | manager/staff`.
- The invite is bound to the invited WhatsApp number using a keyed HMAC. The owner shares the one-time eight-digit code with that person; the invited person must send `JIUNGE CODE` to the official Khan Digital assistant from the exact invited number.
- Invitations expire after 15 minutes, are single-use, and cannot be accepted from a different phone number.
- `WAFANYAKAZI` lists the shop team with role, status and a non-reversible short identity hint. `ONDOA MFANYAKAZI Simu` prepares a revocation that requires a one-time confirmation code before access is removed. Only the shop owner can invite or revoke operators.
- Staff do not need to create a web account to receive WhatsApp operator access. Their operator record has no fabricated Supabase Auth user ID; audit records distinguish their sender hash and role.
- Existing RPC role checks continue to restrict sensitive actions (pricing, order transitions, debt/financial entries and delivery assignment) to the roles explicitly allowed by each function.
- The staff invitation flow is implemented in code and database. It still requires the central Khan Digital WhatsApp number and secrets to be active before a live acceptance test can be run.



## WhatsApp shop profile management

- Owners and managers can send `DUKA` to view the shop name, description, public WhatsApp number, address, currency and public store link.
- They can propose profile changes using `BADILI DUKA JINA | thamani`, `BADILI DUKA MAELEZO | thamani`, `BADILI DUKA ANWANI | thamani`, or `BADILI DUKA SIMU | thamani`.
- Currency changes use `BADILI DUKA SARAFU | TZS` or `USD` and are restricted to the owner because currency affects how future transactions are presented.
- Every profile change requires a one-time confirmation code that expires after five minutes. The server validates field-specific limits and supported currencies before applying the change.
- Existing order totals and currency snapshots are not rewritten when the shop profile changes. This only changes the shop's current profile and currency for future activity.
- The shop's public slug is not automatically changed when its display name changes, preserving existing shared links.



## WhatsApp product availability controls

- Owners and managers can temporarily hide a product from customers with `FICHA BIDHAA Jina` and restore it with `WEKA BIDHAA Jina`.
- Both actions require a one-time confirmation code, and the server checks that the product still belongs to the operator's shop and has not been changed concurrently.
- Hiding a product sets `products.is_available=false`; it does not delete the product, inventory balances, movement history or past order snapshots.
- The product catalogue sync is triggered after confirmation so the availability change propagates to the connected WhatsApp catalogue.
- Product archiving is intentionally reversible. Permanent deletion is not offered through WhatsApp because stock and order history must remain auditable.



## WhatsApp product photo upload

- After a product is created and its confirmation code succeeds, the owner or manager can send that product's photo directly to the official Khan Digital WhatsApp assistant within 30 minutes.
- Accepted formats are JPEG, PNG and WEBP, up to 5 MB. The webhook downloads the media from Meta using the server-side assistant token, checks the MIME type and image signature, then uploads it into the shop's folder in the public `product-images` bucket.
- The public image URL is written to the product only after the database confirms the sender, shop, product and pending image session. The catalogue sync is then queued.
- Images are stored under a random filename scoped to the shop; raw WhatsApp sender numbers are not written into the storage path.
- If the upload or database confirmation fails, the webhook attempts to remove the uploaded object to avoid orphaned files.
- The product photo workflow is code-deployed; live image acceptance testing still requires the central Khan Digital WABA credentials and a connected owner WhatsApp account.



## WhatsApp product categories

- Owners and managers can create a category with `ONGEZA KUNDI Jina` and list categories with `MAKUNDI`.
- Products can be assigned to an existing category using `WEKA KUNDI Jina la bidhaa | Jina la kundi`. The change requires a one-time confirmation code.
- Category names are unique within a shop regardless of letter case. Products and categories are always checked against the same shop, preventing cross-shop assignment.
- Category assignment is reversible by assigning another category. Products and historical order snapshots are not deleted.
- Catalogue sync is triggered after the confirmed category assignment.

## Meta Embedded Signup operator preflight

Before asking a merchant to connect, verify the platform app configuration in Meta:

1. Create/select a Meta Business app and add the WhatsApp product.
2. Configure Facebook Login for Business with the WhatsApp Embedded Signup v5 use case; keep the configuration ID server-side alongside the app ID and app secret.
3. Add `kisyatiabdul16-star.github.io` to the Facebook Login for Business JavaScript SDK allowed domains and use the HTTPS GitHub Pages origin.
4. Configure the required OAuth / JavaScript SDK settings and add any required redirect URIs exactly as Meta's current configuration screen specifies.
5. During Development mode, add each test operator as an app role/tester where Meta requires it. A public GitHub Pages URL does not bypass Meta app-role restrictions.
6. For onboarding external merchants, complete Meta's Tech Provider onboarding, App Review and Advanced Access for the permissions required by the integration. Catalog sync also requires catalog access; do not assume it is granted with messaging access.
7. Configure `META_APP_ID`, `META_APP_SECRET`, and `META_EMBEDDED_SIGNUP_CONFIG_ID` in Supabase Edge Function Secrets. Never place the secret or business access tokens in browser code, GitHub, or chat.

The WhatsApp Manager page now displays this preflight checklist and links to Meta Developer Apps, Business Settings and WhatsApp Manager. The button is enabled only when the server reports that its required Meta configuration is present. A successful popup alone is not acceptance: the backend must exchange the authorization code, validate the selected WABA and phone number, subscribe the webhook, and persist the connection. Confirm the resulting active WABA and run the live message/catalog/order tests before treating onboarding as complete.

Official Meta resources:
- [WhatsApp Business Platform overview](https://developers.facebook.com/documentation/business-messaging/whatsapp/overview)
- [Graph API WhatsApp Business Account reference](https://developers.facebook.com/docs/graph-api/reference/whats-app-business-account)

### 2026-12-13 Meta connection preflight correction

- Fixed the `whatsapp-platform` Edge Function CORS allow-origin hostname to exactly match the deployed GitHub Pages origin: `https://kisyatiabdul16-star.github.io` (the previous value omitted `ul` from the account slug and did not match the actual page origin).
- Deployed `whatsapp-platform` version 4. The function remains `verify_jwt: false` because it performs its own Supabase bearer-token user authentication before processing actions.
- This correction removes a browser-origin mismatch; it does not configure Meta credentials, grant Meta permissions, or create a WABA connection. Those remain separate onboarding requirements.


## Payment reconciliation operations

- The service-role-only RPC `public.whatsapp_payment_reconciliation_snapshot(p_shop_id)` provides a read-only operational snapshot for all shops when `p_shop_id` is null, or for one shop when a valid shop UUID is supplied.
- It reports payment intents pending or processing for more than 15 minutes, verified intents whose order is not marked paid, refunded intents whose order is not marked refunded, terminal failed/cancelled intents attached to paid orders, and AzamPay-paid orders without a verified payment intent.
- It also reports provider callback rejections and verified payment events over the last 24 hours, plus up to 25 non-customer-PII anomaly references for investigation.
- The RPC does not change payment or order state, retry provider calls, or mark anything paid. Reconciliation is an audit signal; any correction must follow provider evidence and the existing verified-payment transition.
- Execute it only from a trusted server-side service-role context. Never expose the RPC to browser clients, merchants, or customers. `select public.whatsapp_payment_reconciliation_snapshot(null);` is the all-shops operational check.
- A stale pending intent is an investigation candidate, not proof that the customer did not pay. Check the provider's authoritative transaction status before any manual resolution.


## Payment recovery queue

Operations can inspect aged unpaid orders and failed or stale payment attempts through the service-role-only read endpoint:

```sql
select public.whatsapp_payment_recovery_queue(null);
```

Pass a shop UUID to scope the queue to one shop. The response is read-only, limited to 100 oldest candidates, and excludes customer phone numbers and names. It distinguishes stale intents, failed/cancelled attempts, and old unpaid orders without an intent. AzamPay candidates are flagged for provider-status verification only when credentials and provider access are available; manual payment candidates require review and must never be auto-verified. This queue does not retry charges, cancel orders, release inventory, or mark orders paid. Payment is marked paid only through the verified provider callback lifecycle.


## Inventory reconciliation

Operators can inspect inventory balance and order-lifecycle consistency using the service-role-only, read-only snapshot:

```sql
select public.whatsapp_inventory_reconciliation_snapshot(null);
```

Pass a shop UUID to scope the snapshot to one shop. It compares each balance against the append-only movement ledger and checks tracked order/product reservation, cancellation release, and completion stock-commit movements. It returns anomaly counts and up to 50 examples without customer phone/name data. The function does not modify balances, orders, or movement history. Investigate discrepancies before any manual correction; never edit the append-only ledger.


## Order exception and recovery queue

Operators can inspect delivery and order exceptions with the service-role-only read endpoint:

```sql
select public.whatsapp_order_exception_queue(null);
```

Pass a shop UUID to scope the queue. It highlights failed or returned deliveries, pending/confirmed orders older than 30 minutes, confirmed orders missing delivery location after 15 minutes, and expired delivery-location sessions. Each candidate includes a safe suggested next action and order/payment/delivery context, but excludes customer phone numbers and names. This is an investigation queue only: it does not change order/payment status, retry a delivery, release or deduct stock, or contact a customer. Resolve each case through the existing authenticated merchant confirmation flow and verified payment/inventory lifecycles.


### Order exception audit and safe recovery

The order exception queue also returns the five latest fulfillment events and the latest manager command-audit action for each affected order. These are read-only audit references; customer phone numbers, courier phone numbers and sender hashes are not included.

For a failed delivery, an owner/manager reviews the failure and uses the existing `DELIVERY ORDER_REFERENCE | assigned | COURIER_NAME | COURIER_PHONE` workflow to propose reassignment. The system requires a registered courier identity on the v2 assignment path, checks the current delivery state again at confirmation, and records both a fulfillment event and manager command-audit entry. Reassignment is never automatic. A returned delivery requires inspection before any stock adjustment; stock must be corrected only through the inventory movement lifecycle, never by editing balances directly. Order cancellation/completion continues to use the existing order confirmation flow, which releases or commits tracked reservations through the database trigger. Payment status is not changed by delivery recovery.


## Business operations intelligence

Owners/operators can retrieve an aggregated, read-only snapshot with the service-role-only RPC:

```sql
select public.whatsapp_business_insights_snapshot(null, 7);
```

Pass a shop UUID to scope the results to one shop. The period is configurable from 1 to 90 days. The snapshot reports order counts by status and currency, verified paid totals only (cancelled orders excluded), top products from verified-paid orders, tracked low-stock products against each configured threshold, delayed fulfillment candidates (preparation over 60 minutes or assigned/picked-up/in-transit over 120 minutes), and customer-credit outstanding by currency. It excludes customer phone numbers and sender hashes. This is decision support only: it does not mutate stock, orders, payments, delivery or credit records. A zero count means no matching records were found in the current data, not that all real-world workflows have been tested.


### WhatsApp command

An active shop owner or manager can send `INTEL` to the connected shop WhatsApp number to receive the seven-day business intelligence summary. The command is restricted to owner/manager roles and returns verified-paid product leaders, configured tracked low-stock warnings, delayed fulfillment candidates, and credit outstanding totals. Staff roles are denied. This command is a read-only view and does not initiate payments, stock changes, order changes, or customer messages.


## Smart reorder and stock forecasting

Owners and managers can inspect read-only reorder estimates through:

```sql
select public.whatsapp_smart_reorder_snapshot('SHOP_UUID', 30, 14);
```

The forecast uses paid, non-cancelled order item quantities from the previous 30 days and current available stock for products with inventory tracking enabled. It estimates average daily units, days of stock cover, and the quantity required to reach a 14-day target cover. The lookback can be set from 7 to 90 days and the target cover from 3 to 60 days. Products without paid sales history are labelled as insufficient history and are not assigned an invented demand forecast.

In WhatsApp, an owner or manager can send `REORDER`. It is a recommendation only: it does not create a purchase order, contact a supplier, change stock, or spend money. The merchant must verify supplier lead time, minimum order quantity, cash availability and real demand before purchasing. The RPC is SECURITY DEFINER with a fixed empty search_path and EXECUTE restricted to service_role; the webhook performs owner/manager role gating before calling it.


## Suppliers and purchase-order drafts

Owners and managers can register suppliers and prepare purchase-order drafts from WhatsApp:

- `SUPPLIER ONGEZA jina | simu | maelezo`
- `SUPPLIERS`
- `PO ANZA supplier | bidhaa | kiasi | gharama ya kipande`
- `MANUNUZI`

Supplier records and purchase-order records are shop-scoped in the private schema. The order draft stores a product-name snapshot, requested quantity, unit cost, currency and generated reference. It does not send an order to a supplier, record a supplier payment, or change inventory. Drafts are visible only through owner/manager-gated webhook commands backed by service-role-only RPCs.

The confirmed receiving workflow is now implemented below. Do not manually mark a draft as received or change stock outside that flow.


## Purchase-order submission and goods receiving

Owners and managers can mark a draft as sent to the supplier only after actually sending it:

- `PO TUMA PO-REFERENCE` — changes draft to submitted; it does not send a WhatsApp message to the supplier.
- `LOCATIONS` — lists active stock locations.
- `PO POKEA PO-REFERENCE | product name | quantity | location name` — records goods physically received.

Receiving is transactional: it locks the purchase order and item, rejects quantities above the outstanding balance, validates the active location within the same shop, updates the inventory balance, appends an inventory movement linked to the purchase order and stores a unique receipt request. It enables inventory tracking for the received product. Partial receipts remain `partially_received`; the order becomes `received` only when all ordered units across its items have been received. Duplicate request IDs return the prior receipt without applying stock twice.

Only owner/manager WhatsApp commands call these service-role-only RPCs. The receiving RPC does not create a supplier payment or mark a customer order paid. A receiving attempt must only be made after physically counting and checking the goods.


## Customer order-status notification outbox

Order and delivery state changes now create durable, private notification events:

- An actual change to `orders.status` creates an `order_status_changed` event.
- A new fulfillment event creates a `delivery_status_changed` event.
- Each source event is idempotently linked to one outbox row; the queue stores only shop/order references and status transitions, not customer or courier phone numbers or access tokens.
- Rows begin in `awaiting_meta_template_or_service_window`. This is an intentional safety gate: the queue does not send messages, does not bypass WhatsApp's customer-service window, and does not assume a template is approved.
- Sending remains disabled until customer consent, WhatsApp service-window or approved-template eligibility, an active WABA connection and Meta configuration are verified. No automatic push notifications are claimed.

The outbox is in the private schema with RLS enabled and no anon/authenticated table privileges. The triggers only record status transitions; they do not alter order, delivery, payment or inventory state.


## Customer order-notification preferences

Customers can manage their per-shop preference inside the shop's WhatsApp chat:

- `ANZA` (or `START`) — opt in to future order and delivery status notifications.
- `STOP` (or `ACHA`) — opt out of those notifications immediately.
- `TAARIFA` — check the current preference.

The preference is scoped to the exact shop and the HMAC-hashed WhatsApp sender identity; raw phone numbers are not stored in this preference table. New customers are opted out by default. Opting out does not block customer-initiated orders, catalogue browsing, or replies to messages they initiate. The command confirmation is an immediate reply to the inbound message.

This preference is consumed by the private notification delivery worker. Even after opt-in, the worker sends only when the active WABA, exact approved template and server-side configuration are valid; it suppresses customers without opt-in. The worker is deployed but not scheduled, and live sending remains blocked until Meta onboarding and template approval are complete.


## Notification delivery engine (approved-template only)

A private delivery worker is available at `supabase/functions/whatsapp-notification-worker`. It is an authenticated internal worker, not a public customer endpoint:

- It claims due outbox events with `FOR UPDATE SKIP LOCKED`, a five-minute reclaim lease, a unique claim token and a bounded retry count.
- It re-checks the customer's per-shop HMAC preference immediately before sending. Customers who have not opted in are suppressed.
- It sends only a WhatsApp template message, using the exact template name and language configured on that shop's WABA connection. The template must have been verified as APPROVED and its approval timestamp recorded in `private.whatsapp_shop_connections.order_update_template_approved_at`.
- The approved template must have exactly two body placeholders: order reference and status. A rejected request is recorded as failed; rate limits and server errors are retried with backoff.
- Completion is fenced by the claim token so a stale worker cannot overwrite a newer claim. A send-start marker prevents automatic re-claim after an ambiguous Meta/network outcome, avoiding blind duplicate sends; ambiguous cases require manual review. Only a definitive HTTP 429 is automatically retried after clearing the send marker.

The worker deliberately does not send free-form messages outside the customer-service window. It is not scheduled and remains unavailable until the server secrets `WHATSAPP_NOTIFICATION_WORKER_SECRET` and `WHATSAPP_SENDER_HASH_SECRET` are configured, the Supabase service credential is present, a WABA is active, and an approved two-placeholder template is configured. Do not set the approval timestamp until Meta confirms the exact template is APPROVED. No live delivery is claimed before those prerequisites are met.


## Notification delivery monitoring and manual recovery

Operators can inspect the private outbox through the service-role-only, read-only RPC:

```sql
select public.whatsapp_notification_delivery_snapshot(null);
```

Pass a shop UUID to scope the snapshot to one shop. It reports queued/in-flight/stale claims, ambiguous send outcomes requiring manual review, retries due, sent/failed/suppressed totals, active connections with an approved order-update template, the top recent error codes, and up to 25 recent event references. It intentionally excludes customer/courier phone numbers, sender hashes and access tokens.

This endpoint never changes event state and never retries a message. A row with `send_started_at` set but no `sent_at` is an ambiguous outcome: check the WhatsApp Manager message logs and provider evidence before deciding what happened. Do not clear the marker or resend automatically; Meta may already have accepted the original message. Stale claims with no send-start marker are distinguishable and may be safely reclaimed by the existing fenced worker when its prerequisites are satisfied.

The snapshot is exposed to the signed-in shop owner through the `whatsapp-notification-status` Edge Function, which validates the bearer session and resolves the owner's shop before calling the service-role RPC. The WhatsApp Manager page renders the operational metrics and recent event references; it does not expose service credentials or customer phone numbers. A zero count means no matching events exist in the current database; it does not prove a live WhatsApp delivery test. Never call this service-role RPC directly from browser code or expose the service-role key.


## Supplier invoices, installments and credit notes

See [Supplier Settlement & Procurement Finance](WHATSAPP-SUPPLIER-FINANCE.md) for the complete workflow. WhatsApp commands for owners/managers:

- `PO ANKARA PO-REFERENCE | invoice-number | amount | invoice-date | due-date/-` — register the supplier invoice.
- `PO LIPA SI-XXXXXXXX | amount | method | payment-reference/- | note` — record a payment installment.
- `PO CREDIT SI-XXXXXXXX | SC-XXXXXXXX | credit-note-number | amount | note` — apply a supplier credit note to an accepted claim from the same PO.
- `SUPPLIER FEDHA` — view invoices, paid amounts, credit notes, outstanding and overdue balances grouped by currency.

Payment entries are accounting records only; they do not initiate or independently verify bank/mobile-money transfers. The system does not issue refunds or pay suppliers automatically.


## Procurement planning and approval

See [Procurement Planning & Approval](WHATSAPP-PROCUREMENT-APPROVAL.md) for the full approval model. A purchase order must be approved before it can be submitted:

- `PO IDHINI PO-REF | sababu` — request approval.
- `MANUNUZI IDHINI` — list pending requests.
- `PO KUBALI PO-REF | maelezo` — approve within the actor's authority.
- `PO KATAA PO-REF | sababu` — owner rejects.
- `MANUNUZI SERA` — inspect currency-specific manager limits.
- `MANUNUZI KIWANGO | TZS | kiasi` — owner configures manager approval limit.

Default manager limit is zero (owner approval required). Managers cannot approve their own requests. `PO TUMA` is blocked by the database until the PO is approved.

- `MANUNUZI BAJETI | TZS | kiasi/-` — set or remove the monthly procurement budget (owner only). Exceeding the budget requires an explicit owner `OVERRIDE BAJETI` approval note and is audited.


## Branch procurement

See [Branch Procurement](WHATSAPP-BRANCH-PROCUREMENT.md) for branch-scoped staff access, requisitions, approval, aggregated demand and destination-specific purchase orders.
