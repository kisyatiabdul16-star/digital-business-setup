# Khan WhatsApp V1 — Finance Ledger Integrity Review
Date: 2026-12-17

## Scope and safety
Read-only inspection of finance account, journal header, journal line constraints, trigger definitions, and current posted journal integrity. No production schema or data was changed. No test journals or transactions were inserted. No paid branch was created.

## Schema controls verified
- Finance account types constrained to asset, liability, equity, income, expense.
- Account currency constrained to three uppercase letters.
- Account code unique per shop.
- Journal entry reference and request ID unique per shop.
- Journal status constrained to draft, posted, reversed.
- Journal currency constrained to three uppercase letters.
- Each journal line must have exactly one positive side: debit or credit; both cannot be positive or zero.
- Journal lines reference an existing account and journal entry.
- Before journal-line insert/update, `private.finance_validate_journal_line_scope()` checks that line, journal, and account belong to the same shop and account currency matches journal currency.
- Deferred balance triggers run after journal header insert/update and journal line insert/update/delete. For posted entries, `private.finance_assert_journal_balanced()` requires positive equal debit and credit totals and checks shop scope.
- Posted/reversed journal lines are immutable; edits are rejected with guidance to use a reversing entry.
- Trigger functions use an empty search_path; the scope validator is SECURITY DEFINER.

## Current production integrity counts
- Posted journal entries: 0
- Posted entries unbalanced or with fewer than two lines: 0
- Cross-shop journal entries: 0
- Journal/account currency mismatch lines: 0
- Draft journal entries: 0
- Finance accounts without journal-line usage: 0

These counts are zero because this project currently has no posted finance journals or finance account rows in the audited scope. They do not constitute a successful live posting test.

## Important limitation
The database controls support balanced, same-shop, same-currency journals and immutable posted lines. However, there are no live journal rows with which to test posting, rollback, idempotency, or tenant isolation end-to-end. The current P&L JSON is not a Balance Sheet or a full account-level trial balance. No opening balances or account-balance report were verified.

## Next safe tests
When a no-cost isolated test database is available, seed disposable fixtures and test:
1. Valid two-line balanced journal posts.
2. Unbalanced journal is rejected at deferred constraint evaluation.
3. Zero-value and dual-sided lines are rejected.
4. Cross-shop account or line is rejected.
5. Currency mismatch is rejected.
6. Duplicate request/reference idempotency behavior is correct.
7. Posted/reversed journal line mutation is rejected; reversing journal remains possible.
8. Concurrent attempts do not create duplicate source journals.

Do not insert synthetic journals into the production project merely to test these cases.
