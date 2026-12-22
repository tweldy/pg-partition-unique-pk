# Gotchas — pg-partition-unique-pk

Structured records for known failure modes. Each record is intentionally shaped like a finding in the low-resource-vision format.

Scope note: the examples in this file reflect PostgreSQL 16.x behavior documented at the sources in `references.md`. PG-version-sensitive claims are annotated.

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

## G3 — Partition DROP blocks and can time out under reader activity

(Revised 2026-12-21 after review finding T05-G3. The original phrasing — "behavior is undefined" and immediate reader failure — was inaccurate.)

- **What:** `DROP TABLE partition_2026_10_01` requests an `ACCESS EXCLUSIVE` lock on the partition. That lock conflicts with every other lock mode, including the `ACCESS SHARE` lock that any running `SELECT` holds. PostgreSQL's default behavior is for the `DROP` to **wait** in the lock queue until it can acquire the exclusive lock, not to kill the reader. During the wait, new readers that arrive after the `DROP` starts queue behind it. Once the drop succeeds, subsequent queries referencing that partition name fail with `relation "..." does not exist`.
- **When it bites:**
  - A long-running analytical query against the partition blocks `DROP` indefinitely (until `statement_timeout` or `lock_timeout` fires on the `DROP`'s session, or until the query finishes).
  - While `DROP` is waiting, new queries against ANY partition of the parent table that need to acquire locks on the partition being dropped (or that take out a parent-level lock) queue behind it — a lock-contention cascade.
  - Cached query plans in long-lived application sessions or prepared statements that reference the dropped partition by name fail on next execution with `relation ... does not exist`.
  - On Aurora PostgreSQL in particular, writer-reader replication of DDL has specific semantics worth testing separately.
- **How to detect:**
  - `SELECT * FROM pg_stat_activity WHERE wait_event_type = 'Lock' AND query LIKE '%DROP TABLE%'` while a drop is pending.
  - Reader error logs showing `relation ... does not exist` errors that temporally correlate with partition-drop events.
- **Workaround:**
  1. Set a `lock_timeout` on the drop session so a blocked drop fails cleanly instead of blocking everything behind it (`SET lock_timeout = '30s'` before `DROP TABLE`). Retry outside business hours.
  2. Prefer `ALTER TABLE parent DETACH PARTITION ... CONCURRENTLY` (PG 14+), which avoids the `ACCESS EXCLUSIVE` on the parent, then `DROP TABLE` the detached partition separately. The detach itself can still block on partition-level locks, but the parent table stays available.
  3. Schedule partition drops for low-traffic windows.
  4. Build an extract-first discipline so partitions are only dropped after the data has been safely written elsewhere (concrete example: an orchestrator DAG that gates the partition drop on successful extract to a downstream durable store such as Iceberg). See the pattern's retention-release authorization doctrine in `PATTERN.md`.

## G4 — RETRACTED: pg_stat_statements with partitioned tables

(Retracted 2026-12-21 after review finding T05-G4.)

The original claim — that `pg_stat_statements` normalization produces separate entries per pruned partition for logically-identical queries — was unsupported by the PostgreSQL documentation and not reproduced against a specific version. Query grouping in `pg_stat_statements` is determined by the normalized query text and the queryId hash, which depend on the AST, not on which partitions get pruned at plan time. Separate entries do appear when queries reference specific partitions by name (direct relation reference bypasses the parent); that is a different mechanism from what the original gotcha described.

If you observe fragmented `pg_stat_statements` behavior against a partitioned table, inspect whether the application code or the query planner is substituting partition names for the parent reference. A reproducible test case with the specific PostgreSQL version and the query shape would be useful for a future revision.

## G5 — Composite PK changes INSERT semantics for callers

- **What:** When PK changes from `(id)` to `(id, created_at)`, callers doing `INSERT ... ON CONFLICT (id) DO ...` will now fail — the conflict target must match the actual unique constraint.
- **When it bites:** Application code that uses `ON CONFLICT (id)` idioms breaks on first INSERT after cutover.
- **How to detect:** grep your application code for `ON CONFLICT` targeting this table before migration.
- **Workaround:** update all callers to use `ON CONFLICT (id, created_at)` or `ON CONFLICT ON CONSTRAINT <constraint_name>`. Consider carefully whether the upsert semantics still make sense with composite key — the answer is often "no, you need to reconsider the application pattern."

## G6 — Compound PK does not enforce global ID uniqueness (INV-01 demonstration)

(Added 2026-12-21 after review finding T01.)

- **What:** The compound PK `(id, created_at)` establishes uniqueness of the `(id, created_at)` *tuple*, not of `id` alone. Any application that reads this table joined on `id` only is depending on an invariant the database is not enforcing — it is depending on the discipline that **every writer sources id values from a single database SEQUENCE and never supplies id explicitly**.
- **When it bites:**
  - A bulk `INSERT ... SELECT` from another system supplies explicit `id` values (the sequence is bypassed, and nothing prevents a value that already exists from being inserted again with a different `created_at`).
  - `pg_restore` restores both data and a sequence, and the sequence is behind the high-water mark of the restored data (next `nextval()` collides).
  - A second writer (another service, a lambda, a repair script) uses a different id source.
  - `ALTER SEQUENCE ... RESTART` is run manually and the new start value overlaps existing data.
- **How to detect (invariant-failure test):**
  ```sql
  -- Both inserts succeed, proving the PK does not enforce global id uniqueness.
  INSERT INTO your_partitioned_table (id, created_at, ...) VALUES (42, '2026-01-15 00:00:00+00', ...);
  INSERT INTO your_partitioned_table (id, created_at, ...) VALUES (42, '2026-02-15 00:00:00+00', ...);

  -- In production, scan periodically for id values that appear more than once:
  SELECT id, count(*) FROM your_partitioned_table GROUP BY id HAVING count(*) > 1 LIMIT 10;
  ```
- **Workaround:**
  1. Make the sequence discipline explicit: the `id` column's default is `DEFAULT nextval('your_seq_name')`, the sequence is `OWNED BY your_partitioned_table.id`, and application code never supplies `id` explicitly in INSERTs.
  2. For bulk imports, verify the import does not supply `id`, OR renumber imported `id` values via the sequence before insert.
  3. If the application semantically requires DB-enforced global id uniqueness (not just "uniqueness in practice"), this pattern as published is the wrong tool. Alternatives: a unique BRIN or hash-partitioned shape with partition-aware uniqueness; or a separate side-table that enforces single-column uniqueness and is kept in sync via trigger.
- **Related:** INV-01 in `pattern.json`.

## G7 — OID-bound dependents are not retargeted by rename cutover

(Added 2026-12-21 after review finding T03.)

- **What:** PostgreSQL tracks dependencies between objects by relation OID, not by relation name. Renaming the old table aside and the new table into place changes the names but keeps the OIDs. Some dependent objects follow the relation by name (they re-resolve at query-parse or plan time); others are bound to the OID at creation and continue to point at the renamed-aside old relation.
  - **Follow the name** (continue to work against the new table after rename): FK constraints by catalog mechanics, index names.
  - **Bound to the old OID** (will NOT target the new table after rename): views (`pg_rewrite` entries reference the OID), materialized views, rules, publications/subscriptions (publication tables are OID-referenced), triggers that were defined on the old relation (they stay on the renamed-aside old relation, not on the new one that now has the original name).
  - **Cached in client sessions, not in the database:** prepared statements, application-side query plan caches, ORM metadata — any of these may need to be refreshed on the client side after the cutover.
- **When it bites:** Dashboards, downstream reports, or ingest jobs that read through a view silently continue to read from the renamed-aside old (now-static) relation and miss new data. Trigger-based side effects (e.g., an audit-log trigger) stop firing on new inserts because the trigger is still on the old relation.
- **How to detect:** inventory dependents before cutover using `pg_depend` + `pg_rewrite` + `pg_trigger`. See `examples/verification.sql` section 3 for the inventory query.
- **Workaround:** pre-cutover: produce a complete list of dependents. Post-cutover (after rename): drop and recreate each view/rule/trigger/materialized view/publication member against the new (now renamed-into-place) table. Or produce the DDL for all dependents before cutover and apply it as part of the cutover transaction. Application-side caches must be refreshed via server bounce or explicit prepared-statement invalidation.

## G8 — Session time zone affects CURRENT_DATE and partition bounds

(Added 2026-12-21 after review finding T06.)

- **What:** `CURRENT_DATE` returns the date in the session's `timezone` setting, not UTC. If the partition-management functions use `CURRENT_DATE + 1` as a partition boundary and the session runs in a non-UTC time zone, the boundary lands on a different UTC instant than you expected. Across DST transitions the magnitude of the slip can be an hour either direction. Across accidentally-not-set-timezone sessions on an RDS instance that defaults to UTC but on a laptop that defaults to America/Los_Angeles, the partition drift can be a whole day.
- **When it bites:** Monday morning, you notice some rows timestamped `2026-11-03 23:40:00+00` landed in the partition named `your_table_p2026_11_04` — because the job that created the partitions ran from a laptop in Pacific time at 5pm local on Sunday, saw `CURRENT_DATE = 2026-11-02` (Pacific), and anchored the bounds to Pacific-midnight rather than UTC-midnight.
- **How to detect:** `SHOW timezone` in the session where partitions get created. Compare the displayed `pg_get_expr(c.relpartbound, c.oid)` for recent partitions against what you expected the UTC bounds to be.
- **Workaround:** the maintenance functions in `examples/partition-maintenance.sql` have been revised to anchor explicitly to UTC via `(CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::DATE`. For any new maintenance code, make the UTC anchor explicit; never rely on session timezone.
- **Related doctrine:** parent repo has a "UTC-anchored schedules, not TZ-aware" principle for schedules; the same principle applies to partition bounds.

## G9 — Schema-qualified table names must be parsed by the maintenance functions

(Added 2026-12-21 after review finding T06.)

- **What:** PostgreSQL's `format('%I', 'myschema.mytable')` quotes the ENTIRE string as a single identifier, producing `"myschema.mytable"` — which is a valid identifier name, but refers to a table literally called "myschema.mytable" in the current schema, not to the `mytable` table in the `myschema` schema. Partition-management functions that accept a `table_name` parameter and pass it through `%I` will silently create partitions under the wrong name.
- **When it bites:** you call `create_next_day_partition('reports.customer_events', ...)` expecting the partition to attach to `reports.customer_events`. Instead the partition attaches to a parent named `"reports.customer_events"` in your current `search_path`, or the attach fails with a parent-not-found error.
- **How to detect:** inspect the exact SQL emitted by `EXECUTE format(...)` via `RAISE NOTICE` or `log_statement = 'all'`. The schema qualification will show up as a quoted dotted identifier.
- **Workaround:** the maintenance functions have been revised to accept `table_schema` and `table_name` as separate parameters and compose them as `%I.%I`. See the revised `examples/partition-maintenance.sql`.
