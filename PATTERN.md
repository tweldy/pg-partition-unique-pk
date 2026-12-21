# Pattern: Convert a PostgreSQL table with a unique primary key to a range-partitioned table

**Pattern id:** `pg-partition-unique-pk`
**Date validated:** 2026-11-17 (draft; not yet validated via portability proof)
**Environment this was validated against:** PostgreSQL 16.x (approach applies to 11+ with minor syntax differences)
**Authors:** TJ Weldy (hypothesis, environment experience), Claude (prose, structure)

## Problem shape — exit here if this isn't yours

You have a PostgreSQL table that has grown organically and is now large enough that operations on it (vacuum, index rebuild, bulk insert, archival) are painful. You want to partition it so that per-partition maintenance replaces per-table maintenance. The table has a unique primary key that you want to preserve.

**The specific friction:** PostgreSQL's native table partitioning requires that any unique constraint or primary key include the partitioning column. If your current primary key is a single column like `id`, and you want to partition by a different column like `created_at`, the naive approach fails.

If your situation is different — table is small, no unique PK, row width is the primary pain rather than table size — this pattern probably doesn't apply. See `../pg-row-width-reduction/` (not yet written) for the row-width case.

## When to use

- "I have a large PostgreSQL table with a unique primary key and I want to partition it."
- "I want to partition a table by a date column but the existing PK isn't that column."
- "I need rolling retention on a PostgreSQL table where old partitions get dropped and new ones get added, and the table has a logical unique key that must be preserved."
- "My PostgreSQL vacuum / maintenance operations are blocking production because the table is too large to maintain atomically."

## When NOT to use

- The table is small (under ~10 GB). The maintenance benefit of partitioning doesn't exceed the complexity cost at that size.
- The unique key is logical only — no actual UNIQUE constraint or PK is declared on the table. In that case, no constraint-preservation problem exists; partition freely.
- You need true global uniqueness across all partitions that includes the partition key as a hidden column. This pattern's composite-PK approach works for most cases but has a specific failure mode when FKs from other tables reference the single-column PK (see Gotcha G1).
- You are considering partitioning for performance (query speed) rather than maintenance. Partitioning is a maintenance tool first; its query-performance benefits require partition pruning, which requires queries that filter on the partition column. If your queries don't do this, partitioning will not help and may hurt.

## Approach

High-level strategy:

1. **Decide on composite PK with the partition column included.** PostgreSQL's constraint requires the partition column be part of any unique constraint. Making the PK composite (e.g., `(id, created_at)`) is the cleanest resolution. Alternative approaches (per-partition unique indexes, triggers enforcing global uniqueness) are more fragile; see Gotcha G2.
2. **Create a new partitioned table in parallel to the existing one.** Do not try to convert the existing table in place. PostgreSQL has no `ALTER TABLE ... SET PARTITIONED BY` operation. The migration is "create new, copy data, cut over."
3. **Copy data in batches, not one transaction.** For tables with meaningful size, a single `INSERT INTO new SELECT * FROM old` will take an exclusive lock and may run for hours. Batched copies with explicit batch commits are safer. See `examples/migration.py`.
4. **Cut over by rename.** Rename the old table aside, rename the new table into place. A short lock, not a long one.
5. **Set up the partition-management job.** Daily job creates tomorrow's partition and drops any partition outside the retention window. Idempotent. Alerts on failure.

## Required decisions (user-specific)

### Decision 1: Which column is the partition column

- What informs: the access pattern of your workload. For time-series data, almost always `created_at` or similar. For customer-isolated data, sometimes `customer_id`. For log-like data, time.
- Default if unsure: the column that most of your `WHERE` clauses filter on, and most of your retention logic operates against.

### Decision 2: Partition granularity (day, week, month)

- What informs: data volume, how often you do maintenance, and your retention window. Daily partitions for high-volume data with short retention; monthly for lower-volume data with longer retention.
- Default if unsure: daily if ingest is more than ~1 GB/day; monthly otherwise.

