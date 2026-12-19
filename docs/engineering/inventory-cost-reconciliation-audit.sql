-- READ-ONLY diagnostic. Safe to run with SELECT-only database access.
-- Reports sale_commit allocation / COGS journal gaps and adjustment_out
-- valuation / write-off journal gaps. It does not change inventory or finance data.

-- 1) Sale COGS: movement quantities must be fully allocated and the
-- order-item COGS journal must agree with the allocated amount.
WITH sale_movements AS (
  SELECT m.shop_id, m.reference_id AS order_id, m.order_item_id,
         sum(m.quantity)::bigint AS committed_qty,
         count(*)::bigint AS movement_count
  FROM private.inventory_movements m
  WHERE m.movement_type='sale_commit'
    AND m.reference_type='order'
    AND m.order_item_id IS NOT NULL
  GROUP BY m.shop_id,m.reference_id,m.order_item_id
),
allocations AS (
  SELECT a.shop_id,a.order_id,a.order_item_id,
         sum(a.quantity_allocated)::bigint AS allocated_qty,
         sum(a.total_cost)::numeric(24,6) AS allocated_cost,
         count(DISTINCT a.currency)::bigint AS allocation_currency_count
  FROM private.inventory_cost_source_sale_allocations a
  GROUP BY a.shop_id,a.order_id,a.order_item_id
),
journal_entries AS (
  SELECT e.id,e.shop_id,e.source_id AS order_item_id,e.status,e.currency,
         coalesce(sum(l.debit),0)::numeric(24,6) AS debit_total,
         coalesce(sum(l.credit),0)::numeric(24,6) AS credit_total
  FROM private.finance_journal_entries e
  LEFT JOIN private.finance_journal_lines l ON l.journal_entry_id=e.id
  WHERE e.source_type='sale_cogs'
  GROUP BY e.id,e.shop_id,e.source_id,e.status,e.currency
),
journals AS (
  SELECT j.shop_id,j.order_item_id,count(*)::bigint AS journal_count,
         count(*) FILTER (WHERE j.status='posted')::bigint AS posted_journal_count,
         count(DISTINCT j.currency)::bigint AS journal_currency_count,
         sum(j.debit_total)::numeric(24,6) AS debit_total,
         sum(j.credit_total)::numeric(24,6) AS credit_total
  FROM journal_entries j
  GROUP BY j.shop_id,j.order_item_id
)
SELECT o.order_reference,o.status AS order_status,
       oi.id AS order_item_id,oi.quantity AS ordered_qty,
       sm.committed_qty,sm.movement_count,
       coalesce(a.allocated_qty,0)::bigint AS allocated_qty,
       coalesce(a.allocated_cost,0)::numeric(24,6) AS allocated_cost,
       a.allocation_currency_count,
       oi.cost_valuation_status,oi.cost_currency_snapshot,
       coalesce(j.journal_count,0)::bigint AS journal_count,
       coalesce(j.posted_journal_count,0)::bigint AS posted_journal_count,
       j.journal_currency_count,j.debit_total,j.credit_total,
       CASE
         WHEN coalesce(a.allocated_qty,0)<>sm.committed_qty THEN 'ALLOCATION_QUANTITY_GAP'
         WHEN a.allocation_currency_count<>1 THEN 'ALLOCATION_CURRENCY_GAP'
         WHEN oi.cost_valuation_status='valued'
              AND round(coalesce(a.allocated_cost,0),6)<>round(oi.total_cost_snapshot,6)
           THEN 'SNAPSHOT_ALLOCATION_AMOUNT_MISMATCH'
         WHEN coalesce(j.posted_journal_count,0)=0 THEN 'COGS_JOURNAL_MISSING'
         WHEN round(coalesce(j.debit_total,0),6)<>round(coalesce(j.credit_total,0),6)
           THEN 'COGS_JOURNAL_UNBALANCED'
         WHEN round(coalesce(j.debit_total,0),6)<>round(coalesce(a.allocated_cost,0),6)
           THEN 'COGS_JOURNAL_AMOUNT_MISMATCH'
         ELSE 'REVIEW'
       END AS audit_status
FROM sale_movements sm
JOIN public.orders o ON o.id=sm.order_id AND o.shop_id=sm.shop_id
JOIN public.order_items oi ON oi.id=sm.order_item_id AND oi.order_id=o.id
LEFT JOIN allocations a ON a.shop_id=sm.shop_id AND a.order_id=sm.order_id
                       AND a.order_item_id=sm.order_item_id
