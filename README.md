# Khan Digital

**WHSP YAKO NDIO DUKA LAKO.**

A WhatsApp-first business operating system for Tanzania, Africa and global markets. Customers discover products, place orders and follow up in WhatsApp; merchants progressively manage the complete business lifecycle—store setup, catalogue, stock, orders, customers, delivery, staff, suppliers, purchasing and reporting—inside WhatsApp. Customer-to-merchant sale payments are arranged directly between the customer and merchant outside Khan Digital. Khan Digital does not collect, hold, route, verify, settle or refund customer sale payments. Web tools are optional supporting surfaces, never the required day-to-day operating channel.

**Live site:** https://kisyatiabdul16-star.github.io/digital-business-setup/

## Product purpose

Khan Digital is designed so a merchant can run the business and a customer can buy without being pushed out of WhatsApp. The long-term product contract is WhatsApp-first end to end. The current codebase still contains transitional web-based account and Meta connection setup; these are migration work, not the intended daily operating experience. No capability should be described as WhatsApp-complete until its full workflow is available and tested in WhatsApp. The product workflow is:

1. A seller creates an account and configures a shop.
2. The seller adds products, prices, descriptions and optional images.
3. Khan Digital publishes a public shop link that can be shared with customers.
4. Customers browse the catalogue, add products to a cart and submit an order.
5. Khan Digital records the order in Supabase with a `DBS-` reference and opens WhatsApp with the order summary.
6. The seller receives, reviews and updates the order in WhatsApp.

The customer and merchant WhatsApp experiences are the primary interface. Kiswahili and English are supported; the initial market focus is Tanzania, with architecture intended to support additional African and global markets.

## Multi-user SaaS model

Khan Digital is a shared multi-tenant application: each registered seller signs in with an individual Supabase Auth account, creates one shop, and manages only that shop's profile, products, images and orders. The database enforces one shop per owner account, and Row Level Security scopes seller data by `auth.uid()`. Anonymous visitors can read only active public shop/catalogue data and available products; order creation is routed through the rate-limited `public-order` Edge Function. A customer does not need a seller account to browse or place an order.

The shop URL uses a readable name prefix plus a 64-bit random suffix to reduce slug collisions as more sellers register. A single seller account currently owns one shop; multiple branches or multiple shops per seller are not part of this release.

### Capacity and rollout

- GitHub Pages serves the static frontend; Supabase Auth, Postgres, Storage and Edge Functions serve shared backend workloads.
- The database has indexes for shop-scoped product/order pagination. Keep queries paginated and image uploads bounded (5 MB).
- Watch Supabase database size, egress, storage, Edge Function invocations, Auth email quotas, database connections and slow queries as usage grows. Rate-limit history is cleaned by an hourly `pg_cron` job rather than deleting stale rows during every checkout. Use Supavisor pooling for server-side connection bursts; do not open direct Postgres connections from browsers.
- Free-tier quotas are useful for a controlled pilot, not a promise of unlimited scale. Supabase currently lists Free at 500 MB database, 1 GB file storage, 5 GB egress and 500,000 Edge Function invocations; Pro starts at $25/month and includes larger quotas. Check live billing/usage before a public campaign.
- The current production database is in Sydney (`ap-southeast-2`). Supabase does not support changing a project's region in place; a move requires a new project and data migration. Before a Tanzania-wide or Africa-wide campaign, benchmark latency from Tanzania and plan a migration to a closer region (for example Mumbai `ap-south-1`) if the measured improvement justifies the cost and migration work.
- For a broad public launch, configure custom SMTP, Auth CAPTCHA, backups/restore testing and operational monitoring. Increase compute only when measured usage requires it.

## V1 release readiness

The V1 scope is frozen: prioritize reliability, security, real WhatsApp acceptance testing and launch readiness over new major modules. See [the V1 release checklist](docs/V1-RELEASE-CHECKLIST.md) for verified engineering status and launch gates. The platform is not ready for public launch until Meta/WABA onboarding, live WhatsApp acceptance tests and production account hardening are complete.

## Current application

| Page | Purpose |
| --- | --- |
| `index.html` | Seller registration, sign-in and password recovery |
| `about.html` | Public information about Khan Digital, its Tanzania focus and Khan Developer |
| `privacy.html` | Privacy policy for sellers and customers |
| `terms.html` | Terms of use for sellers and customers |
| `dashboard.html` | Transitional/optional web support for shop profile and product management; WhatsApp-native setup and management remains the target |
| `store.html?shop=<slug>` | Public customer catalogue, cart and WhatsApp checkout |
| `orders.html` | Transitional/optional web support for order management; WhatsApp-native order operations remain the target |
| `whatsapp-manager.html` | Authenticated WhatsApp merchant-link setup (gated until Meta credentials are configured) |

