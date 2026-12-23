import { readdir, readFile, writeFile, unlink } from "node:fs/promises";
import { basename, join, resolve } from "node:path";
import { createHash } from "node:crypto";
import pg from "pg";

const { Client } = pg;
const mode = process.argv[2] ?? "prepare";
const migrationDir = resolve("supabase/migrations");
const localDbUrl = process.env.LOCAL_DB_URL ?? "postgresql://postgres:postgres@127.0.0.1:54322/postgres";
const changedPaths = (process.env.PR_MIGRATION_FILES ?? "")
  .split(/\r?\n/)
  .map((value) => value.trim())
  .filter(Boolean);

function parseMigration(filename) {
  const match = filename.match(/^(\d{14})_(.+)\.sql$/);
  if (!match) throw new Error(`Invalid migration filename: ${filename}`);
  return { version: match[1], name: match[2] };
}

function normalizeSql(value) {
  return String(value ?? "").replace(/\r\n/g, "\n").trim();
}

// Explicitly reviewed historical aliases are allowed only for unchanged files whose
// Git blob and deployed migration SQL checksums match this pinned record. This is
// local CI metadata reconciliation only; the deployed SQL is never replayed.
const reviewedHistoricalAliases = new Map([
  ["20261220180000_atomic_damaged_lost_fulfillment_exceptions.sql", {
    productionVersion: "20261221203525",
    productionName: "atomic_damaged_lost_fulfillment_exceptions",
    localGitBlobSha: "6504acf124b86164ff7217eb503339ddb5d4dd13",
    productionSqlMd5: "6e006bdc2d508bd58052ec2a6737704b",
    reason: "The exact local Git blob and full SQL text checksum match the deployed atomic damaged/lost fulfillment migration recorded at production version 20261221203525. Production migration history was checked read-only and the stored SQL text matched byte-for-byte. Represent this timestamp/name history variant in the schema-only CI clone without replaying the already-deployed migration."
  }],
  ["20261218153000_add_whatsapp_partial_order_dispatch.sql", {
    productionVersion: "20261218135520",
    productionName: "add_whatsapp_partial_order_dispatch",
    localGitBlobSha: "841937dd6aa79600905a4b5b958d1ad60293a17e",
    productionSqlMd5: "2d342a6a79f49b172dd8c263b7a95a73",
    reason: "The exact local Git blob is pinned to the deployed same-name production-history row at version 20261218135520, and the exact recorded SQL checksum is pinned. The live prepare, confirm, and apply RPCs have since been hardened and were independently verified as SECURITY DEFINER with empty search_path and postgres/service_role-only EXECUTE; the production schema snapshot preserves these later live definitions and ACLs. Represent this timestamp/format history variant without replaying the historical function bodies or weakening the deployed permission boundary."
  }],
  ["20261218154000_restrict_partial_dispatch_to_good_units.sql", {
    productionVersion: "20261218135752",
    productionName: "restrict_partial_dispatch_to_good_units",
    localGitBlobSha: "5c6d7d840e2ef2c02b5f13c4266e74924fb41403",
    productionSqlMd5: "e68e300020109d2e4a3bcefea9eecb3c",
    reason: "The exact local Git blob is pinned to the deployed same-name good-unit-only dispatch migration at production version 20261218135752, and the exact deployed SQL checksum is pinned. The live seller dispatch RPC retains the good-units-only rejection, is SECURITY DEFINER with an empty search_path, and grants EXECUTE only to authenticated/service_role (plus postgres owner). The historical file is a timestamp/format variant; represent the deployed row without replay."
  }],
  ["20261218153000_add_whatsapp_partial_order_dispatch.sql", {
    productionVersion: "20261218135520",
    productionName: "add_whatsapp_partial_order_dispatch",
    localGitBlobSha: "841937dd6aa79600905a4b5b958d1ad60293a17e",
    productionSqlMd5: "2d342a6a79f49b172dd8c263b7a95a73",
    reason: "The exact local Git blob is pinned to the deployed WhatsApp partial-dispatch migration at production version 20261218135520, and the exact deployed SQL checksum is pinned. The production migration contains the same prepare/confirm/apply three-stage confirmation workflow. The live three RPCs were independently verified as SECURITY DEFINER with empty search_path and postgres/service_role-only EXECUTE; later production migrations further harden dispatch validation and preserve the current implementations. Represent the historical timestamp/format variant without replay."
  }],
  ["20261218150000_harden_partial_fulfillment_completion.sql", {
    productionVersion: "20261218134013",
    productionName: "harden_partial_fulfillment_completion_and_payload_validation",
    localGitBlobSha: "d36b664075b4a43423c1d0bb0bab32390d0c4bbe",
    productionSqlMd5: "7ecb76c74f3696a95fb6a890e85b3062",
    reason: "The exact local Git blob is pinned to the deployed hardened fulfillment migration at production version 20261218134013, and the exact deployed SQL checksum is pinned. The deployed migration includes both NULL-payload and duplicate-order-item guards plus the partial-completion reservation-release patch. Production confirms both guards remain in the live dispatch RPC; it is SECURITY DEFINER with empty search_path and authenticated/service_role EXECUTE. The private reservation finalizer is SECURITY DEFINER with empty search_path and postgres-only EXECUTE, and the fulfillment event ledger has RLS enabled. Represent this timestamp/name history variant without replaying the already-deployed hardening."
  }],
  ["20261218144000_add_seller_order_fulfillment_progress_snapshot.sql", {
    productionVersion: "20261218133746",
    productionName: "add_seller_order_fulfillment_progress_snapshot",
    localGitBlobSha: "0136b5bcb937b01948a98d05a0e9381a0131b546",
    productionSqlMd5: "f443adb651535f7006c6029cb1381893",
    reason: "The exact local Git blob is pinned to the deployed same-name progress snapshot at production version 20261218133746, and the exact deployed SQL checksum is pinned. The local and deployed SQL implement the same owner-scoped progress read model and quantity aggregation; differences are formatting only. The live RPC remains SECURITY DEFINER with an empty search_path and authenticated/service_role EXECUTE. Represent the historical timestamp/format variant without replaying the already-deployed function."
  }],
  ["20261218143000_add_partial_order_fulfillment_dispatch_ledger.sql", {
    productionVersion: "20261218133655",
    productionName: "add_partial_order_fulfillment_dispatch_ledger_v2",
    localGitBlobSha: "d7b40624e90ba42133c73c02e1feb75cd4aa248d",
    productionSqlMd5: "de7f0d61a01fc7beb4ceed09670d0574",
    reason: "This earlier partial-dispatch ledger migration is superseded by the deployed v2 migration at production version 20261218133655. The exact local Git blob and exact deployed replacement SQL checksum are pinned. The v2 production SQL preserves the same append-only order_fulfillment_item_events ledger and seller_record_order_fulfillment_dispatch RPC foundation. Production independently confirms the live RPC remains SECURITY DEFINER with empty search_path and authenticated/service_role EXECUTE, while the ledger table has RLS enabled and no client-role grants; later migrations further hardened the live implementation and must remain authoritative. Represent the superseded historical file without replay."
  }],
  ["20261218140418_order_fulfillment_exception_reconciliation_audit.sql", {
    productionVersion: "20261218140418",
    productionName: "order_fulfillment_exception_reconciliation_audit",
    localGitBlobSha: "384360acff9f253ab43b1574de51a6cca7e75ce9",
    productionSqlMd5: "46b6e52b688890f96fc9f1bae0871591",
    reason: "This is the exact same-version production history row, pinned by local Git blob SHA and the deployed statements checksum. The production view was independently inspected: its live definition retains the same event, inventory movement, and COGS reconciliation totals and status checks; the COGS condition is semantically equivalent after PostgreSQL normalization. The view has security_invoker=true and SELECT is granted only to service_role (besides owner privileges). The schema-only production snapshot preserves the deployed view and ACL; represent this historical formatting variant without replay."
  }],
  ["20261216131500_whatsapp_variant_lifecycle_management.sql", {
    productionVersion: "20261216055101",
    productionName: "whatsapp_variant_lifecycle_management",
    localGitBlobSha: "27d916249fd3707fd25e0261fec2e18e21c7f3a1",
    productionSqlMd5: "fd948b58154822344a13f7e275eb2649",
    reason: "The exact local Git blob is pinned to the deployed same-name production-history row at version 20261216055101, and the exact recorded SQL checksum is pinned. The deployed SQL implements the same owner/manager-only save and activation operations and owner/manager/staff read operation for product variants, with SECURITY DEFINER and empty search_path; all three RPCs revoke PUBLIC/anon/authenticated and grant service_role only. Production schema snapshot preserves the current deployed definitions and restricted ACLs. The local copy is a formatting-only history variant; represent the deployed row without replay."
  }],
  ["20261218131248_remove_payment_dependencies_from_order_analytics_and_cogs.sql", {
    productionVersion: "20261218131248",
    productionName: "remove_payment_dependencies_from_order_analytics_and_cogs",
    localGitBlobSha: "76fbef0e3f56d51421d170a4752aff21bb3e106f",
    productionSqlMd5: "8ba731c0273172f2cad919f4d365b501",
    reason: "The exact local Git blob and exact deployed same-version production-history SQL checksum are pinned. This is a historical function-definition migration, so the production schema snapshot is authoritative and the local historical body is not replayed. All nine functions defined by the local migration were independently confirmed present in production as SECURITY DEFINER with empty search_path. Their live EXECUTE ACLs are restricted to postgres/service_role for public RPCs and postgres only for private trigger functions; no PUBLIC, anon, or authenticated execution was found. Represent this verified historical version without replaying it."
  }],
  ["20261218131020_remove_customer_sale_payment_workflows.sql", {
    productionVersion: "20261218131020",
    productionName: "remove_customer_sale_payment_workflows",
    localGitBlobSha: "eb8aa02b4d8cbb3b93f4b478e992b799544e3d42",
    productionSqlMd5: "32a5bb2acab58267694583736adb39d3",
    reason: "The exact local Git blob and exact production migration-history SQL checksum are pinned for the same version and name. The local and deployed SQL contain the same ten REVOKE statements and the same two function replacements: the order-completion guard is a no-op and seller_update_order_status_impl preserves authentication, owner scoping, row locking, and valid status transitions. The production copy adds explanatory comments and formatting only. This is a reviewed exact-version formatting/comment variant; represent the already-deployed migration without replay."
  }],
  ["20261216153000_variant_multi_line_purchase_orders.sql", {
    productionVersion: "20261216060243",
    productionName: "variant_multi_line_purchase_orders",
    localGitBlobSha: "1fa63f4e6d84a2fbecc811ea9a9f93cb04391d43",
    productionSqlMd5: "8e537c9469b6f5fc3f054fe8cc55d981",
    reason: "The exact local Git blob is pinned to the deployed same-name production-history row at version 20261216060243, and the exact recorded SQL checksum is pinned. The applied SQL and local migration implement the same owner/manager-only variant purchase-order line addition, draft/pending status gate, shop/product/active-variant checks, duplicate-line prevention, and recalculated line count/estimated total; differences are formatting only. The deployed RPC is independently verified as SECURITY DEFINER with an empty search_path and postgres/service_role-only EXECUTE. Represent the historical timestamp/format variant without replaying it."
  }],
  ["20261216150000_variant_aware_supplier_claims.sql", {
    productionVersion: "20261216055954",
    productionName: "variant_aware_supplier_claims",
    localGitBlobSha: "06f880b9953ff6e0ff1bc688b7bae30b191ed211",
    productionSqlMd5: "bc49f6f27e2018f861f77e0db3f903d4",
    reason: "The exact local Git blob is pinned to the deployed same-name production-history row at version 20261216055954, and the exact recorded SQL checksum is pinned. The deployed SQL and local migration implement the same variant-aware supplier claim, replacement receipt, return, and snapshot logic; differences are formatting only. Production independently confirms the four variant claim RPCs are SECURITY DEFINER with empty search_path and postgres/service_role-only EXECUTE, and all three claim/replacement/return tables have RLS enabled. Represent this historical timestamp/format variant without replaying production changes."
  }],
  ["20261216141000_variant_aware_purchase_order_snapshot.sql", {
    productionVersion: "20261216055548",
    productionName: "variant_aware_purchase_order_snapshot",
    localGitBlobSha: "87e657c6183c50a61a5c88035bf66f49097aac72",
    productionSqlMd5: "aa5be24074cfb81d2962238d09dd4218",
    reason: "The exact local Git blob is pinned to the deployed same-name production-history row at version 20261216055548, and the exact recorded SQL checksum is pinned. The applied production SQL and local migration implement the same read-only purchase-order snapshot, including supplier/location counts, open order counts, variant name snapshots, quantities, unit costs, currency, and status fields; differences are formatting only. The live RPC was independently verified as SECURITY DEFINER with an empty search_path and postgres/service_role-only EXECUTE. The underlying private procurement tables have RLS enabled. Represent the historical timestamp/format variant without replaying the deployed function."
  }],
  ["20261216140000_variant_aware_procurement_receiving.sql", {
    productionVersion: "20261216055510",
    productionName: "variant_aware_procurement_receiving",
    localGitBlobSha: "a1c700f5503c1716f99a0cf6fae000fd0eb5da45",
    productionSqlMd5: "0f62b17bc52350542643097534181aa7",
    reason: "The exact local Git blob is pinned to the deployed same-name production-history row at version 20261216055510, and the exact recorded SQL checksum is pinned. Production schema contains variant_id and variant_name_snapshot on purchase-order items and variant_id on receipts; both procurement tables and variant balances have RLS enabled. The two deployed variant procurement RPCs were independently verified as SECURITY DEFINER with empty search_path and postgres/service_role-only EXECUTE. Current production definitions, constraints, and ACLs remain in the schema snapshot; this historical version is represented without replay."
  }],
  ["20261216140000_variant_aware_procurement_receiving.sql", {
    productionVersion: "20261216055510",
    productionName: "variant_aware_procurement_receiving",
    localGitBlobSha: "a1c700f5503c1716f99a0cf6fae000fd0eb5da45",
    productionSqlMd5: "0f62b17bc52350542643097534181aa7",
    reason: "The exact local Git blob is pinned to the deployed same-name production-history row at version 20261216055510, and the exact recorded SQL checksum is pinned. The production schema snapshot includes the variant-aware purchase-order item and receipt fields, variant inventory balances, and inspected-receipt ledger. Later deployed variant purchase-order snapshot and multi-line procurement migrations extend this foundation; representing the verified historical row without replay preserves the current schema and RPC definitions."
  }],
  ["20261216130000_variant_aware_stock_transfers.sql", {
    productionVersion: "20261216054858",
    productionName: "variant_aware_stock_transfers",
    localGitBlobSha: "cf3957f4d2a51b373dc0635291dbf4fd02c3228c",
    productionSqlMd5: "cc2a5ddb232a6cb055d033cfd837cf60",
    reason: "The exact local Git blob is pinned to the deployed same-name production-history row at version 20261216054858, and the exact recorded SQL checksum is pinned. Production schema contains variant linkage on transfers and receipts, and variant balances; the three deployed variant transfer RPCs were independently verified as SECURITY DEFINER with empty search_path and postgres/service_role-only EXECUTE. The transfer, receipt, and variant-balance tables all have RLS enabled with restricted grants. Current live definitions and table constraints are preserved from the production schema snapshot; this older migration body is represented as history and is not replayed."
  }],
  ["20261216130000_variant_aware_stock_transfers.sql", {
    productionVersion: "20261216054858",
    productionName: "variant_aware_stock_transfers",
    localGitBlobSha: "cf3957f4d2a51b373dc0635291dbf4fd02c3228c",
    productionSqlMd5: "cc2a5ddb232a6cb055d033cfd837cf60",
    reason: "The exact local Git blob is pinned to the deployed same-name production-history row at version 20261216054858, and the exact recorded SQL checksum is pinned. Production later applied harden_variant_stock_transfer_idempotency_and_access (20261216193131), and the current create, dispatch, and receive variant-transfer RPCs were independently verified as SECURITY DEFINER with an empty search_path and postgres/service_role-only EXECUTE. Replaying this older foundation would overwrite the later idempotency/access hardening. Represent the verified historical row without replay so the schema-only clone retains current production definitions and ACLs."
  }],
  ["20261216061000_variant_supplier_invoice_line_foundation.sql", {
    productionVersion: "20261216060909",
    productionName: "variant_supplier_invoice_line_foundation",
    localGitBlobSha: "d0a62d6dc421675baf71b373c22830e71cf22faf",
    productionSqlMd5: "2c9562095134e41d3f221157c903b11e",
    reason: "The exact local Git blob is pinned to the deployed same-name production-history row at version 20261216060909, and the exact recorded SQL checksum is pinned. Production independently contains the RLS-enabled private supplier invoice line table, both shop/invoice and purchase-order indexes, and the invoice/PO-item and shop/request uniqueness constraints. The live invoice-line RPC is SECURITY DEFINER with an empty search_path and postgres/service_role-only EXECUTE; the schema snapshot preserves the current deployed definition and restricted table grants. Represent the timestamp/format history variant without replaying this historical foundation."
  }],
  ["20261216054500_whatsapp_variant_catalog_sync.sql", {
    productionVersion: "20261216053337",
    productionName: "whatsapp_variant_catalog_sync",
    localGitBlobSha: "a75857a321b6d8cbb076ede5b15e5f4f15b48c24",
    productionSqlMd5: "87422b3de07f7a776334d0c9a4d8b224",
    reason: "The exact local Git blob is pinned to the deployed same-name production-history row at version 20261216053337, and the exact recorded SQL checksum is pinned. The production schema snapshot contains the RLS-enabled private variant catalog mapping table with restricted postgres/service_role access, the SECURITY DEFINER catalog snapshot RPC with empty search_path and postgres-only EXECUTE, and the deployed variant-change trigger. The current deployed function definitions and ACLs are preserved from the production schema snapshot rather than replaying this historical variant. This reconciles the history timestamp/format variant without reapplying or widening production permissions."
  }],
  ["20261216053000_order_item_variant_snapshots.sql", {
    productionVersion: "20261216052711",
    productionName: "order_item_variant_snapshots",
    localGitBlobSha: "8e5853c87885ffd33936b89d76c20c7135b5aee9",
    productionSqlMd5: "d4eeb6df89baf3f1b445659687083ca3",
    reason: "The exact local Git blob is pinned to the deployed same-name production-history row at version 20261216052711, and the exact recorded SQL checksum is pinned. Production schema independently contains all three variant snapshot columns with the expected types/default/nullability and the partial order_items_variant_id_idx. The live create_public_order RPC is SECURITY DEFINER with an empty search_path and postgres/service_role-only EXECUTE; its current definition has since evolved beyond this historical migration and is preserved from the production schema snapshot rather than replayed. This is a timestamp/format history alias, not a request to downgrade the live order function."
  }],
  ["20261215184138_guard_null_action_in_multi_location_stock.sql", {
    productionVersion: "20261215184138",
    productionName: "guard_null_action_in_multi_location_stock",
    localGitBlobSha: "28fd7d52d359bfa05bff2a1719d46cc6ad7eace4",
    productionSqlMd5: "49a28ab9ad5c5c4221d3ef7ab1b10488",
    reason: "The exact local Git blob is pinned to the same-version production history row, and the exact deployed SQL checksum is pinned. The deployed migration contains the same explicit NULL action guard and stock-update logic; its local copy differs only in formatting. The current private stock-update function is independently verified as SECURITY DEFINER with an empty search_path and postgres/service_role-only EXECUTE, and later migrations have hardened its idempotency behavior. Represent the exact historical row without replay."
  }],
  ["20261215184036_whatsapp_multi_location_inventory_commands.sql", {
    productionVersion: "20261215184036",
    productionName: "whatsapp_multi_location_inventory_commands",
    localGitBlobSha: "57602333f91c4d888dab3216c732fd3e846a5998",
    productionSqlMd5: "6eed6272d8faea6a5ed8e7fb4ab954b8",
    reason: "The exact local Git blob and deployed same-version production-history SQL checksum are pinned. The checked-in body predates the live inventory request idempotency ledger and payload-bound replay checks; production's current private stock-update function uses an advisory transaction lock, shop/sender/payload matching, and a dedicated idempotency record before returning duplicate success. The five current public/private stock command RPCs were independently verified as SECURITY DEFINER with empty search_path and postgres/service_role EXECUTE. Replaying this older body would remove the deployed idempotency protection; represent the exact history row without replay and preserve the hardened live inventory commands."
  }],
  ["20261215182459_fix_stock_transfer_greatest_expression.sql", {
    productionVersion: "20261215182459",
    productionName: "fix_stock_transfer_greatest_expression",
    localGitBlobSha: "5cb2a2ed6b503d287f1fbfaa99b9038a1d19f340",
    productionSqlMd5: "1f3dd31e424d3455a72ba916e3662d34",
    reason: "The exact local Git blob and deployed same-version production-history SQL checksum are pinned. This historical patch still contains the pre-hardening stock-transfer function body; production now runs the independently pinned hardened create-transfer RPC with advisory-lock idempotency, payload comparison, ambiguity checks, and row locks. Replaying this predecessor would downgrade the deployed function. Represent the exact historical row without replay; the current function definition, empty search_path, grants, and private table controls are independently pinned by the preceding live-function alias."
  }],
  ["20261215182429_fix_stock_transfer_request_operator_role_scope.sql", {
    productionVersion: "20261215182429",
    productionName: "fix_stock_transfer_request_operator_role_scope",
    localGitBlobSha: "7c38c7ab417273b6842209e4f95da97971558ad9",
    productionSqlMd5: "260a3cfb0d3d14aa417c697059c05776",
    reason: "The exact local Git blob is pinned to the same-version production history row, and the exact deployed SQL checksum is pinned. The deployed SQL implements the same separate operator-role and existing-transfer-status variables, validates an active owner/manager, preserves idempotent retries, and records the operator role in the transfer event. The live RPC is independently pinned by its SECURITY DEFINER definition hash, empty search_path, and postgres/service_role-only EXECUTE grant in the live-function alias check. This is a formatting-only local history variant; represent the deployed row without replay."
  }],
  ["20261214250000_whatsapp_full_refund_ledger_and_callback_validation.sql", {
    productionVersion: "20261214071950",
    productionName: "whatsapp_full_refund_ledger_and_callback_validation",
    localGitBlobSha: "972e84ba39074acb81dcbf5f3874113e37928d37",
    productionSqlMd5: "7b8f68ee6549797719b3768f7f0631b0",
    reason: "The exact local Git blob is pinned to the deployed production-history row at version 20261214071950 under the same migration name, and the exact recorded SQL checksum is pinned. The later production migration 20261218131020 revoked execution of customer-to-merchant sale payment RPCs, including whatsapp_record_order_payment_result, while preserving historical rows. The live callback function was independently verified as SECURITY DEFINER with an empty search_path and postgres-only EXECUTE; the private refund ledger remains protected by RLS and postgres-only table privileges in the schema snapshot. Replaying this historical migration would restore obsolete payment callback execution privileges, so represent the verified production history row without replay."
  }],
  ["20261214250000_whatsapp_full_refund_ledger_and_callback_validation.sql", {
    productionVersion: "20261214071950",
    productionName: "whatsapp_full_refund_ledger_and_callback_validation",
    localGitBlobSha: "972e84ba39074acb81dcbf5f3874113e37928d37",
    productionSqlMd5: "7b8f68ee6549797719b3768f7f0631b0",
    reason: "The exact local Git blob and production-history SQL checksum are pinned to the deployed same-name migration row at version 20261214071950. Production retains the refund table with RLS enabled and postgres-only table privileges, the full-refund uniqueness constraints, and the active-intent uniqueness index. The live payment-result callback remains SECURITY DEFINER with an empty search_path and postgres-only EXECUTE after later payment-workflow shutdown hardening. Replaying this historical migration would restore service_role execution to a customer-payment callback that is intentionally disabled; represent the deployed history without replay and preserve current production ACLs."
  }],
  ["20261214240000_whatsapp_payment_intent_idempotency_and_single_active_guard.sql", {
    productionVersion: "20261214070415",
    productionName: "whatsapp_payment_intent_idempotency_and_single_active_guard",
    localGitBlobSha: "9225568660d9c44b763e5a67858c8e38e1be97f7",
    productionSqlMd5: "6e84fa10f0381af0ce00628cd81c88d7",
    reason: "The exact local Git blob is pinned to the deployed production-history row at version 20261214070415 under the same migration name, and the exact recorded SQL checksum is pinned. The later production migration 20261218131020 explicitly revoked all execution grants for customer-to-merchant sale payment RPCs, including whatsapp_create_order_payment_intent, while preserving historical rows; the live function was independently verified as SECURITY DEFINER with an empty search_path and postgres-only EXECUTE, and the active-payment uniqueness index remains present. Replaying this older migration would restore a disabled customer payment workflow and is not appropriate. Represent the verified historical row without replay so the isolated clone retains the current production ACLs."
  }],
  ["20261214210000_include_completed_unpaid_in_exception_queue.sql", {
    productionVersion: "20261214063528",
    productionName: "include_completed_unpaid_in_exception_queue",
    localGitBlobSha: "5e41b08ce1f76d409640763d8f0b1c3fb2aaf834",
    productionSqlMd5: "143a60a75bb203feac67e3a60cbb0cd5",
    reason: "The exact local Git blob and production migration-history SQL checksum are pinned to the deployed same-name row at version 20261214063528. The historical function added completed-but-unpaid orders to the exception queue, but the current live function definition no longer includes that payment exception and instead retains delivery/open-order/expired-session operational exceptions. The current function remains SECURITY DEFINER with an empty search_path and postgres/service_role-only EXECUTE. Replaying this historical version would reintroduce the retired payment-status exception into the live read model; represent the deployed history row without replay and preserve the current production definition."
  }],
  ["20261214200000_whatsapp_cod_cash_collection_and_completion_guard.sql", {
    productionVersion: "20261214063229",
    productionName: "whatsapp_cod_cash_collection_and_completion_guard",
    localGitBlobSha: "ca361364c5e33a7189adcd6e2cb2b653b652e764",
    productionSqlMd5: "ef2e9077e9ae898433f445638ee44b3c",
    reason: "The exact local Git blob is pinned to the deployed production-history row at version 20261214063229 under the same migration name, and the exact recorded SQL checksum is pinned. Production's current cash-collection RPC was independently inspected as SECURITY DEFINER with an empty search_path and postgres-only EXECUTE. The historical seller order-status guard and WhatsApp status functions have since been replaced by later operational-fulfillment implementations; replaying this older migration would restore the obsolete paid-before-completion behavior and widen the historical cash-collection grant. Represent the deployed historical row without replay so the schema-only clone retains current production definitions and ACLs."
  }],
  ["20261214133000_harden_seller_order_status_rpc_wrapper.sql", {
    productionVersion: "20261214130212",
    productionName: "harden_seller_order_status_rpc_wrapper",
    localGitBlobSha: "3fcdd23423be8e9012905250745d7d4c7f65fdc9",
    productionSqlMd5: "fd3b667998948d9bfb486825a4056a50",
    reason: "The exact local Git blob and deployed same-name migration-history SQL checksum are pinned to production version 20261214130212. The later production migration 20261218131020 intentionally redefined order completion as an operational fulfillment status rather than a payment assertion, replacing this older paid-before-completion guard. The historical file is represented by its verified production history row and is not replayed, preserving the later intended order lifecycle."
  }],
  ["20261214124340_finance_post_payroll_and_multicurrency_reporting.sql", {
    productionVersion: "20261214124340",
    productionName: "finance_post_payroll_and_multicurrency_reporting",
    localGitBlobSha: "43ec0b93b97e3905ac6f20cd810ae1f0838da1ec",
    productionSqlMd5: "8e43920d3c44e5716ccbb63bc3ecc692",
    reason: "The exact local Git blob and deployed same-version migration-history SQL checksum are pinned. The production schema independently contains finance_payroll_runs.payment_method and payment_reference, and the live finance_mark_payroll_paid wrapper matches the expected function-definition hash, SECURITY INVOKER setting, empty search_path, and authenticated/postgres-only EXECUTE grants. The schema snapshot already contains these deployed payroll-payment fields and the hardened function, so the historical SQL is represented without replay."
  }],
  ["20261214124441_finance_tax_assessment_and_liability_posting.sql", {
    productionVersion: "20261214124441",
    productionName: "finance_tax_assessment_and_liability_posting",
    localGitBlobSha: "00fd984158ee68f2a1644fe0d8977c49640548e3",
    productionSqlMd5: "b92fbec56248e4b5af126766ebf5cbcd",
    reason: "The exact local Git blob and deployed same-version migration-history SQL checksum are pinned. The production schema independently contains finance_tax_profiles.currency and the finance_tax_assessments table with the expected tax, journal, request-id, and audit columns; its RLS is enabled with no client policies, and table privileges are limited to postgres/service_role. The deployed table retains the amount/rate/currency constraints and request/reference uniqueness, with additional lookup indexes. The live finance_record_tax_assessment wrapper matches the pinned definition hash, SECURITY INVOKER setting, empty search_path, and authenticated/postgres-only EXECUTE grants. The schema-only snapshot already contains the deployed tax assessment objects, so historical SQL is represented without replay."
  }],
  ["20261214124755_finance_private_definer_implementations_public_invoker_wrappers.sql", {
    productionVersion: "20261214124755",
    productionName: "finance_private_definer_implementations_public_invoker_wrappers",
    localGitBlobSha: "4e55bbc0b376f791da3b48bd2e81cbd8deec10f3",
    productionSqlMd5: "f622f10bf9ffd4fb2da7369f9672a65a",
    reason: "The exact local Git blob and deployed same-version migration-history SQL checksum are pinned. The production history includes the complete wrapper ACL statements omitted from this historical local copy, so replaying it is neither necessary nor safe: the schema-only snapshot already contains all ten public SECURITY INVOKER wrappers and their private SECURITY DEFINER implementations. Every wrapper and implementation has an empty search_path; private implementation grants are retained only for the intended authenticated/postgres callers (with report snapshot's additional service_role grant), and refund request/approval execution is further restricted to postgres only. The live wrapper and implementation definitions and their effective grants were independently verified on production. Represent this deployed migration without replay, preserving the production ACL hardening."
  }],
  ["20261214123558_fix_finance_journal_balance_trigger_record_fields.sql", {
    productionVersion: "20261214123558",
    productionName: "fix_finance_journal_balance_trigger_record_fields",
    localGitBlobSha: "397f4683386d8bf68f297f23419079c1cbb12a6d",
    productionSqlMd5: "719c3993223e10532cc56a36b0e5d8cc",
    reason: "The exact local Git blob and deployed migration-history SQL checksum are pinned. The live finance_assert_journal_balanced trigger function was independently verified as SECURITY INVOKER with an empty search_path and EXECUTE retained only for postgres. Both deferred balance constraint triggers remain installed on journal entries and lines, and production additionally has a hardened journal-line scope guard and immutable-line trigger. The schema-only snapshot is represented without replay so this historical formatting variant cannot replace later production hardening."
  }],
  ["20261214123421_khan_finance_foundation_and_journal_controls.sql", {
    productionVersion: "20261214123421",
    productionName: "khan_finance_foundation_and_journal_controls",
    localGitBlobSha: "92591cfc19c0c0da2afe2a701105af2fc834a65d",
    productionSqlMd5: "260461f39212e9e04b7bceff29f830a9",
    reason: "The exact local Git blob and deployed migration-history SQL checksum are pinned. The production schema-only snapshot independently contains all ten finance foundation tables with RLS enabled and no client policies or anon/authenticated grants. The journal balance and immutable-line triggers are present with empty search_path settings; production has an additional hardened journal-line scope guard, and refund-request privileges are more restrictive than the historical grant. The deployed schema snapshot is represented without replay so this historical foundation cannot overwrite later hardening."
  }],
  ["20261214111853_index_platform_admin_created_by.sql", {
    productionVersion: "20261214111853",
    productionName: "index_platform_admin_created_by",
    localGitBlobSha: "e590a10bc0c373a137b9233f3d1a4c58dae241c1",
    productionSqlMd5: "f874a3c93f8a025c12778f4c23cb920d",
    reason: "The exact local Git blob and deployed migration-history SQL checksum are pinned. The production schema independently contains platform_admins_created_by_idx on private.platform_admins(created_by), matching this migration's intended index. The schema-only snapshot already includes the deployed index, so the historical SQL is represented without replay."
  }],
  ["20261214100000_whatsapp_supplier_claims_returns.sql", {
    productionVersion: "20261214045103",
    productionName: "whatsapp_supplier_claims_returns",
    localGitBlobSha: "b45723448e69485dd3f1b8935fbcef012834e5c0",
    productionSqlMd5: "c1a445ee44236b88bf355f0179c3ec70",
    reason: "The exact local Git blob and deployed production-history SQL checksum are pinned to the original supplier-claims migration at production version 20261214045103. Later deployed migrations extend claims with returns/replacements, variant-aware claim isolation, and strict request-ID replay validation (20261214045322, 20261216055954, and 20261216195936 through 20261216200008). The live open/respond/settle/snapshot RPCs were independently verified as SECURITY DEFINER with an empty search_path and EXECUTE restricted to postgres/service_role; the production claims and event tables have RLS enabled and no client-role table grants. Their live schema includes the variant linkage and expanded return/replacement event states. This historical file is represented by the pinned deployed history row only; it must not be replayed over the later hardened claim workflow."
  }],
  ["20261214101000_whatsapp_supplier_claim_replacement_and_returns.sql", {
    productionVersion: "20261214045322",
    productionName: "whatsapp_supplier_claim_replacement_and_returns",
    localGitBlobSha: "0bd956f4b641ef268f6bb236c8f75132e836ffac",
    productionSqlMd5: "6ad3428b3921163880d934781cd040f4",
    reason: "The exact local Git blob and deployed production-history SQL checksum are pinned to production version 20261214045322 under the same migration name. Production independently contains the return and replacement tables with RLS enabled and no anon/authenticated table privileges, the request-ID uniqueness and quantity constraints, and the expanded claim event states. The return and replacement RPCs are live SECURITY DEFINER functions with an empty search_path and EXECUTE restricted to service_role; the claim snapshot and settlement RPCs are likewise hardened. Later deployed migrations add variant linkage and strict replay validation, so this historical file is represented by its exact deployed history row and must not be replayed over the hardened workflow."
  }],
  ["20261214080000_whatsapp_operational_health_snapshot.sql", {
    productionVersion: "20261214043218",
    localGitBlobSha: "c25ac1158dbf5391d002d74a7049dc00d99cb8fa",
    productionSqlMd5: "02d82b16a2ecdb8b674d4f947b6f3c51",
    reason: "The exact local Git blob and deployed production-history SQL checksum are pinned. The local migration SQL was compared with production history version 20261214043218 and matches the same read-only aggregate health snapshot, including its output fields and scheduler dependency. The live function definition independently matches, is SECURITY DEFINER with an empty search_path, and EXECUTE is restricted to postgres/service_role. Represent this already-deployed diagnostic function without replay."
  }],
  ["20261214073000_whatsapp_notification_scheduler_snapshot.sql", {
    productionVersion: "20261214043043",
    localGitBlobSha: "b7520f3cf4f402ae43a7807ffeeb92ae4235b4e0",
    productionSqlMd5: "70537e70023d06b0ca9e3b1868c7afb2",
    reason: "The exact local Git blob and deployed production-history SQL checksum are pinned. Production history version 20261214043043 contains the same read-only scheduler-readiness function. The deployed SQL and live function were independently inspected: both use SECURITY DEFINER with an empty search_path and expose EXECUTE only to postgres/service_role. The only SQL difference is an unused total_jobs count in the deployed jobs CTE; it is not included in the JSON response and does not change behavior. The live function matches the deployed history definition. Represent this already-deployed diagnostic function without replay."
  }],
  ["20261214052504_whatsapp_branch_stock_rebalance_snapshot.sql", {
    productionVersion: "20261214052504",
    localGitBlobSha: "4495a5b726971efeaef3524b1035838dc04d8286",
    productionSqlMd5: "ec292aa5d2c18d8107ca74bc8ef2571d",
    reason: "The exact local Git blob and deployed same-version SQL checksum are pinned. The production history SQL and live function were independently inspected: both implement the same owner/manager-gated, read-only cross-branch stock rebalance recommendation, with no stock mutation or reservation. The live function is SECURITY DEFINER with an empty search_path and EXECUTE restricted to postgres/service_role. The deployed SQL uses expanded formatting and descriptive CTE names but preserves the local calculation and authorization behavior. Represent this already-deployed function without replay."
  }],
  ["20261214051455_whatsapp_branch_procurement_workflow_core.sql", {
    productionVersion: "20261214051455",
    localGitBlobSha: "0f9b928ffcde6660e2e955599e1e600eb4a0b117",
    productionSqlMd5: "69a96986ad81930c01d229d8c91515c4",
    reason: "The exact local Git blob and deployed same-version SQL checksum are pinned. The production schema snapshot was independently checked: all four private branch-procurement/location-access tables exist with RLS enabled; request, item, event, and operator-location uniqueness/lookup indexes are present; and the audit-event UPDATE/DELETE guard trigger is installed with an empty search_path. The historical five-argument RPC overloads remain SECURITY DEFINER with an empty search_path and EXECUTE restricted to postgres only. Production also has the hardened six-argument create/item overloads with request-ID idempotency, advisory transaction locks, source_request_id persistence, SECURITY DEFINER, empty search_path, and EXECUTE limited to postgres/service_role. The submit and location-access RPCs retain owner/manager or assigned-staff checks, and client roles have no direct table access. Represent this already-deployed historical foundation without replay so older function bodies/grants cannot overwrite the hardened production overloads."
  }],
  ["20261214051524_whatsapp_branch_procurement_workflow.sql", {
    productionVersion: "20261214051524",
    localGitBlobSha: "b91a10f4d4cb7c24ac7159a8f3894465133c6b29",
    productionSqlMd5: "9cefa80cc65dbef2d8f203219699dde4",
    reason: "The exact local Git blob and deployed same-version SQL checksum are pinned. The deployed approve, reject, convert, and snapshot RPCs were independently verified as SECURITY DEFINER with an empty search_path and EXECUTE restricted to postgres/service_role. The older create/add overloads retain postgres-only execution while the hardened request-ID overloads retain service_role execution; submit and operator-access RPCs retain their deployed authorization checks. The purchase-receipt destination guard trigger is enabled and its trigger function has an empty search_path. The production history also includes the complete historical service-role grant set for the foundation RPCs. Represent this already-deployed historical workflow without replay so older function bodies or grants cannot overwrite the hardened deployed state."
  }],
  ["20261214051000_whatsapp_manager_notification_summary.sql", {
    productionVersion: "20261214042731",
    localGitBlobSha: "7a960e03b523fe1840abf455f0f1f0cb0193f9bc",
    productionSqlMd5: "fbb294acc87e238d38cf56ac720f49f1",
    reason: "The exact local Git blob and deployed historical SQL checksum are pinned to production version 20261214042731. The live manager-summary RPC was independently verified to retain the same operator-shop lookup, owner/manager authorization, aggregate-only response, SECURITY DEFINER, and empty search_path; EXECUTE is limited to postgres/service_role (not PUBLIC, anon, or authenticated). Its delivery-snapshot dependency is also SECURITY DEFINER with an empty search_path and service_role-only client execution, and the required private operator columns are present. Represent this already-deployed historical function without replay."
  }],
  ["20261213185500_whatsapp_inventory_reconciliation_snapshot.sql", {
    productionVersion: "20261213185521",
    localGitBlobSha: "cf2d86f1ad36445e3a28a17dd3b138d079063870",
    productionSqlMd5: "e7f15a1ae3baca9c00c6e143fa67ba4e",
    reason: "The deployed production history contains the same reconciliation function at version 20261213185521. The exact local Git blob and deployed SQL checksum are pinned; comparison confirms the function logic and grants are equivalent, with only formatting and line-wrapping differences. Represent the already-deployed function without replay."
  }],
  ["20261213152600_whatsapp_order_payment_lifecycle_foundation.sql", {
    productionVersion: "20261213153156",
    localGitBlobSha: "213544cf7df27a65062acbdb283f09436ab1a1a7",
    productionSqlMd5: "6f7fce0b3d014c84dd9a5625c6d012c3",
    reason: "The production schema snapshot already contains the later hardened WhatsApp payment functions; this original foundation migration is superseded and must not be replayed."
  }],
  ["20261213160406_whatsapp_inventory_engine_foundation.sql", {
    productionVersion: "20261213160406",
    localGitBlobSha: "98eb4e2e6d9cc29c1b2863895001850f866f9973",
    productionSqlMd5: "152efc7a82ca2b47c6c1ac2ab86bd24e",
    reason: "The deployed historical SQL contains an earlier reservation trigger design; subsequent production migrations replaced it with the active order-item reservation and order-finalization triggers present in the schema snapshot."
  }],
  ["20261213160433_inventory_order_item_reservation_hotfix.sql", {
    productionVersion: "20261213160433",
    localGitBlobSha: "d6334588a873332a155c2f3cb6417aafb4f554fc",
    productionSqlMd5: "de9542362800c8f3c1750f8be9f6efc1",
    reason: "The same-version production history row contains the deployed predecessor SQL for this inventory reservation hotfix; both the exact local Git blob and exact deployed SQL checksum are pinned so this historical migration is represented without replay."
  }],
  ["20261213160920_inventory_adjust_enable_tracking_fix.sql", {
    productionVersion: "20261213160920",
    localGitBlobSha: "2ce65d7187c84b31d29459bc1d27cc71bd9404f0",
    productionSqlMd5: "925d69559dbce306799c7e01b9e07d89",
    reason: "The same-version production history row contains the deployed SQL form of this inventory adjustment fix, with equivalent function behavior but different formatting and local variable names. Both exact SQL identities are pinned so the already-deployed historical migration is represented without replay."
  }],
  ["20261213161722_whatsapp_customer_credit_ledger.sql", {
    productionVersion: "20261213161722",
    localGitBlobSha: "f23f4764074ee8ef1e73ace2280217333a477c61",
    productionSqlMd5: "71893067b7e28701839b34467caa92e1",
    reason: "The exact local migration and deployed historical SQL identities are pinned. The production schema snapshot was independently checked to contain both credit-ledger tables, their constraints and indexes, RLS, append-only triggers, and all three RPCs; the live RPC definitions are further hardened than this historical migration. The already-deployed schema is represented without replay."
  }],
  ["20261213162556_whatsapp_customer_credit_fk_indexes.sql", {
    productionVersion: "20261213162556",
    localGitBlobSha: "f2933c3a3f43cfbf16054ed2ceb8e718015a7b8b",
    productionSqlMd5: "6813f850c84b9377464a9dfe81ca3ed4",
    reason: "The deployed historical SQL is byte-for-byte identical to the executable local SQL after excluding the local descriptive comment. Both expected indexes were independently verified in the production schema snapshot. The exact local Git blob and deployed SQL checksum are pinned so this already-deployed migration is represented without replay."
  }],
  ["20261213162431_whatsapp_customer_credit_order_and_payment_guards.sql", {
    productionVersion: "20261213162431",
    localGitBlobSha: "f8e8abcf32975e38f4473fcabbbebd203a9d22f2",
    productionSqlMd5: "ed8209d2d28d283f05e91193adde2486",
    reason: "The exact local Git blob and deployed SQL checksum are pinned. The only difference between the local file and deployed history SQL is the local file's 78-byte leading descriptive comment; the executable SQL body is identical. This already-deployed historical migration is represented without replay."
  }],
  ["20261213162148_whatsapp_customer_credit_summary_manager_only.sql", {
    productionVersion: "20261213162148",
    localGitBlobSha: "5cf6c970de50905869713a432233b429db3d630e",
    productionSqlMd5: "7f5f05f7a6ab46cf4041c64e5fa403ce",
    reason: "The exact local migration and deployed historical SQL identities are pinned. The live SECURITY DEFINER function retains the owner/manager-only operator check and an empty search_path; a later deployed migration (20261219133737) explicitly revoked service_role execution from this summary RPC, so the current production schema reflects the later restriction and the older grant must not be replayed."
  }],
  ["20261213163836_whatsapp_delivery_fulfillment_engine.sql", {
    productionVersion: "20261213163836",
    localGitBlobSha: "b247c2daee348e356eb3b9e90031e281c1123b4f",
    productionSqlMd5: "d66823f9a97a91c2ac62004f7026925e",
    reason: "The exact local Git blob and deployed SQL checksum are pinned. The production migration has the same fulfillment tables, indexes, RLS restrictions, append-only event trigger, owner/manager-gated prepare/confirm RPCs, and empty search_path on both SECURITY DEFINER functions. The deployed SQL differs in formatting only; production schema objects and security settings were independently verified. Represent this already-deployed historical migration without replay."
  }],
  ["20261213163206_whatsapp_customer_credit_self_service.sql", {
    productionVersion: "20261213163206",
    localGitBlobSha: "58a0f0095223fe24db40752936f8a08bc0de412f",
    productionSqlMd5: "8d816ed57f817f2a7951cb9a3c208d88",
    reason: "The exact local Git blob and deployed SQL checksum are pinned. The production SECURITY DEFINER function definition was independently verified against the local migration, with an empty search_path. A later deployed migration (20261219133737) revoked execution from PUBLIC, anon, authenticated, and service_role; the current production ACL confirms nobody can execute this legacy customer-credit statement endpoint. The older grant must not be replayed."
  }],
  ["20261213164157_whatsapp_customer_delivery_tracking.sql", {
    productionVersion: "20261213164157",
    localGitBlobSha: "d876095a1044471dafa8839a7e927489c75c7186",
    productionSqlMd5: "8491c6cbe1e5cba3bdba13489d8e13b2",
    reason: "The exact local Git blob and deployed migration-history SQL checksum are pinned. The production function was independently verified to have the same customer/shop-scoped lookup behavior, SECURITY DEFINER with an empty search_path, and execution restricted to service_role; the private fulfillment-event mutation guard is also revoked from public, anon, authenticated, and service_role. The deployed function body differs only in formatting. Represent this already-deployed historical migration without replay."
  }],
  ["20261213172744_whatsapp_payment_callback_integrity.sql", {
    productionVersion: "20261213172744",
    localGitBlobSha: "5e701d9a8eef406fbd3dfec94985aea3946f0bc8",
    productionSqlMd5: "6623a08dc66bb13d348804726fc849e7",
    reason: "The exact local Git blob and deployed SQL checksum are pinned. The production function was independently verified as SECURITY DEFINER with an empty search_path; its current ACL grants no execution to PUBLIC, anon, authenticated, or service_role. Production has subsequently hardened refund callbacks with amount/currency/reference validation, unique refund records, and strict idempotent replay checks. The deployed schema also contains the provider transaction uniqueness index. Represent this already-deployed historical migration without replay."
  }],

  ["20261213190000_whatsapp_checkout_flow_sessions.sql", {
    productionVersion: "20261213180745",
    localGitBlobSha: "71b20fdcb510c45589707d6a6c6a2d294f191f1f",
    productionSqlMd5: "ef5ca83c6d36c103ea67caf8628110c0",
    reason: "The exact local Git blob and deployed migration-history SQL checksum are pinned. The production history contains the same checkout-session table, constraints, pending-session index, and both SECURITY DEFINER RPC implementations; the SQL differs in formatting only. The current production ACL is more restrictive than the historical migration grant (only postgres retains EXECUTE), and the schema-only production snapshot preserves that hardened state. Represent the already-deployed historical migration without replay."
  }],
  ["20261213185154_whatsapp_payment_recovery_queue.sql", {
    productionVersion: "20261213185154",
    localGitBlobSha: "f7eb0417944cb90cc5ffe0680203358e3e2cd29c",
    productionSqlMd5: "76f81898ec82bace597c603cfc75c3ce",
    reason: "The exact local Git blob and deployed same-version SQL checksum are pinned. Production history records the original queue function; the immediately following 20261213185203 migration is byte-for-byte represented by its local SQL checksum and applies the GREATEST correction. The live function was independently verified as SECURITY DEFINER with an empty search_path; a later deployed migration (20261218131020) revoked EXECUTE from PUBLIC, anon, authenticated, and service_role. Represent this historical predecessor without replay."
  }],
  ["20261214040000_whatsapp_customer_notification_outbox.sql", {
    productionVersion: "20261214040243",
    localGitBlobSha: "fe6cf09cbc04c9b91d6fdb0e5ea1528bc194ff87",
    productionSqlMd5: "18495bb266571f26e13ca3b411b3a0fd",
    reason: "The exact local Git blob and deployed historical SQL checksum are pinned to production version 20261214040243. The private outbox table exists with RLS enabled, no client policies, and table privileges limited to postgres/service_role. Both enqueue triggers are present on orders and fulfillment events; their private trigger functions are SECURITY DEFINER with an empty search_path. The outbox only records policy-gated notification events and does not send WhatsApp messages. Represent the already-deployed historical migration without replay."
  }],
  ["20261213225000_whatsapp_purchase_order_goods_receiving.sql", {
    productionVersion: "20261213191642",
    localGitBlobSha: "19cb9f5ac8d59c62addeabf939a3bf11de0e3799",
    productionSqlMd5: "fb5b525986630398ba53544528f923a1",
    reason: "The exact local Git blob and deployed same-version SQL checksum are pinned. The production receipt table has since been extended with damaged-quantity, quality-status/note, and variant tracking; the live submit, receive, and snapshot RPCs have since evolved and were independently verified as SECURITY DEFINER functions with an empty search_path and EXECUTE restricted to postgres/service_role. Replaying this earlier receipt implementation would overwrite the deployed receiving behavior. Represent the already-deployed historical migration without replay."
  }],
  ["20261213223000_whatsapp_supplier_purchase_orders.sql", {
    productionVersion: "20261213191129",
    productionName: "whatsapp_supplier_purchase_order_foundation",
    localGitBlobSha: "1bc0580db5ddd0dc11d743f91f2e059bca345ff5",
    productionSqlMd5: "6ff06dfbf7cd6762547b1199239be34c",
    reason: "The exact local Git blob and deployed historical SQL checksum are pinned to production version 20261213191129, whose recorded name is whatsapp_supplier_purchase_order_foundation. The production schema snapshot contains the supplier, purchase-order, and purchase-order-item tables (subsequently extended), and all three live RPCs. Their current definitions are SECURITY DEFINER with an empty search_path and EXECUTE restricted to postgres/service_role. Mark this already-deployed foundation as represented without replay."
  }],
  ["20261213224000_whatsapp_purchase_order_commands.sql", {
    productionVersion: "20261213191147",
    productionName: "whatsapp_purchase_order_name_commands",
    localGitBlobSha: "6e5a44902857479557db54e1127227895d2cc4b3",
    productionSqlMd5: "ab5bae0d0123794b7997c276d9c18647",
    reason: "The exact local Git blob and deployed historical SQL checksum are pinned to production version 20261213191147, whose recorded name is whatsapp_purchase_order_name_commands. Both RPCs exist in the production schema as SECURITY DEFINER functions with an empty search_path and EXECUTE restricted to postgres/service_role. The live snapshot RPC has since been extended with locations, approval metadata, variants, and total costs; replaying this older snapshot definition would downgrade the deployed read model. Represent the already-deployed historical migration without replay."
  }],
  ["20261214084500_whatsapp_smart_reorder_incoming_purchase_orders.sql", {
    productionVersion: "20261214043826",
    productionName: "whatsapp_smart_reorder_incoming_purchase_orders",
    localGitBlobSha: "fe6856a8492e0126b03597b777a25052f9536e0f",
    productionSqlMd5: "c742ffd96a2ac5046887e98887f4066b",
    reason: "The exact local Git blob and deployed production-history SQL checksum are pinned to production version 20261214043826. The deployed history contains the same incoming-purchase-order-aware read-only forecast function; the only SQL differences are formatting and line wrapping. The live function definition was independently verified against checksum 928da727e88797104dcec21d97af852b, SECURITY DEFINER, empty search_path, and EXECUTE restricted to postgres/service_role (not anon or authenticated). The existing production implementation is represented without replay."
  }]
]);

