import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";

const tables = await readFile(new URL("../supabase/migrations/20261214051433_whatsapp_branch_procurement_tables.sql", import.meta.url), "utf8");
const core = await readFile(new URL("../supabase/migrations/20261214051455_whatsapp_branch_procurement_workflow_core.sql", import.meta.url), "utf8");
const workflow = await readFile(new URL("../supabase/migrations/20261214051524_whatsapp_branch_procurement_workflow.sql", import.meta.url), "utf8");
const idempotency = await readFile(new URL("../supabase/migrations/20261214051700_whatsapp_branch_procurement_conversion_idempotency.sql", import.meta.url), "utf8");
const snapshot = await readFile(new URL("../supabase/migrations/20261214051600_whatsapp_branch_procurement_demand_snapshot.sql", import.meta.url), "utf8");
const fkIndex = await readFile(new URL("../supabase/migrations/20261214051630_whatsapp_branch_procurement_converted_po_index.sql", import.meta.url), "utf8");
const webhook = await readFile(new URL("../supabase/functions/whatsapp-webhook/index.ts", import.meta.url), "utf8");
const guide = await readFile(new URL("../docs/WHATSAPP-BRANCH-PROCUREMENT.md", import.meta.url), "utf8");

for (const table of ["whatsapp_branch_purchase_requests", "whatsapp_branch_purchase_request_items", "whatsapp_branch_purchase_request_events", "whatsapp_operator_location_access"]) {
  assert.match(tables, new RegExp("CREATE TABLE private\\." + table));
  assert.match(tables, new RegExp("ALTER TABLE private\\." + table + " ENABLE ROW LEVEL SECURITY"));
}
assert.match(tables, /destination_location_id/);
assert.match(tables, /source_branch_request_id/);
assert.match(tables, /whatsapp_branch_purchase_requests_converted_po_fk/);
assert.match(core, /Staff operator is not assigned to this branch/);
assert.match(core, /Only draft branch requests can be edited/);
assert.match(core, /Submitted for central procurement review/);
assert.match(core, /Active owner or manager required/);
assert.match(core, /Target operator is not active/);
assert.match(core, /Location assignments are only for staff operators/);
assert.match(core, /Staff operator is not assigned to this branch/g);
assert.match(core, /Only the request creator can edit this draft/);
assert.match(core, /Only the request creator can submit this draft/);

assert.match(workflow, /Requester cannot approve own branch request/);
assert.match(workflow, /Manager-originated request requires owner approval/);
assert.match(workflow, /Active owner or manager required/g);
assert.match(workflow, /Requester cannot reject own branch request/);
assert.match(workflow, /Requester cannot convert own branch request/);
assert.ok(snapshot.includes("v_role IN ('owner','manager') OR EXISTS"));
assert.ok(snapshot.includes("CASE WHEN v_role IN ('owner','manager') THEN"));

assert.match(workflow, /whatsapp_request_purchase_approval/);
assert.match(idempotency, /\x27duplicate\x27,true/);
assert.match(idempotency, /v_req.status=\x27converted\x27/);
assert.match(workflow, /Goods must be received at the branch destination assigned to this purchase order/);
assert.match(snapshot, /aggregated_demand/);
assert.match(snapshot, /net_gap/);
assert.match(snapshot, /LIMIT 100/);
assert.match(fkIndex, /whatsapp_branch_purchase_requests_converted_po_fk_idx/);
for (const command of ["BRANCH\\s+", "OMBI\\s+ANZA", "OMBI\\s+BIDHAA", "OMBI\\s+TUMA", "OMBI\\s+ORODHA", "OMBI\\s+IDHINISHA", "OMBI\\s+KATAA", "OMBI\\s+GEUZA"]) {
  assert.match(webhook, new RegExp(command));
}
assert.ok(webhook.includes("hmac(senderHashSecret,targetPhone)"));
assert.match(guide, /Aggregated demand is a planning view/);
console.log("WhatsApp branch procurement checks passed.");
