-- Partition maintenance operations for pg-partition-unique-pk.
--
-- SHAPE (do not change): the function structure, the idempotent pattern,
-- the half-open interval convention.
-- PARAMETERS (change for your environment): table name, partition-name prefix,
-- retention window in days, granularity (this example assumes daily).

-- ===================================================================
-- Function: create tomorrow's partition if it does not already exist.
-- Idempotent: safe to run multiple times.
-- Alert on unexpected error, not on "already exists."
-- ===================================================================

CREATE OR REPLACE FUNCTION create_next_day_partition(
    table_name TEXT DEFAULT 'your_table_partitioned',   -- PARAMETER
    partition_prefix TEXT DEFAULT 'your_table_p'        -- PARAMETER
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    target_date DATE := CURRENT_DATE + 1;  -- SHAPE: tomorrow's partition
    partition_name TEXT;
    range_start TIMESTAMPTZ;
    range_end TIMESTAMPTZ;
BEGIN
    partition_name := partition_prefix || to_char(target_date, 'YYYY_MM_DD');
    range_start := target_date::TIMESTAMPTZ;
    range_end := (target_date + 1)::TIMESTAMPTZ;

    -- IF NOT EXISTS makes this idempotent.
    EXECUTE format(
        'CREATE TABLE IF NOT EXISTS %I PARTITION OF %I FOR VALUES FROM (%L) TO (%L)',
        partition_name, table_name, range_start, range_end
    );

    -- Log success. Replace with your logging / alerting system.
    RAISE NOTICE 'Partition % ensured (range % to %)', partition_name, range_start, range_end;
END;
$$;

-- ===================================================================
-- Function: drop the oldest partition if it falls outside the retention window.
--
-- IMPORTANT: this function is dangerous. If you call it without the extract-first
-- gate (see your Airflow sibling task), you can lose data that has not been
-- preserved elsewhere.
--
-- The recommended operational pattern is to have an orchestrator (Airflow, cron
-- with pre-check, etc.) call this ONLY after confirming the partition's data
-- has been safely copied to its downstream destination.
--
-- SHAPE: the retention-check + conditional drop pattern is load-bearing.
-- PARAMETER: retention_days — change to match your retention policy.
-- ===================================================================

CREATE OR REPLACE FUNCTION drop_old_partition_if_safe(
    table_name TEXT DEFAULT 'your_table_partitioned',
    partition_prefix TEXT DEFAULT 'your_table_p',
    retention_days INT DEFAULT 7        -- PARAMETER
)
RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    cutoff_date DATE := CURRENT_DATE - retention_days;
    partition_rec RECORD;
    dropped_count INT := 0;
BEGIN
    -- Find partitions whose range_end falls at or before the cutoff.
    -- PG 12+: pg_partition_tree() is available; this works on PG 10+.
    FOR partition_rec IN
        SELECT c.relname AS partition_name,
               pg_get_expr(c.relpartbound, c.oid) AS bound_expr
        FROM pg_inherits i
        JOIN pg_class c ON c.oid = i.inhrelid
        WHERE i.inhparent = (table_name::regclass)::oid
          AND c.relname LIKE partition_prefix || '%'
    LOOP
        -- Extract the partition's upper bound from the bound expression
        -- and compare against cutoff. Parsing the bound expression is
        -- clunky; a cleaner approach is to encode the date in the partition
        -- name (which this pattern does) and parse that.
        --
        -- SHAPE: this parse must match the naming convention in create_next_day_partition.
        DECLARE
            date_part TEXT;
            parsed_date DATE;
        BEGIN
            date_part := substring(partition_rec.partition_name
                                   FROM length(partition_prefix) + 1);
            parsed_date := to_date(date_part, 'YYYY_MM_DD');

            IF parsed_date < cutoff_date THEN
                EXECUTE format('DROP TABLE IF EXISTS %I', partition_rec.partition_name);
                dropped_count := dropped_count + 1;
                RAISE NOTICE 'Dropped partition % (date %, cutoff %)',
                             partition_rec.partition_name, parsed_date, cutoff_date;
            END IF;
        EXCEPTION
            WHEN others THEN
                -- Partition name does not parse as expected; skip.
                RAISE WARNING 'Could not parse date from partition name %; skipping',
                              partition_rec.partition_name;
        END;
    END LOOP;

    RETURN format('Dropped %s partitions older than %s', dropped_count, cutoff_date);
END;
$$;

-- ===================================================================
-- Schedule these functions via pg_cron, external cron, or your orchestrator.
-- IMPORTANT: drop_old_partition_if_safe should ONLY be called by an orchestrator
-- that first confirms downstream preservation.
-- ===================================================================

-- Example scheduling via pg_cron (if installed):
-- SELECT cron.schedule('create-next-partition', '0 2 * * *',
--     'SELECT create_next_day_partition()');
-- Do NOT schedule drop_old_partition_if_safe via pg_cron without the extract gate.
