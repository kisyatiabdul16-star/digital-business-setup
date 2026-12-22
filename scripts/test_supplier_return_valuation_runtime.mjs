import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import pg from "pg";

const { Client } = pg;
const connectionString = process.env.LOCAL_DB_URL;
assert.ok(connectionString, "LOCAL_DB_URL is required; this test must run against the disposable CI PostgreSQL clone only.");

const UNIT_COST = 100;

function newId() {
  return randomUUID();
}

async function connect() {
  const client = new Client({ connectionString, ssl: false });
  await client.connect();
  return client;
}

async function seedFixture({ label, damagedQuantity, claimQuantities, invoiceConfirmed = false }) {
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
    senderHash: randomBytes(32).toString("hex"),
    claims: [],
    costSourceLayerId: null,
  };

  try {
    await client.query("BEGIN");
    await client.query("INSERT INTO auth.users(id) VALUES ($1)", [ids.ownerId]);
    await client.query(
      `INSERT INTO public.shops(id,owner_id,shop_name,slug,phone_whatsapp,currency)
       VALUES ($1,$2,$3,$4,'255700000021','TZS')`,
      [ids.shopId, ids.ownerId, `CI Supplier Return ${label}`, `ci-supplier-return-${ids.shopId.slice(0, 8)}`],
    );
    await client.query(
      `INSERT INTO public.products(id,shop_id,name,price,is_available)
       VALUES ($1,$2,$3,$4,true)`,
      [ids.productId, ids.shopId, `CI Return Product ${label}`, UNIT_COST * 2],
    );
    await client.query(
      `INSERT INTO private.inventory_locations(id,shop_id,name,location_type,is_active)
       VALUES ($1,$2,$3,'store',true)`,
      [ids.locationId, ids.shopId, `CI Return Location ${label}`],
    );
    await client.query(
      `INSERT INTO private.whatsapp_suppliers(id,shop_id,supplier_name,is_active)
       VALUES ($1,$2,$3,true)`,
      [ids.supplierId, ids.shopId, `CI Return Supplier ${label}`],
    );
    await client.query(
      `INSERT INTO private.whatsapp_purchase_orders(
         id,shop_id,supplier_id,order_reference,status,currency,approval_status
       ) VALUES ($1,$2,$3,$4,'received','TZS','approved')`,
      [ids.purchaseOrderId, ids.shopId, ids.supplierId, `PO-CI-${ids.purchaseOrderId.slice(0, 8)}`],
    );
    await client.query(
      `INSERT INTO private.whatsapp_purchase_order_items(
         id,shop_id,purchase_order_id,product_id,product_name_snapshot,
         quantity_ordered,quantity_received,unit_cost
       ) VALUES ($1,$2,$3,$4,$5,$6,$6,$7)`,
      [ids.purchaseOrderItemId, ids.shopId, ids.purchaseOrderId, ids.productId,
       `CI Return Product ${label}`, damagedQuantity, UNIT_COST],
    );
    await client.query(
      `INSERT INTO private.whatsapp_purchase_receipts(
         id,shop_id,purchase_order_id,purchase_order_item_id,location_id,
         quantity_received,request_id,quantity_damaged,quality_status,quality_note
       ) VALUES ($1,$2,$3,$4,$5,$6,$7,$6,'damaged','CI damaged receipt fixture')`,
      [ids.receiptId, ids.shopId, ids.purchaseOrderId, ids.purchaseOrderItemId,
       ids.locationId, damagedQuantity, ids.receiptRequestId],
    );
    // The receipt insert owns creation of its legacy cost layer. Reuse that
    // row instead of inserting a duplicate against the unique receipt_id key.
    const legacyLayer = await client.query(
      `SELECT id FROM private.inventory_receipt_cost_layers WHERE receipt_id=$1`,
      [ids.receiptId],
    );
    assert.equal(legacyLayer.rowCount, 1,
      "purchase receipt must create exactly one legacy receipt cost layer");
    ids.legacyCostLayerId = legacyLayer.rows[0].id;

    // This receive movement exercises the live source-layer capture trigger.
    await client.query(
      `INSERT INTO private.inventory_movements(
         shop_id,location_id,product_id,variant_id,movement_type,quantity,
         delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
         request_id,note
       ) VALUES ($1,$2,$3,NULL,'receive',$4,$4,0,$4,'purchase_order',$5,$6,'CI supplier return seed receipt')`,
      [ids.shopId, ids.locationId, ids.productId, damagedQuantity,
       ids.purchaseOrderId, ids.receiptRequestId],
    );

    const layer = await client.query(
      `SELECT id FROM private.inventory_cost_source_layers
       WHERE shop_id=$1 AND source_type='purchase_receipt'
         AND source_id=$2 AND location_id=$3 AND product_id=$4 AND variant_id IS NULL`,
      [ids.shopId, ids.receiptId, ids.locationId, ids.productId],
    );
    assert.equal(layer.rowCount, 1, "purchase receipt movement must create exactly one source cost layer");
    ids.costSourceLayerId = layer.rows[0].id;

    await client.query(
      `INSERT INTO private.inventory_balances(
         shop_id,location_id,product_id,on_hand,reserved,blocked
       ) VALUES ($1,$2,$3,$4,0,$4)`,
      [ids.shopId, ids.locationId, ids.productId, damagedQuantity],
    );
    await client.query(
      `INSERT INTO private.whatsapp_merchant_operators(
         shop_id,user_id,sender_hash,operator_role,status
       ) VALUES ($1,$2,$3,'owner','active')`,
      [ids.shopId, ids.ownerId, ids.senderHash],
    );

    for (let i = 0; i < claimQuantities.length; i += 1) {
      const claim = {
        id: newId(),
        reference: `SC-CI-${ids.shopId.slice(0, 6).toUpperCase()}-${i + 1}`,
        requestId: newId(),
        quantity: claimQuantities[i],
      };
      await client.query(
        `INSERT INTO private.whatsapp_supplier_claims(
           id,shop_id,claim_reference,supplier_id,purchase_order_id,
           purchase_order_item_id,source_receipt_id,quantity_claimed,
           claim_reason,status,expected_resolution,request_id
         ) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,'CI damaged goods fixture',
                   'supplier_accepted','refund',$9)`,
        [claim.id, ids.shopId, claim.reference, ids.supplierId,
         ids.purchaseOrderId, ids.purchaseOrderItemId, ids.receiptId,
         claim.quantity, claim.requestId],
      );
      ids.claims.push(claim);
    }

    if (invoiceConfirmed) {
      await insertInvoiceConfirmation(client, ids, damagedQuantity);
    }

    await client.query("COMMIT");
    return ids;
  } catch (error) {
    await client.query("ROLLBACK").catch(() => {});
    throw error;
  } finally {
    await client.end();
  }
}

