# pg-partition-unique-pk

**Convert a non-partitioned PostgreSQL table with a unique primary key into a range-partitioned table with the partition key in the unique constraint, using daily partition rotation for rolling retention.**

This is a **Layer 0 — Database infrastructure** pattern from the system-patterns community of repositories. See [github.com/tweldy/system-patterns](https://github.com/tweldy/system-patterns) for the methodology framework (`PAPER.md`, `PRINCIPLES.md`) and the pattern catalog (`patterns/INDEX.md`).

## When to use this pattern

- You have an existing PostgreSQL table with a unique primary key that has grown large enough that retention management via row-by-row DELETE is operationally painful.
- You want to convert that table to a range-partitioned-by-date shape where old partitions can be dropped as an O(1) metadata operation.
- The table has (or you are willing to add) a timestamp or date column that is populated at insert time and never updated.
- Your reads are already — or can be — expressed with the timestamp column in the WHERE clause, so partition pruning benefits the read path.

## When NOT to use this pattern

- Reads scan by the unique PK alone and never reference the timestamp column. Partition pruning won't help; the compound PK requirement adds cost with no payoff.
- The unique-PK invariant is DB-enforced global uniqueness that your application depends on (e.g., FK targets from other systems assume collision-free unique IDs). The compound PK is **sequence-issued uniqueness under controlled writes**, not DB-enforced global uniqueness. Read the invariant carefully before adopting.
- The source table is actively written by application code that does `UPSERT (ON CONFLICT)` keyed only on the unique PK column (not the compound). That path requires revision before the pattern applies.

## Files

- **`PATTERN.md`** — full pattern description. Start here after the README.
- **`pattern.json`** — machine-readable manifest (`applies_when`, `required_invariants`, `known_failures`, `verification`, `provenance`).
- **`gotchas.md`** — SQL Server / PostgreSQL quirks and failure modes discovered in-flight.
- **`portability.md`** — which `portability.*` dimensions the pattern claims and the evidence for each.
- **`references.md`** — external documentation and prior art.
- **`examples/`** — reference DDL, migration scripts, partition-maintenance code. Treat as shape, not drop-in.

## Status

**Early draft, revision 0.2** (2026-12-21). T01-T07 technical findings from the 2026-11-29 independent review (preserved in the parent system-patterns repo at `reviews/2026-11-29-ginny-gpt-6/`) have been addressed in this revision:

- **T01 — Uniqueness invariant (INV-01) stated explicitly.** Compound PK establishes tuple uniqueness; global `id` uniqueness depends on sequence discipline (see `PATTERN.md` "The uniqueness invariant" and gotcha G6). **Addressed.**
- **T02 — Live-write migration scoped out explicitly as OQ-01.** Published migration path is offline-only with a declared write-freeze precondition. Original implementation's live-migration mechanism is not reproduced here deliberately. **Addressed (scope-reduced).**
- **T03 — OID-bound dependent-object retargeting.** New Approach step 3; `examples/verification.sql` section 3 inventories dependents from `pg_depend` / `pg_rewrite` / `pg_trigger`; gotcha G7 documents the failure mode. **Addressed.**
- **T04 — `drop_old_partition_if_safe` renamed** to `drop_partition_older_than_retention`; `WHEN others` catch-all removed; retention-release authorization doctrine added to `PATTERN.md`. **Addressed.**
- **T05 — PG claim corrections.** G3 rewritten (DROP blocks, does not kill readers); G4 retracted (`pg_stat_statements` normalization claim unsupported); INSERT...SELECT lock claim removed; size thresholds labeled as heuristics / opinions. **Addressed.**
- **T06 — UTC anchoring, schema-qualified identifiers.** `partition-maintenance.sql` now uses `(CURRENT_TIMESTAMP AT TIME ZONE 'UTC')::DATE` and `%I.%I`; gotchas G8 and G9 added. **Addressed.**
- **T07 — Missing artifacts restored.** `examples/migration.py` and `examples/verification.sql` now exist; `portability.md` RDS mislabel corrected; `pattern.json` evidence-status field added; `date_validated` renamed to `date_drafted`. **Addressed.**

**Still not production-ready** despite T01-T07 being addressed. The published files have not been re-executed end-to-end from this repository against a fresh PostgreSQL instance. Evidence status in `pattern.json` is `author_reported`; promote to `reproduced_locally` only after that reproduction run succeeds. See the parent `system-patterns` repo's `dispositions.json` for cross-repo tracking of the full review methodology (M01/A02/A03 findings addressed in the parent repo's `PRINCIPLES.md` P23/P24/P25).

## Contributing

- See [github.com/tweldy/system-patterns/blob/main/CONTRIBUTING.md](https://github.com/tweldy/system-patterns/blob/main/CONTRIBUTING.md) for methodology.
- Substantive critique, especially reproduction reports or counter-examples, is welcome as issues or PRs.
- Reviews of this pattern land in this repo's `reviews/` directory (once established). Cross-cutting methodology reviews live in system-patterns.

## License

CC0 1.0 Universal. See `LICENSE`.