Shared styles are in `assets/css/dbs-design.css`. Static quality checks are in `scripts/check_inline_js.py` and run through the GitHub Actions workflow in `.github/workflows/dbs-quality.yml`.

## Technology

- **Frontend:** HTML, CSS and vanilla JavaScript
- **Authentication and database:** Supabase Auth and PostgreSQL
- **Schema reference:** `supabase/database.types.ts` is generated from the current live public schema; regenerate it after database migrations.
- **Supabase browser SDK:** `@supabase/supabase-js` pinned to `2.120.0` across all pages
- **Product images:** Supabase Storage
- **Hosting:** GitHub Pages
- **Order API:** Supabase Edge Function with database-backed per-shop/IP rate limits
- **Order communication:** WhatsApp click-to-chat

There is no frontend build step at present. The HTML pages load the Supabase JavaScript client from its CDN.

## Supabase integration

The frontend uses the Supabase project URL and a **publishable key**. A publishable key is intended for browser use when database permissions and Row Level Security (RLS) are correctly configured.

The application currently relies on these database objects:

- `shops`
- `shop_categories`
- `products`
- `orders`
- `order_items`
- `public_shop_catalog` view
- `public-order` Edge Function → `create_public_order(...)` RPC
- `consume_public_order_rate_limit(...)` internal rate-limit RPC
- `seller_update_order_status(...)` RPC
- `product-images` Storage bucket

### Required security principles

- Keep Row Level Security enabled on exposed tables.
- Public visitors should read only active shop catalogue information and available products.
- The public shop view must use `security_invoker` and column-level grants must keep owner identifiers private.
- Keep `anon` and `authenticated` table grants minimal; in particular, neither role should retain unnecessary `TRUNCATE` or `TRIGGER` privileges.
- Sellers should access only their own shop data and orders.
- Each account owns at most one shop, matching the seller dashboard's single-shop workflow.
- Product categories must belong to the same shop as their products; the composite foreign key enforces this even for direct API requests.
- Product prices are positive, stored to two decimal places, and capped to the maximum supported order-total range.
- Order creation must go through the database RPC, which validates products and calculates prices on the server; new references use the `DBS-` prefix.
- Checkout uses the WhatsApp destination and currency returned by the server for the saved order, and it fails closed if a retry identifier cannot be persisted in session storage.
- `create_public_order(...)` is not directly executable by `anon` or `authenticated`. Public checkout must pass through the `public-order` Edge Function, which applies rate limits and invokes the RPC with server-side credentials. Keep the RPC narrowly validated, idempotent, use a fixed empty `search_path`, and calculate totals from database prices. Do not expose other write RPCs to anonymous users.
- Public order creation now passes through the `public-order` Edge Function. It applies atomic database-backed limits of 10 attempts per 10 minutes and 60 attempts per UTC day for each shop + hashed client IP. The raw IP is not stored. Direct `anon`/`authenticated` execution of `create_public_order(...)` is revoked; only the Edge Function's server-side secret-key client can call it. This is baseline abuse resistance, not a guarantee against distributed bots; add CAPTCHA/WAF protection before broad public rollout if abuse appears or pilot traffic warrants it.
- `seller_update_order_status(...)` is authenticated-only and must verify that the caller owns the order's shop before changing status.
- The public shop catalogue view uses `security_invoker`; anonymous access is limited by column grants and an active-shop RLS policy.
- Seller write grants are column-scoped: owners cannot change shop ownership/status, product ownership, primary IDs, or creation timestamps through the Data API.
- Do not grant `TRUNCATE`, `TRIGGER` or `REFERENCES` to `anon` or `authenticated` on application tables unless a reviewed feature explicitly needs them.
- Never place a Supabase `service_role` key or any other secret in frontend code, GitHub Pages, or this repository.
- Storage write/delete policies must restrict sellers to their own shop folder.
- Configure Supabase Auth under **Authentication → Sign In / Providers → Email**. Set a minimum of at least 8 characters; the frontend already enforces 8 for new registrations and password resets while preserving sign-in for existing accounts. Enable **Prevent use of leaked passwords** if the Supabase plan supports it (Supabase documents this as Pro plan and above). On a Free plan, this switch is unavailable; keep the 8+ character minimum and choose stronger character requirements, and expect the leaked-password advisor warning to remain until the project is upgraded. The current project advisor reports leaked-password protection is disabled.