async function insertInvoiceConfirmation(client, ids, quantity) {
  await client.query(
    `INSERT INTO private.inventory_receipt_cost_layer_events(
       cost_layer_id,shop_id,event_type,quantity_affected,unit_cost_delta,
       total_cost_delta,currency,source_table,source_id,request_id
     ) VALUES ($1,$2,'invoice_cost_confirmed',$3,0,0,'TZS',
               'ci_supplier_invoice', $4,$5)`,
    [ids.legacyCostLayerId, ids.shopId, quantity, newId(), newId()],
  );
}

async function returnGoods(ids, claim, requestId) {
  const client = await connect();
  try {
    const context = await client.query(
      `SELECT shop_id,user_id,operator_role
       FROM public.whatsapp_manager_context($1)`,
      [ids.senderHash],
    );
    const matchingClaim = await client.query(
      `SELECT id,shop_id,claim_reference,status
       FROM private.whatsapp_supplier_claims
       WHERE shop_id=$1 AND claim_reference=upper(btrim($2))`,
      [ids.shopId, claim.reference],
    );
    if (matchingClaim.rowCount !== 1) {
      const claimDiagnostics = await client.query(
        `SELECT id,shop_id,claim_reference,request_id,status
         FROM private.whatsapp_supplier_claims
         WHERE shop_id=$1 OR id=$2 OR claim_reference=upper(btrim($3))
         ORDER BY created_at DESC
         LIMIT 10`,
        [ids.shopId, claim.id, claim.reference],
      );
      console.error("Supplier-return claim fixture diagnostic:", JSON.stringify({
        expectedShopId: ids.shopId,
        expectedClaimId: claim.id,
        expectedClaimReference: claim.reference,
        context: context.rows,
        claimDiagnostics: claimDiagnostics.rows,
      }));
    }
    assert.equal(
      context.rowCount,
      1,
      `CI owner sender context missing: sender_hash=${ids.senderHash}`,
    );
    assert.equal(
      context.rows[0].shop_id,
      ids.shopId,
      `CI owner sender context resolved the wrong shop: expected=${ids.shopId}; actual=${context.rows[0].shop_id}`,
    );
    assert.equal(
      matchingClaim.rowCount,
      1,
      `CI supplier claim fixture missing before RPC: shop=${ids.shopId}; reference=${claim.reference}`,
    );

    const result = await client.query(
      `SELECT public.whatsapp_return_supplier_claim_goods_authorized(
         $1,$2,$3,$4,$5
       ) AS result`,
      [ids.senderHash, claim.reference, 1, "CI supplier return valuation test", requestId],
    );
    return result.rows[0].result;
  } finally {
    await client.end();
  }
}

