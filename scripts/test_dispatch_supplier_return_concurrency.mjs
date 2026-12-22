import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import pg from "pg";

const { Client } = pg;
const connectionString = process.env.LOCAL_DB_URL;
assert.ok(
  connectionString,
  "LOCAL_DB_URL is required; this test must run against the disposable CI PostgreSQL clone only.",
);

const UNIT_COST = 100;
const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const newId = () => randomUUID();

async function connect() {
  const client = new Client({ connectionString, ssl: false });
  await client.connect();
  return client;
}

async function seedFixture(label) {
  const client = await connect();
  const ids = {
    ownerId: newId(),
    shopId: newId(),
    supplierId: newId(),
    locationId: newId(),
    productId: newId(),
    purchaseOrderId: newId(),
    purchaseOrderItemId: newId(),
    receiptId: newId(),
    receiptRequestId: newId(),
    legacyCostLayerId: null,
    costSourceLayerId: null,
    senderHash: randomBytes(32).toString("hex"),
    claimId: newId(),
    claimReference: `SC-CI-${newId().slice(0, 8).toUpperCase()}`,
    orderId: newId(),
    orderItemId: newId(),
  };

  try {
    await client.query("BEGIN");
    await client.query("INSERT INTO auth.users(id) VALUES ($1)", [ids.ownerId]);
    await client.query(
      `INSERT INTO public.shops(id,owner_id,shop_name,slug,phone_whatsapp,currency)
       VALUES ($1,$2,$3,$4,'255700000031','TZS')`,
      [ids.shopId, ids.ownerId, `CI Dispatch Supplier Return ${label}`, `ci-dsr-${ids.shopId.slice(0, 8)}`],
    );
    await client.query(
      `INSERT INTO public.products(id,shop_id,name,price,is_available)
       VALUES ($1,$2,$3,$4,true)`,
      [ids.productId, ids.shopId, `CI Dispatch Supplier Return Product ${label}`, UNIT_COST * 2],
    );
    await client.query(
      `INSERT INTO private.inventory_product_settings(shop_id,product_id,tracking_enabled)
       VALUES ($1,$2,true)`,
      [ids.shopId, ids.productId],
    );
    await client.query(
      `INSERT INTO private.inventory_locations(id,shop_id,name,location_type,is_active)
       VALUES ($1,$2,$3,'store',true)`,
      [ids.locationId, ids.shopId, `CI Dispatch Supplier Return Location ${label}`],
    );
    await client.query(
      `INSERT INTO private.whatsapp_suppliers(id,shop_id,supplier_name,is_active)
       VALUES ($1,$2,$3,true)`,
      [ids.supplierId, ids.shopId, `CI Dispatch Supplier Return Supplier ${label}`],
    );
    await client.query(
      `INSERT INTO private.whatsapp_purchase_orders(
         id,shop_id,supplier_id,order_reference,status,currency
       ) VALUES ($1,$2,$3,$4,'received','TZS')`,
      [ids.purchaseOrderId, ids.shopId, ids.supplierId, `PO-CI-${ids.purchaseOrderId.slice(0, 8)}`],
    );
    await client.query(
      `INSERT INTO private.whatsapp_purchase_order_items(
         id,shop_id,purchase_order_id,product_id,product_name_snapshot,
         quantity_ordered,quantity_received,unit_cost
       ) VALUES ($1,$2,$3,$4,$5,2,2,$6)`,
      [ids.purchaseOrderItemId, ids.shopId, ids.purchaseOrderId, ids.productId,
       `CI Dispatch Supplier Return Product ${label}`, UNIT_COST],
    );
    await client.query(
      `INSERT INTO private.whatsapp_purchase_receipts(
         id,shop_id,purchase_order_id,purchase_order_item_id,location_id,
         quantity_received,quantity_damaged,quality_status,quality_note,request_id
       ) VALUES ($1,$2,$3,$4,$5,2,1,'partially_damaged',
                 'one good and one damaged unit for FIFO concurrency', $6)`,
      [ids.receiptId, ids.shopId, ids.purchaseOrderId, ids.purchaseOrderItemId,
       ids.locationId, ids.receiptRequestId],
    );

    const legacyLayer = await client.query(
      `SELECT id FROM private.inventory_receipt_cost_layers WHERE receipt_id=$1`,
      [ids.receiptId],
    );
    assert.equal(legacyLayer.rowCount, 1,
      "the inspected purchase receipt must create exactly one legacy valuation layer");
    ids.legacyCostLayerId = legacyLayer.rows[0].id;

    // One purchase receipt creates one source layer containing one good and one
    // damaged unit. The receipt movement records the damaged unit as blocked.
    await client.query(
      `INSERT INTO private.inventory_movements(
         shop_id,location_id,product_id,variant_id,movement_type,quantity,
         delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
         request_id,note
       ) VALUES ($1,$2,$3,NULL,'receive',2,2,0,1,'purchase_order',$4,$5,
                 'CI mixed-quality receipt: one good, one damaged')`,
      [ids.shopId, ids.locationId, ids.productId, ids.purchaseOrderId, ids.receiptRequestId],
    );

    const sourceLayer = await client.query(
      `SELECT id
       FROM private.inventory_cost_source_layers
       WHERE shop_id=$1 AND source_type='purchase_receipt'
         AND source_id=$2 AND location_id=$3 AND product_id=$4 AND variant_id IS NULL`,
      [ids.shopId, ids.receiptId, ids.locationId, ids.productId],
    );
    assert.equal(sourceLayer.rowCount, 1, "purchase receipt must create exactly one source cost layer");
    ids.costSourceLayerId = sourceLayer.rows[0].id;

    // The legacy receipt valuation is invoice-confirmed so the supplier-return
    // path exercises its production valuation gate as well.
    await client.query(
      `INSERT INTO private.inventory_receipt_cost_layer_events(
         cost_layer_id,shop_id,event_type,quantity_affected,unit_cost_delta,
         total_cost_delta,currency,source_table,source_id,request_id
       ) VALUES ($1,$2,'invoice_cost_confirmed',2,0,0,'TZS',
                 'ci_supplier_invoice',$3,$4)`,
      [ids.legacyCostLayerId, ids.shopId, newId(), newId()],
    );
    const legacyValuation = await client.query(
      `SELECT valuation_status,quantity_damaged,damaged_stock_cost
       FROM private.inventory_receipt_cost_layer_valuation
       WHERE cost_layer_id=$1`,
      [ids.legacyCostLayerId],
    );
    assert.equal(legacyValuation.rowCount, 1);
    assert.equal(legacyValuation.rows[0].valuation_status, "invoice_confirmed");
    assert.equal(Number(legacyValuation.rows[0].quantity_damaged), 1);
    assert.equal(Number(legacyValuation.rows[0].damaged_stock_cost), UNIT_COST);

    // Some production snapshots may already have a source valuation event linked
    // to the receipt; seed only when the isolated fixture has no valued event.
    const sourceValuation = await client.query(
      `SELECT count(*)::int AS events,
              coalesce(sum(quantity_affected),0)::bigint AS quantity,
              coalesce(sum(total_cost_delta),0)::numeric(24,6) AS cost
       FROM private.inventory_cost_source_valuation_events
       WHERE shop_id=$1 AND cost_source_layer_id=$2`,
      [ids.shopId, ids.costSourceLayerId],
    );
    if (sourceValuation.rows[0].events === 0) {
      await client.query(
        `INSERT INTO private.inventory_cost_source_valuation_events(
           shop_id,cost_source_layer_id,event_type,quantity_affected,unit_cost_delta,
           total_cost_delta,currency,source_table,source_id,request_id,note
         ) VALUES ($1,$2,'initial_valuation',2,$3,200,'TZS',
                   'ci_dispatch_supplier_return_valuation',$2,$4,
                   'CI mixed good/damaged source-layer valuation')`,
        [ids.shopId, ids.costSourceLayerId, UNIT_COST, newId()],
      );
    } else {
      assert.equal(Number(sourceValuation.rows[0].quantity), 2,
        "existing receipt valuation must cover both physical units");
      assert.equal(Number(sourceValuation.rows[0].cost), UNIT_COST * 2,
        "existing receipt valuation must equal TZS 200");
    }

    const startingGoodPosition = await client.query(
      `SELECT coalesce(sum(good_units_remaining),0)::bigint AS units,
              coalesce(sum(good_cost_remaining),0)::numeric(24,6) AS cost
       FROM private.inventory_cost_source_layer_positions
       WHERE shop_id=$1 AND location_id=$2 AND product_id=$3
         AND variant_id IS NULL`,
      [ids.shopId, ids.locationId, ids.productId],
    );
    assert.equal(Number(startingGoodPosition.rows[0].units), 1,
      "the receipt must expose exactly one good FIFO unit");
    assert.equal(Number(startingGoodPosition.rows[0].cost), UNIT_COST,
      "the receipt must expose exactly TZS 100 of good FIFO value");

    // One good unit is reserved for a confirmed sale; the damaged unit remains blocked.
    await client.query(
      `INSERT INTO private.inventory_balances(
         shop_id,location_id,product_id,on_hand,reserved,blocked
       ) VALUES ($1,$2,$3,2,1,1)`,
      [ids.shopId, ids.locationId, ids.productId],
    );
    await client.query(
      `INSERT INTO public.orders(
         id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status
       ) VALUES ($1,$2,$3,'CI customer','255700000031',100,'TZS','confirmed')`,
      [ids.orderId, ids.shopId, `ORD-CI-${ids.orderId.slice(0, 8)}`],
    );
    await client.query(
      `INSERT INTO public.order_items(
         id,order_id,product_id,variant_id,product_name_snapshot,
         variant_name_snapshot,variant_attributes_snapshot,quantity,
         unit_price_snapshot,line_total,inventory_tracking_enabled_at_creation
       ) VALUES ($1,$2,$3,NULL,$4,NULL,'{}'::jsonb,1,100,100,true)`,
      [ids.orderItemId, ids.orderId, ids.productId, `CI Dispatch Supplier Return Product ${label}`],
    );
    await client.query(
      `INSERT INTO private.inventory_movements(
         shop_id,location_id,product_id,variant_id,movement_type,quantity,
         delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
         order_item_id,request_id,note
       ) VALUES ($1,$2,$3,NULL,'reserve',1,0,1,0,'order',$4,$5,$6,
                 'CI reserve the single good unit for sale')`,
      [ids.shopId, ids.locationId, ids.productId, ids.orderId, ids.orderItemId, newId()],
    );
    await client.query(
      `INSERT INTO private.whatsapp_merchant_operators(
         shop_id,user_id,sender_hash,operator_role,status
       ) VALUES ($1,$2,$3,'owner','active')`,
      [ids.shopId, ids.ownerId, ids.senderHash],
    );
    await client.query(
      `INSERT INTO private.whatsapp_supplier_claims(
         id,shop_id,claim_reference,supplier_id,purchase_order_id,
         purchase_order_item_id,source_receipt_id,quantity_claimed,
         claim_reason,status,expected_resolution,request_id
       ) VALUES ($1,$2,$3,$4,$5,$6,$7,1,'CI damaged unit return',
                 'supplier_accepted','refund',$8)`,
      [ids.claimId, ids.shopId, ids.claimReference, ids.supplierId, ids.purchaseOrderId,
       ids.purchaseOrderItemId, ids.receiptId, newId()],
    );

    await client.query("COMMIT");
    return ids;
  } catch (error) {
    await client.query("ROLLBACK").catch(() => {});
    throw error;
  } finally {
    await client.end();
  }
}