**Database migration tracking:** Incremental live hardening migrations are now recorded in Supabase, including public-catalog view security, least-privilege grants, query indexes and the order rate limiter. The latest rate-limit migration is also committed under `supabase/migrations/`. However, the complete baseline SQL migration history is not yet maintained in this repository. Treat this as an outstanding release-engineering task: export and review the actual database definitions before attempting to recreate the project in another Supabase environment. Do not infer a production schema from this README alone.
## Manual release gates

See [`LAUNCH_CHECKLIST.md`](./LAUNCH_CHECKLIST.md) for the current production release decision, direct Supabase settings links, and the exact provider, CAPTCHA, backup, and acceptance-test gates.

Before accepting the first paying business, complete these checks in the Supabase Dashboard and with a real test seller account:

1. In **Authentication → Settings**, verify **Allow new users to sign up** is enabled. In **Authentication → Sign In / Providers → Email**, set the minimum password length to at least 8 and enable email confirmations. Enable **Prevent use of leaked passwords** if the project is on Pro or above; on Free, choose stronger character requirements instead because leaked-password protection is plan-gated.
2. In **Authentication → URL Configuration**, allow `https://kisyatiabdul16-star.github.io/digital-business-setup/` as a redirect URL.
3. Configure a custom SMTP provider and Auth CAPTCHA before promoting Khan Digital broadly. Supabase's built-in email sender has a low default sending limit; custom SMTP is needed for dependable public onboarding at higher signup volume.
4. Complete real email registration, sign-in, password-recovery and password-update cycles with test mailboxes, then verify a newly registered seller can create a shop without seeing another seller's data.
5. Sign in as a test seller and verify shop setup, product create/edit/availability/delete, image upload, and order status changes.
6. Place one clearly identified test order from the public catalogue and verify that WhatsApp opens with the server-confirmed total, phone destination and `DBS-` order reference. Remove or mark the test record afterward.

These are release gates, not features claimed as completed by the automated browser smoke test. The connected Supabase organization is currently on the Free plan, so leaked-password protection is not available on this project under Supabase's documented plan restriction. The security advisor warning is therefore expected until the project is upgraded to a plan that includes it. The current database is healthy, all five public application tables have RLS enabled, and the current integrity/privilege checks show no orphaned shop/order records, duplicate idempotency keys, or anonymous execution of privileged order RPCs. These checks do not replace provider configuration, backup/restore verification, or a real authenticated seller acceptance test.


## WhatsApp Store Manager and Commerce Integration

The WhatsApp engineering release now includes:
- Personal operator linking to the central Khan Digital Assistant and allowlisted merchant commands for summary, products, orders, price changes and order status transitions.
- Meta Embedded Signup v5 UI and server-side code exchange for each shop's customer-facing WhatsApp Business number.
- Per-shop Meta access tokens stored in Supabase Vault, WABA webhook subscriptions and private connection audit.
- Durable product catalogue sync from the existing Khan Digital `products` table into the Commerce Catalog connected to a WABA. Product saves, price/image/availability changes and deletions enqueue sync jobs.
- Customer-facing WhatsApp Catalog Messages and a webhook route for catalogue `order` messages. Incoming catalogue orders are revalidated and recorded using the existing `create_public_order` function.

**Not live for merchants yet:** the Meta developer app, App Secret, Embedded Signup v5 configuration, Tech Provider/business verification, App Review permissions, central Assistant number and shop WABA/catalog credentials have not been configured in this project. No real WABA or catalogue has passed an end-to-end test. See [the WhatsApp setup and launch guide](docs/WHATSAPP-STORE-MANAGER.md) for the required Meta steps and server secrets. Do not put Meta secrets or access tokens in GitHub or frontend code.

Graph API is currently configured in the software as `v27.0`; check Meta's current versions and Embedded Signup v5 notes before each release. This system does not automatically insert shops into people's private WhatsApp Chats; shoppers must open a business profile/catalogue, use a shared store link or initiate a permitted conversation.

## Local development

Because this is a static site, the pages can be served with any local HTTP server. For example, from the repository root:

```bash
python -m http.server 8000
```

Then open:

- http://localhost:8000/
- http://localhost:8000/dashboard.html
- http://localhost:8000/orders.html
- http://localhost:8000/store.html?shop=<your-shop-slug>