async function countForShop(client, query, values) {
  const result = await client.query(query, values);
  return Number(result.rows[0].n);
}

async function verifyProvisionalRollbackAndIdempotency() {
  const ids = await seedFixture({
    label: "PROVISIONAL",
    damagedQuantity: 2,
    claimQuantities: [2],
    invoiceConfirmed: false,
  });
  const claim = ids.claims[0];
  const requestId = newId();
  const client = await connect();
  try {
    const valuation = await client.query(
      `SELECT valuation_status,quantity_damaged,damaged_stock_cost
       FROM private.inventory_receipt_cost_layer_valuation
       WHERE cost_layer_id=$1`,
      [ids.legacyCostLayerId],
    );
    assert.equal(valuation.rows[0]?.valuation_status, "provisional",
      "receipt must begin with a provisional valuation");

    await assert.rejects(
      () => returnGoods(ids, claim, requestId),
      (error) => {
        console.error(
          `Supplier-return provisional rejection diagnostic: SQLSTATE=${error.code}; message=${error.message}`,
        );
        assert.equal(
          error.code,
          "23514",
          `Unexpected supplier-return rejection SQLSTATE/message: ${error.code}; ${error.message}`,
        );
        assert.match(error.message, /receipt valuation is not invoice-confirmed/i);
        return true;
      },
      "unconfirmed invoice valuation must abort supplier return",
    );

    const balanceAfterRejectedReturn = await client.query(
      `SELECT on_hand,blocked FROM private.inventory_balances
       WHERE shop_id=$1 AND location_id=$2 AND product_id=$3`,
      [ids.shopId, ids.locationId, ids.productId],
    );
    assert.equal(Number(balanceAfterRejectedReturn.rows[0].on_hand), 2,
      "provisional valuation rejection must roll back on_hand decrement");
    assert.equal(Number(balanceAfterRejectedReturn.rows[0].blocked), 2,
      "provisional valuation rejection must roll back blocked decrement");

    assert.equal(await countForShop(client,
      "SELECT count(*)::int AS n FROM private.whatsapp_supplier_claim_returns WHERE shop_id=$1 AND request_id=$2",
      [ids.shopId, requestId]), 0, "failed provisional return row must roll back");
    assert.equal(await countForShop(client,
      "SELECT count(*)::int AS n FROM private.inventory_movements WHERE shop_id=$1 AND request_id=$2 AND movement_type='adjustment_out'",
      [ids.shopId, requestId]), 0, "failed provisional movement must roll back");
    assert.equal(await countForShop(client,
      `SELECT count(*)::int AS n FROM private.inventory_cost_source_valuation_events
       WHERE shop_id=$1 AND cost_source_layer_id=$2 AND event_type='cost_writeoff'
         AND source_table='whatsapp_supplier_claim_returns'`,
      [ids.shopId, ids.costSourceLayerId]), 0, "provisional return must create no cost write-off event");

    await insertInvoiceConfirmation(client, ids, 2);
    const confirmed = await client.query(
      `SELECT valuation_status,quantity_damaged,damaged_stock_cost
       FROM private.inventory_receipt_cost_layer_valuation
       WHERE cost_layer_id=$1`,
      [ids.legacyCostLayerId],
    );
    assert.equal(confirmed.rows[0]?.valuation_status, "invoice_confirmed",
      "full invoice confirmation must move the receipt into invoice_confirmed status");
    assert.equal(Number(confirmed.rows[0].quantity_damaged), 2);
    assert.equal(Number(confirmed.rows[0].damaged_stock_cost), 200);

    const successful = await returnGoods(ids, claim, requestId);
    assert.equal(successful?.success, true, "invoice-confirmed supplier return must succeed");
    // The live RPC omits "duplicate" on a first success and sets it only on replay.
    assert.equal(successful?.duplicate ?? false, false);

    const replay = await returnGoods(ids, claim, requestId);
    assert.equal(replay?.success, true);
    assert.equal(replay?.duplicate, true, "same request replay must be idempotent");

    const balanceAfterSuccess = await client.query(
      `SELECT on_hand,blocked FROM private.inventory_balances
       WHERE shop_id=$1 AND location_id=$2 AND product_id=$3`,
      [ids.shopId, ids.locationId, ids.productId],
    );
    assert.equal(Number(balanceAfterSuccess.rows[0].on_hand), 1,
      "successful return must decrement on_hand once");
    assert.equal(Number(balanceAfterSuccess.rows[0].blocked), 1,
      "successful return must decrement blocked once");

    assert.equal(await countForShop(client,
      "SELECT count(*)::int AS n FROM private.whatsapp_supplier_claim_returns WHERE shop_id=$1 AND request_id=$2",
      [ids.shopId, requestId]), 1);
    assert.equal(await countForShop(client,
      "SELECT count(*)::int AS n FROM private.inventory_movements WHERE shop_id=$1 AND request_id=$2 AND movement_type='adjustment_out'",
      [ids.shopId, requestId]), 1);
    const ledger = await client.query(
      `SELECT count(*)::int AS n,
              coalesce(sum(quantity_affected),0)::bigint AS quantity,
              coalesce(sum(total_cost_delta),0)::numeric(24,6) AS total_cost
       FROM private.inventory_cost_source_valuation_events
       WHERE shop_id=$1 AND cost_source_layer_id=$2
         AND event_type='cost_writeoff'
         AND source_table='whatsapp_supplier_claim_returns'`,
      [ids.shopId, ids.costSourceLayerId],
    );
    assert.equal(ledger.rows[0].n, 1, "successful return must create exactly one cost event");
    assert.equal(Number(ledger.rows[0].quantity), 1);
    assert.equal(Number(ledger.rows[0].total_cost), -100,
      "supplier return must write off the damaged goods' proportional cost exactly once");

    const movement = await client.query(
      `SELECT id FROM private.inventory_movements
       WHERE shop_id=$1 AND request_id=$2 AND movement_type='adjustment_out'`,
      [ids.shopId, requestId],
    );
    assert.equal(movement.rowCount, 1);
    const genericWriteoffs = await client.query(
      `SELECT count(*)::int AS n
       FROM private.inventory_cost_source_valuation_events
       WHERE shop_id=$1 AND cost_source_layer_id=$2 AND event_type='cost_writeoff'
         AND source_table='inventory_movements' AND source_id=$3`,
      [ids.shopId, ids.costSourceLayerId, movement.rows[0].id],
    );
    assert.equal(genericWriteoffs.rows[0].n, 0,
      "generic adjustment-out costing must not write off a supplier_claim movement a second time");
  } finally {
    await client.end();
  }
  console.log("PASS supplier-return runtime: provisional rollback, invoice-confirmed write-off, and duplicate replay.");
}

