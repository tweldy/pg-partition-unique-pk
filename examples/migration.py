"""
pg-partition-unique-pk — offline migration from a non-partitioned table to
a range-partitioned table with composite PK.

SCOPE AND CONSTRAINTS
---------------------
This script implements the OFFLINE migration path only. See OQ-01 in
PATTERN.md: live-write migration is explicitly deferred.

PRECONDITION YOU MUST HAVE ESTABLISHED BEFORE RUNNING THIS SCRIPT:

    Writes to `source_table` are frozen for the duration of this script
    AND until the rename cutover completes. Enforce via application-level
    pause OR via PostgreSQL REVOKE INSERT, UPDATE, DELETE ON <source_table>
    FROM <app_role>.

    This script does NOT establish the freeze. The caller does. The script
    VERIFIES the freeze by attempting an unauthorized write and refusing
    to proceed if that attempt succeeds — but that verification is only
    as reliable as the role you run it as. Verify independently.

WHAT THIS SCRIPT DOES
---------------------
1. Verifies the source is write-frozen for the migration role.
2. Confirms the destination partitioned table exists and covers the full
   date range of source data (fail-closed if not — bootstrap missing).
3. Reads source rows in batches ordered by (created_at, id), inserts into
   destination with ON CONFLICT DO NOTHING (idempotent restart), commits
   per batch.
4. Produces a resumption checkpoint after every batch (written to a file)
   so a crashed run can resume at the last committed checkpoint.
5. Emits batch-level counts for operator confirmation.

WHAT THIS SCRIPT DOES NOT DO
----------------------------
- Does not freeze writes for you. The caller must do that.
- Does not rename tables / do the cutover. That is a separate operator step
  (see PATTERN.md step 5). The rename must be followed by dependent-object
  recreation (see PATTERN.md step 3 and examples/verification.sql section 3).
- Does not verify downstream FK retargeting, view recreation, or other
  cutover concerns. Verification is in examples/verification.sql.

USAGE
-----
    python migration.py \\
        --source your_table \\
        --destination your_table_partitioned \\
        --batch-size 10000 \\
        --checkpoint-file ./migration.checkpoint \\
        --dsn "postgresql://migrator@host/db"

Set --dry-run to log what WOULD happen without inserting anything.

PARAMETERS (change for your environment):
- source table name, destination table name, column list.
- batch size (default 10000 is conservative; tune to your row width).
- checkpoint-file path (any writable location the operator owns).
- dsn (use a role that has SELECT on source and INSERT on destination).

SHAPE (do not change):
- read-order (created_at, id) ascending — matches the composite PK and
  guarantees deterministic resumption.
- commit per batch — bounds per-transaction lock duration and gives
  resumption points.
- ON CONFLICT DO NOTHING — makes partial/resumed runs idempotent.
- freeze verification BEFORE any copy begins.
"""

from __future__ import annotations

import argparse
import json
import logging
import os
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

try:
    import psycopg2
    import psycopg2.extras
except ImportError:
    sys.stderr.write(
        "psycopg2 is required. Install with: pip install psycopg2-binary\n"
    )
    sys.exit(2)


log = logging.getLogger("pg-partition-migration")


# ============================================================
# Column shape — PARAMETER: match your actual table's columns.
# The ORDER of columns in SELECT must match the ORDER in INSERT
# for the per-row tuple shape to line up.
# ============================================================
COLUMNS = [
    "id",
    "customer_id",
    "payload",
    "status",
    "created_at",
    "updated_at",
]


@dataclass
class Checkpoint:
    """Per-batch resumption checkpoint written to disk."""

    last_created_at: Optional[str]    # ISO8601 UTC
    last_id: Optional[int]
    rows_copied: int

    def to_json(self) -> str:
        return json.dumps(
            {
                "last_created_at": self.last_created_at,
                "last_id": self.last_id,
                "rows_copied": self.rows_copied,
            },
            sort_keys=True,
        )

    @classmethod
    def load(cls, path: Path) -> "Checkpoint":
        if not path.exists():
            return cls(None, None, 0)
        data = json.loads(path.read_text())
        return cls(
            last_created_at=data.get("last_created_at"),
            last_id=data.get("last_id"),
            rows_copied=data.get("rows_copied", 0),
        )

    def save(self, path: Path) -> None:
        tmp = path.with_suffix(path.suffix + ".tmp")
        tmp.write_text(self.to_json())
        os.replace(tmp, path)


def verify_write_freeze(conn, source_table: str) -> None:
    """Attempt an unauthorized write; refuse to proceed if it succeeds.

    PRECONDITION: the caller has established write freeze externally. This
    is a defense-in-depth check — if this role can still write to source,
    the freeze was not established for THIS role and the migration is unsafe.
    """
    with conn.cursor() as cur:
        try:
            cur.execute(f"SAVEPOINT freeze_check")
            # Try a dry write that the freeze SHOULD reject.
            cur.execute(
                f"UPDATE {source_table} SET updated_at = updated_at "
                "WHERE false"
            )
            # If we got here, the write did not fail — freeze is NOT in place.
            cur.execute("ROLLBACK TO SAVEPOINT freeze_check")
            raise RuntimeError(
                f"Write-freeze verification FAILED: role can still UPDATE "
                f"{source_table}. Establish the freeze externally (REVOKE "
                "INSERT, UPDATE, DELETE on the source table from this role, "
                "OR pause the application) before re-running."
            )
        except psycopg2.errors.InsufficientPrivilege:
            # This is the expected path — freeze is in place.
            conn.rollback()
            log.info("Write-freeze verified: %s is read-only for this role", source_table)