A local server is recommended over opening files directly, particularly for authentication redirects and browser security features.

## Deployment

The production site is hosted through GitHub Pages from this repository. Changes pushed to the configured publishing branch trigger the Pages workflow.

After a change:
1. Confirm the GitHub Actions quality workflow passes.
2. Confirm the GitHub Pages build and deployment workflow succeeds.
3. Verify the changed flow in a real browser and test its Supabase interactions.

A successful static quality check or Pages deployment confirms neither full browser functionality nor live database behavior.

## Automated quality checks

The current GitHub Actions quality workflow checks the four application pages for:

- Inline JavaScript syntax errors (using Node.js syntax checking)
- Duplicate HTML IDs
- Missing accessible names on form controls
- Labels and `aria-labelledby` references to missing IDs
- Images without `alt` attributes
- New-tab links missing `noopener noreferrer`

The Playwright browser smoke workflow additionally checks the live catalogue, cart quantity controls, client-side invalid-phone rejection, product search, language switching, unknown-shop handling, password recovery entry, password policy UI, redirects from protected seller pages, and WCAG 2.1/2.2 serious/critical accessibility violations on the homepage, public storefront, legal pages and seller dashboard. A scheduled uptime workflow checks the public pages, indexing directives and order API CORS preflight every six hours; failures appear in GitHub Actions. The storefront loads products in 24-item pages and the seller dashboard loads products in 50-item pages, so neither side needs to download a very large catalogue before displaying the first products. It does not submit a real customer order or test authenticated seller changes. These checks do not replace accessibility testing with assistive technology or direct Supabase policy/RPC tests.

## Public policies

The public site includes a privacy policy and terms of use. The privacy page accurately identifies the current third-party providers and the Supabase Sydney region. Before a broad public launch, publish a formal privacy contact channel, define a detailed data-retention/deletion schedule, and review the policy and terms against applicable Tanzanian law.

## Current implementation boundaries

### Implemented foundations (database/code deployed; live acceptance still required)
- Seller authentication, shop profile, product catalogue, images, public catalogue, cart and order creation
- WhatsApp customer catalogue/order intake, delivery-location capture and customer order tracking
- WhatsApp merchant commands for orders, products, prices, stock, customer credit, business reports and shop profile
- Inventory balances, reservations, releases and append-only stock movements
- Staff invitations, role-scoped management and confirmed revocation
- Product availability controls, categories and WhatsApp product-image upload
- Delivery fulfillment lifecycle, courier registration/assignment and courier status updates
- Merchant internal operations for supplier commitments, purchasing, expenses and payroll; these do not process customer sale payments
- Kiswahili and English interface

### Not yet live or not yet implemented
- A live multi-merchant WhatsApp Business Platform rollout: Meta approvals, credentials, central assistant activation, merchant WABA connections and real WhatsApp acceptance tests are still pending
- Published WhatsApp Flows and a verified encrypted data-exchange endpoint
- Customer-to-merchant sale payment processing, collection, verification, settlement and refunds are intentionally outside Khan Digital scope
- Native WhatsApp-only seller account/shop onboarding; transitional web setup remains
- Automated courier matching, GPS tracking, proof-of-delivery media and courier payout settlement
- Approved-template customer notifications outside the WhatsApp service window
- Advanced tax accounting and multi-warehouse procurement workflows
- Subscription billing and native Android/iOS applications

A deployed foundation is not a live service. Do not claim any of these workflows production-ready until real WhatsApp events, provider callbacks and end-to-end acceptance tests pass.

## Product direction

The non-negotiable principle is **the whole business should be operable inside WhatsApp**. A merchant must not need a website to create a store, manage products and stock, handle orders, customers, delivery, staff, suppliers and reports. A customer must not need a website to discover a store, browse, order and track. Customer and merchant arrange sale payment directly outside Khan Digital. Use native WhatsApp interactive lists, reply buttons, product catalogues and WhatsApp Flows where supported; use conversational prompts only when they are clearer. Keep complex validation, permissions, inventory, supplier finance, internal accounting, audit and orchestration behind the scenes. Web surfaces may provide optional advanced support, but may not be a mandatory step in the normal business journey. Each capability must have end-to-end WhatsApp acceptance tests before being called complete.

## Project status

See [KhanWHSP master implementation status](docs/KHANWHSP-MASTER-STATUS.md) for implemented modules, verified tests, production blockers and remaining work.
