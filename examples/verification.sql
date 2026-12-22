-- Verification queries for pg-partition-unique-pk.
--
-- Each section is independent; run them in order after a migration or when
-- diagnosing a problem. Parameters are called out inline. See PATTERN.md
-- "Verification" section for the matching verification checklist.
--
-- PARAMETERS TO SUBSTITUTE:
--   :source_table_name       -- e.g. 'your_table_old' (renamed-aside pre-migration table)
--   :destination_table_name  -- e.g. 'your_table'
--   :partition_prefix        -- e.g. 'your_table_p'
--   :source_schema           -- e.g. 'public'
--   :destination_schema      -- e.g. 'public'
--
-- Replace with your actual values; this file uses the names from examples/ddl.sql
-- as placeholders.

\set source_table_name  your_table_old
\set destination_table_name  your_table
\set partition_prefix  'your_table_p'
\set source_schema  public
\set destination_schema  public

-- ===================================================================
-- Section 1: Row-count equivalence
-- EXPECT: counts match post-migration (minus any retention-window exclusion).
-- ===================================================================

SELECT
    (SELECT count(*) FROM :source_schema.:source_table_name)      AS source_rows,
    (SELECT count(*) FROM :destination_schema.:destination_table_name) AS destination_rows;

-- ===================================================================
-- Section 2: Representative sample equivalence
-- Compare 100 primary-key values across old and new.
-- EXPECT: no rows returned (the LEFT JOIN turns up any mismatch).
-- ===================================================================

WITH sample AS (
    SELECT id, created_at
    FROM :source_schema.:source_table_name
    ORDER BY id
    -- SHAPE: random would also work; deterministic sample is easier to re-run.
    LIMIT 100
)
SELECT s.id, s.created_at,
       (o.id IS NULL)       AS missing_in_source,
       (n.id IS NULL)       AS missing_in_destination,
       (o.*)::text IS DISTINCT FROM (n.*)::text AS row_content_differs
FROM sample s
LEFT JOIN :source_schema.:source_table_name      o
       ON o.id = s.id AND o.created_at = s.created_at
LEFT JOIN :destination_schema.:destination_table_name n
       ON n.id = s.id AND n.created_at = s.created_at
WHERE o.id IS NULL
   OR n.id IS NULL
   OR (o.*)::text IS DISTINCT FROM (n.*)::text;

-- ===================================================================
-- Section 3: Dependent-object retargeting (T03, Gotcha G7)
-- Lists OID-bound dependents of the OLD relation. After rename cutover,
-- this list should be EMPTY for anything you care about — each dependent
-- must have been recreated to point at the new (now renamed-into-place)
-- table.
--
-- Run this query BEFORE cutover to produce the inventory, and AFTER
-- cutover to verify every dependent was retargeted.
-- ===================================================================

-- 3a: Views that reference the relation (by OID via pg_rewrite).
SELECT 'view' AS object_kind, n.nspname || '.' || c.relname AS object_name
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.oid IN (
    SELECT DISTINCT ev_class
    FROM pg_rewrite
    WHERE ev_type = '1'  -- SELECT rules (views)
      AND EXISTS (
          SELECT 1 FROM pg_depend d
          WHERE d.objid = pg_rewrite.oid
            AND d.refobjid = (:'source_schema' || '.' || :'source_table_name')::regclass
      )
)
AND c.relkind = 'v'

UNION ALL

-- 3b: Materialized views that reference the relation.
SELECT 'materialized_view', n.nspname || '.' || c.relname
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
JOIN pg_depend  d ON d.objid = c.oid
WHERE d.refobjid = (:'source_schema' || '.' || :'source_table_name')::regclass
  AND c.relkind = 'm'

UNION ALL

-- 3c: Triggers defined ON the relation.
SELECT 'trigger', t.tgname
FROM pg_trigger t
WHERE t.tgrelid = (:'source_schema' || '.' || :'source_table_name')::regclass
  AND NOT t.tgisinternal

UNION ALL

-- 3d: Rules defined ON the relation.
SELECT 'rule', r.rulename
FROM pg_rewrite r
WHERE r.ev_class = (:'source_schema' || '.' || :'source_table_name')::regclass
  AND r.rulename != '_RETURN'

UNION ALL

-- 3e: Foreign keys from other tables REFERENCING the relation.
SELECT 'foreign_key_ref',
       conrelid::regclass || '.' || conname
FROM pg_constraint
WHERE confrelid = (:'source_schema' || '.' || :'source_table_name')::regclass
  AND contype = 'f'

UNION ALL

-- 3f: Publications that include this relation as a member.
SELECT 'publication_member', p.pubname
FROM pg_publication_tables p
WHERE p.schemaname = :'source_schema'
  AND p.tablename  = :'source_table_name';

-- ===================================================================
-- Section 4: Partition inventory
-- EXPECT: one row per partition. Confirm the names and bound expressions
-- look correct.
-- ===================================================================

SELECT
    c.relname                                AS partition_name,
    pg_get_expr(c.relpartbound, c.oid)       AS bound_expr,
    pg_size_pretty(pg_total_relation_size(c.oid)) AS size
FROM pg_inherits i
JOIN pg_class    c ON c.oid = i.inhrelid
JOIN pg_class    p ON p.oid = i.inhparent
WHERE p.relname = :'destination_table_name'
ORDER BY c.relname;

-- ===================================================================
-- Section 5: Partition-create job dry run
-- EXPECT: first invocation creates tomorrow's partition; second invocation
-- succeeds with no error (idempotent).
-- ===================================================================

-- First invocation:
SELECT create_next_day_partition(
    :'destination_schema',
    :'destination_table_name',
    :partition_prefix
);

-- Second invocation (idempotency check):
SELECT create_next_day_partition(
    :'destination_schema',
    :'destination_table_name',
    :partition_prefix
);

-- ===================================================================
-- Section 6: Partition-drop job dry run (scratch partition)
-- Run only against a scratch partition that you have explicitly staged
-- for destruction. DO NOT run against production partitions without the
-- retention-release authorization doctrine (PATTERN.md).
-- ===================================================================

-- Example scratch setup:
--   CREATE TABLE your_table_p1900_01_01
--       PARTITION OF your_table_partitioned
--       FOR VALUES FROM ('1900-01-01 00:00:00+00') TO ('1900-01-02 00:00:00+00');
--
-- Then:
--   SELECT drop_partition_older_than_retention(
--       'public', 'your_table_partitioned', 'your_table_p',
--       retention_days => 7
--   );
--
-- EXPECT: the 1900-01-01 partition is dropped; parent table intact.

-- ===================================================================
-- Section 7: INV-01 negative test (Gotcha G6)
-- Demonstrates that the compound PK does NOT enforce global id uniqueness.
-- EXPECT: both INSERTs succeed with no uniqueness violation. This is the
-- invariant demonstration, not a failure.
-- ===================================================================

-- Staging table for this test; DO NOT run against production tables.
-- Comment out and replace with your explicitly-staged test table.
--
-- INSERT INTO your_test_partitioned (id, created_at, customer_id)
--   VALUES (999999, '2026-01-15 00:00:00+00', 1);
-- INSERT INTO your_test_partitioned (id, created_at, customer_id)
--   VALUES (999999, '2026-02-15 00:00:00+00', 1);
-- -- Both succeed; id=999999 appears in TWO partitions. See PATTERN.md INV-01.

-- Periodic scan for actual duplicates across partitions in production:
--   SELECT id, count(*)
--   FROM your_destination_table
--   GROUP BY id
--   HAVING count(*) > 1
--   LIMIT 10;
