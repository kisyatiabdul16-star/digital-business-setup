import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import pg from "pg";

const { Client } = pg;
const connectionString = process.env.LOCAL_DB_URL;
assert.ok(connectionString, "LOCAL_DB_URL is required");

const pause = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function seed(label) {
  const ids = {
    owner: randomUUID(), shop: randomUUID(), source: randomUUID(), destination: randomUUID(),
    product: randomUUID(), order: randomUUID(), item: randomUUID(), 
    reference: "CI-ADJ-" + randomUUID().slice(0, 8).toUpperCase(), label, adjustmentRequest: randomUUID(),
    sender: randomBytes(32).toString("hex"),
  };
  const c = new Client({ connectionString, ssl: false });
  await c.connect();
  try {
    await c.query("GRANT USAGE ON SCHEMA public TO authenticated");
    await c.query("BEGIN");
    await c.query("INSERT INTO auth.users(id) VALUES ($1)", [ids.owner]);
    await c.query(
      "INSERT INTO public.shops(id,owner_id,shop_name,slug,phone_whatsapp,currency) VALUES ($1,$2,$3,$4,'255700000015','TZS')",
      [ids.shop,ids.owner,"CI sale/adjustment "+label,"ci-st-"+ids.shop.slice(0,8)],
    );
    await c.query(
      "INSERT INTO private.inventory_locations(id,shop_id,name,location_type,is_active) VALUES ($1,$3,$4,'store',true),($2,$3,$5,'warehouse',true)",
      [ids.source,ids.destination,ids.shop,"CI FIFO source "+label,"CI FIFO destination "+label],
    );
    await c.query("INSERT INTO public.products(id,shop_id,name,price,is_available) VALUES ($1,$2,$3,100,true)",[ids.product,ids.shop,"CI FIFO "+label]);
    await c.query("INSERT INTO private.inventory_product_settings(shop_id,product_id,tracking_enabled) VALUES ($1,$2,true)",[ids.shop,ids.product]);
    await c.query(
      "INSERT INTO public.orders(id,shop_id,order_reference,customer_name,customer_phone,total_amount,currency,status) VALUES ($1,$2,$3,'CI customer','255700000015',100,'TZS','confirmed')",
      [ids.order,ids.shop,ids.reference],
    );
    await c.query(
      "INSERT INTO public.order_items(id,order_id,product_id,variant_id,product_name_snapshot,quantity,unit_price_snapshot,line_total,inventory_tracking_enabled_at_creation) VALUES ($1,$2,$3,NULL,$4,1,100,100,true)",
      [ids.item,ids.order,ids.product,"CI item "+label],
    );
    const movement=randomUUID(), layer=randomUUID();
    await c.query(
      "INSERT INTO private.inventory_movements(id,shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,delta_reserved,delta_blocked,reference_type,reference_id,request_id,note) VALUES ($1,$2,$3,$4,'receive',2,2,0,0,'ci_sale_transfer_seed',$5,$6,'two-unit FIFO seed')",
      [movement,ids.shop,ids.source,ids.product,randomUUID(),randomUUID()],
    );
    await c.query(
      "INSERT INTO private.inventory_cost_source_layers(id,shop_id,source_type,source_movement_id,source_id,location_id,product_id,currency,quantity_total,quantity_good,quantity_damaged) VALUES ($1,$2,'opening_stock',$3,$3,$4,$5,'TZS',2,2,0)",
      [layer,ids.shop,movement,ids.source,ids.product],
    );
    await c.query(
      "INSERT INTO private.inventory_cost_source_valuation_events(shop_id,cost_source_layer_id,event_type,quantity_affected,unit_cost_delta,total_cost_delta,currency,source_table,source_id,request_id,note) VALUES ($1,$2,'initial_valuation',2,100,200,'TZS','ci_sale_transfer_valuation',$2,$3,'two-unit FIFO valuation')",
      [ids.shop,layer,randomUUID()],
    );
    await c.query("INSERT INTO private.inventory_balances(shop_id,location_id,product_id,on_hand,reserved,blocked) VALUES ($1,$2,$3,2,1,0)",[ids.shop,ids.source,ids.product]);
    await c.query(
      "INSERT INTO private.inventory_movements(shop_id,location_id,product_id,movement_type,quantity,delta_on_hand,delta_reserved,reference_type,reference_id,order_item_id,request_id,note) VALUES ($1,$2,$3,'reserve',1,0,1,'order',$4,$5,$6,'one reserved sale unit')",
      [ids.shop,ids.source,ids.product,ids.order,ids.item,randomUUID()],
    );
    await c.query(
      "INSERT INTO private.whatsapp_merchant_operators(shop_id,user_id,sender_hash,operator_role,status) VALUES ($1,$2,$3,'owner','active')",
      [ids.shop,ids.owner,ids.sender],
    );
    await c.query("COMMIT");
    return ids;
  } catch(e) { await c.query("ROLLBACK"); throw e; }
  finally { await c.end(); }
}