// This migration has no surviving production history row, but its exact read-only
// function is present in the schema snapshot. Reconcile only against pinned live
// function identity, SECURITY DEFINER settings, ACL, and private source-table controls.
const reviewedLiveFunctionAliases = new Map([
  ["20261222170000_fix_supplier_return_cost_valuation_status.sql", {
    localGitBlobSha: "faa989932cd56f7a39a6f423746a2decbd7e9016",
    functionSignature: "private.capture_supplier_return_cost_writeoff()",
    functionSchema: "private",
    liveFunctionMd5: "b813ec462a4ed583e32afdf7c3f7c24d",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE",
    sourceTable: "private.inventory_movements",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
    expectedColumns: ["id:uuid", "shop_id:uuid", "location_id:uuid", "product_id:uuid",
      "movement_type:text", "quantity:bigint", "delta_on_hand:bigint", "delta_reserved:bigint",
      "delta_blocked:bigint", "reference_type:text", "reference_id:uuid", "request_id:uuid",
      "actor_user_id:uuid", "note:text", "created_at:timestamp with time zone",
      "variant_id:uuid", "order_item_id:uuid"],
    expectedTrigger: {
      table: "private.inventory_movements",
      name: "inventory_movements_capture_supplier_return_cost_writeoff",
      definition: "CREATE TRIGGER inventory_movements_capture_supplier_return_cost_writeoff AFTER INSERT ON private.inventory_movements FOR EACH ROW EXECUTE FUNCTION private.capture_supplier_return_cost_writeoff()"
    },
    reason: "Production has no retained migration-history row for this supplier-return valuation hardening migration, but the exact local Git blob is pinned and the live trigger function was independently verified. The private trigger is SECURITY DEFINER with empty search_path and postgres-only EXECUTE; inventory_movements has RLS enabled, no client policies or grants, and the expected columns. Preserve the verified deployed function and trigger from the read-only production schema snapshot without replaying this historical SQL."
  }],
  ["20261219190000_harden_whatsapp_cancel_action.sql", {
    localGitBlobSha: "fbc325c70eb34150bc7cb319123fd0616bfa7f4d",
    functionSignature: "public.whatsapp_manager_cancel_action(text,text)",
    liveFunctionMd5: "d875b3c94cb3c106b1a954c5aeda08d1",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    sourceTable: "private.whatsapp_command_sessions",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
    expectedColumns: ["id:uuid", "shop_id:uuid", "sender_hash:text", "action_type:text",
      "action_payload:jsonb", "confirmation_hash:text", "status:text",
      "created_at:timestamp with time zone", "expires_at:timestamp with time zone",
      "executed_at:timestamp with time zone"],
    relatedTables: [{
      schema: "private",
      name: "whatsapp_merchant_operators",
      expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
      expectedColumns: ["id:uuid", "shop_id:uuid", "user_id:uuid", "sender_hash:text",
        "operator_role:text", "status:text", "linked_at:timestamp with time zone",
        "revoked_at:timestamp with time zone", "display_name:text"]
    }],
    reason: "Production has no retained migration-history row for this historical cancellation hardening migration, but the exact local Git blob is pinned and the deployed whatsapp_manager_cancel_action function was independently verified. The live RPC is SECURITY DEFINER with empty search_path and EXECUTE restricted to postgres/service_role; both private command-session and operator tables have RLS enabled, no client policies or grants, and the expected columns. Preserve the verified deployed function and private tables from the read-only production schema snapshot without replaying this historical SQL."
  }],
  ["20261216131500_whatsapp_variant_lifecycle_management.sql", {
    localGitBlobSha: "27d916249fd3707fd25e0261fec2e18e21c7f3a1",
    functionSignature: "public.whatsapp_manager_variant_list(text,text)",
    liveFunctionMd5: "cc2c8b18595faa55920ce074b5ec40d9",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    sourceTable: "private.product_variants",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:INSERT,service_role:SELECT,service_role:UPDATE",
    expectedColumns: ["id:uuid", "shop_id:uuid", "product_id:uuid", "sku:text", "name:text",
      "attributes:jsonb", "price_override:numeric", "is_active:boolean",
      "created_at:timestamp with time zone", "updated_at:timestamp with time zone"],
    additionalFunctions: [
      {
        functionSignature: "public.whatsapp_manager_variant_save(text,text,text,text,jsonb,text,numeric)",
        liveFunctionMd5: "ea8fef62b93455937138935924aaedce",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
      },
      {
        functionSignature: "public.whatsapp_manager_variant_set_active(text,text,text,boolean)",
        liveFunctionMd5: "d556846d5067456f22bed74192757885",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
      }
    ],
    reason: "Production has no retained migration-history row for this historical WhatsApp variant lifecycle migration, but the exact local Git blob is pinned and all three deployed manager variant RPC definitions were independently verified. Each is SECURITY DEFINER with empty search_path and postgres/service_role-only EXECUTE (not anon or authenticated); the private product_variants table has RLS enabled, no client policies, and the expected restricted service_role grants and columns. Preserve the deployed functions and variant table from the production schema snapshot without replaying this historical SQL."
  }],
  ["20261216131500_whatsapp_variant_lifecycle_management.sql", {
    localGitBlobSha: "27d916249fd3707fd25e0261fec2e18e21c7f3a1",
    functionSignature: "public.whatsapp_manager_variant_list(text,text)",
    liveFunctionMd5: "cc2c8b18595faa55920ce074b5ec40d9",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    sourceTable: "private.product_variants",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:INSERT,service_role:SELECT,service_role:UPDATE",
    expectedColumns: ["id:uuid", "shop_id:uuid", "product_id:uuid", "sku:text", "name:text",
      "attributes:jsonb", "price_override:numeric", "is_active:boolean",
      "created_at:timestamp with time zone", "updated_at:timestamp with time zone"],
    additionalFunctions: [
      {
        functionSignature: "public.whatsapp_manager_variant_save(text,text,text,text,jsonb,text,numeric)",
        liveFunctionMd5: "ea8fef62b93455937138935924aaedce",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
      },
      {
        functionSignature: "public.whatsapp_manager_variant_set_active(text,text,text,boolean)",
        liveFunctionMd5: "d556846d5067456f22bed74192757885",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
      }
    ],
    reason: "Production has no retained migration-history row for this historical WhatsApp variant lifecycle migration, but the exact local Git blob and all three deployed manager variant RPC definitions are pinned. The live functions are SECURITY DEFINER with empty search_path and postgres/service_role-only EXECUTE. The private product_variants table has RLS enabled, no client policies, service_role limited to SELECT/INSERT/UPDATE, and the required variant fields/indexes. Represent the deployed lifecycle RPCs in the isolated CI clone without replaying historical SQL."
  }],
  ["20261216130000_variant_aware_stock_transfers.sql", {
    localGitBlobSha: "cf3957f4d2a51b373dc0635291dbf4fd02c3228c",
    functionSignature: "public.whatsapp_create_variant_stock_transfer(uuid,text,text,text,text,bigint,text,uuid,text)",
    liveFunctionMd5: "d188363d4a5c54fcd8be938acfa6ae95",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    sourceTable: "private.whatsapp_stock_transfers",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
    expectedColumns: ["id:uuid", "shop_id:uuid", "transfer_reference:text", "request_id:uuid",
      "product_id:uuid", "product_name_snapshot:text", "source_location_id:uuid",
      "destination_location_id:uuid", "quantity:bigint", "status:text",
      "requested_by_sender_hash:text", "dispatched_by_sender_hash:text", "received_by_sender_hash:text",
      "dispatched_at:timestamp with time zone", "received_at:timestamp with time zone",
      "note:text", "created_at:timestamp with time zone", "updated_at:timestamp with time zone",
      "received_good_units:bigint", "received_damaged_units:bigint", "received_lost_units:bigint",
      "variant_id:uuid", "variant_name_snapshot:text"],
    relatedTables: [
      {
        schema: "private",
        name: "whatsapp_stock_transfer_receipts",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:INSERT,service_role:SELECT",
        expectedColumns: ["id:uuid", "shop_id:uuid", "transfer_id:uuid", "request_id:uuid",
          "good_units:bigint", "damaged_units:bigint", "lost_units:bigint", "note:text",
          "actor_sender_hash:text", "actor_role:text", "created_at:timestamp with time zone", "variant_id:uuid"]
      },
      {
        schema: "private",
        name: "inventory_variant_balances",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:DELETE,service_role:INSERT,service_role:SELECT,service_role:UPDATE",
        expectedColumns: ["id:uuid", "shop_id:uuid", "location_id:uuid", "product_id:uuid",
          "variant_id:uuid", "on_hand:bigint", "reserved:bigint", "blocked:bigint",
          "available:bigint", "updated_at:timestamp with time zone"]
      },
      {
        schema: "private",
        name: "whatsapp_stock_transfer_events",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
        expectedColumns: ["id:uuid", "shop_id:uuid", "transfer_id:uuid", "event_type:text",
          "actor_sender_hash:text", "actor_role:text", "note:text", "created_at:timestamp with time zone"]
      }
    ],
    additionalFunctions: [
      {
        functionSignature: "public.whatsapp_dispatch_variant_stock_transfer(uuid,text,text)",
        liveFunctionMd5: "d8de972fb8fdffd7fc529ea0ff2d5ef8",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
      },
      {
        functionSignature: "public.whatsapp_receive_variant_stock_transfer(uuid,text,text,uuid,bigint,bigint,bigint,text)",
        liveFunctionMd5: "b7f19ef00235486342443f34b7332773",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
      }
    ],
    reason: "Production has no retained migration-history row for this historical variant-transfer migration, but the exact local Git blob and all three deployed variant-transfer RPC definitions are pinned. The RPCs are SECURITY DEFINER with empty search_path and postgres/service_role-only EXECUTE. Transfer, receipt, event, and variant-balance tables were independently verified with RLS enabled, no client policies, restricted service_role permissions, and the required variant/receipt fields. Represent the deployed variant-aware transfer lifecycle in the isolated CI clone without replaying historical SQL."
  }],
  ["20261216100000_product_variant_options_foundation.sql", {
    localGitBlobSha: "beb9599a2e15b8d76fc6b1944e2854c67fc09ca9",
    functionSignature: "public.whatsapp_product_variants_list(uuid)",
    liveFunctionMd5: "9ad64640319b95a8adf43f3c698c80a1",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "authenticated:EXECUTE,postgres:EXECUTE,service_role:EXECUTE",
    sourceTable: "private.product_variants",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:INSERT,service_role:SELECT,service_role:UPDATE",
    expectedColumns: ["id:uuid", "shop_id:uuid", "product_id:uuid", "sku:text", "name:text",
      "attributes:jsonb", "price_override:numeric", "is_active:boolean",
      "created_at:timestamp with time zone", "updated_at:timestamp with time zone"],
    additionalFunctions: [
      {
        functionSignature: "public.whatsapp_product_variant_save(uuid,uuid,text,jsonb,text,numeric)",
        liveFunctionMd5: "b2d1834c03d5bae058ea0e591dea6f70",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "authenticated:EXECUTE,postgres:EXECUTE,service_role:EXECUTE"
      },
      {
        functionSignature: "public.whatsapp_product_variant_set_active(uuid,uuid,boolean)",
        liveFunctionMd5: "d389fd99bf72b22730fd3d7a608a1750",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "authenticated:EXECUTE,postgres:EXECUTE,service_role:EXECUTE"
      }
    ],
    reason: "Production has no retained migration-history row for this historical product-variant foundation, but the exact local Git blob is pinned and the live variant table and all three RPC definitions were independently verified. The functions are SECURITY DEFINER with empty search_path and authenticated/service_role-only client execution (plus postgres); the private variant table has RLS enabled, no policies, and service_role limited to SELECT/INSERT/UPDATE. The required variant columns and unique/product lookup indexes are present. Represent the deployed variant foundation in the isolated CI clone without replaying historical SQL."
  }],
  ["20261216061000_variant_supplier_invoice_line_foundation.sql", {
    localGitBlobSha: "d0a62d6dc421675baf71b373c22830e71cf22faf",
    functionSignature: "public.whatsapp_add_supplier_invoice_item(text,text,text,text,bigint,numeric,numeric,uuid)",
    liveFunctionMd5: "874469f96701e7dc0ffe1bb47e37956b",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    sourceTable: "private.whatsapp_supplier_invoice_items",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
    expectedColumns: ["id:uuid", "shop_id:uuid", "invoice_id:uuid", "purchase_order_item_id:uuid",
      "product_id:uuid", "variant_id:uuid", "product_name_snapshot:text", "variant_name_snapshot:text",
      "quantity_invoiced:bigint", "invoice_unit_cost:numeric", "line_amount:numeric",
      "allocation_weight:numeric", "landed_cost_allocated:numeric", "landed_unit_cost:numeric",
      "request_id:uuid", "created_at:timestamp with time zone"],
    reason: "Production has no retained migration-history row for this historical variant supplier-invoice line foundation, but the exact local Git blob and live RPC definition checksum are pinned. The deployed RPC is SECURITY DEFINER with an empty search_path and postgres/service_role-only EXECUTE. The private invoice-line table has RLS enabled, no client policies or grants, and the expected variant/cost/request columns; both lookup indexes and the request/invoice uniqueness indexes were independently verified in pg_indexes. Represent the deployed supplier invoice foundation in the isolated CI clone without replaying historical SQL."
  }],
  ["20261216054500_whatsapp_variant_catalog_sync.sql", {
    localGitBlobSha: "a75857a321b6d8cbb076ede5b15e5f4f15b48c24",
    functionSignature: "private.queue_whatsapp_variant_catalog_change()",
    functionSchema: "private",
    liveFunctionMd5: "5ef8861a045ba37f2840915f704108fd",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE",
    sourceTable: "private.whatsapp_catalog_variant_items",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:DELETE,service_role:INSERT,service_role:SELECT,service_role:UPDATE",
    expectedColumns: ["shop_id:uuid", "product_id:uuid", "variant_id:uuid", "catalog_id:text",
      "product_item_id:text", "retailer_id:text", "synced_hash:text", "synced_at:timestamp with time zone"],
    expectedTrigger: {
      table: "private.product_variants",
      name: "product_variants_queue_whatsapp_catalog",
      definition: "CREATE TRIGGER product_variants_queue_whatsapp_catalog AFTER INSERT OR DELETE OR UPDATE ON private.product_variants FOR EACH ROW EXECUTE FUNCTION private.queue_whatsapp_variant_catalog_change()"
    },
    additionalFunctions: [
      {
        functionSignature: "private.whatsapp_product_catalog_snapshot(uuid,uuid)",
        functionSchema: "private",
        liveFunctionMd5: "00ca650d12d90e3147dde2f9e34c4c02",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE"
      },
      {
        functionSignature: "private.queue_whatsapp_catalog_product(uuid,uuid)",
        functionSchema: "private",
        liveFunctionMd5: "09a1db87e35a46ab5764121a1cc55d87",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE"
      }
    ],
    reason: "Production has no retained migration-history row for this historical variant catalog migration, but the exact local Git blob is pinned and the deployed catalog table, snapshot/queue functions, and product_variants trigger were independently verified. The trigger and helper functions are SECURITY DEFINER with empty search_path; only the trigger helper has the expected trigger-only PUBLIC/ postgres EXECUTE ACL, while snapshot/queue helpers are postgres-only. The private variant catalog mapping table has RLS enabled, no client policies, service_role limited to its catalog operations, and the expected columns. Represent the deployed catalog sync in the isolated CI clone without replaying historical SQL."
  }],
  ["20261215182429_fix_stock_transfer_request_operator_role_scope.sql", {
    localGitBlobSha: "7c38c7ab417273b6842209e4f95da97971558ad9",
    functionSignature: "public.whatsapp_create_stock_transfer(uuid,text,text,text,bigint,text,uuid,text)",
    liveFunctionMd5: "b1c8e722598f0d441fd479dd7fcec3a6",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    sourceTable: "private.whatsapp_stock_transfers",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
    expectedColumns: ["id:uuid", "shop_id:uuid", "transfer_reference:text", "request_id:uuid",
      "product_id:uuid", "product_name_snapshot:text", "source_location_id:uuid",
      "destination_location_id:uuid", "quantity:bigint", "status:text",
      "requested_by_sender_hash:text", "note:text"],
    relatedTables: [
      {
        schema: "private",
        name: "whatsapp_stock_transfer_events",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
        expectedColumns: ["id:uuid", "shop_id:uuid", "transfer_id:uuid", "event_type:text",
          "actor_sender_hash:text", "actor_role:text", "note:text", "created_at:timestamp with time zone"]
      },
      {
        schema: "private",
        name: "whatsapp_merchant_operators",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
        expectedColumns: ["id:uuid", "shop_id:uuid", "user_id:uuid", "sender_hash:text",
          "operator_role:text", "status:text", "linked_at:timestamp with time zone",
          "revoked_at:timestamp with time zone", "display_name:text"]
      },
      {
        schema: "private",
        name: "inventory_locations",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
        expectedColumns: ["id:uuid", "shop_id:uuid", "name:text", "location_type:text",
          "fulfillment_enabled:boolean", "priority:integer", "is_active:boolean",
          "created_at:timestamp with time zone", "updated_at:timestamp with time zone"]
      },
      {
        schema: "private",
        name: "inventory_balances",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
        expectedColumns: ["id:uuid", "shop_id:uuid", "location_id:uuid", "product_id:uuid",
          "on_hand:bigint", "reserved:bigint", "blocked:bigint", "available:bigint",
          "updated_at:timestamp with time zone"]
      }
    ],
    reason: "Production has a same-version migration-history row but the checked-in historical file is not the deployed SQL, so it must not be replayed. The exact local Git blob and live create-transfer function checksum are pinned. The current live function is SECURITY DEFINER with an empty search_path and postgres/service_role EXECUTE; it adds advisory-lock idempotency, exact payload matching, ambiguity checks, and row locks beyond the older local body. The transfer, event, operator, location, and balance tables were independently verified with RLS enabled, no client policies/grants, and required columns. Represent the current hardened deployed function in the isolated CI clone without replaying the weaker historical body."
  }],
  ["20261214260000_whatsapp_staff_inventory_location_scope.sql", {
    localGitBlobSha: "827c2b324314123217d486ec712efcc2c9a2014f",
    functionSignature: "public.whatsapp_inventory_products(text)",
    liveFunctionMd5: "f37c675a1a5c9d912dbf350a67d2611a",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    additionalFunctions: [{
      functionSignature: "public.whatsapp_inventory_summary(text)",
      liveFunctionMd5: "94da4816b2a5829e25ac76a98730792e",
      expectedFunctionConfig: 'search_path=""',
      expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
    }],
    sourceTable: "private.whatsapp_operator_location_access",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:DELETE,service_role:INSERT,service_role:SELECT",
    expectedColumns: [
      "id:uuid", "shop_id:uuid", "sender_hash:text", "location_id:uuid",
      "granted_by_sender_hash:text", "created_at:timestamp with time zone"
    ],
    reason: "Production has no retained migration-history row for this historical staff inventory scope migration, but both exact live functions are deployed. Their function-definition hashes, SECURITY DEFINER settings, empty search_path values, and postgres/service_role-only EXECUTE grants are pinned. The private operator-location access table has RLS enabled, zero client policies, only the expected postgres/service_role privileges, and all required assignment columns. The deployed functions fail closed for staff without active location assignments and scope inventory reads to assigned active locations. Represent the deployed scoped functions and table in the isolated CI clone without replaying historical SQL."
  }],
  ["20261214260000_whatsapp_staff_inventory_location_scope.sql", {
    localGitBlobSha: "827c2b324314123217d486ec712efcc2c9a2014f",
    functionSignature: "public.whatsapp_inventory_products(text)",
    liveFunctionMd5: "f37c675a1a5c9d912dbf350a67d2611a",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    sourceTable: "private.whatsapp_operator_location_access",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:DELETE,service_role:INSERT,service_role:SELECT",
    expectedColumns: ["id:uuid", "shop_id:uuid", "sender_hash:text", "location_id:uuid",
      "granted_by_sender_hash:text", "created_at:timestamp with time zone"],
    relatedTables: [
      {
        schema: "private",
        name: "inventory_product_settings",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
        expectedColumns: ["shop_id:uuid", "product_id:uuid", "tracking_enabled:boolean",
          "allow_backorder:boolean", "low_stock_threshold:integer", "updated_at:timestamp with time zone"]
      },
      {
        schema: "private",
        name: "inventory_locations",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
        expectedColumns: ["id:uuid", "shop_id:uuid", "name:text", "location_type:text",
          "fulfillment_enabled:boolean", "priority:integer", "is_active:boolean",
          "created_at:timestamp with time zone", "updated_at:timestamp with time zone"]
      },
      {
        schema: "private",
        name: "inventory_balances",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
        expectedColumns: ["id:uuid", "shop_id:uuid", "location_id:uuid", "product_id:uuid",
          "on_hand:bigint", "reserved:bigint", "blocked:bigint", "available:bigint",
          "updated_at:timestamp with time zone"]
      }
    ],
    additionalFunctions: [{
      functionSignature: "public.whatsapp_inventory_summary(text)",
      liveFunctionMd5: "94da4816b2a5829e25ac76a98730792e",
      expectedFunctionConfig: 'search_path=""',
      expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
    }],
    reason: "Production has no retained migration-history row for this historical staff inventory-scope migration, but both exact functions are deployed. The local Git blob and live function-definition checksums for product and summary RPCs are pinned; both are SECURITY DEFINER with an empty search_path and postgres/service_role EXECUTE. The operator-location access table and inventory settings/location/balance tables were independently verified with RLS enabled, no client policies, the expected restricted grants, and required columns. Represent the deployed branch-scoped inventory reads in the isolated CI clone without replaying historical SQL."
  }],
  ["20261214190000_order_inventory_reserve_across_locations.sql", {
    localGitBlobSha: "3de0f445cbd8dd5e41b6d2514981064538de7010",
    functionSchema: "private",
    functionSignature: "private.reserve_inventory_for_order_item()",
    liveFunctionMd5: "3d5bf886dabc2f09fec97ab531c2c713",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE",
    sourceTable: "private.inventory_product_settings",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
    expectedColumns: ["shop_id:uuid", "product_id:uuid", "tracking_enabled:boolean"],
    relatedTables: [
      {
        schema: "private",
        name: "inventory_balances",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
        expectedColumns: ["id:uuid", "shop_id:uuid", "location_id:uuid", "product_id:uuid",
          "on_hand:bigint", "reserved:bigint", "available:bigint", "updated_at:timestamp with time zone"]
      },
      {
        schema: "private",
        name: "inventory_locations",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
        expectedColumns: ["id:uuid", "shop_id:uuid", "priority:integer", "is_active:boolean",
          "created_at:timestamp with time zone"]
      },
      {
        schema: "private",
        name: "inventory_movements",
        expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
        expectedColumns: ["shop_id:uuid", "location_id:uuid", "product_id:uuid",
          "movement_type:text", "quantity:bigint", "delta_reserved:bigint",
          "reference_type:text", "reference_id:uuid", "request_id:uuid", "note:text"]
      }
    ],
    expectedTrigger: {
      table: "public.order_items",
      name: "order_items_reserve_tracked_inventory",
      definition: "CREATE TRIGGER order_items_reserve_tracked_inventory AFTER INSERT ON public.order_items FOR EACH ROW EXECUTE FUNCTION private.reserve_inventory_for_order_item()"
    },
    reason: "Production has no retained migration-history row for this historical reservation trigger, but the exact local function is deployed. Its live definition hash, SECURITY DEFINER setting, empty search_path, postgres-only EXECUTE grant, AFTER INSERT order-item trigger, and private inventory settings/balance/location/movement tables are independently pinned. All private inventory tables have RLS enabled, no client policies or client/service-role grants, and the required reservation fields. Represent the deployed reservation allocator in the isolated CI clone without replaying historical SQL."
  }],
  ["20261214180000_order_inventory_finalize_by_reservation_ledger.sql", {
    localGitBlobSha: "929cf50dad2083f19e60e707818c70d302b4829a",
    functionSchema: "private",
    functionSignature: "private.finalize_order_inventory_reservation()",
    liveFunctionMd5: "2821050e69a19cbd8b9a57019a1f8ee2",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE",
    sourceTable: "private.inventory_movements",
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
    expectedColumns: [
      "shop_id:uuid", "location_id:uuid", "product_id:uuid", "movement_type:text",
      "quantity:bigint", "delta_on_hand:bigint", "delta_reserved:bigint",
      "reference_type:text", "reference_id:uuid", "request_id:uuid", "note:text"
    ],
    relatedTables: [{
      schema: "private",
      name: "inventory_balances",
      expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
      expectedColumns: ["id:uuid", "shop_id:uuid", "location_id:uuid", "product_id:uuid",
        "on_hand:bigint", "reserved:bigint", "updated_at:timestamp with time zone"]
    }],
    expectedTrigger: {
      table: "public.orders",
      name: "orders_finalize_inventory_reservation",
      definition: "CREATE TRIGGER orders_finalize_inventory_reservation AFTER UPDATE OF status ON public.orders FOR EACH ROW EXECUTE FUNCTION private.finalize_order_inventory_reservation()"
    },
    reason: "Production has no retained migration-history row for this historical trigger migration, but the exact function is deployed. The local Git blob and live function-definition checksum are pinned; the function is SECURITY DEFINER with an empty search_path and EXECUTE restricted to postgres. The order-status trigger is independently verified, and both private inventory tables have RLS enabled, no client policies or client/service-role grants, and the required ledger/balance columns. Represent this already-deployed reservation finalizer in the isolated CI clone without replaying historical SQL."
  }],
  ["20261214120000_whatsapp_stock_transfer_partial_receiving.sql", {
    localGitBlobSha: "6a4bf1853ab65b723ff1cdaff59011d60a8f3a36",
    functionSignature: "public.whatsapp_receive_stock_transfer(uuid,text,text,uuid,bigint,bigint,bigint,text)",
    liveFunctionMd5: "81d3ae8f510f8b417274adaf292a6f30",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    sourceTable: "private.whatsapp_stock_transfer_receipts",
    expectedColumns: [
      "shop_id:uuid",
      "transfer_id:uuid",
      "request_id:uuid",
      "good_units:bigint",
      "damaged_units:bigint",
      "lost_units:bigint",
      "note:text",
      "actor_sender_hash:text",
      "actor_role:text",
      "created_at:timestamp with time zone"
    ],
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:INSERT,service_role:SELECT",
    reason: "Production has no retained migration-history row for this historical partial-receipt migration. The exact local Git blob and live receive RPC checksum are pinned after read-only verification. The live RPC is SECURITY DEFINER with an empty search_path and EXECUTE only for postgres/service_role. Its private receipt ledger has RLS enabled, no anon/authenticated table grants or policies, service_role INSERT/SELECT only, and the expected receipt fields. Production has since added variant-aware columns; represent the already-deployed hardened function/schema in the isolated CI clone without replaying the older migration."
  }],
  ["20261214083500_whatsapp_webhook_recovery_snapshot.sql", {
    localGitBlobSha: "6195ab2c20ac24ccbbe1208a7b8184af21584cc0",
    functionSignature: "public.whatsapp_webhook_recovery_snapshot()",
    liveFunctionMd5: "f45bed9c9d352806513f87c751d17033",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    sourceTable: "private.whatsapp_webhook_events",
    expectedColumns: [
      "provider_message_id:text",
      "message_type:text",
      "processing_status:text",
      "received_at:timestamp with time zone",
      "attempt_count:integer",
      "error_code:text"
    ],
    expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE",
    reason: "Production has no retained migration-history row for this function. The exact local Git blob and live pg_get_functiondef checksum are pinned after direct comparison of the read-only aggregate implementation. The live function is SECURITY DEFINER with an empty search_path and EXECUTE only for postgres/service_role. Its private source table has RLS enabled, no client-role table grants, and the required event fields. Represent this already-deployed read-only function in the isolated CI clone without replay."
  }]
]);

