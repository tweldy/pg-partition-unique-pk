# Gotchas — pg-partition-unique-pk

Structured records for known failure modes. Each record is intentionally shaped like a finding in the low-resource-vision format.

## G1 — Foreign-key references to the single-column PK break

- **What:** Other tables in your schema may have FK columns referencing the old single-column PK (`REFERENCES your_table(id)`). After converting to a composite PK on `(id, created_at)`, those FKs are invalid — PostgreSQL does not allow partial references to a multi-column PK.
- **When it bites:** The migration cutover (or any `ALTER TABLE` that tries to update the FK) fails with a cryptic error about missing unique constraint. Easy to miss during local testing if your test schema doesn't include all FKs.
- **How to detect:** Before migrating, audit all FKs referencing the table:
  ```sql
  SELECT conname, conrelid::regclass AS referencing_table
  FROM pg_constraint
  WHERE confrelid = 'your_table'::regclass AND contype = 'f';
  ```
- **Workaround options:**
  1. Change each referencing FK to a composite that includes the partition column (requires the referencing table to carry the partition column too — invasive).
  2. Drop the FK constraint entirely and enforce the relationship at application level (acceptable only if the FK was advisory, not load-bearing).
  3. Keep a materialized side-table that preserves the single-column unique mapping, and have FKs reference that (hack; adds maintenance cost).
- **Recommended:** before starting the migration, inventory all FKs; if there are many, this pattern may not be the right choice.

## G2 — Per-partition unique indexes don't enforce global uniqueness

- **What:** An intuitive alternative to composite PK is "put a unique index on each partition." PostgreSQL allows this. But it does not aggregate — a row with id=100 can exist in both the Jan partition and the Feb partition without the database complaining.
- **When it bites:** Silent duplicate rows across partitions. Downstream queries that join on the supposedly-unique id return more rows than expected. Hard to detect because there's no constraint violation; just wrong results.
- **How to detect:**
  ```sql
  SELECT id, count(*) FROM your_partitioned_table GROUP BY id HAVING count(*) > 1 LIMIT 10;
  ```
- **Workaround:** use the composite PK approach from the main pattern instead. Per-partition unique indexes are only safe if the uniqueness really is per-partition (which is rare in practice; if that's your case, you probably don't have a "unique primary key" in the first place).

## G3 — Partition DROP is destructive and asynchronous relative to readers

- **What:** `DROP TABLE partition_2026_10_01` immediately removes the partition. Any reader currently executing a query against that partition fails. Any reader with a cached plan referencing that partition may error on next execution.
- **When it bites:** Your partition-maintenance job runs during business hours; a long-running analytical query hits the exact moment a partition is dropped; that query fails.
- **How to detect:** reader error logs showing "relation does not exist" errors that temporally correlate with partition-drop events.
- **Workaround:**
  1. Schedule partition drops for low-traffic windows.
  2. Use `DETACH PARTITION ... CONCURRENTLY` (PG 14+) before `DROP TABLE`; this avoids the AccessExclusiveLock but leaves the detached partition as a separate table that must be dropped separately.
  3. Build an extract-first discipline so partitions are only dropped after the data has been safely written elsewhere (concrete example: an Airflow DAG that gates the partition drop on successful extract to a downstream durable store such as Iceberg).

## G4 — pg_stat_statements query normalization with partitioned tables

- **What:** `pg_stat_statements` normalizes queries by replacing literals with placeholders. For partitioned tables, queries that reference specific partitions in their plan (via pruning) may show up as separate entries in `pg_stat_statements` even though they're logically the same query. Makes performance analysis across the partitioned fleet harder.
- **When it bites:** You see 50 rows in `pg_stat_statements` for what is actually one query hitting different partitions. Calls, total_time, and shared_blks_read look fragmented.
- **How to detect:** sort `pg_stat_statements` by query text — partitioned tables will have many entries with the same shape but different partition names.
- **Workaround:** aggregate `pg_stat_statements` results manually by query shape, ignoring the partition identifier. OR use `pg_stat_statements_info` to understand the normalization behavior; recent PG versions have improved this.

## G5 — Composite PK changes INSERT semantics for callers

- **What:** When PK changes from `(id)` to `(id, created_at)`, callers doing `INSERT ... ON CONFLICT (id) DO ...` will now fail — the conflict target must match the actual unique constraint.
- **When it bites:** Application code that uses `ON CONFLICT (id)` idioms breaks on first INSERT after cutover.
- **How to detect:** grep your application code for `ON CONFLICT` targeting this table before migration.
- **Workaround:** update all callers to use `ON CONFLICT (id, created_at)` or `ON CONFLICT ON CONSTRAINT <constraint_name>`. Consider carefully whether the upsert semantics still make sense with composite key — the answer is often "no, you need to reconsider the application pattern."
