# WhatsApp Inventory Engine

Khan Digital inventory is managed from the merchant's WhatsApp conversation. The web manager is not required for routine stock work.

## Merchant commands

- `MENYU` — show the manager menu.
- `STOCK` — list tracked products with on-hand, reserved and available quantities.
- `WEKA STOCK Sukari 1kg | 50` — set the product's opening/current stock to 50.
- `ONGEZA STOCK Sukari 1kg | 20` — receive 20 additional units.
- `PUNGUZA STOCK Sukari 1kg | 5` — remove 5 units from available stock.

Only linked shop owners and managers may change quantities. Linked staff may view stock. Product names must match exactly (case-insensitive); ambiguous names are rejected.

## Inventory model

- `private.inventory_locations`: shop stores and warehouses.
- `private.inventory_product_settings`: stock tracking is opt-in per product. Existing products are not assigned invented quantities.
- `private.inventory_balances`: source-of-truth on-hand, reserved, blocked and generated available quantities.
- `private.inventory_movements`: append-only movement ledger with idempotent request IDs.

Available stock is calculated as `on_hand - reserved - blocked`. A tracked product's order item reserves stock inside the same database transaction. If there is insufficient available stock, the order transaction fails. When an order is cancelled, the reservation is released; when it is completed, reserved units are deducted from on-hand stock.

## Safety and rollout notes

- Existing products remain untracked until a merchant explicitly sets stock. This avoids assuming their real-world stock.
- Existing orders created before tracking is enabled are not retroactively reserved.
- Inventory tables are in the non-exposed `private` schema with RLS enabled and direct grants revoked.
- WhatsApp RPCs are service-role-only and independently validate the linked sender's shop and role.
- Movement history rejects update, delete and truncate.
- The live Meta/WABA merchant connection and end-to-end WhatsApp acceptance test are still required before claiming live production operation.
