-- Cover foreign-key lookups on tax assessments as finance records grow.
CREATE INDEX IF NOT EXISTS finance_tax_assessments_created_by_idx
  ON private.finance_tax_assessments (created_by);

CREATE INDEX IF NOT EXISTS finance_tax_assessments_journal_entry_idx
  ON private.finance_tax_assessments (journal_entry_id);

CREATE INDEX IF NOT EXISTS finance_tax_assessments_tax_profile_idx
  ON private.finance_tax_assessments (tax_profile_id);
