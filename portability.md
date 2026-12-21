# Portability — pg-partition-unique-pk

## Stacks tested

### Primary: PostgreSQL 16.14

- Validated on: self-hosted PostgreSQL 16.14 running on AWS RDS db.m6in.4xlarge
- Status: approach confirmed. DDL in `examples/ddl.sql` runs without modification. Partition management via plain SQL functions works as documented.
- Test procedure: created a scratch schema, replicated the pattern end-to-end on a 1M-row table, verified row-count equivalence and partition inventory, exercised partition-create and partition-drop operations.

### Secondary: NOT YET VALIDATED

The pattern is nominally portable to:

- PostgreSQL 13.x, 14.x, 15.x — minor DDL syntax tweaks may apply; approach is identical.
- PostgreSQL 17.x — minor conveniences (improved `CREATE TABLE ... PARTITION BY` ergonomics) but no breaking changes expected.
- Amazon Aurora PostgreSQL-compatible — partitioning behavior is PostgreSQL-equivalent; should port cleanly.
- Google Cloud SQL for PostgreSQL — same.
- Azure Database for PostgreSQL — same.
- On-premises PostgreSQL — same.

None of the above have been empirically verified. Until they are, the "portability claim" is a hypothesis, not a demonstration.

## Portability proof requirement (per P18)

This pattern will be considered portable after it has been demonstrated end-to-end on at least two of the following combinations, with the reproduction procedure documented:

1. PostgreSQL 16.x on AWS RDS (primary — DONE)
2. PostgreSQL 15.x on Google Cloud SQL or Azure Database (not yet)
3. PostgreSQL 14.x on Amazon Aurora (not yet)
4. PostgreSQL 13.x on-premises / self-hosted (not yet)
5. PostgreSQL 17.x on any of the above (not yet)

Community contribution for any of the above would move the pattern from "nominally portable" to "demonstrated portable."

## Known non-portability

- **CockroachDB, YugabyteDB, PostgreSQL-compatible-but-not-PostgreSQL databases:** these implement partitioning differently or not at all. This pattern specifically does NOT apply there.
- **Citus / PostgreSQL extension-based distributed partitioning:** different model (hash-based distribution + data placement). This pattern is PG-native partitioning only.
- **Older PostgreSQL versions (< 10.x):** PG 10 introduced declarative partitioning. Earlier versions require `INHERITS`-based workarounds that are substantially different and not covered by this pattern.

## Reproduction procedure

When testing against a new stack, run:

1. Create a test database on the target stack.
2. Create a source table matching the shape in `examples/ddl.sql` (comments mark the shape parts).
3. Load a representative data volume (at least 100k rows; 1M+ is better).
4. Follow the migration procedure: create partitioned table, batch-copy, cut over.
5. Run the verification queries from `../PATTERN.md` section "Verification."
6. Exercise the partition-management operations (create tomorrow's partition, drop oldest).
7. Document the result in a new section of this file.

If any step fails or behaves differently from PG 16.14, document the delta.

## Status

The portability claim is currently **"validated on 1 stack, nominally portable to several more."** When the second stack validation lands, the status becomes "demonstrated portable (2 stacks)."
