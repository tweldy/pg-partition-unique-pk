# Pattern: Convert a PostgreSQL table with a unique primary key to a range-partitioned table

**Pattern id:** `pg-partition-unique-pk`
**Version:** 0.2 (revised 2026-12-21 against review findings T01-T07)
**Date drafted:** 2026-11-17
**Environment drafted against:** PostgreSQL 16.14 on AWS RDS db.m6in.4xlarge (managed service)
**Evidence status:** `author_reported` — the shape has been run against the drafting environment, but an end-to-end reproduction from THIS repository's published files has not been executed
**Scope:** offline migration only; see **Open question OQ-01** below for live-write migration (deferred)
**Authors:** TJ Weldy (hypothesis, environment experience, factual corrections); Claude Opus 4.7 (prose, structure, revision)

## Problem shape — exit here if this isn't yours

You have a PostgreSQL table that has grown organically and is now large enough that operations on it (vacuum, index rebuild, bulk insert, archival) are painful. You want to partition it so that per-partition maintenance replaces per-table maintenance. The table has a unique primary key that you want to preserve.

**The specific friction:** PostgreSQL's native table partitioning requires that any unique constraint or primary key include the partitioning column. If your current primary key is a single column like `id`, and you want to partition by a different column like `created_at`, the naive approach fails.

If your situation is different — table is small, no unique PK, row width is the primary pain rather than table size — this pattern probably doesn't apply.

## The uniqueness invariant (INV-01) — read this before adopting

The composite primary key `(id, created_at)` that this pattern recommends enforces uniqueness of the **tuple** `(id, created_at)`. It does **NOT** enforce global uniqueness of `id` across partitions on its own.

> `INSERT ... (id, created_at) VALUES (42, '2026-01-15')` and
> `INSERT ... (id, created_at) VALUES (42, '2026-02-15')`
> **both succeed.** PostgreSQL sees them as two distinct tuples.

The practical uniqueness of `id` that application code relies on comes from a separate mechanism: a database SEQUENCE supplies `id` values at insert time, every writer uses that sequence, and no writer supplies `id` explicitly. In other words — this pattern's `id` uniqueness is **sequence-issued uniqueness under controlled writes**, NOT **DB-enforced global uniqueness**.

Read the distinction carefully before adopting. If your application semantically requires DB-enforced global `id` uniqueness — for instance, FKs from other systems that assume `id` alone is collision-free, imports from upstream sources that supply explicit `id` values, bulk loads that bypass the sequence — then this pattern as published is not the right tool. See gotcha G6 for the failure test and the sequence-discipline requirements.

## When to use

- "I have a large PostgreSQL table with a unique primary key and I want to partition it."
- "I want to partition a table by a date column but the existing PK isn't that column."
- "I need rolling retention on a PostgreSQL table where old partitions get dropped and new ones get added, and the table has a logical unique key that must be preserved."
- "My PostgreSQL vacuum / maintenance operations are blocking production because the table is too large to maintain atomically."

## When NOT to use

- The table is small enough that per-table maintenance operations complete without operational impact. The pattern justifies its cost against operational pain, not against table size on its own. Common heuristic thresholds are quoted in community discussion (around 10 GB) but these are opinions, not measured applicability boundaries.
- The unique key is logical only — no actual UNIQUE constraint or PK is declared on the table. In that case, no constraint-preservation problem exists; partition freely.
- Your application depends on **DB-enforced global `id` uniqueness**, not sequence-issued-under-controlled-writes uniqueness. See INV-01 above and gotcha G6.
- You need true global uniqueness across all partitions that includes the partition key as a hidden column. This pattern's composite-PK approach has a specific failure mode when FKs from other tables reference the single-column PK (see Gotcha G1).
- You are considering partitioning for performance (query speed) rather than maintenance. Partitioning is a maintenance tool first; its query-performance benefits require partition pruning, which requires queries that filter on the partition column. If your queries don't do this, partitioning will not help and may hurt.
- **The source table is actively written during migration.** See OQ-01 below.

## Open question OQ-01 — concurrent writes during migration

The migration procedure in this pattern — batch copy, rename cutover — assumes **no writes against the source table** during the window from "first batch begins" to "rename completes". Running the published procedure against a live-write table will silently drop rows inserted after their batch was copied.

The author's original production implementation addressed intervening writes. That mechanism is not reliably recalled and is **not reproduced here, deliberately**, to avoid fabricating fluent prose that the author cannot stand behind. A clean-room live-migration design is deferred to a future version of this pattern.

**Mitigation available today:**
- Declare a write freeze on the source table for the duration of batch copy + rename. Enforce via application-level pause OR PostgreSQL `REVOKE INSERT, UPDATE, DELETE ON old_table FROM app_role` for the migration window.
- Verify the freeze before starting the migration by attempting an unauthorized write and confirming it fails.
- Resume writes against the new (renamed-into-place) table.

**Revisit when:** original mechanism is recovered from source control, OR a clean-room live-migration design is independently validated under sustained concurrent workload. Preserved in parent `system-patterns/FUTURE_VERSIONS.md` under *Live-migration mechanism for `pg-partition-unique-pk`*.