LEFT JOIN journals j ON j.shop_id=sm.shop_id AND j.order_item_id=sm.order_item_id
WHERE coalesce(a.allocated_qty,0)<>sm.committed_qty
   OR a.allocation_currency_count IS DISTINCT FROM 1
   OR (oi.cost_valuation_status='valued'
       AND round(coalesce(a.allocated_cost,0),6)<>round(oi.total_cost_snapshot,6))
   OR coalesce(j.posted_journal_count,0)=0
   OR round(coalesce(j.debit_total,0),6)<>round(coalesce(j.credit_total,0),6)
   OR round(coalesce(j.debit_total,0),6)<>round(coalesce(a.allocated_cost,0),6)
ORDER BY o.created_at,oi.id;

-- 2) Inventory write-offs: every eligible adjustment_out movement must have
-- valuation events covering the full quantity and one balanced posted journal.
WITH writeoff_movements AS (
  SELECT m.id,m.shop_id,m.location_id,m.product_id,m.variant_id,
         m.quantity,m.reference_type,m.created_at,m.note
  FROM private.inventory_movements m
  WHERE m.movement_type='adjustment_out'
    AND coalesce(m.reference_type,'') NOT IN ('supplier_claim','stock_transfer','order')
),
valuations AS (
  SELECT e.shop_id,e.source_id AS movement_id,
         sum(e.quantity_affected)::bigint AS valued_qty,
         sum(-e.total_cost_delta)::numeric(24,6) AS valued_cost,
         count(DISTINCT e.currency)::bigint AS valuation_currency_count,
         count(*)::bigint AS valuation_event_count
  FROM private.inventory_cost_source_valuation_events e
  WHERE e.event_type='cost_writeoff'
    AND e.source_table='inventory_movements'
  GROUP BY e.shop_id,e.source_id
),
journal_entries AS (
  SELECT e.id,e.shop_id,e.source_id AS movement_id,e.status,e.currency,
         coalesce(sum(l.debit),0)::numeric(24,6) AS debit_total,
         coalesce(sum(l.credit),0)::numeric(24,6) AS credit_total
  FROM private.finance_journal_entries e
  LEFT JOIN private.finance_journal_lines l ON l.journal_entry_id=e.id
  WHERE e.source_type='inventory_writeoff'
  GROUP BY e.id,e.shop_id,e.source_id,e.status,e.currency
),
journals AS (
  SELECT j.shop_id,j.movement_id,count(*)::bigint AS journal_count,
         count(*) FILTER (WHERE j.status='posted')::bigint AS posted_journal_count,
         count(DISTINCT j.currency)::bigint AS journal_currency_count,
         sum(j.debit_total)::numeric(24,6) AS debit_total,
         sum(j.credit_total)::numeric(24,6) AS credit_total
  FROM journal_entries j
  GROUP BY j.shop_id,j.movement_id
)
SELECT m.id AS inventory_movement_id,m.shop_id,m.location_id,m.product_id,
       m.variant_id,m.quantity,m.reference_type,m.created_at,m.note,
       coalesce(v.valued_qty,0)::bigint AS valued_qty,
       coalesce(v.valued_cost,0)::numeric(24,6) AS valued_cost,
       v.valuation_currency_count,v.valuation_event_count,
       coalesce(j.journal_count,0)::bigint AS journal_count,
       coalesce(j.posted_journal_count,0)::bigint AS posted_journal_count,
       j.journal_currency_count,j.debit_total,j.credit_total,
       CASE
         WHEN coalesce(v.valued_qty,0)<>m.quantity THEN 'VALUATION_QUANTITY_GAP'
         WHEN v.valuation_currency_count<>1 THEN 'VALUATION_CURRENCY_GAP'
         WHEN coalesce(j.posted_journal_count,0)=0 THEN 'WRITEOFF_JOURNAL_MISSING'
         WHEN round(coalesce(j.debit_total,0),6)<>round(coalesce(j.credit_total,0),6)
           THEN 'WRITEOFF_JOURNAL_UNBALANCED'
         WHEN round(coalesce(j.debit_total,0),6)<>round(coalesce(v.valued_cost,0),6)
           THEN 'WRITEOFF_JOURNAL_AMOUNT_MISMATCH'
         ELSE 'REVIEW'
       END AS audit_status
FROM writeoff_movements m
LEFT JOIN valuations v ON v.shop_id=m.shop_id AND v.movement_id=m.id
LEFT JOIN journals j ON j.shop_id=m.shop_id AND j.movement_id=m.id
WHERE coalesce(v.valued_qty,0)<>m.quantity
   OR v.valuation_currency_count IS DISTINCT FROM 1
   OR coalesce(j.posted_journal_count,0)=0
   OR round(coalesce(j.debit_total,0),6)<>round(coalesce(j.credit_total,0),6)
   OR round(coalesce(j.debit_total,0),6)<>round(coalesce(v.valued_cost,0),6)
