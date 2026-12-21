-- Example DDL for pg-partition-unique-pk pattern
--
-- SHAPE (do not change): the partitioning structure, the composite PK pattern,
-- the range function usage.
-- PARAMETERS (change for your environment): table name, column list, partition
-- column choice, partition granularity, retention window.
--
-- This example partitions by day. For weekly or monthly, change the FOR VALUES
-- FROM / TO clauses and the partition-create procedure accordingly.

-- ===================================================================
-- Step 1: Create the partitioned table.
-- Note the composite PRIMARY KEY: both id and created_at are included,
-- because PG requires the partition column in any unique constraint.
-- ===================================================================

CREATE TABLE IF NOT EXISTS your_table_partitioned (
    -- PARAMETER: these columns match your actual table. Replace with yours.
    id          BIGINT NOT NULL,
    customer_id BIGINT NOT NULL,
    payload     JSONB,
    status      TEXT,
    created_at  TIMESTAMPTZ NOT NULL,  -- SHAPE: this is the partition column.
                                       --         Must be NOT NULL and part of PK.
    updated_at  TIMESTAMPTZ,

    -- SHAPE: composite PK includes the partition column.
    -- See Gotcha G1 for FK implications.
    PRIMARY KEY (id, created_at)
)
PARTITION BY RANGE (created_at);  -- SHAPE: declares the partitioning strategy.

-- ===================================================================
-- Step 2: Create initial partitions.
-- Create today's partition + a few days back + a few days forward as a buffer.
-- The partition-management job (see partition-maintenance.sql) takes over
-- after that to create and drop partitions on a rolling basis.
-- ===================================================================

-- PARAMETER: adjust the dates to your actual initial window.
-- SHAPE: the pattern of CREATE TABLE ... PARTITION OF ... FOR VALUES FROM ... TO
--        with half-open intervals ([from, to)) is load-bearing.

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
    'Range-partitioned by created_at (daily). Rolling 7-day retention managed by cron. '
    'See https://your-docs-link/pg-partition-unique-pk';