### Decision 3: Retention window

- What informs: business requirement for how far back data must be accessible in the hot table, versus how old data gets archived or dropped.
- Default if unsure: 7 or 30 days in the hot partitioned table, with older data moved to a separate archive mechanism or dropped.

### Decision 4: How to handle FKs from other tables

- What informs: whether other tables have FK references to this table's single-column PK. If yes, see Gotcha G1 — those FKs will need to change to reference the composite PK, or you'll need a workaround.
- Default if unsure: audit all FKs before starting the migration, not during.

## Reference implementation

See `examples/`:

- `ddl.sql` — the partitioned table DDL with partition function and initial partitions
- `migration.py` — batched data copy from old table to new (Python, uses psycopg2 or asyncpg)
- `partition-maintenance.sql` — the daily partition-create and partition-drop operations
- `verification.sql` — queries to confirm the migration succeeded and partitions are being managed correctly

Each file carries inline comments marking shape (do not change) vs. parameters (change for your environment).

## Verification

1. **Row-count equivalence:** `SELECT count(*) FROM old_table` should equal `SELECT count(*) FROM new_table` after migration (minus any rows filtered out by retention window if you compressed the window during migration).
2. **Representative sample equivalence:** For a sample of 100 primary-key values, confirm that `SELECT * FROM old_table WHERE id = ?` and `SELECT * FROM new_table WHERE id = ? AND created_at = ?` return equivalent rows.
3. **Partition inventory:** `SELECT inhrelid::regclass FROM pg_inherits WHERE inhparent = 'new_table'::regclass` returns the expected partition set.
4. **Partition-create job dry run:** Manually invoke the partition-create procedure; confirm tomorrow's partition appears. Re-run; confirm idempotency (no duplicate).
5. **Partition-drop job dry run:** Manually invoke the partition-drop procedure against a scratch partition; confirm removal.

If verification fails, see `gotchas.md`.

## Gotchas

See `gotchas.md` for the structured record. Highlights:

- **G1:** FK references from other tables will break if they reference the single-column PK after you switch to composite.
- **G2:** Using per-partition unique indexes instead of composite PK sounds cleaner but creates a different problem — PG can't enforce uniqueness across partitions at the parent level.
- **G3:** Partition-DROP is destructive and asynchronous relative to downstream readers. If a reader is mid-transaction holding rows from the partition being dropped, behavior is undefined.
- **G4:** `log_min_duration_statement` and `pg_stat_statements` interactions with partitioned tables have specific quirks around query normalization.

## Portability

See `portability.md`. Currently tested against PostgreSQL 16.14 only; needs validation on 13.x and 17.x.

PostgreSQL's partitioning has evolved substantially across versions:
- 10.x: declarative partitioning introduced, but with significant limitations (no default partitions, no FKs to partitioned tables, etc.)
- 11.x: most limitations lifted
- 12.x-16.x: incremental improvements
- 17.x: minor DDL conveniences

The pattern applies broadly but specific DDL syntax may need minor adjustment per version.

## Edge cases not covered

- Multi-column partition keys (`PARTITION BY RANGE (date, customer_id)`). This pattern uses single-column partition keys only.
- Hash partitioning. This pattern is range-partitioning only. For hash, see `../pg-partition-hash/` (not yet written).
- Tables with triggers that reference the single-column PK. Trigger refactoring is out of scope.
- Online migration with zero-downtime cutover using logical replication. This pattern uses the "copy + rename" approach, which has a short window of unavailability during the cutover rename. For zero-downtime, see `../pg-migration-logical-replication/` (not yet written).

## What is intentionally NOT in this pattern

- Decisions about whether to partition at all. This pattern assumes you've decided to partition; the decision itself is a different conversation.
- Performance tuning after partitioning. Partition pruning requires query plan verification; tuning is downstream work.
- Archive strategy for dropped partitions. "Drop partition" vs. "move to cold storage" vs. "export to Parquet" is a separate decision.