async function ownerSession(appName, ownerId) {
  const client = await connect();
  await client.query("SELECT set_config('application_name',$1,false)", [appName]);
  await client.query("BEGIN");
  await client.query("SELECT set_config('request.jwt.claim.sub',$1,true)", [ownerId]);
  await client.query("SET LOCAL ROLE authenticated");
  return client;
}

async function returnSession(appName) {
  const client = await connect();
  await client.query("SELECT set_config('application_name',$1,false)", [appName]);
  return client;
}

async function runSale(client, ids) {
  const result = await client.query(
    `SELECT public.seller_record_order_fulfillment_dispatch($1,$2,$3::jsonb,$4) AS result`,
    [ids.orderId, newId(),
      JSON.stringify([{ order_item_id: ids.orderItemId, quantity_dispatched: 1 }]),
      "CI sale consumes only the good unit"],
  );
  assert.equal(result.rows[0].result.status, "applied",
    `sale dispatch did not apply: ${JSON.stringify(result.rows[0].result)}`);
  await client.query("SET CONSTRAINTS ALL IMMEDIATE");
  return result.rows[0].result;
}

async function runSupplierReturn(client, ids) {
  const result = await client.query(
    `SELECT public.whatsapp_return_supplier_claim_goods_authorized($1,$2,1,$3,$4) AS result`,
    [ids.senderHash, ids.claimReference, "CI supplier return consumes only the damaged unit", newId()],
  );
  assert.equal(result.rows[0].result.success, true,
    `supplier return did not apply: ${JSON.stringify(result.rows[0].result)}`);
  return result.rows[0].result;
}

