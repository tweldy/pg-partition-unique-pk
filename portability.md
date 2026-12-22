# Portability — pg-partition-unique-pk

Portability claims are scoped per the `A03` dimensions-of-portability taxonomy (see parent `system-patterns` repo, principle P25):

- `deployment_portability`: same technology on alternative infrastructure (e.g., PostgreSQL on RDS vs. self-hosted Postgres).
- `technology_portability`: replace implementation technology while preserving externally visible behavior (e.g., Postgres → MySQL).
- `architectural_portability`: replace the surrounding ecosystem of interacting services while preserving required capabilities.

Each stack test exercises one specific dimension; two stacks that differ only in minor version do not demonstrate deployment portability, let alone technology portability.

## Stacks drafted against

### PostgreSQL 16.14 on AWS RDS (managed service)

- **Dimension exercised:** **none proven.** This is the single stack the pattern was drafted against. It is not a portability demonstration on its own.
- **Infrastructure:** AWS RDS db.m6in.4xlarge instance class, RDS-managed PostgreSQL 16.14. RDS is a managed service, not self-hosted; this detail was mislabeled in an earlier revision and corrected.
- **Status:** approach drafted, DDL in `examples/ddl.sql` is believed to run without modification (not re-verified end-to-end against a fresh RDS instance from the published files).
- **Reproduction procedure used (reported):** created a scratch schema, replicated the pattern end-to-end on a table with meaningful volume, verified row-count equivalence and partition inventory, exercised partition-create and partition-drop operations.
- **Evidence status:** `author_reported`. Promote to `reproduced_locally` only after the published files produce an end-to-end working migration against a fresh RDS instance.

### Everything else: NOT YET DEMONSTRATED

The pattern is nominally portable along the `deployment_portability` dimension to:

- PostgreSQL 16.x on other managed services (Aurora PostgreSQL, Cloud SQL, Azure Database for PostgreSQL).
- PostgreSQL 16.x self-hosted (bare-metal or VM).
- PostgreSQL 13.x, 14.x, 15.x on any infrastructure — minor DDL syntax adjustments may apply; approach is identical.
- PostgreSQL 17.x — minor conveniences, no breaking changes expected.

**None of the above have been empirically verified.** Until they are, the portability claim remains a hypothesis, not a demonstration.

**Technology portability (Postgres → non-Postgres) is not claimed.** The partition-column-in-PK requirement is a PostgreSQL-specific constraint; other engines have different uniqueness-under-partitioning rules.

**Architectural portability is not meaningfully discussable at this pattern's layer.** This is a Layer 0 pattern (database-internal shape change); it is consumed by Layer 1 capture patterns, which is where architectural choices appear.

## Portability proof requirement (per parent-repo P18, P24, P25)

**Deployment portability is considered demonstrated** after the pattern has been end-to-end reproduced on at least two distinct infrastructure variants, with the reproduction procedure documented and the result independently verifiable:

1. PostgreSQL 16.x on AWS RDS (primary environment — needs re-run from published files to count)
2. PostgreSQL 16.x self-hosted or on a different managed service (not yet)
3. PostgreSQL 15.x on any infrastructure (not yet)

Community contribution for any of the above would move the deployment-portability claim from "nominally portable" to "demonstrated portable on N stacks."

## Known non-portability

- **CockroachDB, YugabyteDB, PostgreSQL-compatible-but-not-PostgreSQL databases:** these implement partitioning differently or not at all. This pattern specifically does NOT apply there.
- **Citus / PostgreSQL extension-based distributed partitioning:** different model (hash-based distribution + data placement). This pattern is PG-native partitioning only.
- **Older PostgreSQL versions (< 10.x):** PG 10 introduced declarative partitioning. Earlier versions require `INHERITS`-based workarounds that are substantially different and not covered by this pattern.

## Reproduction procedure

When testing against a new stack, run:

1. Create a test database on the target stack.
2. Apply `examples/ddl.sql` to create the partitioned table + initial partitions.
3. Create a source (non-partitioned) table with the same column shape; load a representative data volume (at least 100k rows; 1M+ is better).
4. Follow the migration procedure in `examples/migration.py` (offline-only; write-freeze the source first).
5. Run the verification queries from `examples/verification.sql`.
6. Exercise the partition-management operations in `examples/partition-maintenance.sql` (create tomorrow's partition, drop oldest).
7. Document the result in a new section of this file, including PostgreSQL version, infrastructure, exact commands, and any deltas from the published files.

If any step fails or behaves differently from PG 16.14, document the delta.

## Status

Current deployment-portability status: **drafted against 1 stack, no independent reproduction of the published files, nominally portable to several more PostgreSQL versions and infrastructure variants.**

When the first independent reproduction lands, the status becomes "demonstrated on 1 stack via published files." When the second independent reproduction on a different infrastructure variant lands, the status becomes "deployment-portability demonstrated (2 stacks)."
