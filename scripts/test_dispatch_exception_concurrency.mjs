import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import pg from "pg";

const { Client } = pg;
const connectionString = process.env.LOCAL_DB_URL;
assert.ok(connectionString, "LOCAL_DB_URL is required for the isolated dispatch/exception concurrency test");

const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function seedScenario(label) {
  const ids = {
    ownerId: randomUUID(),
    shopId: randomUUID(),
    locationId: randomUUID(),
    productId: randomUUID(),
    orderId: randomUUID(),
    orderItemId: randomUUID(),
    orderReference: "CI-" + label + "-" + randomUUID().slice(0, 8).toUpperCase(),
  };
  const client = new Client({ connectionString, ssl: false });
  await client.connect();
  try {
    await client.query("GRANT USAGE ON SCHEMA public TO authenticated");
    await client.query("BEGIN");
    await client.query("INSERT INTO auth.users(id) VALUES ($1)", [ids.ownerId]);
    await client.query(
      "INSERT INTO public.shops(id,owner_id,shop_name,slug,phone_whatsapp,currency) VALUES ($1,$2,$3,$4,$5,'TZS')",
      [ids.shopId, ids.ownerId, "CI Dispatch Exception " + label, "ci-dx-" + ids.shopId.slice(0, 8), "255700000013"],
    );
    await client.query(
      "INSERT INTO private.inventory_locations(id,shop_id,name,location_type,is_active) VALUES ($1,$2,$3,'store',true)",
      [ids.locationId, ids.shopId, "CI Dispatch Exception " + label],
    );
    await client.query(
      "INSERT INTO public.products(id,shop_id,name,price,is_available) VALUES ($1,$2,$3,100,true)",
      [ids.productId, ids.shopId, "CI Dispatch Exception " + label],
    );
    await client.query(
      "INSERT INTO private.inventory_product_settings(shop_id,product_id,tracking_enabled) VALUES ($1,$2,true)",
      [ids.shopId, ids.productId],
    );
    await client.query(
      `INSERT INTO public.orders(
         id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
       ) VALUES ($1,$2,$3,'CI Dispatch Exception Customer','255700000013',100,'TZS','confirmed')`,
      [ids.orderId, ids.shopId, ids.orderReference],
    );
    await client.query(
      `INSERT INTO public.order_items(
         id,order_id,product_id,variant_id,product_name_snapshot,variant_name_snapshot,
         quantity,unit_price_snapshot,line_total,inventory_tracking_enabled_at_creation
       ) VALUES ($1,$2,$3,NULL,$4,NULL,1,100,100,true)`,
      [ids.orderItemId, ids.orderId, ids.productId, "CI Dispatch Exception " + label],
    );

    const receiveMovementId = randomUUID();
    const layerId = randomUUID();
    await client.query(
      `INSERT INTO private.inventory_movements(
         id,shop_id,location_id,product_id,variant_id,movement_type,quantity,
         delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,request_id,note
       ) VALUES ($1,$2,$3,$4,NULL,'receive',1,1,0,0,'ci_dispatch_exception_seed',$5,$6,'CI cost seed')`,
      [receiveMovementId, ids.shopId, ids.locationId, ids.productId, randomUUID(), randomUUID()],
    );
    await client.query(
      `INSERT INTO private.inventory_cost_source_layers(
         id,shop_id,source_type,source_movement_id,source_id,location_id,product_id,variant_id,
         currency,quantity_total,quantity_good,quantity_damaged,created_at
       ) VALUES ($1,$2,'opening_stock',$3,$3,$4,$5,NULL,'TZS',1,1,0,now())`,
      [layerId, ids.shopId, receiveMovementId, ids.locationId, ids.productId],
    );
    await client.query(
      `INSERT INTO private.inventory_cost_source_valuation_events(
         shop_id,cost_source_layer_id,event_type,quantity_affected,unit_cost_delta,total_cost_delta,
         currency,source_table,source_id,request_id,note
       ) VALUES ($1,$2,'initial_valuation',1,100,100,'TZS','ci_dispatch_exception_valuation',$2,$3,'CI valuation')`,
      [ids.shopId, layerId, randomUUID()],
    );
    await client.query(
      "INSERT INTO private.inventory_balances(shop_id,location_id,product_id,on_hand,reserved,blocked) VALUES ($1,$2,$3,1,1,0)",
      [ids.shopId, ids.locationId, ids.productId],
    );
    await client.query(
      `INSERT INTO private.inventory_movements(
         shop_id,location_id,product_id,variant_id,movement_type,quantity,
         delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
         order_item_id,request_id,note
       ) VALUES ($1,$2,$3,NULL,'reserve',1,0,1,0,'order',$4,$5,$6,'CI dispatch/exception reservation')`,
      [ids.shopId, ids.locationId, ids.productId, ids.orderId, ids.orderItemId, randomUUID()],
    );
    await client.query("COMMIT");
    return ids;
  } catch (error) {
    await client.query("ROLLBACK");
    throw error;
  } finally {
    await client.end();
  }
}