## Approach

High-level strategy. Each numbered step maps to a section in `examples/migration.py`.

### 1. Decide on composite PK with the partition column included.

PostgreSQL's constraint requires the partition column be part of any unique constraint. Making the PK composite (e.g., `(id, created_at)`) is the cleanest resolution. Alternative approaches (per-partition unique indexes, triggers enforcing global uniqueness) are more fragile; see Gotcha G2. Also re-read INV-01 above — you are explicitly accepting the "sequence-issued, not DB-enforced" invariant.

### 2. Create the partitioned table in parallel to the existing one.

Do not try to convert the existing table in place. PostgreSQL has no `ALTER TABLE ... SET PARTITIONED BY` operation. The migration is "create new, copy data, cut over." See `examples/ddl.sql` for the shape.

### 3. Inventory and plan dependent-object retargeting BEFORE cutover.

PostgreSQL tracks object dependencies by relation OID, not by name. The rename cutover in Step 5 changes names but keeps OIDs. Some dependents follow the name and will keep working against the new table after rename; others are bound to the old OID at creation and will continue to point at the renamed-aside old relation after cutover.

- **Follow the name** (continue to work against the new table after rename): FK constraints, index names.
- **Bound to the old OID** (will NOT target the new table after rename): views (`pg_rewrite` entries reference the view's definition tree, which is OID-bound), materialized views, rules, publications (their table membership is OID-referenced), triggers that were defined on the old relation (the trigger stays on the renamed-aside old relation, not on the new one that now has the original name).
- **Client-side caches**: prepared statements, application-side query plan caches, ORM metadata. Not retargeted by the database; the client must re-prepare.

**Before cutover, produce a complete inventory of dependents**. See `examples/verification.sql` section 3 for the inventory query. For each dependent, produce the DDL that recreates it against the new table name. The cutover plan is: rename old aside, rename new into place, THEN apply the dependent-recreation DDL in the same transaction (if feasible) or immediately after. Application servers may need to be bounced to refresh prepared-statement caches.

See Gotcha G7 for the full failure mode and recovery.

### 4. Copy data in batches, not one transaction.

For tables with meaningful size, a single `INSERT INTO new SELECT * FROM old` runs as one long-running transaction. The precise lock behavior depends on the statement and the engine version — a plain `INSERT ... SELECT` takes `ROW EXCLUSIVE` on the destination and `ACCESS SHARE` on the source (not `ACCESS EXCLUSIVE`), but the duration and resource use of a single statement running for hours is a problem regardless of what locks it takes. Batched copies with explicit batch commits are safer because they bound the per-statement duration. See `examples/migration.py`.

**Precondition:** write freeze on the source is in place (OQ-01).

### 5. Cut over by rename.

```sql
BEGIN;
ALTER TABLE your_table            RENAME TO your_table_old;
ALTER TABLE your_table_new        RENAME TO your_table;
-- Then apply the dependent-recreation DDL from step 3.
COMMIT;
```

The rename itself is a short lock on each relation. The dependent-recreation DDL may take substantially longer — plan accordingly.

After cutover, verify dependent retargeting with `examples/verification.sql` section 3.

### 6. Install the partition-management job.

Daily job creates tomorrow's partition. See `examples/partition-maintenance.sql`.

**The partition-drop operation is governed by retention-release authorization doctrine (see below); it is NOT installed as an unattended cron job.**

## Retention-release authorization doctrine

The partition-drop function in `examples/partition-maintenance.sql` is named `drop_partition_older_than_retention`. The earlier `drop_old_partition_if_safe` name — revised 2026-12-21 — implied a safety invariant the function does not actually establish. The function does one thing: it drops partitions whose name-encoded date is older than a given cutoff. It does **not** verify that the partition's data has been preserved elsewhere.

The doctrine for safe operation is:

1. An **orchestrator** (Airflow, workflow engine, cron-with-pre-check — any system external to the database) is responsible for retention-release authorization.
2. Before the orchestrator calls `drop_partition_older_than_retention` for a given partition, the orchestrator MUST independently confirm the partition's data has reached its downstream durable store (e.g., Iceberg extract succeeded, checksum verified, downstream commit recorded).
3. The orchestrator records the authorization (per-partition success marker) and the drop call is gated on that marker.
4. If the orchestrator cannot confirm preservation, it does NOT call the drop function; it alerts instead.

Direct scheduling of `drop_partition_older_than_retention` via `pg_cron` is unsafe because `pg_cron` has no mechanism to verify downstream preservation. The partition-create function is safe to schedule unattended because the worst-case failure (already-exists) is idempotent.

## Required decisions (user-specific)

### Decision 1: Which column is the partition column

- What informs: the access pattern of your workload. For time-series data, almost always `created_at` or similar. For customer-isolated data, sometimes `customer_id`. For log-like data, time.
- Default if unsure: the column that most of your `WHERE` clauses filter on, and most of your retention logic operates against.

### Decision 2: Partition granularity (day, week, month)

- What informs: data volume, how often you do maintenance, and your retention window. Daily partitions for high-volume data with short retention; monthly for lower-volume data with longer retention.
- Default heuristic: daily if ingest is roughly ~1 GB/day or larger OR retention is under ~30 days; monthly otherwise. **This is an opinion from one environment**, not a measured threshold.

### Decision 3: Retention window

- What informs: business requirement for how far back data must be accessible in the hot table, versus how old data gets archived or dropped.
- Default heuristic: 7 or 30 days in the hot partitioned table, with older data moved to a separate archive mechanism or dropped. Heuristic only; depends entirely on access patterns and compliance requirements.

### Decision 4: How to handle FKs from other tables

- What informs: whether other tables have FK references to this table's single-column PK. If yes, see Gotcha G1 — those FKs will need to change to reference the composite PK, or you'll need a workaround.
- Default if unsure: audit all FKs before starting the migration, not during.

## Reference implementation

See `examples/`:

- `ddl.sql` — partitioned table DDL with sequence, composite PK, initial partitions
- `migration.py` — batched data copy from old table to new (Python, offline-only; declares write-freeze precondition)
- `partition-maintenance.sql` — the daily partition-create and partition-drop operations
- `verification.sql` — queries to confirm the migration succeeded and partitions are being managed correctly, including the dependent-object inventory (step 3)

Each file carries inline comments marking shape (do not change) vs. parameters (change for your environment).

## Verification

See `examples/verification.sql` for the executable queries. The verification steps are:

1. **Row-count equivalence** (section 1): `SELECT count(*) FROM your_table_old` should equal `SELECT count(*) FROM your_table` after cutover (minus any rows filtered out by retention window if you compressed the window during migration).
2. **Representative sample equivalence** (section 2): for a sample of 100 primary-key values, confirm equivalent rows from old and new.
3. **Dependent-object retargeting** (section 3): every view, trigger, FK, rule, publication member, materialized view that referenced the old relation now references the new relation. No dangling references on the old OID.
4. **Partition inventory** (section 4): `pg_inherits` lists one child per partition defined.
5. **Partition-create job dry run** (section 5): Manually invoke `create_next_day_partition()`; confirm tomorrow's partition appears. Re-run; confirm idempotency (no duplicate).
6. **Partition-drop job dry run** (section 6): Manually invoke `drop_partition_older_than_retention` against a scratch partition; confirm removal.
7. **INV-01 negative test** (gotcha G6): insert the same `id` twice with different `created_at` values; observe both succeed. This is the invariant demonstration, not a failure — it shows what the compound PK does NOT enforce, which is critical to understand before adopting.

If verification fails, see `gotchas.md`.

## Gotchas

See `gotchas.md` for the structured record. Highlights:

- **G1:** FK references from other tables will break if they reference the single-column PK after you switch to composite.
- **G2:** Using per-partition unique indexes instead of composite PK sounds cleaner but creates a different problem — PG can't enforce uniqueness across partitions at the parent level.
- **G3:** Partition DROP blocks under reader activity and can time out; it does not kill readers, but it can cause cascading lock contention. Use `lock_timeout` and `DETACH PARTITION ... CONCURRENTLY` where available.
- **G4:** RETRACTED after review — original claim about `pg_stat_statements` normalization with partitioned tables was unsupported.
- **G5:** Composite PK changes INSERT ON CONFLICT semantics for callers.
- **G6:** Compound PK does NOT enforce global `id` uniqueness; sequence discipline does (invariant INV-01).
- **G7:** OID-bound dependents (views, triggers, rules, publications, materialized views) are not retargeted by rename cutover.
- **G8:** Session timezone affects `CURRENT_DATE` and partition bounds; anchor to UTC explicitly.
- **G9:** Schema-qualified table names in partition-management functions must be parsed by `%I.%I`, not a single `%I`.

## Portability

See `portability.md`. Currently drafted against PostgreSQL 16.14 on AWS RDS only; needs independent reproduction from the published files on at least one additional stack before any deployment-portability claim can be demonstrated. Technology portability (Postgres → non-Postgres) is not claimed.

## Edge cases not covered

- Multi-column partition keys (`PARTITION BY RANGE (date, customer_id)`). This pattern uses single-column partition keys only.
- Hash partitioning. This pattern is range-partitioning only.
- Tables with triggers that reference the single-column PK. Trigger refactoring is out of scope beyond the inventory in Step 3.
- **Online (live-write) migration.** See OQ-01 above.
- Zero-downtime migration via logical replication. This pattern uses the write-freeze + copy + rename approach. For zero-downtime, see `pg-migration-logical-replication` (not yet written).

## What is intentionally NOT in this pattern

- Decisions about whether to partition at all. This pattern assumes you've decided to partition; the decision itself is a different conversation.
- Performance tuning after partitioning. Partition pruning requires query plan verification; tuning is downstream work.
- Archive strategy for dropped partitions. "Drop partition" vs. "move to cold storage" vs. "export to Parquet" is a separate decision — the retention-release authorization doctrine is where this pattern plugs into your archive strategy, but this pattern does not prescribe the archive mechanism.