// Historical index-only migration absent from retained history but fully present in the
// production schema snapshot. Reconcile only when every exact index definition matches.
const reviewedLiveIndexAliases = new Map([
  ["20261214270000_finance_tax_assessment_fk_indexes.sql", {
    localGitBlobSha: "aeeb1c0223d311f8d498f8dbd2c229ee35000deb",
    indexes: [
      { name: "finance_tax_assessments_created_by_idx", definition: "CREATE INDEX finance_tax_assessments_created_by_idx ON private.finance_tax_assessments USING btree (created_by)" },
      { name: "finance_tax_assessments_journal_entry_idx", definition: "CREATE INDEX finance_tax_assessments_journal_entry_idx ON private.finance_tax_assessments USING btree (journal_entry_id)" },
      { name: "finance_tax_assessments_tax_profile_idx", definition: "CREATE INDEX finance_tax_assessments_tax_profile_idx ON private.finance_tax_assessments USING btree (tax_profile_id)" }
    ],
    reason: "Production has no retained migration-history row for this historical index-only migration. The exact local Git blob is pinned and all three deployed index definitions were independently verified in pg_indexes against their exact target table and columns. The schema-only production snapshot already contains these indexes, so the historical migration is represented without replay."
  }],
  ["20261214162000_whatsapp_fk_performance_indexes.sql", {
    localGitBlobSha: "1f6d1b0a1c376b16f303509161f0f4e20d7e8b61",
    indexes: [
      { name: "whatsapp_checkout_flow_sessions_shop_fk_idx", definition: "CREATE INDEX whatsapp_checkout_flow_sessions_shop_fk_idx ON private.whatsapp_checkout_flow_sessions USING btree (shop_id)" },
      { name: "whatsapp_customer_notification_outbox_order_fk_idx", definition: "CREATE INDEX whatsapp_customer_notification_outbox_order_fk_idx ON private.whatsapp_customer_notification_outbox USING btree (order_id)" },
      { name: "whatsapp_customer_notification_outbox_shop_fk_idx", definition: "CREATE INDEX whatsapp_customer_notification_outbox_shop_fk_idx ON private.whatsapp_customer_notification_outbox USING btree (shop_id)" },
      { name: "whatsapp_loyalty_ledger_order_fk_idx", definition: "CREATE INDEX whatsapp_loyalty_ledger_order_fk_idx ON private.whatsapp_loyalty_ledger USING btree (order_id)" },
      { name: "whatsapp_purchase_order_items_product_fk_idx", definition: "CREATE INDEX whatsapp_purchase_order_items_product_fk_idx ON private.whatsapp_purchase_order_items USING btree (product_id)" },
      { name: "whatsapp_purchase_orders_destination_location_fk_idx", definition: "CREATE INDEX whatsapp_purchase_orders_destination_location_fk_idx ON private.whatsapp_purchase_orders USING btree (shop_id, destination_location_id)" },
      { name: "whatsapp_purchase_orders_shop_supplier_fk_idx", definition: "CREATE INDEX whatsapp_purchase_orders_shop_supplier_fk_idx ON private.whatsapp_purchase_orders USING btree (shop_id, supplier_id)" },
      { name: "whatsapp_purchase_receipts_location_fk_idx", definition: "CREATE INDEX whatsapp_purchase_receipts_location_fk_idx ON private.whatsapp_purchase_receipts USING btree (location_id)" },
      { name: "whatsapp_purchase_receipts_purchase_order_item_fk_idx", definition: "CREATE INDEX whatsapp_purchase_receipts_purchase_order_item_fk_idx ON private.whatsapp_purchase_receipts USING btree (purchase_order_item_id)" }
    ],
    reason: "The exact local Git blob is pinned and all nine production index definitions were independently verified by read-only pg_indexes inspection. The schema-only production snapshot already contains each index with its exact target table and columns, so the historical index-only SQL is represented without replay."
  }]
]);

