import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261213185500_whatsapp_inventory_reconciliation_snapshot.sql", import.meta.url), "utf8");
const locationScope = await readFile(new URL("../supabase/migrations/20261214260000_whatsapp_staff_inventory_location_scope.sql", import.meta.url), "utf8");
assert.match(migration, /whatsapp_inventory_reconciliation_snapshot/);
assert.match(migration, /on_hand_ledger_mismatch/);
assert.match(migration, /reserved_ledger_mismatch/);
assert.match(migration, /active_order_reservation_mismatch/);
assert.match(migration, /cancelled_order_release_mismatch/);
assert.match(migration, /completed_order_stock_commit_mismatch/);
assert.match(migration, /reference_type='order'/);
assert.match(migration, /SECURITY DEFINER/);
assert.match(migration, /SET search_path = ''/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_inventory_reconciliation_snapshot\(uuid\) FROM PUBLIC,anon,authenticated/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_inventory_reconciliation_snapshot\(uuid\) TO service_role/);
assert.doesNotMatch(migration, /UPDATE private\.inventory_balances|INSERT INTO private\.inventory_movements|DELETE FROM/);

assert.match(locationScope, /CREATE OR REPLACE FUNCTION public\.whatsapp_inventory_products/);
assert.match(locationScope, /CREATE OR REPLACE FUNCTION public\.whatsapp_inventory_summary/);
assert.equal((locationScope.match(/whatsapp_operator_location_access/g) || []).length >= 4, true);
assert.equal((locationScope.match(/Staff location access not assigned/g) || []).length, 2);
assert.match(locationScope, /v_role IN \('owner','manager'\)/);
assert.match(locationScope, /l\.is_active = true/);
assert.match(locationScope, /SET search_path = ''/);
console.log("KhanWHSP inventory reconciliation contract checks passed.");