async function waitUntilBlocked(appName, observer) {
  for (let attempt = 0; attempt < 240; attempt += 1) {
    const result = await observer.query(
      "SELECT wait_event_type FROM pg_stat_activity WHERE application_name=$1",
      [appName],
    );
    if (result.rows[0]?.wait_event_type === "Lock") return;
    await pause(25);
  }
  throw new Error(`Expected ${appName} to block on the shared inventory balance row`);
}

async function assertGoodPosition(client, ids, units, cost) {
  // Test-only inspection needs the privileged CI session; do not grant the
  // production authenticated role access to this private valuation view.
  await client.query("RESET ROLE");
  const position = await client.query(
    `SELECT coalesce(sum(good_units_remaining),0)::bigint AS units,
            coalesce(sum(good_cost_remaining),0)::numeric(24,6) AS cost
     FROM private.inventory_cost_source_layer_positions
     WHERE shop_id=$1 AND location_id=$2 AND product_id=$3
       AND variant_id IS NULL`,
    [ids.shopId, ids.locationId, ids.productId],
  );
  assert.equal(Number(position.rows[0].units), units,
    `unexpected good FIFO units: ${JSON.stringify(position.rows[0])}`);
  assert.equal(Number(position.rows[0].cost), cost,
    `unexpected good FIFO cost: ${JSON.stringify(position.rows[0])}`);
}

