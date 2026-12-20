import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import pg from "pg";

const { Client } = pg;
const connectionString = process.env.LOCAL_DB_URL;
assert.ok(connectionString, "LOCAL_DB_URL is required for the isolated PostgreSQL concurrency test");

const ownerId = randomUUID();
const shopId = randomUUID();
const locationId = randomUUID();
const productId = randomUUID();
const orderId = randomUUID();
const orderItemId = randomUUID();
const orderReference = "CI-CONC-" + randomUUID().slice(0, 8).toUpperCase();
const requestA = randomUUID();
const requestB = randomUUID();
const hashA = "a".repeat(64);
const hashB = "b".repeat(64);

const seed = new Client({ connectionString, ssl: false });
await seed.connect();
try {
  // The schema-only production snapshot omits Supabase's default public-schema USAGE ACL.
  // Recreate that baseline permission in this isolated CI clone before exercising the seller RPC.
  await seed.query("GRANT USAGE ON SCHEMA public TO authenticated");
  await seed.query("BEGIN");
  await seed.query("INSERT INTO auth.users(id) VALUES ($1)", [ownerId]);
  await seed.query(
    "INSERT INTO public.shops(id,owner_id,shop_name,slug,phone_whatsapp,currency) VALUES ($1,$2,$3,$4,$5,'TZS')",
    [shopId, ownerId, "CI Exception Concurrency", "ci-exception-" + shopId.slice(0, 8), "255700000013"],
  );
  await seed.query(
    "INSERT INTO private.inventory_locations(id,shop_id,name,location_type,is_active) VALUES ($1,$2,'CI Concurrency Location','store',true)",
    [locationId, shopId],
  );
  await seed.query(
    "INSERT INTO public.products(id,shop_id,name,price,is_available) VALUES ($1,$2,'CI Concurrency Product',100,true)",
    [productId, shopId],
  );
  await seed.query(
    "INSERT INTO private.inventory_product_settings(shop_id,product_id,tracking_enabled) VALUES ($1,$2,true)",
    [shopId, productId],
  );
  await seed.query(
    `INSERT INTO public.orders(id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status)
     VALUES ($1,$2,$3,'CI Concurrency Customer','255700000013',100,'TZS','confirmed')`,
    [orderId, shopId, orderReference],
  );
  await seed.query(
    `INSERT INTO public.order_items(id,order_id,product_id,variant_id,product_name_snapshot,variant_name_snapshot,
       quantity,unit_price_snapshot,line_total,inventory_tracking_enabled_at_creation)
     VALUES ($1,$2,$3,NULL,'CI Concurrency Product',NULL,1,100,100,true)`,
    [orderItemId, orderId, productId],
  );

  const receiveMovementId = randomUUID();
  const layerId = randomUUID();
  await seed.query(
    `INSERT INTO private.inventory_movements(
       id,shop_id,location_id,product_id,variant_id,movement_type,quantity,
       delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,request_id,note
     ) VALUES ($1,$2,$3,$4,NULL,'receive',1,1,0,0,'ci_concurrency_seed',$5,$6,'CI cost seed')`,
    [receiveMovementId, shopId, locationId, productId, randomUUID(), randomUUID()],
  );
  await seed.query(
    `INSERT INTO private.inventory_cost_source_layers(
       id,shop_id,source_type,source_movement_id,source_id,location_id,product_id,variant_id,
       currency,quantity_total,quantity_good,quantity_damaged,created_at
     ) VALUES ($1,$2,'opening_stock',$3,$3,$4,$5,NULL,'TZS',1,1,0,now())`,
    [layerId, shopId, receiveMovementId, locationId, productId],
  );
  await seed.query(
    `INSERT INTO private.inventory_cost_source_valuation_events(
       shop_id,cost_source_layer_id,event_type,quantity_affected,unit_cost_delta,total_cost_delta,
       currency,source_table,source_id,request_id,note
     ) VALUES ($1,$2,'initial_valuation',1,100,100,'TZS','ci_concurrency_initial_valuation',$2,$3,'CI valuation')`,
    [shopId, layerId, randomUUID()],
  );
  await seed.query(
    "INSERT INTO private.inventory_balances(shop_id,location_id,product_id,on_hand,reserved,blocked) VALUES ($1,$2,$3,1,1,0)",
    [shopId, locationId, productId],
  );
  await seed.query(
    `INSERT INTO private.inventory_movements(
       shop_id,location_id,product_id,variant_id,movement_type,quantity,
       delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
       order_item_id,request_id,note
     ) VALUES ($1,$2,$3,NULL,'reserve',1,0,1,0,'order',$4,$5,$6,'CI concurrency reservation')`,
    [shopId, locationId, productId, orderId, orderItemId, randomUUID()],
  );
  await seed.query("COMMIT");
} catch (error) {
  await seed.query("ROLLBACK");
  throw error;
} finally {
  await seed.end();
}

