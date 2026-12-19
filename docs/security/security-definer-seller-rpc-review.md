# SECURITY DEFINER execution review — seller fulfillment and product variants

Audit date: 2026-12-19  
Project: `mrtfagryspzupulbutra`  
Scope: five live functions flagged by Supabase's `authenticated_security_definer_function_executable` advisor.  
Method: read-only PostgreSQL catalog inspection using `pg_get_functiondef`, ACL inspection, and `has_function_privilege`. No production changes.

## Result summary

The five warnings are not, by themselves, proof of an authorization bypass. All five functions are owned by `postgres`, are `SECURITY DEFINER`, use an empty `search_path`, and explicitly require a non-null `auth.uid()`. Each function resolves the requested order or product through `public.shops.owner_id = auth.uid()` before reading or mutating shop-owned data.

The live privilege check returned the same result for all five functions:

| Role | EXECUTE |
|---|---|
| `anon` | false |
| `authenticated` | true |
| `service_role` | true |
| `PUBLIC` | false |

Thus anonymous and inherited PUBLIC execution are not enabled. Authenticated execution is intentional for seller-facing RPC use, but the functions remain privileged database entry points and require regression coverage.

## Function-by-function review

### `public.seller_order_fulfillment_progress(uuid)`

- Requires `auth.uid()` and resolves the order only where the owning shop's `owner_id` equals the caller.
- Returns only fulfillment aggregates for that resolved shop/order.
- Uses fully qualified object names and `SET search_path TO ''`.
- Preliminary assessment: owner-scoped read path; no cross-shop read identified in the inspected body.

### `public.seller_record_order_fulfillment_dispatch(uuid,uuid,jsonb,text)`

- Requires `auth.uid()`, locks the requested order, and resolves it only through a shop owned by the caller.
- Validates tracked order items belong to the requested order, checks outstanding reservation, updates matching inventory balances, and writes movement/event rows under the resolved shop.
- Uses fully qualified names and an empty search path.
- Important separate integrity finding: the live production body currently returns `already_applied` for a matching request ID without comparing the incoming payload to the original payload. PR #26 proposes payload-bound idempotency, but that migration is not deployed. Until it is safely tested and deployed, request-ID reuse with altered payload remains an integrity concern. Do not treat the PR branch as live protection.
- Preliminary assessment: owner-scoped authorization is present; idempotency integrity is separately tracked in PR #26.

### `public.whatsapp_product_variant_save(uuid,uuid,text,jsonb,text,numeric)`

- Requires `auth.uid()`.
- Resolves product and shop through `public.shops.owner_id = auth.uid()` and requires active shop status.
- On update, constrains the variant by variant ID, product ID, and the already-resolved shop ID.
- Uses fully qualified names and an empty search path.
- Preliminary assessment: owner-scoped create/update path; no cross-shop mutation identified in the inspected body.

### `public.whatsapp_product_variant_set_active(uuid,uuid,boolean)`

- Requires `auth.uid()`.
- Resolves product through an active shop owned by the caller.
- Updates only a variant matching variant ID, product ID, and resolved shop ID.
- Uses fully qualified names and an empty search path.
- Preliminary assessment: owner-scoped update path; no cross-shop mutation identified in the inspected body.

### `public.whatsapp_product_variants_list(uuid)`

- Requires `auth.uid()`.
- Resolves the product through an active shop owned by the caller.
- Lists variants constrained by both resolved shop ID and requested product ID.
- Uses fully qualified names and an empty search path.
- Preliminary assessment: owner-scoped read path; no cross-shop read identified in the inspected body.

## Security decisions

1. Do not blindly revoke `authenticated` EXECUTE: these are seller-facing RPCs and revocation may break the seller interface.
2. Do not grant `anon` or `PUBLIC` execution. The live audit confirms neither currently has it.
3. Keep `auth.uid()` checks, owner/shop scoping, fully qualified names, and empty search paths as explicit invariants.
4. Add two-account negative tests for every function: account A must not read or mutate account B's order, product, or variant, including guessed UUIDs.
5. Add unauthenticated tests proving null `auth.uid()` is rejected.
6. Test inactive-shop behavior for the three product-variant functions.
7. For dispatch, test wrong-shop order IDs, wrong-order item IDs, untracked items, insufficient reservation, concurrent requests, and changed-payload request-ID reuse.
8. Review whether manager/staff users are intended to use these public seller RPCs. Current bodies authorize shop owners only; do not broaden access without an explicit role/permission policy and tests.
9. Re-run Supabase advisors after any future function/grant change. Review any changed ACLs rather than suppressing the advisor warning.

## Limitations

- This was a read-only source/ACL review, not a runtime adversarial test using two authenticated accounts.
- No production data mutation, function replacement, grant/revoke, migration, or deployment was performed.
- The five advisor warnings should remain visible until a reviewed hardening decision is implemented; the correct fix is not automatically to revoke authenticated execution.
- The separate customer-to-merchant sale-payment prohibition remains unchanged. These functions do not introduce customer payment collection, custody, transfer, verification, settlement, or refunds.