async function session(app, owner) {
  const c=new Client({connectionString,ssl:false});
  await c.connect();
  await c.query("SELECT set_config('application_name',$1,false)",[app]);
  await c.query("BEGIN");
  if(owner) {
    await c.query("SELECT set_config('request.jwt.claim.sub',$1,true)",[owner]);
    await c.query("SET LOCAL ROLE authenticated");
  }
  return c;
}
async function waitBlocked(app, observer) {
  for(let i=0;i<200;i++) {
    const r=await observer.query("SELECT wait_event_type FROM pg_stat_activity WHERE application_name=$1",[app]);
    if(r.rows[0]?.wait_event_type==="Lock") return;
    await pause(25);
  }
  throw new Error("Sale and transfer did not serialize: "+app);
}
async function sale(c,ids) {
  const r=await c.query(
    "SELECT public.seller_record_order_fulfillment_dispatch($1,$2,$3::jsonb,$4) result",
    [ids.order,randomUUID(),JSON.stringify([{order_item_id:ids.item,quantity_dispatched:1}]),"CI competing sale"],
  );
  assert.equal(r.rows[0].result.status,"applied");
  await c.query("SET CONSTRAINTS ALL IMMEDIATE");
}
async function adjustment(c,ids) {
  const r=await c.query(
    "SELECT public.whatsapp_inventory_adjust_stock_at_location($1,$2,$3,$4,$5,$6) result",
    [ids.sender,"CI FIFO "+ids.label,"CI FIFO source "+ids.label,-1,ids.adjustmentRequest,"CI competing adjustment-out"],
  );
  assert.equal(r.rows[0].result.success,true);
}
async function verify(ids) {
  const c=new Client({connectionString,ssl:false}); await c.connect();
  try {
    const b=await c.query("SELECT on_hand,reserved FROM private.inventory_balances WHERE shop_id=$1 AND location_id=$2 AND product_id=$3",[ids.shop,ids.source,ids.product]);
    assert.equal(Number(b.rows[0].on_hand),0);
    assert.equal(Number(b.rows[0].reserved),0);
    const w=await c.query(
      "SELECT count(*)::int n,sum(e.quantity_affected)::bigint qty,sum(-e.total_cost_delta)::numeric(24,2) cost FROM private.inventory_cost_source_valuation_events e JOIN private.inventory_movements m ON m.id=e.source_id WHERE e.shop_id=$1 AND e.event_type='cost_writeoff' AND e.source_table='inventory_movements' AND m.shop_id=$1 AND m.request_id=$2",
      [ids.shop,ids.adjustmentRequest],
    );
    assert.equal(w.rows[0].n,1); assert.equal(Number(w.rows[0].qty),1); assert.equal(Number(w.rows[0].cost),100);
    const j=await c.query(
      "SELECT count(DISTINCT e.id)::int journals,coalesce(sum(l.debit),0)::numeric(24,2) debit,coalesce(sum(l.credit),0)::numeric(24,2) credit FROM private.inventory_movements m JOIN private.finance_journal_entries e ON e.shop_id=m.shop_id AND e.source_type='inventory_writeoff' AND e.source_id=m.id AND e.status='posted' JOIN private.finance_journal_lines l ON l.journal_entry_id=e.id WHERE m.shop_id=$1 AND m.request_id=$2",
      [ids.shop,ids.adjustmentRequest],
    );
    assert.equal(j.rows[0].journals,1); assert.equal(Number(j.rows[0].debit),100); assert.equal(Number(j.rows[0].credit),100);
    const s=await c.query(
      "WITH event_scope AS (SELECT e.id,e.shop_id FROM private.order_fulfillment_item_events e WHERE e.shop_id=$1 AND e.order_id=$2 AND e.order_item_id=$3 AND e.event_type='dispatch'), alloc AS (SELECT e.id,sum(a.quantity_allocated)::bigint qty,sum(a.total_cost)::numeric(24,6) cost,count(*)::int allocation_rows FROM event_scope e JOIN private.inventory_movements m ON m.fulfillment_event_id=e.id JOIN private.inventory_cost_source_sale_allocations a ON a.inventory_movement_id=m.id GROUP BY e.id), journal AS (SELECT e.id,count(DISTINCT j.id)::int journals,coalesce(sum(l.debit),0)::numeric(24,4) debit,coalesce(sum(l.credit),0)::numeric(24,4) credit FROM event_scope e LEFT JOIN private.finance_journal_entries j ON j.shop_id=e.shop_id AND j.source_type='sale_cogs' AND j.source_id=e.id AND j.status='posted' LEFT JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id GROUP BY e.id) SELECT e.id,coalesce(a.qty,0)::bigint qty,coalesce(a.cost,0)::numeric(24,6) cost,coalesce(a.allocation_rows,0)::int allocation_rows,coalesce(j.journals,0)::int journals,coalesce(j.debit,0)::numeric(24,4) debit,coalesce(j.credit,0)::numeric(24,4) credit FROM event_scope e LEFT JOIN alloc a ON a.id=e.id LEFT JOIN journal j ON j.id=e.id",
      [ids.shop,ids.order,ids.item],
    );
    assert.equal(s.rows.length,1,`expected one dispatch event allocation group; got ${JSON.stringify(s.rows)}`);
    assert.equal(Number(s.rows[0].qty),1,`expected one allocated unit; got ${JSON.stringify(s.rows)}`);
    assert.equal(Number(s.rows[0].allocation_rows),1,`expected one FIFO allocation row; got ${JSON.stringify(s.rows)}`);
    assert.equal(Number(s.rows[0].cost),100,`expected TZS 100 allocated cost; got ${JSON.stringify(s.rows)}`);
    assert.equal(Number(s.rows[0].journals),1,`expected one posted COGS journal; got ${JSON.stringify(s.rows)}`);
    assert.equal(Number(s.rows[0].debit),100,`expected debit TZS 100; got ${JSON.stringify(s.rows)}`);
    assert.equal(Number(s.rows[0].credit),100,`expected credit TZS 100; got ${JSON.stringify(s.rows)}`);
    const p=await c.query("SELECT sum(good_units_remaining)::bigint units,sum(good_cost_remaining)::numeric(24,6) cost FROM private.inventory_cost_source_layer_positions WHERE shop_id=$1 AND location_id=$2 AND product_id=$3 AND variant_id IS NULL",[ids.shop,ids.source,ids.product]);
    assert.equal(Number(p.rows[0].units),0); assert.equal(Number(p.rows[0].cost),0);
    const m=await c.query("SELECT movement_type,count(*)::int n FROM private.inventory_movements WHERE shop_id=$1 AND location_id=$2 AND product_id=$3 AND movement_type IN ('sale_commit','adjustment_out') GROUP BY movement_type",[ids.shop,ids.source,ids.product]);
    const counts=Object.fromEntries(m.rows.map(x=>[x.movement_type,x.n]));
    assert.equal(counts.sale_commit??0,1); assert.equal(counts.adjustment_out??0,1);
  } finally { await c.end(); }
}
async function saleWins() {
  const ids=await seed("SALE-WINS"), observer=new Client({connectionString,ssl:false}); await observer.connect();
  const s=await session("ci_sale_wins_holder",ids.owner); await sale(s,ids);
  const app="ci_sale_wins_adjustment_waiter";
  const pending=(async()=>{const c=await session(app);try{await adjustment(c,ids);await c.query("COMMIT");return {ok:true};}catch(e){await c.query("ROLLBACK").catch(()=>{});return {ok:false,error:e.message};}finally{await c.end();}})();
  await waitBlocked(app,observer); await s.query("COMMIT"); await s.end();
  const result=await pending; assert.equal(result.ok,true,result.error); await verify(ids); await observer.end();
}
async function adjustmentWins() {
  const ids=await seed("ADJUSTMENT-WINS"), observer=new Client({connectionString,ssl:false}); await observer.connect();
  const t=await session("ci_adjustment_wins_holder"); await adjustment(t,ids);
  const app="ci_adjustment_wins_sale_waiter";
  const pending=(async()=>{const c=await session(app,ids.owner);try{await sale(c,ids);await c.query("COMMIT");return {ok:true};}catch(e){await c.query("ROLLBACK").catch(()=>{});return {ok:false,error:e.message};}finally{await c.end();}})();
  await waitBlocked(app,observer); await t.query("COMMIT"); await t.end();
  const result=await pending; assert.equal(result.ok,true,result.error); await verify(ids); await observer.end();
}
await saleWins();
await adjustmentWins();
console.log("Sale dispatch and generic WhatsApp adjustment-out FIFO concurrency passed in both operation orders; stock, writeoff and COGS reconciled.");
