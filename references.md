# References — pg-partition-unique-pk

External documentation and tools that this pattern depends on or recommends.

## PostgreSQL documentation

- **Table partitioning** — https://www.postgresql.org/docs/current/ddl-partitioning.html
  The canonical reference for declarative partitioning. Covers CREATE TABLE ... PARTITION BY, attaching / detaching partitions, and constraint behavior.
- **Unique constraints on partitioned tables** — https://www.postgresql.org/docs/current/ddl-partitioning.html#DDL-PARTITIONING-DECLARATIVE-LIMITATIONS
  The specific rule that unique constraints must include the partition column. The constraint that gives this pattern its reason to exist.
- **pg_inherits catalog** — https://www.postgresql.org/docs/current/catalog-pg-inherits.html
  Used by the partition-maintenance SQL to enumerate partitions.
- **ALTER TABLE ... DETACH PARTITION CONCURRENTLY** — https://www.postgresql.org/docs/current/sql-altertable.html
  PostgreSQL 14+ feature that allows partition detachment without an AccessExclusiveLock. Relevant to Gotcha G3.

## Tools referenced in the pattern

- **pg_cron** — https://github.com/citusdata/pg_cron
  In-database job scheduler. Can run partition-management functions on a schedule.
- **pg_partman** — https://github.com/pgpartman/pg_partman
  Extension that automates partition maintenance (create/drop) for time-based and serial-based partitioning. An alternative to writing the partition-maintenance SQL yourself. Mature, well-maintained.
- **wal2json** — https://github.com/eulerto/wal2json
  Logical decoding output plugin that emits WAL changes as JSON. Useful if you want to read partition changes via CDC rather than polling the table directly. PostgreSQL CDC is zero-cost on the source side, which is why this is relevant.
- **pglogical** — https://github.com/2ndQuadrant/pglogical
  Logical replication framework. Relevant if you want zero-downtime migration (edge case not covered by this pattern).

## Reading on partitioning strategy

- **"Table partitioning in PostgreSQL" by Hubert "depesz" Lubaczewski** — https://www.depesz.com/tag/partitioning/
  Depesz's long-running blog has multiple detailed posts on partitioning edge cases, including the unique-constraint problem and various workarounds.
- **"PostgreSQL partitioning: Best practices" — Crunchy Data blog** — https://www.crunchydata.com/blog/partitioning-postgresql-with-table-inheritance-and-partitioning
  Working practitioner's overview; complements the official docs with real-world advice.
- **PostgreSQL wiki on partitioning** — https://wiki.postgresql.org/wiki/Table_partitioning
  Community wiki with historical context on how partitioning evolved across PG versions.

## Prior art — specific sites that have done this at scale

- **Zalando's PostgreSQL deployment** (open-sourced as Spilo and Patroni) partitions heavily and has published on the operational patterns.
- **GitLab's database documentation** describes their partitioning strategy for the issues and merge_requests tables, which is a close analog to this pattern at larger scale.
- **TimescaleDB** — https://www.timescale.com/
  PostgreSQL extension specifically for time-series workloads. For time-partitioned data, TimescaleDB's "hypertables" automate many of the operations in this pattern. Worth evaluating as an alternative if your workload is time-series specifically.

## Related patterns in this library (planned)

- `pg-row-width-reduction` — for the "wide table" problem that often co-occurs with "large table"
- `pg-partition-hash` — for hash-partitioned workloads
- `pg-migration-logical-replication` — zero-downtime migration via pglogical or native logical replication
- `airflow-gated-partition-drop` — the orchestration pattern for safely gating partition-drop on downstream preservation

## What is NOT referenced here

- Vendor-specific partitioning features (Aurora-specific optimizations, Azure Hyperscale Citus, etc.). This pattern is PostgreSQL-native. Vendor-specific features are intentionally out of scope.
- Deep internals of PostgreSQL partition pruning. The pattern treats pruning as a black-box optimization; readers interested in the internals should start with the official docs and the PG source.