async function asSeller(requestId, confirmationHash, confirm = false) {
  const client = new Client({ connectionString, ssl: false });
  await client.connect();
  try {
    await client.query("SELECT set_config('request.jwt.claim.sub',$1,false)", [ownerId]);
    await client.query("SET ROLE authenticated");
    if (!confirm) {
      const prepared = await client.query(
        "SELECT public.seller_prepare_order_fulfillment_exception($1,$2,$3::jsonb,$4,$5) AS result",
        [
          orderId,
          requestId,
          JSON.stringify([{ order_item_id: orderItemId, quantity_damaged: 1, quantity_lost: 0 }]),
          "concurrency race",
          confirmationHash,
        ],
      );
      return prepared.rows[0].result;
    }
    const confirmed = await client.query(
      "SELECT public.seller_confirm_order_fulfillment_exception($1,$2) AS result",
      [requestId, confirmationHash],
    );
    return confirmed.rows[0].result;
  } finally {
    await client.end();
  }
}

const [preparedA, preparedB] = await Promise.all([
  asSeller(requestA, hashA, false),
  asSeller(requestB, hashB, false),
]);
assert.equal(preparedA.requires_confirmation, true, "first request must be pending confirmation");
assert.equal(preparedB.requires_confirmation, true, "second request must be pending confirmation");

const [resultA, resultB] = await Promise.all([
  asSeller(requestA, hashA, true),
  asSeller(requestB, hashB, true),
]);
const outcomes = [resultA, resultB];
assert.equal(outcomes.filter((x) => x?.success === true).length, 1, "exactly one concurrent exception may succeed");
assert.equal(outcomes.filter((x) => x?.success === false).length, 1, "the competing exception must fail cleanly");

const verify = new Client({ connectionString, ssl: false });
await verify.connect();
try {
  const balances = await verify.query(
    "SELECT on_hand,reserved FROM private.inventory_balances WHERE shop_id=$1 AND location_id=$2 AND product_id=$3",
    [shopId, locationId, productId],
  );
  assert.equal(Number(balances.rows[0]?.on_hand), 0, "stock must be decremented exactly once");
  assert.equal(Number(balances.rows[0]?.reserved), 0, "reservation must be released exactly once");

  const events = await verify.query(
    `SELECT count(*)::int AS n FROM private.order_fulfillment_item_events
     WHERE shop_id=$1 AND order_id=$2 AND order_item_id=$3 AND event_type='delivery_exception'`,
    [shopId, orderId, orderItemId],
  );
  assert.equal(events.rows[0].n, 1, "only one exception event may be committed");

  const movements = await verify.query(
    `SELECT movement_type,count(*)::int AS n
     FROM private.inventory_movements
     WHERE shop_id=$1 AND reference_id=$2 AND order_item_id=$3
       AND ((movement_type='adjustment_out' AND reference_type='order_fulfillment_exception')
         OR (movement_type='release' AND reference_type='order'))
     GROUP BY movement_type`,
    [shopId, orderId, orderItemId],
  );
  const movementCounts = Object.fromEntries(movements.rows.map((row) => [row.movement_type, row.n]));
  assert.equal(movementCounts.adjustment_out, 1, "one writeoff movement must be committed");
  assert.equal(movementCounts.release, 1, "one reservation release must be committed");

  const journals = await verify.query(
    `SELECT count(*)::int AS n
     FROM private.finance_journal_entries j
     WHERE j.shop_id=$1 AND j.source_type='inventory_writeoff'
       AND j.source_id IN (
         SELECT m.id FROM private.inventory_movements m
         WHERE m.shop_id=$1 AND m.reference_id=$2 AND m.order_item_id=$3
           AND m.reference_type='order_fulfillment_exception' AND m.movement_type='adjustment_out'
       ) AND j.status='posted'`,
    [shopId, orderId, orderItemId],
  );
  assert.equal(journals.rows[0].n, 1, "one posted writeoff journal must be committed");
} finally {
  await verify.end();
}

console.log("Atomic fulfillment exception concurrency test passed: exactly one writer committed.");
