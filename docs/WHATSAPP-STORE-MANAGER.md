# Khan Digital WhatsApp Store Manager

## What this first slice does

- Authenticated seller can request a one-time 10-digit link code from
  `whatsapp-manager.html`.
- The seller sends `UNGANISHA <code>` to the official Khan Digital Assistant
  WhatsApp number once the Meta sender and secrets are configured.
- The signed webhook validates `X-Hub-Signature-256`, deduplicates provider
  message IDs, HMAC-hashes sender identity and rate-limits sender commands.
- Supported commands:
  - `MENYU`
  - `MUHTASARI`
  - `BIDHAA`
  - `ODA`
  - `ONGEZA <jina la bidhaa> | <bei>`
  - `BEI <jina la bidhaa> | <bei mpya>`
  - `THIBITISHA ODA <rejea>`
  - `KAMILISHA ODA <rejea>`
  - `GHAIRI ODA <rejea>`
  - `THIBITISHA <msimbo wa tarakimu 8>`
  - `GHAIRI <msimbo wa tarakimu 8>`
- Product creation, price changes and order-status transitions are confirmed
  with a single-use code that expires after five minutes. Existing order
  transition rules are enforced again at commit time. No arbitrary SQL or
  free-form AI execution is accepted.

## Deployment prerequisites

Configure these as **Supabase Edge Function secrets**, never in Git:

- `WHATSAPP_PHONE_NUMBER_ID`: Meta phone-number ID for the central Khan Digital Assistant.
- `WHATSAPP_ACCESS_TOKEN`: server-side access token with the required WhatsApp permissions.
- `WHATSAPP_VERIFY_TOKEN`: random webhook verification secret.
- `WHATSAPP_APP_SECRET`: Meta application secret used to validate webhook signatures.
- `WHATSAPP_SENDER_HASH_SECRET`: high-entropy private HMAC key for hashing sender IDs.
- `WHATSAPP_GRAPH_API_VERSION`: set to `v27.0` for the current Meta Graph API documentation checked on 13 December 2026; verify the active version again when deploying because Meta versions change.
- `WHATSAPP_ASSISTANT_DISPLAY_NUMBER`: optional formatted phone number shown in the seller UI.

Webhook callback URL:

`https://mrtfagryspzupulbutra.supabase.co/functions/v1/whatsapp-webhook`

Subscribe the Meta app to the WhatsApp Business Account `messages` webhook field. Meta verification is served through GET and signatures are verified for POST requests.

## Customer catalogue integration (next engineering slice)

Meta's current Graph API documentation exposes the WABA `product_catalogs` edge. Reading it requires `whatsapp_business_management`, `whatsapp_business_messaging` and `catalog_management` permissions. WhatsApp catalog messages require products to be uploaded to a commerce catalogue already connected to the WABA. Product-item APIs support create and update operations, so the next slice will use the existing Khan Digital product IDs as retailer IDs and keep price, image, description and availability synchronized. No catalogue is considered connected or synchronized until a real WABA and Meta token pass an end-to-end test.

## Security design

- Private tables use RLS and deny direct access to `anon`, `authenticated` and
  `service_role`; narrow SECURITY DEFINER RPCs are executable by `service_role` only.
- Seller link codes are hashed in Postgres and expire after 10 minutes.
- WhatsApp sender IDs are stored as keyed HMAC hashes, not raw phone numbers.
- Webhook message IDs are deduplicated.
- Commands are allowlisted; product creation, price edits and order status changes require explicit confirmation.
- Command audit rows are append-only.
- The Edge Function uses the server-side Supabase key; it is never shipped to the browser.

## Current limits (do not market as complete yet)

- A central Khan Digital Assistant number and Meta app are not yet configured here.
- Meta Tech Provider / app permission review and business onboarding may take
  longer than the 2–3 day code MVP window.
- Embedded Signup for each shop's own number is not yet implemented.
- Syncing the product database into each seller's WhatsApp catalogue is not yet
  implemented.
- Numeric stock quantities, editing product names/descriptions/images from
  WhatsApp, mobile-money collection and subscription billing are outside this
  first slice. Price edits and the existing order-status transitions are included.
- A WhatsApp Business App number and the central Khan Digital Assistant number
  serve different purposes; the merchant must not confuse them.

## Acceptance tests before public launch

1. Meta GET webhook challenge succeeds with the configured verify token.
2. Invalid POST signature is rejected.
3. Replayed provider message IDs are ignored.
4. Unknown sender cannot read any shop information.
5. A code links only one owner number, expires and cannot be reused.
6. One linked sender sees only their own shop data.
7. Summary, product and order commands show the correct shop-specific data.
8. Add-product and price-change drafts do not write before confirmation.
9. Order-status drafts do not mutate the order before confirmation.
10. Wrong, expired and reused confirmation codes do not mutate data.
11. A confirmed product appears in the same seller catalogue.
12. Revoking the WhatsApp link removes subsequent access.
13. Current privacy notice, Meta terms and Tanzanian legal obligations are reviewed.