async function sellerTransaction(ids, applicationName) {
  const client = new Client({ connectionString, ssl: false });
  await client.connect();
  await client.query("SELECT set_config('application_name',$1,false)", [applicationName]);
  await client.query("BEGIN");
  await client.query("SELECT set_config('request.jwt.claim.sub',$1,true)", [ids.ownerId]);
  await client.query("SET LOCAL ROLE authenticated");
  return client;
}

async function waitUntilBlocked(applicationName, observer) {
  for (let attempt = 0; attempt < 200; attempt += 1) {
    const result = await observer.query(
      `SELECT wait_event_type,wait_event,state
       FROM pg_stat_activity
       WHERE application_name=$1`,
      [applicationName],
    );
    if (result.rows[0]?.wait_event_type === "Lock") return result.rows[0];
    await pause(25);
  }
  throw new Error("Concurrent RPC did not block on the shared order lock: " + applicationName);
}

async function verifyOutcome(ids, expected) {
  const client = new Client({ connectionString, ssl: false });
  await client.connect();
  try {
    const balance = await client.query(
      "SELECT on_hand,reserved FROM private.inventory_balances WHERE shop_id=$1 AND location_id=$2 AND product_id=$3",
      [ids.shopId, ids.locationId, ids.productId],
    );
    assert.equal(Number(balance.rows[0]?.on_hand), 0, "exactly one operation must consume on-hand stock");
    assert.equal(Number(balance.rows[0]?.reserved), 0, "exactly one operation must consume the reservation");

    const events = await client.query(
      `SELECT event_type,count(*)::int AS n
       FROM private.order_fulfillment_item_events
       WHERE shop_id=$1 AND order_id=$2 AND order_item_id=$3
       GROUP BY event_type`,
      [ids.shopId, ids.orderId, ids.orderItemId],
    );
    const eventCounts = Object.fromEntries(events.rows.map((row) => [row.event_type, row.n]));
    assert.equal(eventCounts.dispatch ?? 0, expected.dispatchEvents, "dispatch event count must match the winner");
    assert.equal(eventCounts.delivery_exception ?? 0, expected.exceptionEvents, "exception event count must match the winner");

    const movements = await client.query(
      `SELECT movement_type,count(*)::int AS n
       FROM private.inventory_movements
       WHERE shop_id=$1 AND reference_id=$2 AND order_item_id=$3
         AND ((movement_type='sale_commit' AND reference_type='order')
           OR (movement_type='adjustment_out' AND reference_type='order_fulfillment_exception')
           OR (movement_type='release' AND reference_type='order'))
       GROUP BY movement_type`,
      [ids.shopId, ids.orderId, ids.orderItemId],
    );
    const movementCounts = Object.fromEntries(movements.rows.map((row) => [row.movement_type, row.n]));
    assert.equal(movementCounts.sale_commit ?? 0, expected.saleMovements, "sale movement count must match the winner");
    assert.equal(movementCounts.adjustment_out ?? 0, expected.writeoffMovements, "writeoff movement count must match the winner");
    assert.equal(movementCounts.release ?? 0, expected.releaseMovements, "reservation release count must match the winner");

    const journals = await client.query(
      `SELECT
         count(*) FILTER (WHERE j.source_type='sale_cogs' AND j.status='posted')::int AS cogs,
         count(*) FILTER (WHERE j.source_type='inventory_writeoff' AND j.status='posted')::int AS writeoff
       FROM private.finance_journal_entries j
       WHERE j.shop_id=$1
         AND (
           (j.source_type='sale_cogs' AND j.source_id IN (
             SELECT e.id FROM private.order_fulfillment_item_events e
             WHERE e.shop_id=$1 AND e.order_id=$2 AND e.order_item_id=$3 AND e.event_type='dispatch'
           ))
           OR (j.source_type='inventory_writeoff' AND j.source_id IN (
             SELECT m.id FROM private.inventory_movements m
             WHERE m.shop_id=$1 AND m.reference_id=$2 AND m.order_item_id=$3
               AND m.reference_type='order_fulfillment_exception' AND m.movement_type='adjustment_out'
           ))
         )`,
      [ids.shopId, ids.orderId, ids.orderItemId],
    );
    assert.equal(journals.rows[0].cogs, expected.cogsJournals, "COGS journal count must match the winner");
    assert.equal(journals.rows[0].writeoff, expected.writeoffJournals, "writeoff journal count must match the winner");
  } finally {
    await client.end();
  }
}

