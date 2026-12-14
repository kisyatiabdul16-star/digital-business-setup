import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(
  new URL("../supabase/migrations/20261214190000_order_inventory_reserve_across_locations.sql", import.meta.url),
  "utf8"
);

assert.match(migration, /CREATE OR REPLACE FUNCTION private\.reserve_inventory_for_order_item\(\)/);
assert.match(migration, /SECURITY DEFINER/);
assert.match(migration, /SET search_path = ''/);
assert.match(migration, /FOR UPDATE OF b/);
assert.match(migration, /ORDER BY l\.priority, l\.created_at, b\.location_id/);
assert.match(migration, /least\(v_remaining, v_balance\.available\)/);
assert.match(migration, /UPDATE private\.inventory_balances[\s\S]*reserved = reserved \+ v_take/);
assert.match(migration, /INSERT INTO private\.inventory_movements/);
assert.match(migration, /movement_type[\s\S]*'reserve'/);
assert.match(migration, /reference_type, reference_id, request_id/);
assert.match(migration, /IF v_remaining > 0 THEN[\s\S]*RAISE EXCEPTION/);
assert.doesNotMatch(migration, /LIMIT 1/);
assert.doesNotMatch(migration, /UPDATE private\.inventory_balances[\s\S]*available\s*=/);

console.log("KhanWHSP multi-location reservation contract checks passed.");