async function saleWins() {
  const ids = await seedFixture("SALE-WINS");
  const observer = await connect();
  const sale = await ownerSession("ci_supplier_return_sale_wins_holder", ids.ownerId);

  try {
    await runSale(sale, ids);
    await assertGoodPosition(sale, ids, 0, 0);

    const appName = "ci_supplier_return_sale_wins_waiter";
    const pending = (async () => {
      const client = await returnSession(appName);
      try {
        const result = await runSupplierReturn(client, ids);
        return { ok: true, result };
      } catch (error) {
        return { ok: false, error };
      } finally {
        await client.end();
      }
    })();

    await waitUntilBlocked(appName, observer);
    await sale.query("COMMIT");
    const outcome = await pending;
    assert.equal(outcome.ok, true, outcome.error?.message);
  } finally {
    await sale.query("ROLLBACK").catch(() => {});
    await sale.end();
    await observer.end();
  }
  await verifyReconciliation(ids, "sale-wins");
}

async function supplierReturnWins() {
  const ids = await seedFixture("SUPPLIER-RETURN-WINS");
  const observer = await connect();
  const returned = await returnSession("ci_supplier_return_wins_holder");

  try {
    await returned.query("BEGIN");
    await runSupplierReturn(returned, ids);
    // Returning damaged stock must not consume the good FIFO position.
    await assertGoodPosition(returned, ids, 1, UNIT_COST);

    const appName = "ci_supplier_return_wins_waiter";
    const pending = (async () => {
      const client = await ownerSession(appName, ids.ownerId);
      try {
        const result = await runSale(client, ids);
        await client.query("COMMIT");
        return { ok: true, result };
      } catch (error) {
        await client.query("ROLLBACK").catch(() => {});
        return { ok: false, error };
      } finally {
        await client.end();
      }
    })();

    await waitUntilBlocked(appName, observer);
    await returned.query("COMMIT");
    const outcome = await pending;
    assert.equal(outcome.ok, true, outcome.error?.message);
  } finally {
    await returned.query("ROLLBACK").catch(() => {});
    await returned.end();
    await observer.end();
  }
  await verifyReconciliation(ids, "supplier-return-wins");
}

