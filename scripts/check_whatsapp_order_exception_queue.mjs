import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const migration = await readFile(new URL("../supabase/migrations/20261213210000_whatsapp_order_exception_queue.sql", import.meta.url), "utf8");
assert.match(migration, /whatsapp_order_exception_queue/);
assert.match(migration, /delivery_failed/);
assert.match(migration, /delivery_returned/);
assert.match(migration, /stale_open_order/);
assert.match(migration, /confirmed_order_missing_delivery_location/);
assert.match(migration, /expired_delivery_location_session/);
assert.match(migration, /SECURITY DEFINER/);
assert.match(migration, /SET search_path = ''/);
assert.match(migration, /REVOKE ALL ON FUNCTION public\.whatsapp_order_exception_queue\(uuid\) FROM PUBLIC,anon,authenticated/);
assert.match(migration, /GRANT EXECUTE ON FUNCTION public\.whatsapp_order_exception_queue\(uuid\) TO service_role/);
assert.doesNotMatch(migration, /UPDATE public\.orders|UPDATE private\.inventory_balances|INSERT INTO private\.inventory_movements|DELETE FROM/);
console.log("KhanWHSP order exception queue contract checks passed.");