async function verifyConcurrentValidReturns() {
  const ids = await seedFixture({
    label: "CONCURRENT-VALID",
    damagedQuantity: 2,
    claimQuantities: [1, 1],
    invoiceConfirmed: true,
  });
  const requestIds = [newId(), newId()];

  const outcomes = await Promise.allSettled([
    returnGoods(ids, ids.claims[0], requestIds[0]),
    returnGoods(ids, ids.claims[1], requestIds[1]),
  ]);
  const successful = outcomes.filter((x) => x.status === "fulfilled" && x.value?.success === true);
  const failed = outcomes.filter((x) => x.status === "rejected");
  assert.equal(successful.length, 2,
    `two concurrent valid claims against two damaged units must both succeed; outcomes=${JSON.stringify(outcomes.map(x => x.status === "rejected" ? x.reason?.message : x.value))}`);
  assert.equal(failed.length, 0);

  const client = await connect();
  try {
    const balance = await client.query(
      `SELECT on_hand,blocked FROM private.inventory_balances
       WHERE shop_id=$1 AND location_id=$2 AND product_id=$3`,
      [ids.shopId, ids.locationId, ids.productId],
    );
    assert.equal(Number(balance.rows[0].on_hand), 0);
    assert.equal(Number(balance.rows[0].blocked), 0);

    const returns = await client.query(
      `SELECT count(*)::int AS n,sum(quantity_returned)::bigint AS quantity
       FROM private.whatsapp_supplier_claim_returns WHERE shop_id=$1`,
      [ids.shopId],
    );
    assert.equal(returns.rows[0].n, 2);
    assert.equal(Number(returns.rows[0].quantity), 2);

    const movements = await client.query(
      `SELECT count(*)::int AS n FROM private.inventory_movements
       WHERE shop_id=$1 AND movement_type='adjustment_out'
         AND reference_type='supplier_claim'`,
      [ids.shopId],
    );
    assert.equal(movements.rows[0].n, 2);

    const events = await client.query(
      `SELECT count(*)::int AS n,
              coalesce(sum(quantity_affected),0)::bigint AS quantity,
              coalesce(sum(total_cost_delta),0)::numeric(24,6) AS total_cost
       FROM private.inventory_cost_source_valuation_events
       WHERE shop_id=$1 AND cost_source_layer_id=$2 AND event_type='cost_writeoff'
         AND source_table='whatsapp_supplier_claim_returns'`,
      [ids.shopId, ids.costSourceLayerId],
    );
    assert.equal(events.rows[0].n, 2);
    assert.equal(Number(events.rows[0].quantity), 2,
      "concurrent requests must not over-write-off the damaged quantity");
    assert.equal(Number(events.rows[0].total_cost), -200,
      "concurrent requests must not over-write-off the damaged cost");
  } finally {
    await client.end();
  }
  console.log("PASS supplier-return concurrency: two valid simultaneous requests wrote off exactly two units and TZS 200.");
}

