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

**Early draft.** The pattern has been authored but has pending revisions from a 2026-11-29 independent review (preserved in the parent system-patterns repo at `reviews/2026-11-29-ginny-gpt-6/`). Specifically:

- T01: ID uniqueness invariant was unstated. Compound PK is sequence-issued uniqueness under controlled writes, not DB-enforced global uniqueness. **Revision pending.**
- T02: Concurrent writes during backfill/cutover unspecified. The original implementation's mechanism is not reliably recalled; this will be labeled as an explicit open question in a subsequent revision rather than fabricated. **Revision pending.**
- T03: OID-bound dependency handling omitted (views, FKs, triggers, rules, prepared statements). **Revision pending.**
- T04: `drop_old_partition_if_safe()` name implies an invariant the code does not establish. Rename + fail-closed + retention-release authorization. **Revision pending.**
- T05: Specific PostgreSQL claims need correction or retraction (G3 lock-behavior overgeneralization, G4 `pg_stat_statements` claim unsupported, INSERT...SELECT lock claim, size thresholds mislabeled). **Revision pending.**
- T06: Time-zone, schema-qualification, catalog-based partition bounds. **Revision pending.**
- T07: Missing artifacts (`examples/migration.py`, `examples/verification.sql`), status contradictions, RDS mislabel in `portability.md`. **Revision pending.**

Do not treat the current content as production-ready. Watch commits as revisions land, or check the parent system-patterns repo's dispositions file for cross-repo pointers.

## Contributing

- See [github.com/tweldy/system-patterns/blob/main/CONTRIBUTING.md](https://github.com/tweldy/system-patterns/blob/main/CONTRIBUTING.md) for methodology.
- Substantive critique, especially reproduction reports or counter-examples, is welcome as issues or PRs.
- Reviews of this pattern land in this repo's `reviews/` directory (once established). Cross-cutting methodology reviews live in system-patterns.

## License

CC0 1.0 Universal. See `LICENSE`.