ORDER BY m.created_at,m.id;

-- 3) Sale allocation integrity at the individual movement level.
-- This catches a movement whose total order-item allocation looks correct
-- but whose own quantity or currency allocation is incomplete.
WITH movement_allocations AS (
  SELECT a.shop_id,a.inventory_movement_id,
         sum(a.quantity_allocated)::bigint AS allocated_qty,
         sum(a.total_cost)::numeric(24,6) AS allocated_cost,
         count(DISTINCT a.currency)::bigint AS allocation_currency_count,
         min(a.currency) AS allocation_currency
  FROM private.inventory_cost_source_sale_allocations a
  GROUP BY a.shop_id,a.inventory_movement_id
)
SELECT m.id AS inventory_movement_id,m.shop_id,m.reference_id AS order_id,
       m.order_item_id,m.quantity AS movement_qty,o.currency AS order_currency,
       coalesce(a.allocated_qty,0)::bigint AS allocated_qty,
       coalesce(a.allocated_cost,0)::numeric(24,6) AS allocated_cost,
       a.allocation_currency_count,a.allocation_currency
FROM private.inventory_movements m
JOIN public.orders o ON o.id=m.reference_id AND o.shop_id=m.shop_id
LEFT JOIN movement_allocations a
  ON a.shop_id=m.shop_id AND a.inventory_movement_id=m.id
WHERE m.movement_type='sale_commit'
  AND m.reference_type='order'
  AND m.order_item_id IS NOT NULL
  AND (
    coalesce(a.allocated_qty,0)<>m.quantity
    OR a.allocation_currency_count IS DISTINCT FROM 1
    OR a.allocation_currency IS DISTINCT FROM o.currency
  )
ORDER BY m.created_at,m.id;

-- 4) Orphan or misclassified write-off valuation events.
-- A valuation event must point to an existing adjustment_out movement
-- that is eligible for inventory write-off accounting.
SELECT e.id AS valuation_event_id,e.shop_id,e.source_id AS movement_id,
       e.quantity_affected,e.total_cost_delta,e.currency,e.created_at,
       m.movement_type,m.reference_type
FROM private.inventory_cost_source_valuation_events e
LEFT JOIN private.inventory_movements m
  ON m.id=e.source_id AND m.shop_id=e.shop_id
WHERE e.event_type='cost_writeoff'
  AND e.source_table='inventory_movements'
  AND (
    m.id IS NULL
    OR m.movement_type IS DISTINCT FROM 'adjustment_out'
    OR m.reference_type IN ('supplier_claim','stock_transfer','order')
  )
ORDER BY e.created_at,e.id;

-- 5) Write-off journal currency and source integrity.
-- The journal currency must match the single currency of the valuation events.
WITH valuation_currency AS (
  SELECT e.shop_id,e.source_id AS movement_id,
         count(DISTINCT e.currency)::bigint AS currency_count,
         min(e.currency) AS currency,
         sum(-e.total_cost_delta)::numeric(24,6) AS valued_cost
  FROM private.inventory_cost_source_valuation_events e
  WHERE e.event_type='cost_writeoff'
    AND e.source_table='inventory_movements'
  GROUP BY e.shop_id,e.source_id
)
SELECT j.id AS journal_entry_id,j.shop_id,j.source_id AS movement_id,
       j.currency AS journal_currency,v.currency AS valuation_currency,
       v.currency_count,v.valued_cost,
       coalesce(sum(l.debit),0)::numeric(24,6) AS debit_total,
       coalesce(sum(l.credit),0)::numeric(24,6) AS credit_total,
       j.status
FROM private.finance_journal_entries j
LEFT JOIN valuation_currency v
  ON v.shop_id=j.shop_id AND v.movement_id=j.source_id
LEFT JOIN private.finance_journal_lines l ON l.journal_entry_id=j.id
WHERE j.source_type='inventory_writeoff'
GROUP BY j.id,j.shop_id,j.source_id,j.currency,j.status,
         v.currency,v.currency_count,v.valued_cost
HAVING v.currency_count IS DISTINCT FROM 1
    OR j.currency IS DISTINCT FROM v.currency
    OR j.status IS DISTINCT FROM 'posted'
    OR round(coalesce(sum(l.debit),0),6)<>round(coalesce(sum(l.credit),0),6)
    OR round(coalesce(sum(l.debit),0),6)<>round(coalesce(v.valued_cost,0),6)
ORDER BY j.created_at,j.id;