async function verifyCostLayerAdvisoryLockRejectsOverrun() {
  const ids = await seedFixture({
    label: "LAYER-LOCK-RACE",
    damagedQuantity: 1,
    claimQuantities: [1],
    invoiceConfirmed: true,
  });
  const claim = ids.claims[0];
  const requestIds = [newId(), newId()];
  const clients = await Promise.all([connect(), connect()]);

  try {
    await Promise.all(clients.map((client) => client.query("BEGIN")));
    await Promise.all(clients.map((client, i) =>
      client.query(
        `INSERT INTO private.whatsapp_supplier_claim_returns(
           shop_id,claim_id,source_receipt_id,quantity_returned,return_note,request_id,variant_id
         ) VALUES ($1,$2,$3,1,'CI trigger concurrency overrun test',$4,NULL)`,
        [ids.shopId, claim.id, ids.receiptId, requestIds[i]],
      ),
    ));

    const movementPromises = clients.map((client, i) => (async () => {
      try {
        await client.query(
          `INSERT INTO private.inventory_movements(
             shop_id,location_id,product_id,variant_id,movement_type,quantity,
             delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,
             request_id,note
           ) VALUES ($1,$2,$3,NULL,'adjustment_out',1,-1,0,-1,
                     'supplier_claim',$4,$5,'CI concurrent trigger lock test')`,
          [ids.shopId, ids.locationId, ids.productId, claim.id, requestIds[i]],
        );
        await client.query("COMMIT");
        return { ok: true };
      } catch (error) {
        await client.query("ROLLBACK").catch(() => {});
        return { ok: false, error };
      }
    })());

    const outcomes = await Promise.all(movementPromises);
    assert.equal(outcomes.filter((x) => x.ok).length, 1,
      "exactly one concurrent movement may consume the final damaged valuation layer");
    const rejected = outcomes.find((x) => !x.ok);
    assert.ok(rejected, "one competing movement must be rejected");
    assert.equal(rejected.error.code, "23514");
    assert.match(rejected.error.message, /quantity exceeds remaining valued damaged stock/i);
  } finally {
    await Promise.all(clients.map((client) => client.end()));
  }

  const verify = await connect();
  try {
    const [returnRows, movementRows, ledger] = await Promise.all([
      verify.query("SELECT count(*)::int AS n FROM private.whatsapp_supplier_claim_returns WHERE shop_id=$1", [ids.shopId]),
      verify.query(`SELECT count(*)::int AS n FROM private.inventory_movements
                    WHERE shop_id=$1 AND movement_type='adjustment_out' AND reference_type='supplier_claim'`, [ids.shopId]),
      verify.query(
        `SELECT count(*)::int AS n,
                coalesce(sum(quantity_affected),0)::bigint AS quantity,
                coalesce(sum(total_cost_delta),0)::numeric(24,6) AS total_cost
         FROM private.inventory_cost_source_valuation_events
         WHERE shop_id=$1 AND cost_source_layer_id=$2 AND event_type='cost_writeoff'
           AND source_table='whatsapp_supplier_claim_returns'`,
        [ids.shopId, ids.costSourceLayerId],
      ),
    ]);
    assert.equal(returnRows.rows[0].n, 1, "losing concurrent return row must roll back");
    assert.equal(movementRows.rows[0].n, 1, "losing concurrent inventory movement must roll back");
    assert.equal(ledger.rows[0].n, 1);
    assert.equal(Number(ledger.rows[0].quantity), 1);
    assert.equal(Number(ledger.rows[0].total_cost), -100);
  } finally {
    await verify.end();
  }
  console.log("PASS supplier-return layer lock: concurrent overrun rolled back one return, one movement, and its cost event.");
}

await verifyProvisionalRollbackAndIdempotency();
await verifyConcurrentValidReturns();
await verifyCostLayerAdvisoryLockRejectsOverrun();
console.log("All supplier-return populated runtime and concurrency tests passed on the disposable database clone.");