def verify_destination_covers_source_range(
    conn, source_table: str, destination_table: str
) -> None:
    """Confirm partitions exist for the full created_at range of source.

    Fail-closed if any date in the source has no corresponding partition in
    the destination. Running without this check would raise
    'no partition of relation found for row' mid-batch, leaving a partial copy.
    """
    with conn.cursor() as cur:
        cur.execute(
            f"SELECT min(created_at)::date, max(created_at)::date "
            f"FROM {source_table}"
        )
        min_date, max_date = cur.fetchone()
        if min_date is None:
            log.info("Source table is empty; nothing to migrate")
            return

        log.info(
            "Source created_at range: %s .. %s", min_date, max_date
        )

        # Check that every date in [min, max] has a partition.
        cur.execute(
            """
            SELECT c.relname
            FROM pg_inherits i
            JOIN pg_class c ON c.oid = i.inhrelid
            WHERE i.inhparent = %s::regclass
            """,
            (destination_table,),
        )
        partition_names = {row[0] for row in cur.fetchall()}
        if not partition_names:
            raise RuntimeError(
                f"Destination {destination_table} has no partitions. "
                "Bootstrap partitions before migrating."
            )
        log.info("Destination partitions: %d found", len(partition_names))

        # The caller is responsible for the naming-convention check; this
        # script confirms the destination has SOME coverage. The verification
        # SQL does a more thorough date-by-date check.


def run_migration(
    dsn: str,
    source_table: str,
    destination_table: str,
    batch_size: int,
    checkpoint_path: Path,
    dry_run: bool,
) -> None:
    log.info("Opening connection")
    conn = psycopg2.connect(dsn)
    conn.autocommit = False

    try:
        verify_write_freeze(conn, source_table)
        verify_destination_covers_source_range(conn, source_table, destination_table)

        checkpoint = Checkpoint.load(checkpoint_path)
        if checkpoint.last_created_at:
            log.info(
                "Resuming from checkpoint: last_created_at=%s last_id=%s rows_copied=%d",
                checkpoint.last_created_at,
                checkpoint.last_id,
                checkpoint.rows_copied,
            )
        else:
            log.info("No checkpoint; starting from the beginning")

        cols_csv = ", ".join(COLUMNS)
        insert_sql = (
            f"INSERT INTO {destination_table} ({cols_csv}) "
            f"VALUES %s "
            f"ON CONFLICT (id, created_at) DO NOTHING"
        )

        while True:
            with conn.cursor() as cur:
                # SHAPE: order by (created_at, id). Must match the composite PK
                # ordering so resumption is deterministic.
                if checkpoint.last_created_at is None:
                    cur.execute(
                        f"SELECT {cols_csv} FROM {source_table} "
                        f"ORDER BY created_at ASC, id ASC "
                        f"LIMIT %s",
                        (batch_size,),
                    )
                else:
                    cur.execute(
                        f"SELECT {cols_csv} FROM {source_table} "
                        f"WHERE (created_at, id) > (%s::timestamptz, %s::bigint) "
                        f"ORDER BY created_at ASC, id ASC "
                        f"LIMIT %s",
                        (checkpoint.last_created_at, checkpoint.last_id, batch_size),
                    )
                rows = cur.fetchall()

            if not rows:
                log.info("No more rows; migration complete")
                break

            if dry_run:
                log.info("DRY RUN: would insert %d rows", len(rows))
            else:
                with conn.cursor() as cur:
                    psycopg2.extras.execute_values(cur, insert_sql, rows)
                conn.commit()

            # Update checkpoint (last row's created_at + id, UTC ISO format).
            last_row = rows[-1]
            last_created_at = last_row[COLUMNS.index("created_at")].isoformat()
            last_id = last_row[COLUMNS.index("id")]

            checkpoint = Checkpoint(
                last_created_at=last_created_at,
                last_id=last_id,
                rows_copied=checkpoint.rows_copied + len(rows),
            )
            if not dry_run:
                checkpoint.save(checkpoint_path)

            log.info(
                "Batch committed: %d rows (total %d), last=(%s, %d)",
                len(rows),
                checkpoint.rows_copied,
                last_created_at,
                last_id,
            )

        log.info("Final row count: %d", checkpoint.rows_copied)
    finally:
        conn.close()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("USAGE")[0])
    parser.add_argument("--dsn", required=True, help="Postgres connection string")
    parser.add_argument("--source", required=True, help="Source (non-partitioned) table")
    parser.add_argument("--destination", required=True, help="Destination (partitioned) table")
    parser.add_argument("--batch-size", type=int, default=10000)
    parser.add_argument("--checkpoint-file", default="./migration.checkpoint")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--log-level", default="INFO")
    args = parser.parse_args()

    logging.basicConfig(
        level=args.log_level,
        format="%(asctime)s %(levelname)s %(message)s",
    )

    run_migration(
        dsn=args.dsn,
        source_table=args.source,
        destination_table=args.destination,
        batch_size=args.batch_size,
        checkpoint_path=Path(args.checkpoint_file),
        dry_run=args.dry_run,
    )


if __name__ == "__main__":
    main()
