# Reproducible database baseline

## Status

**Design/audit in progress — not a production deployment.**

The current CI workflow restores a schema-only snapshot of the live Supabase `public` and `private` schemas and imports migration-history rows into a disposable PostgreSQL 15 database. It then runs selected migrations and role-matrix/integration tests against that clone.

This is useful for validating changes against the current production shape, but it is **not** a clean-from-zero bootstrap.

## Why the current snapshot is not a baseline

The workflow currently uses:

- `pg_dump --schema=public --schema=private --schema-only --no-owner --no-privileges`
- a separate data-only dump of `supabase_migrations.schema_migrations`

Consequences:

1. Object owners are not restored.
2. ACLs/grants are not restored by the dump.
3. The workflow creates a small, explicit set of extension schemas/extensions before restoring; this is not yet a complete inventory of all production extension dependencies.
4. The restored schema is current-state DDL, not a replay of the repository's migration history from an empty database.
5. Historical migration aliases in `scripts/prepare_pr_migrations.mjs` are deliberately reconciled using pinned Git blob SHAs and deployed SQL checksums. Do not replace this with a version-only mapping or blindly replay old migration bodies over the current-state snapshot.

## First clone inventory (2026-12-21)

CI run [#1361](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50858128159) completed successfully, including the read-only catalog inventory against the disposable schema clone.

Observed structural results from that clone:

- 92 application tables and 20 views in `private`, plus one sequence.
- 5 tables and 1 view in `public`.
- RLS was enabled on all 97 application tables; none had FORCE RLS enabled.
- 11 RLS policies were present in the restored `public`/`private` schemas.
- 65 non-internal triggers were present in `public`/`private`.
- The test database reported 9 installed extensions; this is not yet a verified production extension manifest because the CI image and explicit setup contribute extensions.

**Important interpretation:** the clone is restored with `--no-owner --no-privileges`. Consequently, the reported `postgres` object owners and reconstructed/default ACL entries are artifacts of the clone, not evidence of production ownership or grants. The zero-row default-privileges result is likewise not evidence that production has no default privileges. The initial clone inventory is useful for object shape, RLS flags/policies, and trigger shape only.

The workflow now adds a separate catalog-only inventory step against the production connection with PostgreSQL `default_transaction_read_only=on`. It runs the same SELECT-only script and does not query application rows. Its output must be reviewed before the production owner/grant/extension manifest is considered verified.

## Required baseline design

A production-safe baseline must be built from a reviewed, versioned source and tested without production writes.

### 1. Inventory and capture

Capture and review, by schema:

- tables, partitioning, sequences, identity definitions and defaults
- primary/foreign/unique/check constraints and indexes
- views and materialized views, including security-invoker options
- functions, procedures, triggers and event triggers
- RLS enabled/forced flags and every policy
- object owners, schema privileges, table/column/function privileges and default privileges
- extensions, versions, schemas and required extension dependencies
- roles/role memberships needed by the application, without exporting credentials or auth secrets
- Supabase-managed dependencies that must be provisioned by the platform rather than recreated as application DDL

Do not export customer rows, auth users, tokens, secrets, payment data, or production business records into a baseline artifact.

### 2. Separate platform bootstrap from application schema

Document which resources are provided by Supabase/platform provisioning (for example, managed auth/storage/realtime schemas and service roles) and which objects are owned by this application.

The baseline must not attempt to create or alter Supabase-managed roles, system schemas, secrets, or production configuration blindly.

### 3. Establish a reviewed baseline cutoff

Choose a precise migration-history cutoff only after the captured schema and required privileges are independently reviewed. The baseline must state:

- cutoff version and rationale
- source commit and capture date
- PostgreSQL/Supabase compatibility target
- required extensions and versions
- owner/grant/RLS restoration strategy
- known platform prerequisites and exclusions

Only migration history represented by the baseline may be marked as already applied. Later migrations must execute in timestamp order.

### 4. Validate from an empty disposable database

A dedicated CI job should:

1. Provision a fresh PostgreSQL/Supabase-compatible test database.
2. Apply platform prerequisites.
3. Apply the versioned baseline.
4. Apply every migration after the cutoff in strict order.
5. Verify migration history has no missing, duplicate, or unrepresented versions.
6. Compare expected schema objects, owners, grants, RLS flags and policies against the reviewed manifest.
7. Run SQL role-matrix, integration, concurrency and browser tests.
8. Destroy the disposable database even when a step fails.

The existing production-schema-clone job should remain a separate compatibility lane until the clean bootstrap lane is proven.

## Release gates

Do not call the baseline complete until all are true:

- [ ] No production data or secrets are embedded in the baseline.
- [ ] Owners and required grants are represented and tested.
- [ ] RLS policies and security-definer function grants are represented and tested.
- [ ] Extension and platform prerequisites are explicit.
- [ ] Clean database bootstrap succeeds repeatedly.
- [ ] All post-cutoff migrations replay in order.
- [ ] Full SQL integration and authorization tests pass.
- [ ] The resulting schema/privilege manifest matches the reviewed expected manifest.
- [ ] Existing production-schema-clone compatibility tests still pass.

## Current known rollout boundary

The following migrations were previously tested on an isolated production-schema clone but were not confirmed as deployed to production:

- `20261219103000_supplier_claim_rpc_operator_context.sql`
- `20261219160000_scope_whatsapp_staff_reads_to_assigned_locations.sql`
- `20261219190000_harden_whatsapp_cancel_action.sql`
- `20261220180000_atomic_damaged_lost_fulfillment_exceptions.sql`

A passing isolated test is not production deployment approval. Do not deploy these migrations, alter production migration history, or repair production business records without separate explicit approval for that action.

## Immediate next engineering tasks

1. Build a read-only schema/privilege/extension inventory report from the current clone workflow.
2. Classify Supabase-managed versus application-owned objects.
3. Generate a reviewed manifest for owners, grants, RLS and extensions.
4. Select a baseline cutoff only after the manifest review.
5. Implement the clean bootstrap CI lane alongside—not in place of—the current clone lane.

## Production catalog inventory (2026-12-21, CI run #50860606712)

The read-only production inventory completed successfully after correcting the column-ACL query. The inventory connection used `default_transaction_read_only=on`; it queried PostgreSQL catalogs only and did not select business rows.

Observed production catalog facts:

- Non-system schemas: `auth`, `cron`, `extensions`, `graphql`, `graphql_public`, `net`, `pgbouncer`, `private`, `public`, `realtime`, `storage`, `supabase_migrations`, and `vault`.
- Schema ownership is mixed: Supabase-managed schemas are owned by `supabase_admin` (with `pgbouncer` owned by `pgbouncer`); `private` and `supabase_migrations` are owned by `postgres`; `public` is owned by `pg_database_owner`; `extensions` is owned by `postgres`.
- Production extension inventory returned 7 entries: `pg_cron 1.6.4` (pg_catalog), `pg_net 0.20.4`, `pg_stat_statements 1.11`, `pgcrypto 1.3`, `plpgsql 1.0` (pg_catalog), `supabase_vault 0.3.2` (vault), and `uuid-ossp 1.1`. Treat this as the observed extension manifest for this capture; verify compatibility/provisioning on the target clean-bootstrap platform before encoding install steps.
- Application relation inventory: 92 private tables, 20 private views, 1 private sequence; 5 public tables and 1 public view. The application relation-owner inventory returned 119 rows.
- RLS is enabled on all 97 application tables; FORCE RLS is disabled on all 97. There are 11 RLS policies and 65 non-internal triggers.
- ACL inventory returned 1,195 relation privilege rows and 7,531 column privilege rows; role-membership inventory returned 24 rows. Schema ACL inventory returned 38 rows; default-privilege inventory returned 0 rows.
- `private` schema USAGE is granted to `authenticated` and `service_role`, but not `anon`. `public` schema USAGE is granted to PUBLIC, `anon`, and `authenticated`.

### Security-definer grant review queue

The production inventory reports EXECUTE for `authenticated` on several SECURITY DEFINER `private.finance_*_impl` functions, and PUBLIC EXECUTE on a small set of private notification/catalog helper functions. The finance implementation migration deliberately moved these implementations into `private`, granted `authenticated` execution for use by public SECURITY INVOKER wrappers, and retains the owner check inside the SECURITY DEFINER implementation. Do not revoke these grants without redesigning and retesting the wrapper path. The PUBLIC grants on private trigger/helper functions also require function-type and call-path review; trigger-returning functions cannot be called as ordinary SQL functions. This catalog report is a review queue, not by itself proof of an exploitable vulnerability.

### CI run #50860606712 outcome

The run completed **SUCCESS**. Production metadata capture, schema-only dump, migration-history-only dump, and restore into the isolated clone passed. Supplier-claim, staff-read-scope, cancel-action, and atomic damaged/lost fulfillment integration/regression/concurrency tests passed.

The generic pending-baseline/PR migration replay and final local migration-history verification steps were skipped because `PR_MIGRATION_FILES` was empty for this commit (it changed audit/docs/workflow files, not migration SQL). Therefore this run is not proof of clean-from-zero bootstrap or full migration replay. The schema dump still uses `--no-owner --no-privileges`, so it does not reproduce production owners or ACLs.

The Pages deployment for the same commit also completed **SUCCESS**. No production migration, ACL repair, deployment, or business-data mutation occurred in this baseline audit run.


## Follow-up CI and trigger-helper review (2026-12-21, run #50861507944)

CI run [#50861507944](https://github.com/kisyatiabdul16-star/digital-business-setup/actions/runs/50861507944) completed **SUCCESS**. The production read-only metadata capture, schema/history dumps, isolated restore and audit all passed. The supplier-claim authorization matrix, staff read-scope matrix, cancel-action runtime tests, damaged/lost fulfillment integration/regression tests, and atomic concurrency test also passed.

As in the previous run, generic pending-baseline/PR migration replay and final migration-history verification were skipped because `PR_MIGRATION_FILES` was empty. This is an explicitly tested compatibility lane, not a clean-from-zero migration replay.

A follow-up read-only production catalog query inspected all seven private SECURITY DEFINER helpers that had PUBLIC EXECUTE in the ACL report. All seven are zero-argument PL/pgSQL functions returning `trigger`, owned by `postgres`, and each is attached to at least one expected table trigger:

- `enqueue_whatsapp_delivery_status_notification` → AFTER INSERT on `private.whatsapp_fulfillment_events`.
- `enqueue_whatsapp_order_status_notification` → AFTER UPDATE on `public.orders`.
- `ensure_inventory_default_location` → AFTER INSERT on `public.shops`.
- `queue_whatsapp_inventory_catalog_change` → AFTER INSERT/UPDATE/DELETE on `private.inventory_balances` and `private.inventory_product_settings`.
- `queue_whatsapp_product_catalog_change` → AFTER INSERT/UPDATE/DELETE on `public.products`.
- `queue_whatsapp_variant_catalog_change` → AFTER INSERT/UPDATE/DELETE on `public.product_variants`.
- `queue_whatsapp_variant_inventory_catalog_change` → AFTER INSERT/UPDATE/DELETE on `private.inventory_variant_balances`.

These are trigger entry points, not ordinary callable RPCs. In addition, the `private` schema does not grant USAGE to `PUBLIC` or `anon` (USAGE is granted to `authenticated` and `service_role`). Therefore the observed PUBLIC EXECUTE entries do not establish an anonymous direct-call path. No grant was revoked: retain these as trigger-only helpers unless a separate review identifies an actual exposed wrapper or unsafe call path. This finding is limited to these seven functions and does not clear other SECURITY DEFINER functions.


### Public SECURITY DEFINER RPC review and production compatibility gap

A read-only production catalog query found five application-facing `public` SECURITY DEFINER functions with EXECUTE for `authenticated` and `service_role`, but not `anon`:

- `seller_order_fulfillment_progress(uuid)`
- `seller_record_order_fulfillment_dispatch(uuid,uuid,jsonb,text)`
- `whatsapp_product_variant_save(uuid,uuid,text,jsonb,text,numeric)`
- `whatsapp_product_variant_set_active(uuid,uuid,boolean)`
- `whatsapp_product_variants_list(uuid)`

The inspected definitions use an empty `search_path`. Each checks `auth.uid()` before work. The seller order functions join the order to its shop and require `shops.owner_id = auth.uid()`; the product-variant functions require the authenticated user to own the active shop containing the product. This is a positive source-level review of these five functions only; it is not a blanket approval of all SECURITY DEFINER routines.

One compatibility gap is confirmed in the currently deployed production schema: `seller_record_order_fulfillment_dispatch` is the older good-units dispatch RPC and explicitly rejects nonzero damaged/lost quantities, directing them to a separate exception workflow. The separate seller and WhatsApp delivery-exception RPCs introduced by `20261220180000_atomic_damaged_lost_fulfillment_exceptions.sql` were not found in production, and the migration history query did not show that migration as applied. The progress RPC in production also still has its pre-exception definition. The only version among the checked set recorded in production history was `20261221170417`.

This means the atomic damaged/lost exception feature is proven on the isolated clone, but is **not yet available in production**. Do not route production UI or WhatsApp flows to those RPCs until the migration and dependent compatibility changes receive explicit rollout approval and are deployed/verified. No production mutation was made during this review.