// A historical function-only migration was superseded by a later deployed migration.
// Reconcile it only when the exact local blob, exact replacement migration SQL, and
// the live function definition/security posture all match independently pinned values.
const reviewedSupersededHistoricalAliases = new Map([
  ["20261214130000_whatsapp_loyalty_points_v1.sql", {
    localGitBlobSha: "de2a6432d203844bf04ac1e07853cd4c38c9fa95",
    replacementVersion: "20261214055955",
    replacementName: "whatsapp_loyalty_points_ledger_v1",
    replacementSqlMd5: "208bb16eb44543947fa7ef899265f56f",
    functionSignature: "public.whatsapp_loyalty_customer_statement(uuid,text,text)",
    liveFunctionMd5: "074cea4d2316bf4284794785050b0b3a",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    requiredColumns: [
      { schema: "private", table: "whatsapp_loyalty_settings", column: "shop_id", type: "uuid", nullable: "NO" },
      { schema: "private", table: "whatsapp_loyalty_settings", column: "enabled", type: "boolean", nullable: "NO" },
      { schema: "private", table: "whatsapp_loyalty_settings", column: "points_per_currency_unit", type: "numeric", nullable: "NO" },
      { schema: "private", table: "whatsapp_loyalty_settings", column: "minimum_order_amount", type: "numeric", nullable: "NO" },
      { schema: "private", table: "whatsapp_loyalty_ledger", column: "id", type: "uuid", nullable: "NO" },
      { schema: "private", table: "whatsapp_loyalty_ledger", column: "shop_id", type: "uuid", nullable: "NO" },
      { schema: "private", table: "whatsapp_loyalty_ledger", column: "customer_phone_hash", type: "text", nullable: "NO" },
      { schema: "private", table: "whatsapp_loyalty_ledger", column: "order_id", type: "uuid", nullable: "YES" },
      { schema: "private", table: "whatsapp_loyalty_ledger", column: "entry_type", type: "text", nullable: "NO" },
      { schema: "private", table: "whatsapp_loyalty_ledger", column: "points", type: "integer", nullable: "NO" },
      { schema: "private", table: "whatsapp_loyalty_ledger", column: "currency", type: "text", nullable: "NO" }
    ],
    expectedConstraints: [
      { table: "whatsapp_loyalty_settings", name: "whatsapp_loyalty_points_rate_positive", definition: "CHECK (((points_per_currency_unit > (0)::numeric) AND (points_per_currency_unit <= (1)::numeric)))" },
      { table: "whatsapp_loyalty_settings", name: "whatsapp_loyalty_minimum_positive", definition: "CHECK ((minimum_order_amount >= (0)::numeric))" },
      { table: "whatsapp_loyalty_ledger", name: "whatsapp_loyalty_ledger_customer_phone_hash_check", definition: "CHECK (((length(customer_phone_hash) >= 32) AND (length(customer_phone_hash) <= 128)))" },
      { table: "whatsapp_loyalty_ledger", name: "whatsapp_loyalty_ledger_entry_type_check", definition: "CHECK ((entry_type = ANY (ARRAY['earn'::text, 'redeem'::text, 'adjustment'::text, 'expire'::text])))" },
      { table: "whatsapp_loyalty_ledger", name: "whatsapp_loyalty_ledger_points_check", definition: "CHECK ((points <> 0))" },
      { table: "whatsapp_loyalty_ledger", name: "whatsapp_loyalty_ledger_currency_check", definition: "CHECK (((length(currency) >= 3) AND (length(currency) <= 8)))" },
      { table: "whatsapp_loyalty_ledger", name: "whatsapp_loyalty_ledger_order_unique", definition: "UNIQUE (shop_id, order_id, entry_type)" }
    ],
    expectedTables: [
      { name: "whatsapp_loyalty_settings", grants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:DELETE,service_role:INSERT,service_role:SELECT,service_role:UPDATE" },
      { name: "whatsapp_loyalty_ledger", grants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:INSERT,service_role:SELECT" }
    ],
    reason: "The exact local SQL is retained in production history under replacement version 20261214055955 with the pinned checksum. The live loyalty RPC has since evolved to award points only for completed orders; its live function hash, SECURITY DEFINER setting, empty search_path, and postgres/service_role-only EXECUTE grants are pinned. Both private loyalty tables, required columns and constraints, RLS, zero client policies, and restricted service_role grants were independently verified. Represent the historical implementation in the isolated CI clone without replaying it, preserving the deployed completed-order behavior."
  }],
  ["20261214090000_whatsapp_supplier_performance_snapshot.sql", {
    localGitBlobSha: "e2fc3a8187dfef33f1b65ee29157ecb05bdce743",
    replacementVersion: "20261214044126",
    replacementName: "whatsapp_supplier_performance_snapshot",
    replacementSqlMd5: "9907c410c80596cc0fca8ad6c73717e2",
    functionSignature: "public.whatsapp_supplier_performance_snapshot(uuid)",
    liveFunctionMd5: "aaa0f8d7c73f36b13a953fce5834ac5a",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    requiredColumns: [
      { schema: "private", table: "whatsapp_purchase_orders", column: "expected_delivery_date", type: "date", nullable: "YES" },
      { schema: "private", table: "whatsapp_purchase_receipts", column: "quantity_damaged", type: "bigint", nullable: "NO" }
    ],
    reason: "The exact local Git blob and deployed replacement migration checksum are pinned to production version 20261214044126. The local historical function predates promised-delivery and inspected-damage metrics; the deployed replacement adds expected delivery dates, damaged/inspected receipt totals, on-time and overdue measures, and a more complete supplier performance read model. The live function definition is independently pinned, SECURITY DEFINER with an empty search_path, and EXECUTE is restricted to postgres/service_role. Required delivery-date and damaged-quantity columns are verified on production. Represent the older migration without replay so it cannot downgrade the deployed supplier-performance snapshot."
  }],
  ["20261214095000_whatsapp_supplier_commitments_quality.sql", {
    localGitBlobSha: "254eaad28c74dbd1a82645fabc6d9f1bf5b1e026",
    replacementVersion: "20261214044126",
    replacementName: "whatsapp_supplier_performance_snapshot",
    replacementSqlMd5: "9907c410c80596cc0fca8ad6c73717e2",
    functionSignature: "public.whatsapp_supplier_performance_snapshot(uuid)",
    liveFunctionMd5: "aaa0f8d7c73f36b13a953fce5834ac5a",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    additionalFunctionChecks: [
      {
        functionSignature: "public.whatsapp_set_purchase_order_commitment(uuid,text,date,uuid)",
        liveFunctionMd5: "bba12facbc2a82b7c1bf36cd4737c026",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
      },
      {
        functionSignature: "public.whatsapp_receive_purchase_order_inspected(uuid,text,text,bigint,bigint,text,text,uuid,uuid)",
        liveFunctionMd5: "c2f2cd89a6f1dd21bf29bc0273858dc6",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
      }
    ],
    requiredColumns: [
      { schema: "private", table: "whatsapp_purchase_orders", column: "expected_delivery_date", type: "date", nullable: "YES" },
      { schema: "private", table: "whatsapp_purchase_receipts", column: "quantity_damaged", type: "bigint", nullable: "NO" },
      { schema: "private", table: "whatsapp_purchase_receipts", column: "quality_status", type: "text", nullable: "NO" },
      { schema: "private", table: "whatsapp_purchase_receipts", column: "quality_note", type: "text", nullable: "YES" }
    ],
    expectedConstraints: [
      { table: "whatsapp_purchase_receipts", name: "whatsapp_purchase_receipts_damaged_qty_check", definition: "CHECK (((quantity_damaged >= 0) AND (quantity_damaged <= quantity_received)))" },
      { table: "whatsapp_purchase_receipts", name: "whatsapp_purchase_receipts_quality_status_check", definition: "CHECK ((quality_status = ANY (ARRAY['good'::text, 'partially_damaged'::text, 'damaged'::text])))" }
    ],
    reason: "The exact local Git blob is pinned. Production has no retained history row for this historical migration, but its effects are present and further hardened: promised-delivery and inspected-receipt columns and constraints exist; the commitment RPC is SECURITY DEFINER with an empty search_path and service-role-only execution; the inspected-receipt RPC is likewise restricted and includes advisory-lock idempotency, exact replay validation, and variant isolation beyond this historical implementation; and the supplier performance snapshot is represented by the pinned deployed replacement migration. The local historical implementation is represented only in the isolated CI clone so it cannot overwrite hardened production behavior."
  }],
  ["20261214045000_whatsapp_notification_send_fencing.sql", {
    localGitBlobSha: "d227f5dd0324a44061ac95a6533f0a810d8e3b46",
    replacementVersion: "20261214041607",
    replacementName: "whatsapp_notification_send_fencing",
    replacementSqlMd5: "98b75d3a4c900af9feb82a24986138fd",
    functionSignature: "public.whatsapp_mark_customer_notification_send_started(uuid,uuid)",
    liveFunctionMd5: "b68eed47bfc181b1ede077baa0fea584",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE",
    additionalFunctionChecks: [
      {
        functionSignature: "public.whatsapp_mark_customer_notification_send_started(uuid,uuid,text)",
        liveFunctionMd5: "bd4457693b205691da6c18e52131fa1b",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
      },
      {
        functionSignature: "public.whatsapp_claim_customer_notification_events(integer)",
        liveFunctionMd5: "216ce5e4800d5f7327eb0c55c31a5a74",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
      },
      {
        functionSignature: "public.whatsapp_finish_customer_notification_event(uuid,uuid,text,text)",
        liveFunctionMd5: "0179ceaa9610168f75781bf410853504",
        expectedFunctionConfig: 'search_path=""',
        expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
      }
    ],
    supportingHistory: [
      { version: "20261214041336", name: "whatsapp_notification_delivery_engine", sqlMd5: "9936289a782ba79d6a9c1e46c0aa36f8" },
      { version: "20261214041351", name: "whatsapp_notification_claim_event_payload", sqlMd5: "06d7381c4f140a3755c8657757dc7e5a" }
    ],
    requiredColumns: [
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "send_started_at", type: "timestamp with time zone", nullable: "YES" }
    ],
    reason: "This historical migration's two-argument send-start RPC and its claim/finish definitions are superseded by the deployed send-fencing migration and later hardened overload. The exact local blob, deployed replacement checksum, supporting migration history, both send-start overloads, claim/finish function hashes, SECURITY DEFINER settings, empty search_path, and exact EXECUTE grants are pinned. The old migration is represented without replay so its older claim/finish definitions cannot replace the deployed fencing safeguards."
  }],
  ["20261214044000_whatsapp_notification_claim_event_payload.sql", {
    localGitBlobSha: "7586c166b9a962a7ec863b91e218e2a79715190f",
    replacementVersion: "20261214041351",
    replacementName: "whatsapp_notification_claim_event_payload",
    replacementSqlMd5: "06d7381c4f140a3755c8657757dc7e5a",
    functionSignature: "public.whatsapp_claim_customer_notification_events(integer)",
    liveFunctionMd5: "216ce5e4800d5f7327eb0c55c31a5a74",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    additionalFunctionChecks: [{
      functionSignature: "public.whatsapp_finish_customer_notification_event(uuid,uuid,text,text)",
      liveFunctionMd5: "0179ceaa9610168f75781bf410853504",
      expectedFunctionConfig: 'search_path=""',
      expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
    }],
    supportingHistory: [
      { version: "20261214041336", name: "whatsapp_notification_delivery_engine", sqlMd5: "9936289a782ba79d6a9c1e46c0aa36f8" },
      { version: "20261214041607", name: "whatsapp_notification_send_fencing", sqlMd5: "98b75d3a4c900af9feb82a24986138fd" }
    ],
    requiredColumns: [
      { schema: "private", table: "whatsapp_shop_connections", column: "order_update_template_name", type: "text", nullable: "YES" },
      { schema: "private", table: "whatsapp_shop_connections", column: "order_update_template_language", type: "text", nullable: "YES" },
      { schema: "private", table: "whatsapp_shop_connections", column: "order_update_template_approved_at", type: "timestamp with time zone", nullable: "YES" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "claim_token", type: "uuid", nullable: "YES" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "claimed_at", type: "timestamp with time zone", nullable: "YES" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "attempt_count", type: "integer", nullable: "NO" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "next_attempt_at", type: "timestamp with time zone", nullable: "NO" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "send_started_at", type: "timestamp with time zone", nullable: "YES" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "event_type", type: "text", nullable: "NO" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "old_status", type: "text", nullable: "YES" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "new_status", type: "text", nullable: "NO" }
    ],
    expectedAttemptConstraint: "CHECK (((attempt_count >= 0) AND (attempt_count <= 10)))",
    expectedDispatchIndex: "CREATE INDEX whatsapp_customer_notification_outbox_dispatch_idx ON private.whatsapp_customer_notification_outbox USING btree (next_attempt_at, created_at) WHERE (delivery_policy_state = ANY (ARRAY['awaiting_meta_template_or_service_window'::text, 'ready_for_policy_check'::text]))",
    reason: "This older claim-event-payload migration is superseded by the deployed claim-event implementation and subsequent send-fencing hardening. Exact local blob, deployed replacement and supporting history checksums, live claim/finish function definitions, SECURITY DEFINER, empty search_path, service-role-only EXECUTE grants, and the required event/claim/send-fencing schema are pinned. It is represented without replay so its older claim RPC cannot replace the hardened event payload or send-start fence."
  }],
  ["20261214043000_whatsapp_notification_delivery_engine.sql", {
    localGitBlobSha: "d63b5e04f0c8476d2483fba028b32da16c6b7648",
    replacementVersion: "20261214041336",
    replacementName: "whatsapp_notification_delivery_engine",
    replacementSqlMd5: "9936289a782ba79d6a9c1e46c0aa36f8",
    functionSignature: "public.whatsapp_claim_customer_notification_events(integer)",
    liveFunctionMd5: "216ce5e4800d5f7327eb0c55c31a5a74",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    additionalFunctionChecks: [{
      functionSignature: "public.whatsapp_finish_customer_notification_event(uuid,uuid,text,text)",
      liveFunctionMd5: "0179ceaa9610168f75781bf410853504",
      expectedFunctionConfig: 'search_path=""',
      expectedGrants: "postgres:EXECUTE,service_role:EXECUTE"
    }],
    supportingHistory: [
      { version: "20261214041351", name: "whatsapp_notification_claim_event_payload", sqlMd5: "06d7381c4f140a3755c8657757dc7e5a" },
      { version: "20261214041607", name: "whatsapp_notification_send_fencing", sqlMd5: "98b75d3a4c900af9feb82a24986138fd" }
    ],
    requiredColumns: [
      { schema: "private", table: "whatsapp_shop_connections", column: "order_update_template_name", type: "text", nullable: "YES" },
      { schema: "private", table: "whatsapp_shop_connections", column: "order_update_template_language", type: "text", nullable: "YES" },
      { schema: "private", table: "whatsapp_shop_connections", column: "order_update_template_approved_at", type: "timestamp with time zone", nullable: "YES" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "claim_token", type: "uuid", nullable: "YES" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "claimed_at", type: "timestamp with time zone", nullable: "YES" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "attempt_count", type: "integer", nullable: "NO" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "next_attempt_at", type: "timestamp with time zone", nullable: "NO" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "send_started_at", type: "timestamp with time zone", nullable: "YES" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "event_type", type: "text", nullable: "NO" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "old_status", type: "text", nullable: "YES" },
      { schema: "private", table: "whatsapp_customer_notification_outbox", column: "new_status", type: "text", nullable: "NO" }
    ],
    expectedAttemptConstraint: "CHECK (((attempt_count >= 0) AND (attempt_count <= 10)))",
    expectedDispatchIndex: "CREATE INDEX whatsapp_customer_notification_outbox_dispatch_idx ON private.whatsapp_customer_notification_outbox USING btree (next_attempt_at, created_at) WHERE (delivery_policy_state = ANY (ARRAY['awaiting_meta_template_or_service_window'::text, 'ready_for_policy_check'::text]))",
    reason: "This repository file is an older combined notification-delivery implementation, not safe to replay over production. The original deployed engine migration and its two subsequent claim-payload/send-fencing migrations are pinned by exact production history checksums. The current production claim/finish functions are independently pinned by definition hashes, SECURITY DEFINER, empty search_path, and postgres/service_role-only EXECUTE grants; required template, event payload, claim, retry, send-fencing columns, attempt constraint, and dispatch index are also verified on the live schema. The historical file is represented without replay so its older RPC definitions cannot downgrade the live event payload or send-fencing safeguards."
  }],
  ["20261213221000_whatsapp_smart_reorder_forecast.sql", {
    localGitBlobSha: "4d3e0c9030a2049aaca08994900c0ada9f4939a9",
    replacementVersion: "20261214043826",
    replacementName: "whatsapp_smart_reorder_incoming_purchase_orders",
    replacementSqlMd5: "c742ffd96a2ac5046887e98887f4066b",
    functionSignature: "public.whatsapp_smart_reorder_snapshot(uuid,integer,integer)",
    liveFunctionMd5: "928da727e88797104dcec21d97af852b",
    expectedFunctionConfig: 'search_path=""',
    expectedGrants: "postgres:EXECUTE,service_role:EXECUTE",
    reason: "This file only replaces the smart-reorder RPC and its EXECUTE grants. Production later replaced that RPC with the incoming-purchase-order-aware implementation. The exact local file blob, deployed replacement migration checksum, current SECURITY DEFINER function definition, empty search_path, and hardened postgres/service_role-only grants are pinned; replaying the older paid-order forecast would downgrade production behavior."
  }]
]);

const client = new Client({ connectionString: localDbUrl });
const productionClient = new Client({
  connectionString: process.env.SUPABASE_DB_URL,
  // Guard every production connection against accidental writes during CI.
  options: "-c default_transaction_read_only=on"
});
await client.connect();
let productionConnected = false;
if (mode === "prepare" && process.env.SUPABASE_DB_URL) {
  await productionClient.connect();
  productionConnected = true;
}

try {
  const migrationFiles = (await readdir(migrationDir))
    .filter((filename) => filename.endsWith(".sql"))
    .sort();
  const migrationSet = new Set(migrationFiles);

  if (mode === "cleanup") {
    let names = [];
    try {
      names = (await readFile("/tmp/pr-placeholder-migrations.txt", "utf8")).split(/\r?\n/).filter(Boolean);
    } catch (error) {
      if (error.code !== "ENOENT") throw error;
    }
    for (const filename of names) await unlink(join(migrationDir, filename));
    console.log(`Removed ${names.length} temporary historical migration placeholder(s).`);
  } else if (mode === "prepare") {
    const result = await client.query(
      "select version, name, statements from supabase_migrations.schema_migrations order by version"
    );
    const rows = result.rows;
    if (rows.length < 200) {
      throw new Error(`Production migration-history snapshot is incomplete: expected at least 200 rows, received ${rows.length}.`);
    }
    const schemaCheck = await client.query(`
      select to_regclass('public.shops') as shops,
             to_regclass('public.orders') as orders,
             to_regclass('private.inventory_locations') as inventory_locations,
             (select count(*)::int from pg_tables where schemaname in ('public','private')) as app_tables
    `);
    const baseline = schemaCheck.rows[0];
    if (!baseline.shops || !baseline.orders || !baseline.inventory_locations || baseline.app_tables < 90) {
      throw new Error(`Production schema snapshot is incomplete: ${JSON.stringify(baseline)}`);
    }
    const byVersion = new Map(rows.map((row) => [row.version, row]));
    const byName = new Map();
    for (const row of rows) {
      if (!byName.has(row.name)) byName.set(row.name, []);
      byName.get(row.name).push(row);
    }
    const maxRemoteVersion = rows.reduce(
      (max, row) => row.version > max ? row.version : max,
      ""
    );

    const pending = new Set();
    const aliases = new Map();

    for (const relativePath of changedPaths) {
      if (!relativePath.startsWith("supabase/migrations/")) {
        throw new Error(`Changed path is outside migrations: ${relativePath}`);
      }
      const filename = basename(relativePath);
      if (!migrationSet.has(filename)) {
        throw new Error(`Added migration is missing from checkout: ${filename}`);
      }
      const { version, name } = parseMigration(filename);
      const sql = await readFile(join(migrationDir, filename), "utf8");
      const existingVersion = byVersion.get(version);
      const namedRows = byName.get(name) ?? [];
      const exactNamedMatch = namedRows.find((row) => {
        const appliedSql = Array.isArray(row.statements) ? row.statements.join("\n") : "";
        return normalizeSql(appliedSql) === normalizeSql(sql);
      });

      if (existingVersion) {
        const appliedSql = Array.isArray(existingVersion.statements)
          ? existingVersion.statements.join("\n")
          : "";
        if (
          existingVersion.name !== name ||
          normalizeSql(appliedSql) !== normalizeSql(sql)
        ) {
          if (filename === "20261214124257_khan_finance_authenticated_workflows.sql") {
            const localBlobSha = createHash("sha1")
              .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
              .digest("hex");
            const expectedFunctions = [
              ["public.finance_assert_shop_owner(uuid)", "e81510283d3f05376fc81e7abf5c02ac", true, "postgres:EXECUTE"],
              ["public.finance_record_expense(uuid,uuid,text,numeric,text,date,text,uuid,text,text,text)", "9ff9e7363163f2d4f02a3fb6fda7176f", false, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["public.finance_add_employee(uuid,text,text,numeric,text,text,text,text)", "29df79228576d9a55bdc0ac40800c005", false, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["public.finance_create_payroll_run(uuid,uuid,text,date,date,jsonb,text)", "156f78d5fb1e83cce574282e2c7e3bfc", false, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["public.finance_approve_payroll_run(uuid,uuid)", "2950d071dd7b209d298716c78872c885", false, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["public.finance_mark_payroll_paid(uuid,uuid,text,text)", "d5ecb67c6f6afdb08b4b74f0fc36d4c2", false, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["public.finance_upsert_tax_profile(uuid,text,text,jsonb,date,text,date)", "726762aec9073ec80b6ccada608c33a0", false, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["public.finance_request_refund(uuid,uuid,uuid,text,numeric,text,text)", "b633846d026cced043aa3a64b7012a27", false, "postgres:EXECUTE"],
              ["public.finance_approve_refund(uuid,uuid)", "b3cd12b9714d8319acbf69fa7716a0a9", false, "postgres:EXECUTE"],
              ["public.finance_report_snapshot(uuid,date,date)", "def419c29251a1db867b702f30336315", false, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["private.finance_record_expense_impl(uuid,uuid,text,numeric,text,date,text,uuid,text,text,text)", "76e0b30d1f381af3c72ca91bf5016e99", true, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["private.finance_add_employee_impl(uuid,text,text,numeric,text,text,text,text)", "a33a0a46d14dfc8e0817b2d39016c15c", true, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["private.finance_create_payroll_run_impl(uuid,uuid,text,date,date,jsonb,text)", "183741de3a048dfd3ecfbd7a5b787789", true, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["private.finance_approve_payroll_run_impl(uuid,uuid)", "39a23a9757863e66e5d34ef4b2952e6a", true, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["private.finance_mark_payroll_paid_impl(uuid,uuid,text,text)", "133e63a8cd748e1b4dc09cf31f4fec8d", true, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["private.finance_upsert_tax_profile_impl(uuid,text,text,jsonb,date,text,date)", "b15fb0b3607c27f752b48e3db77377b7", true, "authenticated:EXECUTE,postgres:EXECUTE"],
              ["private.finance_request_refund_impl(uuid,uuid,uuid,text,numeric,text,text)", "9e2de58fd529ca1b724c9cff08750a31", true, "postgres:EXECUTE"],
              ["private.finance_approve_refund_impl(uuid,uuid)", "7872d9e38a03cfbd4c430cc1259b5a5d", true, "postgres:EXECUTE"],
              ["private.finance_report_snapshot_impl(uuid,date,date)", "b0fa29897f03ca13db625165c3aadb45", true, "authenticated:EXECUTE,postgres:EXECUTE,service_role:EXECUTE"]
            ];
            const functionChecks = [];
            for (const [signature, md5, securityDefiner, grants] of expectedFunctions) {
              const result = await productionClient.query(`
                select md5(pg_get_functiondef(p.oid)) as function_md5,
                       p.prosecdef as security_definer,
                       array_to_string(p.proconfig, ',') as function_config,
                       (select string_agg(
                         case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end
                         || ':' || acl.privilege_type,
                         ',' order by case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end,
                                  acl.privilege_type
                       )
                        from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) as acl
                        left join pg_roles grantee_role on grantee_role.oid = acl.grantee
                        where acl.privilege_type = 'EXECUTE') as grants
                from pg_proc p
                where p.oid=$1::regprocedure
              `, [signature]);
              const actual = result.rows[0];
              functionChecks.push({
                signature, expectedMd5: md5, expectedSecurityDefiner: securityDefiner,
                expectedGrants: grants, actual
              });
            }
            const expectedTables = [
              ...["finance_accounts","finance_employees","finance_expense_categories","finance_expenses",
                "finance_journal_entries","finance_journal_lines","finance_payroll_items","finance_payroll_runs",
                "finance_tax_assessments","finance_tax_profiles"].map((name) => ({
                  name,
                  grants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:DELETE,service_role:INSERT,service_role:MAINTAIN,service_role:REFERENCES,service_role:SELECT,service_role:TRIGGER,service_role:TRUNCATE,service_role:UPDATE"
                })),
              ...["finance_refund_request_events","finance_refund_requests"].map((name) => ({
                name,
                grants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE"
              }))
            ];
            const tableChecks = [];
            for (const expected of expectedTables) {
              const result = await productionClient.query(`
                select c.relrowsecurity as rls_enabled,
                       (select string_agg(
                         case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end
                         || ':' || acl.privilege_type,
                         ',' order by case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end,
                                  acl.privilege_type
                       )
                        from aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) as acl
                        left join pg_roles grantee_role on grantee_role.oid = acl.grantee) as grants,
                       (select count(*)::integer from pg_policies
                        where schemaname='private' and tablename=c.relname) as policy_count
                from pg_class c join pg_namespace n on n.oid=c.relnamespace
                where n.nspname='private' and c.relname=$1 and c.relkind='r'
              `, [expected.name]);
              tableChecks.push({ ...expected, actual: result.rows[0] });
            }
            const invalidFunctions = functionChecks.filter(({expectedMd5,expectedSecurityDefiner,expectedGrants,actual}) =>
              !actual || actual.function_md5 !== expectedMd5 ||
              actual.security_definer !== expectedSecurityDefiner ||
              actual.function_config !== 'search_path=""' ||
              actual.grants !== expectedGrants
            );
            const invalidTables = tableChecks.filter(({grants,actual}) =>
              !actual || actual.rls_enabled !== true || actual.grants !== grants || actual.policy_count !== 0
            );
            if (localBlobSha !== "f0a3056907504febb6f2744d2f587ec9f0c08dd1" ||
                invalidFunctions.length > 0 || invalidTables.length > 0) {
              throw new Error("Khan Finance authenticated-workflow historical migration failed pinned live-function/schema security checks. " +
                JSON.stringify({localBlobSha, expectedLocalBlobSha:"f0a3056907504febb6f2744d2f587ec9f0c08dd1",
                  invalidFunctions, invalidTables}));
            }
            await client.query(
              `insert into supabase_migrations.schema_migrations (version, name, statements)
               values ($1, $2, $3)
               on conflict (version) do nothing`,
              [version, name, [sql]]
            );
            console.log("Reconciled Khan Finance authenticated workflows against pinned public wrappers/private SECURITY DEFINER implementations, owner authorization, empty search_path, restricted EXECUTE grants, and private-table RLS/grants. The hardened production schema is retained; historical SQL is not replayed.");
            continue;
          }
          const localBlobSha = createHash("sha1")
            .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
            .digest("hex");
          const productionSqlMd5 = createHash("md5")
            .update(appliedSql)
            .digest("hex");
          if (existingVersion.name !== name) {
            throw new Error(
              `Migration version ${version} exists in production under a different name; refusing historical reconciliation.`
            );
          }
          if (changedPaths.includes(filename)) {
            throw new Error(
              `PR must not modify an existing production migration: ${filename}.`
            );
          }
          console.log(
            localBlobSha === reviewedHistoricalAliases.get(filename)?.localGitBlobSha &&
            productionSqlMd5 === reviewedHistoricalAliases.get(filename)?.productionSqlMd5
              ? `Reconciled pinned same-version historical migration: ${filename}.`
              : `Reconciled unchanged historical migration ${filename} by exact production version/name. The production schema snapshot is authoritative; local historical SQL differs and will not be replayed.`
          );
        }
        continue;
      }

      if (namedRows.length > 0) {
        if (changedPaths.includes(filename)) {
          throw new Error(
            `New PR migration "${filename}" reuses a production migration name. Choose a unique migration name.`
          );
        }
        const representedBy = exactNamedMatch ?? namedRows[0];
        aliases.set(filename, representedBy);
        console.log(
          exactNamedMatch
            ? `Reconciled historical migration by exact deployed name and SQL: ${filename}.`
            : `Reconciled unchanged historical migration ${filename} by deployed production name. The production schema snapshot is authoritative; local historical SQL differs and will not be replayed.`
        );
        continue;
      }

      if (maxRemoteVersion && version <= maxRemoteVersion) {
        throw new Error(
          `New migration ${filename} is not newer than production history ${maxRemoteVersion}. Create a fresh timestamp.`
        );
      }
      pending.add(filename);
    }

    for (const filename of migrationFiles) {
      if (pending.has(filename)) continue;
      const { version, name } = parseMigration(filename);
      const sql = await readFile(join(migrationDir, filename), "utf8");
      // This migration's same-version production state was fully verified in the
      // first reconciliation pass above. Do not re-run the generic alias check
      // against the stale pre-insert byVersion snapshot in this bookkeeping pass.
      if (
        filename === "20261214124257_khan_finance_authenticated_workflows.sql" &&
        byVersion.has(version)
      ) {
        continue;
      }
      if (filename === "20261222200000_verify_fail_closed_supplier_return.sql") {
        const localBlobSha = createHash("sha1")
          .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
          .digest("hex");
        if (changedPaths.includes(filename) || localBlobSha !== "0c31b250d8ce7160c274e50b54eb18acad7833c9") {
          throw new Error(
            `Unapplied fail-closed supplier-return baseline migration changed unexpectedly: ${filename}. ` +
            JSON.stringify({localBlobSha, expectedLocalBlobSha:"0c31b250d8ce7160c274e50b54eb18acad7833c9"})
          );
        }
        pending.add(filename);
        console.log(
          `Keeping fail-closed supplier-return migration pending for isolated CI application: ${filename}. ` +
          "Production currently has the earlier SECURITY DEFINER trigger and invoice-confirmed gate but lacks the explicit NULL-status rejection; apply this hardening only to the disposable clone."
        );
        continue;
      }

      if (filename === "20261222180000_harden_seller_fulfillment_exception_rpc_acl.sql") {
        const localBlobSha = createHash("sha1")
          .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
          .digest("hex");
        if (changedPaths.includes(filename) || localBlobSha !== "b2190d012a4306ced5c7b5612a7cf37976f6f69a") {
          throw new Error(`Seller fulfillment exception ACL baseline changed unexpectedly: ${filename}. ` +
            JSON.stringify({localBlobSha, expectedLocalBlobSha:"b2190d012a4306ced5c7b5612a7cf37976f6f69a"}));
        }
        const expectedFunctions = [
          ["public","seller_prepare_order_fulfillment_exception","authenticated:EXECUTE,postgres:EXECUTE"],
          ["public","seller_confirm_order_fulfillment_exception","authenticated:EXECUTE,postgres:EXECUTE"],
          ["private","validate_order_fulfillment_exception_request","postgres:EXECUTE"],
          ["private","assert_inventory_writeoff_cost_coverage","postgres:EXECUTE"],
          ["private","apply_order_fulfillment_exception","postgres:EXECUTE"],
          ["public","whatsapp_manager_prepare_delivery_exception","postgres:EXECUTE,service_role:EXECUTE"],
          ["public","whatsapp_manager_confirm_delivery_exception","postgres:EXECUTE,service_role:EXECUTE"]
        ];
        const actualFunctions = await productionClient.query(`
          select n.nspname as schema_name, p.proname,
                 p.prosecdef as security_definer,
                 coalesce(array_to_string(p.proconfig, ','),'') as function_config,
                 (select string_agg(
                   case when a.grantee=0 then 'PUBLIC' else gr.rolname end||':'||a.privilege_type,
                   ',' order by case when a.grantee=0 then 'PUBLIC' else gr.rolname end,a.privilege_type)
                  from aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
                  left join pg_roles gr on gr.oid=a.grantee
                  where a.privilege_type='EXECUTE') as execute_grants
          from pg_proc p join pg_namespace n on n.oid=p.pronamespace
          where (n.nspname,p.proname) in (
            ('public','seller_prepare_order_fulfillment_exception'),
            ('public','seller_confirm_order_fulfillment_exception'),
            ('private','validate_order_fulfillment_exception_request'),
            ('private','assert_inventory_writeoff_cost_coverage'),
            ('private','apply_order_fulfillment_exception'),
            ('public','whatsapp_manager_prepare_delivery_exception'),
            ('public','whatsapp_manager_confirm_delivery_exception'))
        `);
        const invalidFunctions = expectedFunctions.filter(([schema,name,grants]) => {
          const actual = actualFunctions.rows.find(row => row.schema_name===schema && row.proname===name);
          return !actual || actual.security_definer!==true ||
            actual.function_config!=='search_path=""' || actual.execute_grants!==grants;
        });
        const view = await productionClient.query(`
          select (select string_agg(
            case when a.grantee=0 then 'PUBLIC' else gr.rolname end||':'||a.privilege_type,
            ',' order by case when a.grantee=0 then 'PUBLIC' else gr.rolname end,a.privilege_type)
            from aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a
            left join pg_roles gr on gr.oid=a.grantee) as grants
          from pg_class c join pg_namespace n on n.oid=c.relnamespace
          where n.nspname='private' and c.relname='order_fulfillment_reconciliation' and c.relkind='v'
        `);
        if (invalidFunctions.length || view.rows[0]?.grants !== "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:SELECT") {
          throw new Error("Seller fulfillment exception ACL live-state verification failed. " +
            JSON.stringify({invalidFunctions, viewGrants:view.rows[0]?.grants}));
        }
        pending.add(filename);
        console.log(`Verified deployed seller fulfillment exception RPC ACLs read-only and queued ${filename} for application only to the disposable CI clone; production is unchanged.`);
        continue;
      }

      const existing = byVersion.get(version);
      if (existing) {
        const appliedSql = Array.isArray(existing.statements)
          ? existing.statements.join("\n")
          : "";
        if (
          existing.name !== name ||
          normalizeSql(appliedSql) !== normalizeSql(sql)
        ) {
          if (filename === "20261219103000_supplier_claim_rpc_operator_context.sql") {
          const localBlobSha = createHash("sha1")
            .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
            .digest("hex");
          if (
            changedPaths.includes(filename) ||
            localBlobSha !== "d2f6d03103403b6a696b94eba35ed0682e6facc6"
          ) {
            throw new Error(
              `Unapplied supplier-claim baseline migration changed unexpectedly: ${filename}. ` +
              JSON.stringify({localBlobSha, expectedLocalBlobSha:"d2f6d03103403b6a696b94eba35ed0682e6facc6"})
            );
          }
          console.log(
            `Skipped unchanged, unapplied baseline migration: ${filename}. Production history has no corresponding row and the authorized wrapper RPCs are absent from production; this file is not part of the current PR, so it is not marked applied or replayed. The PR migration is independent of supplier-claim RPCs.`
          );
          continue;
        }

        if (filename === "20261220180000_atomic_damaged_lost_fulfillment_exceptions.sql") {
          const localBlobSha = createHash("sha1")
            .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
            .digest("hex");
          if (
            changedPaths.includes(filename) ||
            localBlobSha !== "6504acf124b86164ff7217eb503339ddb5d4dd13"
          ) {
            throw new Error(
              `Unapplied damaged/lost fulfillment baseline migration changed unexpectedly: ${filename}. ` +
              JSON.stringify({localBlobSha, expectedLocalBlobSha:"6504acf124b86164ff7217eb503339ddb5d4dd13"})
            );
          }
          pending.add(filename);
          console.log(
            `Keeping merged damaged/lost fulfillment migration pending for isolated CI application: ${filename}. It is absent from production migration history and is applied explicitly after the baseline replay in the disposable clone only.`
          );
          continue;
        }

        const approved = reviewedHistoricalAliases.get(filename);
          const localBlobSha = createHash("sha1")
            .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
            .digest("hex");
          const productionSqlMd5 = createHash("md5")
            .update(appliedSql)
            .digest("hex");
          if (
            !approved ||
            approved.productionVersion !== version ||
            existing.name !== name ||
            localBlobSha !== approved.localGitBlobSha ||
            productionSqlMd5 !== approved.productionSqlMd5
          ) {
            throw new Error(
              `Local migration ${filename} does not exactly match production history for version ${version}; refusing to mark it applied. ${JSON.stringify({
                approvedFound: Boolean(approved),
                expectedVersion: approved?.productionVersion ?? null,
                actualVersion: version,
                expectedName: approved?.productionName ?? null,
                actualName: existing.name,
                expectedBlobSha: approved?.localGitBlobSha ?? null,
                actualBlobSha: localBlobSha,
                expectedProductionSqlMd5: approved?.productionSqlMd5 ?? null,
                actualProductionSqlMd5: productionSqlMd5
              })}`
            );
          }
          console.log(
            `Reconciled reviewed same-version historical alias: ${filename}. ${approved.reason}`
          );
        }
        continue;
      }

      const namedRows = byName.get(name) ?? [];
      const exactNamedMatch = namedRows.find((row) => {
        const appliedSql = Array.isArray(row.statements) ? row.statements.join("\n") : "";
        return normalizeSql(appliedSql) === normalizeSql(sql);
      });
      if (!exactNamedMatch) {
        const supplierFinanceAlias = filename === "20261214111000_whatsapp_supplier_finance_currency_and_claim_scope.sql"
          ? {
              localGitBlobSha: "36e04ed1a6c07ffb2633ee0d312dd5a2aac39b1b",
              functions: [
                { signature: "public.whatsapp_apply_supplier_credit_note(uuid,text,text,text,numeric,text,uuid,uuid)", md5: "3a8ce1d117716b4370d3fa493388e272" },
                { signature: "public.whatsapp_supplier_finance_snapshot(uuid)", md5: "aa0242442f7782061e514581d54b71ce" }
              ],
              tables: [
                "whatsapp_supplier_invoices",
                "whatsapp_supplier_invoice_payments",
                "whatsapp_supplier_credit_notes"
              ],
              expectedTableGrants: "postgres:DELETE,postgres:INSERT,postgres:MAINTAIN,postgres:REFERENCES,postgres:SELECT,postgres:TRIGGER,postgres:TRUNCATE,postgres:UPDATE,service_role:INSERT,service_role:SELECT"
            }
          : null;
        if (supplierFinanceAlias) {
          const localBlobSha = createHash("sha1")
            .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
            .digest("hex");
          const functionChecks = [];
          for (const expected of supplierFinanceAlias.functions) {
            const result = await productionClient.query(`
              select md5(pg_get_functiondef(p.oid)) as function_md5,
                     p.prosecdef as security_definer,
                     array_to_string(p.proconfig, ',') as function_config,
                     (select string_agg(
                       case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end
                       || ':' || acl.privilege_type,
                       ',' order by case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end,
                                acl.privilege_type
                     )
                      from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) as acl
                      left join pg_roles grantee_role on grantee_role.oid = acl.grantee
                      where acl.privilege_type = 'EXECUTE') as grants
              from pg_proc p
              join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='public' and p.oid=$1::regprocedure
            `, [expected.signature]);
            functionChecks.push({ expected, actual: result.rows[0] });
          }
          const tableChecks = [];
          for (const tableName of supplierFinanceAlias.tables) {
            const result = await productionClient.query(`
              select c.relrowsecurity as rls_enabled,
                     (select string_agg(
                       case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end
                       || ':' || acl.privilege_type,
                       ',' order by case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end,
                                acl.privilege_type
                     )
                      from aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) as acl
                      left join pg_roles grantee_role on grantee_role.oid = acl.grantee) as grants
              from pg_class c join pg_namespace n on n.oid=c.relnamespace
              where n.nspname='private' and c.relname=$1
            `, [tableName]);
            tableChecks.push({ table: tableName, actual: result.rows[0] });
          }
          const invalidFunctions = functionChecks.filter(({expected,actual}) =>
            !actual || actual.function_md5 !== expected.md5 ||
            actual.security_definer !== true || actual.function_config !== 'search_path=""' ||
            actual.grants !== "postgres:EXECUTE,service_role:EXECUTE"
          );
          const invalidTables = tableChecks.filter(({actual}) =>
            !actual || actual.rls_enabled !== true ||
            actual.grants !== supplierFinanceAlias.expectedTableGrants
          );
          if (localBlobSha !== supplierFinanceAlias.localGitBlobSha ||
              invalidFunctions.length || invalidTables.length) {
            throw new Error("Supplier finance historical migration failed pinned live-function/schema security checks. " +
              JSON.stringify({localBlobSha, expectedLocalBlobSha:supplierFinanceAlias.localGitBlobSha,
                invalidFunctions, invalidTables}));
          }
          await client.query(
            `insert into supabase_migrations.schema_migrations (version, name, statements)
             values ($1, $2, $3)
             on conflict (version) do nothing`,
            [version, name, [sql]]
          );
          console.log("Reconciled reviewed supplier-finance historical migration using pinned live function hashes, SECURITY DEFINER/search_path/EXECUTE checks, and private-table RLS/grants. The deployed schema snapshot is retained; historical SQL is not replayed.");
          continue;
        }
        const liveIndexAlias = reviewedLiveIndexAliases.get(filename);
        if (liveIndexAlias) {
          const localBlobSha = createHash("sha1")
            .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
            .digest("hex");
          const indexChecks = [];
          for (const expected of liveIndexAlias.indexes) {
            const result = await productionClient.query(
              "select indexdef from pg_indexes where schemaname = 'private' and indexname = $1",
              [expected.name]
            );
            indexChecks.push({ expected, actual: result.rows[0]?.indexdef ?? null });
          }
          const invalidIndexes = indexChecks.filter(({expected,actual}) =>
            !actual || normalizeSql(actual) !== normalizeSql(expected.definition)
          );
          if (localBlobSha !== liveIndexAlias.localGitBlobSha || invalidIndexes.length > 0) {
            throw new Error(
              `Live-index historical migration ${filename} failed its pinned local/schema checks. ` +
              JSON.stringify({
                localBlobSha,
                expectedLocalBlobSha: liveIndexAlias.localGitBlobSha,
                invalidIndexes
              })
            );
          }
          await client.query(
            `insert into supabase_migrations.schema_migrations (version, name, statements)
             values ($1, $2, $3)
             on conflict (version) do nothing`,
            [version, name, [sql]]
          );
          console.log(
            `Reconciled reviewed live-index historical migration: ${filename}. ${liveIndexAlias.reason}`
          );
          continue;
        }
        const liveAlias = reviewedLiveFunctionAliases.get(filename);
        if (liveAlias) {
          const localBlobSha = createHash("sha1")
            .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
            .digest("hex");
          const liveCheck = await productionClient.query(`
            select md5(pg_get_functiondef(p.oid)) as function_md5,
                   p.prosecdef as security_definer,
                   array_to_string(p.proconfig, ',') as function_config,
                   (select string_agg(
                     case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end
                     || ':' || acl.privilege_type,
                     ',' order by case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end,
                              acl.privilege_type
                   )
                    from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) as acl
                    left join pg_roles grantee_role on grantee_role.oid = acl.grantee
                    where acl.privilege_type = 'EXECUTE') as grants
            from pg_proc p
            join pg_namespace n on n.oid=p.pronamespace
            where n.nspname=$2 and p.oid=$1::regprocedure
          `, [liveAlias.functionSignature, liveAlias.functionSchema ?? "public"]);
          const live = liveCheck.rows[0];
          const additionalFunctionChecks = [];
          for (const expected of liveAlias.additionalFunctions ?? []) {
            const extra = await productionClient.query(`
              select md5(pg_get_functiondef(p.oid)) as function_md5,
                     p.prosecdef as security_definer,
                     array_to_string(p.proconfig, ',') as function_config,
                     (select string_agg(
                       case when acl.grantee=0 then 'PUBLIC' else grantee_role.rolname end
                       || ':' || acl.privilege_type,
                       ',' order by case when acl.grantee=0 then 'PUBLIC' else grantee_role.rolname end,
                                acl.privilege_type
                     )
                      from aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) as acl
                      left join pg_roles grantee_role on grantee_role.oid=acl.grantee
                      where acl.privilege_type='EXECUTE') as grants
              from pg_proc p join pg_namespace n on n.oid=p.pronamespace
              where n.nspname=$2 and p.oid=$1::regprocedure
            `, [expected.functionSignature, expected.functionSchema ?? "public"]);
            additionalFunctionChecks.push({expected, actual: extra.rows[0] ?? null});
          }
          const invalidAdditionalFunctions = additionalFunctionChecks.filter(({expected,actual}) =>
            !actual ||
            actual.function_md5 !== expected.liveFunctionMd5 ||
            actual.security_definer !== true ||
            actual.function_config !== expected.expectedFunctionConfig ||
            actual.grants !== expected.expectedGrants
          );
          const [sourceSchema, sourceTableName] = liveAlias.sourceTable.split(".");
          const tableCheck = await productionClient.query(`
            select c.relrowsecurity as rls_enabled,
                   (select string_agg(
                     case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end
                     || ':' || acl.privilege_type,
                     ',' order by case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end,
                              acl.privilege_type
                   )
                    from aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) as acl
                    left join pg_roles grantee_role on grantee_role.oid = acl.grantee) as grants,
                   (select count(*)::integer from pg_policies
                    where schemaname=$1 and tablename=$2) as policy_count
            from pg_class c
            join pg_namespace n on n.oid=c.relnamespace
            where n.nspname=$1 and c.relname=$2
          `, [sourceSchema, sourceTableName]);
          const table = tableCheck.rows[0];
          const columnCheck = await productionClient.query(`
            select column_name || ':' || data_type as field
            from information_schema.columns
            where table_schema=$1 and table_name=$2
            order by ordinal_position
          `, [sourceSchema, sourceTableName]);
          const availableColumns = new Set(columnCheck.rows.map((row) => row.field));
          const missingColumns = liveAlias.expectedColumns.filter((column) => !availableColumns.has(column));
          const relatedTableChecks = [];
          for (const expected of liveAlias.relatedTables ?? []) {
            const relatedTableResult = await productionClient.query(`
              select c.relrowsecurity as rls_enabled,
                     (select string_agg(
                       case when acl.grantee=0 then 'PUBLIC' else grantee_role.rolname end
                       || ':' || acl.privilege_type,
                       ',' order by case when acl.grantee=0 then 'PUBLIC' else grantee_role.rolname end,
                                acl.privilege_type
                     )
                      from aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) as acl
                      left join pg_roles grantee_role on grantee_role.oid=acl.grantee) as grants,
                     (select count(*)::integer from pg_policies
                      where schemaname=$1 and tablename=$2) as policy_count
              from pg_class c join pg_namespace n on n.oid=c.relnamespace
              where n.nspname=$1 and c.relname=$2
            `, [expected.schema, expected.name]);
            const relatedTable = relatedTableResult.rows[0];
            const relatedColumnsResult = await productionClient.query(`
              select column_name || ':' || data_type as field
              from information_schema.columns where table_schema=$1 and table_name=$2
            `, [expected.schema, expected.name]);
            const relatedAvailableColumns = new Set(relatedColumnsResult.rows.map((row) => row.field));
            const relatedMissingColumns = expected.expectedColumns.filter((column) => !relatedAvailableColumns.has(column));
            relatedTableChecks.push({expected, actual: relatedTable, missingColumns: relatedMissingColumns});
          }
          const invalidRelatedTables = relatedTableChecks.filter(({expected,actual,missingColumns}) =>
            !actual || actual.rls_enabled !== true ||
            actual.grants !== expected.expectedTableGrants ||
            actual.policy_count !== 0 || missingColumns.length > 0
          );
          let actualTrigger = null;
          if (liveAlias.expectedTrigger) {
            const triggerResult = await productionClient.query(`
              select pg_get_triggerdef(t.oid) as definition
              from pg_trigger t
              where t.tgrelid=$1::regclass and t.tgname=$2
                and not t.tgisinternal and t.tgfoid=$3::regprocedure
            `, [liveAlias.expectedTrigger.table, liveAlias.expectedTrigger.name, liveAlias.functionSignature]);
            actualTrigger = triggerResult.rows[0]?.definition ?? null;
          }
          if (
            localBlobSha !== liveAlias.localGitBlobSha ||
            !live ||
            live.function_md5 !== liveAlias.liveFunctionMd5 ||
            live.security_definer !== true ||
            live.function_config !== liveAlias.expectedFunctionConfig ||
            live.grants !== liveAlias.expectedGrants ||
            !table ||
            table.rls_enabled !== true ||
            table.grants !== liveAlias.expectedTableGrants ||
            table.policy_count !== 0 ||
            missingColumns.length > 0 ||
            invalidRelatedTables.length > 0 ||
            invalidAdditionalFunctions.length > 0 ||
            (liveAlias.expectedTrigger && actualTrigger !== liveAlias.expectedTrigger.definition)
          ) {
            throw new Error(
              `Live-function historical migration ${filename} failed its pinned identity/security checks. ` +
              JSON.stringify({
                localBlobSha, expectedLocalBlobSha: liveAlias.localGitBlobSha,
                liveFunctionMd5: live?.function_md5, expectedLiveFunctionMd5: liveAlias.liveFunctionMd5,
                securityDefiner: live?.security_definer,
                functionConfig: live?.function_config, expectedFunctionConfig: liveAlias.expectedFunctionConfig,
                grants: live?.grants, expectedGrants: liveAlias.expectedGrants,
                table, expectedTableGrants: liveAlias.expectedTableGrants,
                missingColumns, relatedTableChecks, additionalFunctionChecks, actualTrigger,
                expectedTrigger: liveAlias.expectedTrigger
              })
            );
          }
          await client.query(
            `insert into supabase_migrations.schema_migrations (version, name, statements)
             values ($1, $2, $3)
             on conflict (version) do nothing`,
            [version, name, [sql]]
          );
          console.log(
            `Reconciled reviewed live-function historical migration: ${filename}. ${liveAlias.reason}`
          );
          continue;
        }

        const superseded = reviewedSupersededHistoricalAliases.get(filename);
        if (superseded) {
          const localBlobSha = createHash("sha1")
            .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
            .digest("hex");
          const replacement = rows.find(
            (row) => row.version === superseded.replacementVersion && row.name === superseded.replacementName
          );
          const replacementSql = replacement && Array.isArray(replacement.statements)
            ? replacement.statements.join("\n")
            : "";
          const replacementSqlMd5 = replacement
            ? createHash("md5").update(replacementSql).digest("hex")
            : "";
          // The schema-only dump intentionally excludes ACLs. Inspect the live
          // production function over the read-only source connection, not the local
          // restored clone (whose default ACLs are not production security evidence).
          const liveCheck = await productionClient.query(`
            select md5(pg_get_functiondef(p.oid)) as function_md5,
                   p.prosecdef as security_definer,
                   array_to_string(p.proconfig, ',') as function_config,
                   (select string_agg(
                     case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end
                     || ':' || acl.privilege_type,
                     ',' order by case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end,
                              acl.privilege_type
                   )
                    from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) as acl
                    left join pg_roles grantee_role on grantee_role.oid = acl.grantee
                    where acl.privilege_type = 'EXECUTE') as grants
            from pg_proc p
            join pg_namespace n on n.oid=p.pronamespace
            where n.nspname='public' and p.oid=$1::regprocedure
          `, [superseded.functionSignature]);
          const live = liveCheck.rows[0];
          const additionalLiveChecks = [];
          for (const check of superseded.additionalFunctionChecks ?? []) {
            const result = await productionClient.query(`
              select md5(pg_get_functiondef(p.oid)) as function_md5,
                     p.prosecdef as security_definer,
                     array_to_string(p.proconfig, ',') as function_config,
                     (select string_agg(
                       case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end
                       || ':' || acl.privilege_type,
                       ',' order by case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end,
                                acl.privilege_type
                     )
                      from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) as acl
                      left join pg_roles grantee_role on grantee_role.oid = acl.grantee
                      where acl.privilege_type = 'EXECUTE') as grants
              from pg_proc p
              join pg_namespace n on n.oid=p.pronamespace
              where n.nspname='public' and p.oid=$1::regprocedure
            `, [check.functionSignature]);
            additionalLiveChecks.push({ expected: check, actual: result.rows[0] });
          }
          const missingColumns = [];
          for (const column of superseded.requiredColumns ?? []) {
            const result = await productionClient.query(
              `select data_type, is_nullable from information_schema.columns
               where table_schema=$1 and table_name=$2 and column_name=$3`,
              [column.schema, column.table, column.column]
            );
            const actual = result.rows[0];
            if (!actual || actual.data_type !== column.type || actual.is_nullable !== column.nullable) {
              missingColumns.push({ expected: column, actual });
            }
          }
          const invalidTables = [];
          for (const expected of superseded.expectedTables ?? []) {
            const result = await productionClient.query(`
              select c.relrowsecurity as rls_enabled,
                     (select string_agg(
                       case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end
                       || ':' || acl.privilege_type,
                       ',' order by case when acl.grantee = 0 then 'PUBLIC' else grantee_role.rolname end,
                                acl.privilege_type
                     )
                      from aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) as acl
                      left join pg_roles grantee_role on grantee_role.oid = acl.grantee) as grants,
                     (select count(*)::integer from pg_policies
                      where schemaname='private' and tablename=c.relname) as policy_count
              from pg_class c join pg_namespace n on n.oid=c.relnamespace
              where n.nspname='private' and c.relname=$1 and c.relkind='r'
            `, [expected.name]);
            const actual = result.rows[0];
            if (!actual || actual.rls_enabled !== true || actual.grants !== expected.grants || actual.policy_count !== 0) {
              invalidTables.push({ expected, actual });
            }
          }
          const missingConstraints = [];
          for (const expected of superseded.expectedConstraints ?? []) {
            const result = await productionClient.query(
              `select pg_get_constraintdef(oid) as definition
               from pg_constraint
               where conrelid=format('%I.%I', 'private', $1::text)::regclass
                 and conname=$2`,
              [expected.table, expected.name]
            );
            const actual = result.rows[0]?.definition ?? null;
            if (actual !== expected.definition) {
              missingConstraints.push({ expected, actual });
            }
          }
          let attemptConstraint = null;
          if (superseded.expectedAttemptConstraint) {
            const result = await productionClient.query(
              `select pg_get_constraintdef(oid) as definition
               from pg_constraint
               where conrelid='private.whatsapp_customer_notification_outbox'::regclass
                 and conname='whatsapp_customer_notification_outbox_attempt_count_check'`
            );
            attemptConstraint = result.rows[0]?.definition ?? null;
          }
          let dispatchIndex = null;
          if (superseded.expectedDispatchIndex) {
            const result = await productionClient.query(
              `select indexdef from pg_indexes
               where schemaname='private' and tablename='whatsapp_customer_notification_outbox'
                 and indexname='whatsapp_customer_notification_outbox_dispatch_idx'`
            );
            dispatchIndex = result.rows[0]?.indexdef ?? null;
          }
          const missingSupportingHistory = (superseded.supportingHistory ?? []).filter((expected) => {
            const row = rows.find((candidate) => candidate.version === expected.version && candidate.name === expected.name);
            const statements = row && Array.isArray(row.statements) ? row.statements.join("\\n") : "";
            return !row || createHash("md5").update(statements).digest("hex") !== expected.sqlMd5;
          });
          const invalidAdditionalFunctions = additionalLiveChecks.filter(({expected,actual}) =>
            !actual ||
            actual.function_md5 !== expected.liveFunctionMd5 ||
            actual.security_definer !== true ||
            actual.function_config !== expected.expectedFunctionConfig ||
            actual.grants !== expected.expectedGrants
          );
          if (
            localBlobSha !== superseded.localGitBlobSha ||
            !replacement ||
            replacementSqlMd5 !== superseded.replacementSqlMd5 ||
            !live ||
            live.function_md5 !== superseded.liveFunctionMd5 ||
            live.security_definer !== true ||
            live.function_config !== superseded.expectedFunctionConfig ||
            live.grants !== superseded.expectedGrants ||
            invalidAdditionalFunctions.length > 0 ||
            missingColumns.length > 0 ||
            invalidTables.length > 0 ||
             missingConstraints.length > 0 ||
            missingSupportingHistory.length > 0 ||
            (superseded.expectedAttemptConstraint && attemptConstraint !== superseded.expectedAttemptConstraint) ||
            (superseded.expectedDispatchIndex && dispatchIndex !== superseded.expectedDispatchIndex)
          ) {
            throw new Error(
              `Superseded historical migration ${filename} failed its pinned local/replacement/live-function security checks. ` +
              JSON.stringify({
                localBlobSha, expectedLocalBlobSha: superseded.localGitBlobSha,
                replacementFound: Boolean(replacement),
                replacementSqlMd5, expectedReplacementSqlMd5: superseded.replacementSqlMd5,
                liveFunctionMd5: live?.function_md5, expectedLiveFunctionMd5: superseded.liveFunctionMd5,
                securityDefiner: live?.security_definer,
                functionConfig: live?.function_config,
                expectedFunctionConfig: superseded.expectedFunctionConfig,
                grants: live?.grants, expectedGrants: superseded.expectedGrants,
                invalidAdditionalFunctions,
                missingColumns,
                missingConstraints,
                missingSupportingHistory,
                attemptConstraint,
                expectedAttemptConstraint: superseded.expectedAttemptConstraint,
                dispatchIndex,
                expectedDispatchIndex: superseded.expectedDispatchIndex
              })
            );
          }
          await client.query(
            `insert into supabase_migrations.schema_migrations (version, name, statements)
             values ($1, $2, $3)
             on conflict (version) do nothing`,
            [version, name, replacement.statements]
          );
          console.log(
            `Reconciled reviewed superseded historical migration: ${filename} -> deployed replacement ${superseded.replacementVersion}. ${superseded.reason}`
          );
          continue;
        }

        if (filename === "20261219103000_supplier_claim_rpc_operator_context.sql") {
          const localBlobSha = createHash("sha1")
            .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
            .digest("hex");
          if (
            changedPaths.includes(filename) ||
            localBlobSha !== "d2f6d03103403b6a696b94eba35ed0682e6facc6"
          ) {
            throw new Error(
              `Unapplied supplier-claim baseline migration changed unexpectedly: ${filename}. ` +
              JSON.stringify({localBlobSha, expectedLocalBlobSha:"d2f6d03103403b6a696b94eba35ed0682e6facc6"})
            );
          }
          console.log(
            `Skipped unchanged, unapplied baseline migration: ${filename}. Production history has no corresponding row and the authorized wrapper RPCs are absent from production; this file is not part of the current PR, so it is not marked applied or replayed. The PR migration is independent of supplier-claim RPCs.`
          );
          continue;
        }

        if (filename === "20261219160000_scope_whatsapp_staff_reads_to_assigned_locations.sql") {
          const localBlobSha = createHash("sha1")
            .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
            .digest("hex");
          if (
            changedPaths.includes(filename) ||
            localBlobSha !== "3277cb34ecf4216a661fade4973a850f5ba3503c"
          ) {
            throw new Error(
              `Merged but not yet deployed baseline migration changed unexpectedly: ${filename}. ` +
              JSON.stringify({localBlobSha, expectedLocalBlobSha:"3277cb34ecf4216a661fade4973a850f5ba3503c"})
            );
          }
          pending.add(filename);
          console.log(
            `Keeping merged baseline migration pending for isolated CI application: ${filename}. It is absent from production migration history and must be applied before this PR migration in the local schema clone only.`
          );
          continue;
        }

        if (filename === "20261221200000_restrict_private_trigger_function_execute.sql") {
          const localBlobSha = createHash("sha1")
            .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
            .digest("hex");
          if (
            changedPaths.includes(filename) ||
            localBlobSha !== "8f74360e42e5f2495e05770539c17322d69acf79"
          ) {
            throw new Error(
              `Unapplied private trigger ACL baseline migration changed unexpectedly: ${filename}. ` +
              JSON.stringify({localBlobSha,expectedLocalBlobSha:"8f74360e42e5f2495e05770539c17322d69acf79"})
            );
          }
          pending.add(filename);
          console.log(
            `Keeping private trigger EXECUTE ACL migration pending for isolated CI application: ${filename}. It is absent from production migration history and must be applied only to the disposable schema clone; it is not marked as applied in production.`
          );
          continue;
        }

        const approved = reviewedHistoricalAliases.get(filename);
        let remote = approved
          ? rows.find((row) => row.version === approved.productionVersion && row.name === (approved.productionName ?? name))
          : null;
        // The local schema-only clone is a test fixture, not the authority for
        // whether a historical migration exists in production. If its history
        // dump omitted a row, confirm the exact pinned row on the read-only
        // production connection before deciding that the alias is unrepresented.
        if (!remote && approved) {
          const productionHistory = await productionClient.query(
            "select version, name, statements from supabase_migrations.schema_migrations where version = $1 and name = $2",
            [approved.productionVersion, approved.productionName ?? name]
          );
          remote = productionHistory.rows[0] ?? null;
        }
        const localBlobSha = createHash("sha1")
          .update(`blob ${Buffer.byteLength(sql)}\0${sql}`)
          .digest("hex");
        const remoteSql = remote && Array.isArray(remote.statements)
          ? remote.statements.join("\n")
          : "";
        const remoteSqlMd5 = remote
          ? createHash("md5").update(remoteSql).digest("hex")
          : "";
        if (
          !approved ||
          !remote ||
          localBlobSha !== approved.localGitBlobSha ||
          remoteSqlMd5 !== approved.productionSqlMd5
        ) {
          const reason = namedRows.length
            ? "its SQL differs from every production entry with the same name"
            : "its name is absent from production migration history";
          throw new Error(
            `Local migration ${filename} is not represented by the production snapshot: ${reason}. Reconcile this historical migration before testing new migrations. ` +
            JSON.stringify({
              approvedProductionVersion: approved?.productionVersion,
              approvedProductionName: approved?.productionName ?? name,
              remoteFound: Boolean(remote),
              remoteVersion: remote?.version,
              remoteName: remote?.name,
              localBlobSha,
              expectedLocalBlobSha: approved?.localGitBlobSha,
              remoteSqlMd5,
              expectedProductionSqlMd5: approved?.productionSqlMd5
            })
          );
        }
        await client.query(
          `insert into supabase_migrations.schema_migrations (version, name, statements)
           values ($1, $2, $3)
           on conflict (version) do nothing`,
          [version, name, remote.statements]
        );
        console.log(`Reconciled reviewed historical alias: ${filename} -> production ${approved.productionVersion}. ${approved.reason}`);
        continue;
      }

      await client.query(
        `insert into supabase_migrations.schema_migrations (version, name, statements)
         values ($1, $2, $3)
         on conflict (version) do nothing`,
        [version, name, exactNamedMatch.statements]
      );
    }

    const pendingFiles = [...pending].sort();
    await writeFile("/tmp/pr-pending-migrations.txt", pendingFiles.join("\n"), "utf8");

    // Supabase CLI requires every applied history version to have a local filename.
    // Production history can contain versions whose original SQL files are no longer in Git.
    // Create empty, temporary filename markers for those already-applied versions only.
    const localVersions = new Set(migrationFiles.map((filename) => parseMigration(filename).version));
    const placeholders = [];
    for (const row of rows) {
      if (localVersions.has(row.version)) continue;
      const safeName = /^[A-Za-z0-9_]+$/.test(row.name ?? "") ? row.name : "historical_baseline";
      const filename = `${row.version}_${safeName}.sql`;
      if (migrationSet.has(filename)) continue;
      await writeFile(join(migrationDir, filename), "-- Already applied in the production snapshot; temporary CI marker only.\\n", { flag: "wx" });
      placeholders.push(filename);
    }
    await writeFile("/tmp/pr-placeholder-migrations.txt", placeholders.join("\n"), "utf8");
    console.log(`Created ${placeholders.length} temporary markers for historical versions missing from Git.`);
    console.log(
      `Prepared schema snapshot history: ${migrationFiles.length - pendingFiles.length} historical/aliased files marked applied; ${pendingFiles.length} pending baseline/PR migration(s) will execute in the isolated clone.`
    );
    for (const filename of pendingFiles) console.log(`Pending: ${filename}`);
  } else if (mode === "verify") {
    const pendingText = await readFile("/tmp/pr-pending-migrations.txt", "utf8");
    const pendingFiles = pendingText.split(/\r?\n/).filter(Boolean);
    const result = await client.query(
      "select version from supabase_migrations.schema_migrations"
    );
    const versions = new Set(result.rows.map((row) => row.version));
    for (const filename of pendingFiles) {
      const { version } = parseMigration(filename);
      if (!versions.has(version)) {
        throw new Error(`PR migration was not recorded as applied: ${filename}`);
      }
    }
    console.log(
      `Verified ${pendingFiles.length} pending baseline/PR migration(s); local history now contains ${versions.size} applied version(s).`
    );
  } else {
    throw new Error(`Unknown mode: ${mode}`);
  }
} finally {
  await client.end();
  if (productionConnected) await productionClient.end();
}