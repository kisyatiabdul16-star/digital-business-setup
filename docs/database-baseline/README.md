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