async function verifyReconciliation(ids, scenario) {
  const client = await connect();
  try {
    const balance = await client.query(
      `SELECT on_hand,reserved,blocked,available
       FROM private.inventory_balances
       WHERE shop_id=$1 AND location_id=$2 AND product_id=$3`,
      [ids.shopId, ids.locationId, ids.productId],
    );
    assert.equal(balance.rowCount, 1);
    assert.equal(Number(balance.rows[0].on_hand), 0, `${scenario}: all two units must be physically consumed`);
    assert.equal(Number(balance.rows[0].reserved), 0, `${scenario}: sale reservation must be consumed exactly once`);
    assert.equal(Number(balance.rows[0].blocked), 0, `${scenario}: damaged block must be released exactly once`);
    assert.equal(Number(balance.rows[0].available), 0);

    const returned = await client.query(
      `SELECT count(*)::int AS n,coalesce(sum(quantity_returned),0)::bigint AS quantity
       FROM private.whatsapp_supplier_claim_returns WHERE shop_id=$1 AND claim_id=$2`,
      [ids.shopId, ids.claimId],
    );
    assert.equal(returned.rows[0].n, 1);
    assert.equal(Number(returned.rows[0].quantity), 1);

    const movements = await client.query(
      `SELECT movement_type,reference_type,delta_on_hand,delta_reserved,delta_blocked,
              count(*)::int AS n,sum(quantity)::bigint AS quantity
       FROM private.inventory_movements
       WHERE shop_id=$1 AND location_id=$2 AND product_id=$3
         AND movement_type IN ('sale_commit','adjustment_out')
       GROUP BY movement_type,reference_type,delta_on_hand,delta_reserved,delta_blocked`,
      [ids.shopId, ids.locationId, ids.productId],
    );
    const saleMovement = movements.rows.filter((row) => row.movement_type === "sale_commit");
    const returnMovement = movements.rows.filter((row) =>
      row.movement_type === "adjustment_out" && row.reference_type === "supplier_claim");
    assert.equal(saleMovement.length, 1, "exactly one good-unit sale movement must commit");
    assert.equal(returnMovement.length, 1, "exactly one damaged-unit supplier-return movement must commit");
    assert.equal(Number(saleMovement[0].quantity), 1);
    assert.equal(Number(returnMovement[0].quantity), 1);
    assert.equal(Number(saleMovement[0].delta_on_hand), -1);
    assert.equal(Number(saleMovement[0].delta_reserved), -1);
    assert.equal(Number(returnMovement[0].delta_on_hand), -1);
    assert.equal(Number(returnMovement[0].delta_reserved), 0);
    assert.equal(Number(returnMovement[0].delta_blocked), -1);

    const cogs = await client.query(
      `WITH event_scope AS (
         SELECT e.id,e.shop_id FROM private.order_fulfillment_item_events e
         WHERE e.shop_id=$1 AND e.order_id=$2 AND e.order_item_id=$3 AND e.event_type='dispatch'
       ), allocations AS (
         SELECT e.id,sum(a.quantity_allocated)::bigint AS quantity,
                sum(a.total_cost)::numeric(24,6) AS cost,count(*)::int AS rows
         FROM event_scope e
         JOIN private.inventory_movements m ON m.fulfillment_event_id=e.id
         JOIN private.inventory_cost_source_sale_allocations a ON a.inventory_movement_id=m.id
         GROUP BY e.id
       ), journals AS (
         SELECT e.id,count(DISTINCT j.id)::int AS journals,
                coalesce(sum(l.debit),0)::numeric(24,4) AS debit,
                coalesce(sum(l.credit),0)::numeric(24,4) AS credit
         FROM event_scope e
         LEFT JOIN private.finance_journal_entries j
           ON j.shop_id=e.shop_id AND j.source_type='sale_cogs' AND j.source_id=e.id AND j.status='posted'
         LEFT JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id
         GROUP BY e.id
       )
       SELECT e.id,coalesce(a.quantity,0)::bigint AS quantity,
              coalesce(a.cost,0)::numeric(24,6) AS cost,coalesce(a.rows,0)::int AS rows,
              coalesce(j.journals,0)::int AS journals,
              coalesce(j.debit,0)::numeric(24,4) AS debit,
              coalesce(j.credit,0)::numeric(24,4) AS credit
       FROM event_scope e
       LEFT JOIN allocations a ON a.id=e.id
       LEFT JOIN journals j ON j.id=e.id`,
      [ids.shopId, ids.orderId, ids.orderItemId],
    );
    assert.equal(cogs.rowCount, 1, "one item-level dispatch event must exist");
    assert.equal(Number(cogs.rows[0].quantity), 1);
    assert.equal(Number(cogs.rows[0].cost), UNIT_COST);
    assert.equal(Number(cogs.rows[0].rows), 1);
    assert.equal(Number(cogs.rows[0].journals), 1);
    assert.equal(Number(cogs.rows[0].debit), UNIT_COST);
    assert.equal(Number(cogs.rows[0].credit), UNIT_COST);

    await assertGoodPosition(client, ids, 0, 0);

    const genericDoubleWriteoff = await client.query(
      `SELECT count(*)::int AS n
       FROM private.inventory_cost_source_valuation_events
       WHERE shop_id=$1 AND cost_source_layer_id=$2 AND event_type='cost_writeoff'
         AND source_table='inventory_movements' AND source_id IN (
           SELECT id FROM private.inventory_movements
           WHERE shop_id=$1 AND request_id IN (
             SELECT request_id FROM private.whatsapp_supplier_claim_returns
             WHERE shop_id=$1 AND claim_id=$3
           )
         )`,
      [ids.shopId, ids.costSourceLayerId, ids.claimId],
    );
    assert.equal(genericDoubleWriteoff.rows[0].n, 0,
      "supplier-claim return must not also be written off through the generic movement source");

    const supplierWriteoff = await client.query(
      `SELECT count(*)::int AS n,
              coalesce(sum(quantity_affected),0)::bigint AS quantity,
              coalesce(sum(total_cost_delta),0)::numeric(24,6) AS cost
       FROM private.inventory_cost_source_valuation_events
       WHERE shop_id=$1 AND cost_source_layer_id=$2 AND event_type='cost_writeoff'
         AND source_table='whatsapp_supplier_claim_returns'`,
      [ids.shopId, ids.costSourceLayerId],
    );
    // In the combined PR replay, the fail-closed supplier-return trigger must
    // write off exactly the damaged unit's invoice-confirmed TZS 100 valuation.
    assert.equal(Number(supplierWriteoff.rows[0].n), 1,
      "one supplier return must create exactly one damaged-stock cost write-off");
    assert.equal(Number(supplierWriteoff.rows[0].quantity), 1,
      "supplier-return write-off quantity must match the single damaged unit");
    assert.equal(Number(supplierWriteoff.rows[0].cost), -UNIT_COST,
      "supplier-return write-off must release the damaged unit's TZS 100 value exactly once");
  } finally {
    await client.end();
  }
  console.log(
    `PASS sale/supplier-return FIFO interaction (${scenario}): one good unit posted one TZS 100 COGS journal; one damaged unit returned; no duplicate generic write-off.`,
  );
}

await saleWins();
await supplierReturnWins();
console.log(
  "Sale-dispatch vs supplier-return concurrency passed in both operation orders on the disposable schema-only clone.",
);
