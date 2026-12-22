-- Example DDL for pg-partition-unique-pk pattern
--
-- SHAPE (do not change): the partitioning structure, the composite PK pattern,
-- the range function usage, UTC-anchored bounds.
-- PARAMETERS (change for your environment): table name, column list, partition
-- column choice, partition granularity, retention window, sequence name.
--
-- This example partitions by day. For weekly or monthly, change the FOR VALUES
-- FROM / TO clauses and the partition-create procedure accordingly.
--
-- Invariant note (INV-01, see pattern.json): the compound PK below establishes
-- uniqueness of the tuple (id, created_at), NOT global uniqueness of id across
-- partitions. Production uniqueness of id depends on EVERY writer sourcing id
-- values from the sequence defined in Step 0 and never supplying id explicitly.
-- See gotcha G6 for the failure test.

-- ===================================================================
-- Step 0: Create the sequence that supplies id values.
-- SHAPE: a single sequence owned by the id column, used as the column default.
--        This is the discipline that gives you practical id uniqueness.
-- PARAMETER: sequence name; align with your naming convention.
-- ===================================================================

CREATE SEQUENCE IF NOT EXISTS your_table_id_seq;

-- ===================================================================
-- Step 1: Create the partitioned table.
-- Note the composite PRIMARY KEY: both id and created_at are included,
-- because PG requires the partition column in any unique constraint.
-- ===================================================================

CREATE TABLE IF NOT EXISTS your_table_partitioned (
    -- PARAMETER: these columns match your actual table. Replace with yours.
    id          BIGINT NOT NULL DEFAULT nextval('your_table_id_seq'),
    customer_id BIGINT NOT NULL,
    payload     JSONB,
    status      TEXT,
    created_at  TIMESTAMPTZ NOT NULL,  -- SHAPE: this is the partition column.
                                       --         Must be NOT NULL and part of PK.
    updated_at  TIMESTAMPTZ,

    -- SHAPE: composite PK includes the partition column.
    -- INVARIANT (INV-01): this enforces uniqueness of (id, created_at),
    -- NOT global uniqueness of id. Sequence discipline provides the
    -- latter in practice; see pattern.json and gotcha G6.
    -- See Gotcha G1 for FK implications.
    PRIMARY KEY (id, created_at)
)
PARTITION BY RANGE (created_at);  -- SHAPE: declares the partitioning strategy.

-- Wire the sequence to the id column so it is dropped with the table.
ALTER SEQUENCE your_table_id_seq OWNED BY your_table_partitioned.id;

-- ===================================================================
-- Step 2: Create initial partitions.
-- Create today's partition + a few days back + a few days forward as a buffer.
-- The partition-management job (see partition-maintenance.sql) takes over
-- after that to create and drop partitions on a rolling basis.
-- ===================================================================

-- PARAMETER: adjust the dates to your actual initial window.
-- SHAPE: the pattern of CREATE TABLE ... PARTITION OF ... FOR VALUES FROM ... TO
--        with half-open intervals ([from, to)) and explicit UTC offsets is
--        load-bearing. Omitting the '+00' makes bounds session-tz-dependent.

CREATE TABLE IF NOT EXISTS your_table_p2026_11_15
    PARTITION OF your_table_partitioned
    FOR VALUES FROM ('2026-11-15 00:00:00+00') TO ('2026-11-16 00:00:00+00');

CREATE TABLE IF NOT EXISTS your_table_p2026_11_16
    PARTITION OF your_table_partitioned
    FOR VALUES FROM ('2026-11-16 00:00:00+00') TO ('2026-11-17 00:00:00+00');

CREATE TABLE IF NOT EXISTS your_table_p2026_11_17
    PARTITION OF your_table_partitioned
    FOR VALUES FROM ('2026-11-17 00:00:00+00') TO ('2026-11-18 00:00:00+00');

CREATE TABLE IF NOT EXISTS your_table_p2026_11_18
    PARTITION OF your_table_partitioned
    FOR VALUES FROM ('2026-11-18 00:00:00+00') TO ('2026-11-19 00:00:00+00');

-- NOTE: bootstrap coverage. Create partitions that cover your actual
-- backfill date range before starting the migration, not just a few
-- example dates. Inserts for a date with no matching partition fail
-- with "no partition of relation ... found for row".

-- ===================================================================
-- Step 3: Secondary indexes.
-- PARAMETER: these are the indexes YOUR workload needs. The ones below are
--            examples; replace with your actual access patterns.
-- SHAPE: index names follow a convention; tweak but keep consistent across
--        partitions. Indexes on the partitioned parent cascade to partitions.
-- ===================================================================

CREATE INDEX IF NOT EXISTS your_table_customer_id_idx
    ON your_table_partitioned (customer_id);

CREATE INDEX IF NOT EXISTS your_table_status_idx
    ON your_table_partitioned (status)
    WHERE status != 'done';  -- PARAMETER: partial index condition; adjust.

-- ===================================================================
-- Step 4: Comment the table for discoverability.
-- ===================================================================

COMMENT ON TABLE your_table_partitioned IS
    'Range-partitioned by created_at (daily, UTC-anchored). Rolling retention '
    'managed by orchestrator. See https://github.com/tweldy/pg-partition-unique-pk';
