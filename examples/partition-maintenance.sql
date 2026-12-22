-- Partition maintenance operations for pg-partition-unique-pk.
--
-- SHAPE (do not change):
--   - the function structure, the idempotent pattern,
--   - the half-open interval convention [range_start, range_end),
--   - UTC-anchored boundaries,
--   - schema-qualified identifier composition via %I.%I.
-- PARAMETERS (change for your environment):
--   - table_schema, table_name, partition_prefix, retention_days.
--
-- Revisions landed 2026-12-21 (review findings T04, T06):
--   - drop_old_partition_if_safe RENAMED to drop_partition_older_than_retention.
--     The old name implied a safety invariant the function does not establish —
--     see the retention-release authorization doctrine in PATTERN.md.
--   - EXCEPTION WHEN others blanket catch removed; unexpected errors now raise.
--     Only the specific name-parse failure is caught, with explicit WARNING logging.
--   - CURRENT_DATE references replaced with UTC-anchored dates derived from
--     (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::DATE. See gotcha G8.
--   - table_name parameter split into table_schema + table_name; composition via
--     format('%I.%I', ...). See gotcha G9.

-- ===================================================================
-- Function: create tomorrow's partition if it does not already exist.
-- Idempotent: safe to run multiple times.
-- Alert on unexpected error, not on "already exists".
--
-- Runs as SECURITY INVOKER by default. If scheduled via pg_cron as a
-- non-superuser role, grant the role CREATE on the partition schema OR
-- define the function SECURITY DEFINER with a role that has CREATE.
-- ===================================================================

CREATE OR REPLACE FUNCTION create_next_day_partition(
    table_schema     TEXT DEFAULT 'public',                 -- PARAMETER
    table_name       TEXT DEFAULT 'your_table_partitioned', -- PARAMETER
    partition_prefix TEXT DEFAULT 'your_table_p'            -- PARAMETER
)
RETURNS VOID
LANGUAGE plpgsql
AS $$
DECLARE
    -- SHAPE: bounds anchored to UTC. See gotcha G8.
    today_utc       DATE          := (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::DATE;
    target_date     DATE          := today_utc + 1;  -- SHAPE: tomorrow's partition.
    partition_name  TEXT;
    range_start     TIMESTAMPTZ;
    range_end       TIMESTAMPTZ;
BEGIN
    partition_name := partition_prefix || to_char(target_date, 'YYYY_MM_DD');

    -- SHAPE: range_start and range_end are UTC midnight boundaries.
    range_start := (target_date::TEXT || ' 00:00:00+00')::TIMESTAMPTZ;
    range_end   := ((target_date + 1)::TEXT || ' 00:00:00+00')::TIMESTAMPTZ;

    -- SHAPE: %I.%I composes schema and table separately. See gotcha G9.
    -- IF NOT EXISTS makes this idempotent.
    EXECUTE format(
        'CREATE TABLE IF NOT EXISTS %I.%I PARTITION OF %I.%I FOR VALUES FROM (%L) TO (%L)',
        table_schema, partition_name,
        table_schema, table_name,
        range_start,  range_end
    );

    -- Log success. Replace RAISE NOTICE with your logging / alerting hook.
    RAISE NOTICE 'Partition %.% ensured (range % to %)',
                 table_schema, partition_name, range_start, range_end;
END;
$$;

-- ===================================================================
-- Function: drop partitions whose date is older than the retention window.
--
-- This function DOES NOT verify that the partition's data has been preserved
-- elsewhere. The caller is responsible for retention-release authorization:
-- an orchestrator (Airflow, cron with pre-check, etc.) MUST independently
-- confirm the partition's data has reached its downstream durable store
-- BEFORE invoking this function for a given partition.
--
-- Prior revision called this function drop_old_partition_if_safe; the "if_safe"
-- suffix implied an invariant this function does not establish. Renamed
-- 2026-12-21 (T04) to match actual behavior.
--
-- Known limitation: this implementation reads the partition date from the
-- partition NAME (via substring(name) + to_date parse), not from the actual
-- partition bound in the catalog. A future revision may read pg_get_expr(
-- c.relpartbound, c.oid) and parse the UTC bound directly; the name-parse
-- approach is retained in v0.1 for simplicity. If your environment has
-- irregular partition names (hand-created, imported from another system,
-- different naming convention), use the catalog-based approach instead.
--
-- SHAPE: the retention-check + conditional drop pattern is load-bearing.
-- PARAMETERS: table_schema, table_name, partition_prefix, retention_days.
-- ===================================================================

CREATE OR REPLACE FUNCTION drop_partition_older_than_retention(
    table_schema     TEXT DEFAULT 'public',                 -- PARAMETER
    table_name       TEXT DEFAULT 'your_table_partitioned', -- PARAMETER
    partition_prefix TEXT DEFAULT 'your_table_p',           -- PARAMETER
    retention_days   INT  DEFAULT 7                         -- PARAMETER
)
RETURNS TEXT
LANGUAGE plpgsql
AS $$
DECLARE
    today_utc     DATE := (CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::DATE;
    cutoff_date   DATE := today_utc - retention_days;
    partition_rec RECORD;
    dropped_count INT  := 0;
    date_part     TEXT;
    parsed_date   DATE;
BEGIN
    -- Find partitions of the parent table matching the prefix.
    FOR partition_rec IN
        SELECT c.relname AS partition_name,
               n.nspname AS partition_schema
        FROM pg_inherits i
        JOIN pg_class    c ON c.oid = i.inhrelid
        JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE i.inhparent = (
            quote_ident(table_schema) || '.' || quote_ident(table_name)
          )::regclass
          AND c.relname LIKE partition_prefix || '%'
    LOOP
        -- Parse the date from the partition name. The ONLY exception swallowed
        -- is parse failure of the name suffix; any other error propagates.
        BEGIN
            date_part   := substring(partition_rec.partition_name
                                     FROM length(partition_prefix) + 1);
            parsed_date := to_date(date_part, 'YYYY_MM_DD');
        EXCEPTION
            WHEN invalid_datetime_format OR datetime_field_overflow THEN
                RAISE WARNING 'Partition name % does not match expected YYYY_MM_DD suffix; skipping',
                              partition_rec.partition_name;
                CONTINUE;
        END;

        IF parsed_date < cutoff_date THEN
            -- SHAPE: %I.%I composes schema and partition_name separately.
            EXECUTE format(
                'DROP TABLE IF EXISTS %I.%I',
                partition_rec.partition_schema, partition_rec.partition_name
            );
            dropped_count := dropped_count + 1;
            RAISE NOTICE 'Dropped partition %.% (date %, cutoff %)',
                         partition_rec.partition_schema,
                         partition_rec.partition_name,
                         parsed_date, cutoff_date;
        END IF;
    END LOOP;

    RETURN format('Dropped %s partitions older than %s', dropped_count, cutoff_date);
END;
$$;

-- ===================================================================
-- Scheduling.
--
-- create_next_day_partition is safe to schedule unattended: idempotent,
-- recoverable, no data destroyed on failure.
--
-- drop_partition_older_than_retention is NOT safe to schedule unattended
-- from pg_cron alone. It MUST be called by an orchestrator (Airflow,
-- workflow engine, cron-with-pre-check) that has independently confirmed
-- the partition's data has reached its downstream durable store (e.g., an
-- Iceberg extract DAG that records a per-partition success marker).
-- ===================================================================

-- Example safe scheduling via pg_cron (partition CREATE only):
--
--   SELECT cron.schedule('create-next-partition', '0 2 * * *',
--       $$SELECT create_next_day_partition('public', 'your_table_partitioned', 'your_table_p')$$);
--
-- Do NOT schedule drop_partition_older_than_retention via pg_cron without the
-- extract-success gate. The canonical pattern is:
--
--   orchestrator_dag:
--     for partition in partitions_older_than_retention:
--       if extract_to_iceberg(partition).status == 'success':
--         psql -c "SELECT drop_partition_older_than_retention(..., retention_days => 7)"
--       else:
--         alert("partition {partition} not safe to drop; extract failed/incomplete")