async function dispatchWins() {
  const ids = await seedScenario("DISPATCH-WINS");
  const observer = new Client({ connectionString, ssl: false });
  await observer.connect();

  const dispatch = await sellerTransaction(ids, "ci_dispatch_wins_holder");
  const dispatchResult = await dispatch.query(
    "SELECT public.seller_record_order_fulfillment_dispatch($1,$2,$3::jsonb,$4) AS result",
    [ids.orderId, randomUUID(), JSON.stringify([{ order_item_id: ids.orderItemId, quantity_dispatched: 1 }]), "CI dispatch wins"],
  );
  assert.equal(dispatchResult.rows[0].result.status, "applied");

  const exceptionApp = "ci_dispatch_wins_exception_waiter";
  const exceptionPromise = (async () => {
    const client = await sellerTransaction(ids, exceptionApp);
    try {
      const result = await client.query(
        "SELECT public.seller_prepare_order_fulfillment_exception($1,$2,$3::jsonb,$4,$5) AS result",
        [ids.orderId, randomUUID(), JSON.stringify([{ order_item_id: ids.orderItemId, quantity_damaged: 1, quantity_lost: 0 }]), "CI competing exception", "a".repeat(64)],
      );
      return { ok: true, result: result.rows[0].result };
    } catch (error) {
      return { ok: false, error: error.message };
    } finally {
      await client.end();
    }
  })();

  await waitUntilBlocked(exceptionApp, observer);
  await dispatch.query("COMMIT");
  await dispatch.end();
  const exceptionResult = await exceptionPromise;
  assert.equal(exceptionResult.ok, false, "exception must fail after dispatch consumes the reservation");
  assert.match(exceptionResult.error, /remaining ordered quantity|outstanding reserved stock/i);
  await verifyOutcome(ids, {
    dispatchEvents: 1, exceptionEvents: 0, saleMovements: 1,
    writeoffMovements: 0, releaseMovements: 0, cogsJournals: 1, writeoffJournals: 0,
  });
  await observer.end();
}

async function exceptionWins() {
  const ids = await seedScenario("EXCEPTION-WINS");
  const observer = new Client({ connectionString, ssl: false });
  await observer.connect();

  const exception = await sellerTransaction(ids, "ci_exception_wins_holder");
  const prepared = await exception.query(
    "SELECT public.seller_prepare_order_fulfillment_exception($1,$2,$3::jsonb,$4,$5) AS result",
    [ids.orderId, randomUUID(), JSON.stringify([{ order_item_id: ids.orderItemId, quantity_damaged: 1, quantity_lost: 0 }]), "CI exception wins", "b".repeat(64)],
  );
  assert.equal(prepared.rows[0].result.requires_confirmation, true);
  const confirmed = await exception.query(
    "SELECT public.seller_confirm_order_fulfillment_exception($1,$2) AS result",
    [prepared.rows[0].result.request_id, "b".repeat(64)],
  );
  assert.equal(confirmed.rows[0].result.success, true, "exception must complete before competing dispatch");

  const dispatchApp = "ci_exception_wins_dispatch_waiter";
  const dispatchPromise = (async () => {
    const client = await sellerTransaction(ids, dispatchApp);
    try {
      const result = await client.query(
        "SELECT public.seller_record_order_fulfillment_dispatch($1,$2,$3::jsonb,$4) AS result",
        [ids.orderId, randomUUID(), JSON.stringify([{ order_item_id: ids.orderItemId, quantity_dispatched: 1 }]), "CI competing dispatch"],
      );
      return { ok: true, result: result.rows[0].result };
    } catch (error) {
      return { ok: false, error: error.message };
    } finally {
      await client.query("ROLLBACK").catch(() => {});
      await client.end();
    }
  })();

  await waitUntilBlocked(dispatchApp, observer);
  await exception.query("COMMIT");
  await exception.end();
  const dispatchResult = await dispatchPromise;
  assert.equal(dispatchResult.ok, false, "dispatch must fail after exception consumes the reservation");
  // The RPC may reject at the ordered-quantity guard before checking reservations.
  assert.match(dispatchResult.error, /exceeds outstanding reservation|exceeds ordered quantity/i);
  await verifyOutcome(ids, {
    dispatchEvents: 0, exceptionEvents: 1, saleMovements: 0,
    writeoffMovements: 1, releaseMovements: 1, cogsJournals: 0, writeoffJournals: 1,
  });
  await observer.end();
}

await dispatchWins();
await exceptionWins();

console.log("Dispatch-vs-delivery-exception concurrency passed in both operation orders; stock was consumed exactly once.");
