"""Controlled MySQL schema migration utility for GatherSeat.

Tracks applied migrations in `schema_migrations` and introspects existing databases
so already-applied DDL migrations (such as 001, 002, 004) are never blindly rerun.

Usage (from repository root):
    python db/migrate.py --status
    python db/migrate.py --baseline
    python db/migrate.py --apply

Connection environment variables:
    GATHERSEAT_DB_HOST          (default: 127.0.0.1)
    GATHERSEAT_DB_PORT          (default: 3307)
    GATHERSEAT_DB_NAME          (default: gatherseat)
    GATHERSEAT_DB_USER          (default: root for --apply, gatherseat for --status)
    GATHERSEAT_DB_ROOT_PASSWORD (used when user is root)
    GATHERSEAT_DB_PASSWORD      (used for non-root user)
"""

import argparse
import os
import re
import sys
from pathlib import Path

MIGRATIONS_DIR = Path(__file__).resolve().parent / "migrations"
MIGRATION_FILE_RE = re.compile(r"^(\d{3}_[a-z0-9_]+)\.sql$")

SCHEMA_MIGRATIONS_DDL = """
CREATE TABLE IF NOT EXISTS schema_migrations (
    version VARCHAR(64) PRIMARY KEY,
    description VARCHAR(255) NOT NULL,
    applied_at TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6)
) ENGINE=InnoDB
"""


def discover_migrations(migrations_dir=MIGRATIONS_DIR):
    """Return sorted list of (version, Path) tuples for numbered migration files."""
    found = []
    for path in sorted(Path(migrations_dir).glob("*.sql")):
        match = MIGRATION_FILE_RE.match(path.name)
        if match:
            found.append((match.group(1), path))
    return found


def split_sql_statements(sql_text):
    """Split a MySQL script containing DELIMITER directives into executable statements."""
    delimiter = ";"
    statements = []
    buf = []

    for raw_line in sql_text.splitlines():
        stripped = raw_line.strip()
        if stripped.upper().startswith("DELIMITER "):
            if buf:
                pending = "\n".join(buf).strip()
                if pending:
                    statements.append(pending)
                buf = []
            delimiter = stripped.split(None, 1)[1].strip()
            continue

        # Skip full-line comments when buffer is empty so comments don't create empty statements
        if not buf and (not stripped or stripped.startswith("--")):
            continue

        buf.append(raw_line)
        joined = "\n".join(buf)
        if delimiter == ";":
            # Only split when the line itself ends with ';' (ignores ';' inside string literals mid-line)
            if stripped.endswith(";"):
                stmt = joined.strip()
                if stmt.endswith(";"):
                    stmt = stmt[:-1].strip()
                if stmt:
                    statements.append(stmt)
                buf = []
        else:
            if stripped.endswith(delimiter):
                stmt = joined.strip()
                if stmt.endswith(delimiter):
                    stmt = stmt[: -len(delimiter)].strip()
                if stmt:
                    statements.append(stmt)
                buf = []

    if buf:
        trailing = "\n".join(buf).strip()
        if trailing.endswith(delimiter):
            trailing = trailing[: -len(delimiter)].strip()
        if trailing and not all(
            not ln.strip() or ln.strip().startswith("--") for ln in trailing.splitlines()
        ):
            statements.append(trailing)

    return statements


def inspect_schema_migrations(cursor, db_name):
    """Inspect information_schema and return (detected_complete_set, partial_missing_dict).

    A migration is placed in `detected_complete_set` only when ALL of its required schema
    artifacts are present. If SOME (but not all) artifacts are present, it is placed in
    `partial_missing_dict` mapping version -> list of missing artifact descriptions so the
    runner can refuse unsafe automatic `--apply` or `--baseline`.
    """
    detected = set()
    partial = {}

    def has_column(table, column):
        cursor.execute(
            "SELECT COUNT(*) FROM information_schema.COLUMNS "
            "WHERE TABLE_SCHEMA = %s AND TABLE_NAME = %s AND COLUMN_NAME = %s",
            (db_name, table, column),
        )
        return cursor.fetchone()[0] > 0

    def has_table(table):
        cursor.execute(
            "SELECT COUNT(*) FROM information_schema.TABLES "
            "WHERE TABLE_SCHEMA = %s AND TABLE_NAME = %s",
            (db_name, table),
        )
        return cursor.fetchone()[0] > 0

    def has_trigger(trigger):
        cursor.execute(
            "SELECT COUNT(*) FROM information_schema.TRIGGERS "
            "WHERE TRIGGER_SCHEMA = %s AND TRIGGER_NAME = %s",
            (db_name, trigger),
        )
        return cursor.fetchone()[0] > 0

    def has_procedure(proc):
        cursor.execute(
            "SELECT COUNT(*) FROM information_schema.ROUTINES "
            "WHERE ROUTINE_SCHEMA = %s AND ROUTINE_TYPE = 'PROCEDURE' AND ROUTINE_NAME = %s",
            (db_name, proc),
        )
        return cursor.fetchone()[0] > 0

    def has_table_allocation_3way_check():
        cursor.execute(
            "SELECT COUNT(*) "
            "FROM information_schema.TABLE_CONSTRAINTS tc "
            "JOIN information_schema.CHECK_CONSTRAINTS cc "
            "  ON cc.CONSTRAINT_SCHEMA = tc.CONSTRAINT_SCHEMA "
            " AND cc.CONSTRAINT_NAME = tc.CONSTRAINT_NAME "
            "WHERE tc.TABLE_SCHEMA = %s "
            "  AND tc.TABLE_NAME = 'table_allocation' "
            "  AND tc.CONSTRAINT_TYPE = 'CHECK' "
            "  AND LOCATE('reservation_id', LOWER(cc.CHECK_CLAUSE)) > 0 "
            "  AND LOCATE('group_id', LOWER(cc.CHECK_CLAUSE)) > 0 "
            "  AND LOCATE('offer_id', LOWER(cc.CHECK_CLAUSE)) > 0",
            (db_name,),
        )
        return cursor.fetchone()[0] > 0

    def classify(version, checks):
        missing = [label for label, present in checks if not present]
        if not missing:
            detected.add(version)
        elif len(missing) < len(checks):
            partial[version] = missing

    if has_column("app_user", "password_hash"):
        detected.add("001_add_password_hash")
    if has_column("reservation", "active_flag") and has_procedure("book_table"):
        detected.add("002_booking_rules")
    if has_table("dining_slot"):
        cursor.execute("SELECT COUNT(*) FROM dining_slot WHERE starts_at >= CURDATE()")
        if cursor.fetchone()[0] > 0:
            detected.add("003_seed_slots")

    classify(
        "004_group_bookings",
        [
            ("table:group_booking", has_table("group_booking")),
            ("table:group_member", has_table("group_member")),
            ("table:notification", has_table("notification")),
            ("column:table_allocation.group_id", has_column("table_allocation", "group_id")),
            ("procedure:group_create", has_procedure("group_create")),
            ("procedure:group_respond", has_procedure("group_respond")),
            ("procedure:group_confirm", has_procedure("group_confirm")),
            ("procedure:group_cancel", has_procedure("group_cancel")),
            ("procedure:group_expire", has_procedure("group_expire")),
        ],
    )

    classify(
        "005_group_outbox",
        [
            ("table:event_outbox", has_table("event_outbox")),
            ("procedure:enqueue_group_changed", has_procedure("enqueue_group_changed")),
            ("trigger:group_status_changed_event", has_trigger("group_status_changed_event")),
        ],
    )

    classify(
        "006_waiting_lists",
        [
            ("table:waitlist_entry", has_table("waitlist_entry")),
            ("table:waitlist_offer", has_table("waitlist_offer")),
            ("column:table_allocation.offer_id", has_column("table_allocation", "offer_id")),
            ("check:table_allocation_3way_owner", has_table_allocation_3way_check()),
            ("procedure:waitlist_promote_table", has_procedure("waitlist_promote_table")),
            ("procedure:waitlist_join", has_procedure("waitlist_join")),
            ("procedure:waitlist_leave", has_procedure("waitlist_leave")),
            ("procedure:waitlist_respond", has_procedure("waitlist_respond")),
            ("procedure:waitlist_expire", has_procedure("waitlist_expire")),
        ],
    )

    classify(
        "007_floor_plan",
        [
            ("table:dining_area", has_table("dining_area")),
            ("column:dining_table.area_id", has_column("dining_table", "area_id")),
            ("column:dining_table.shape", has_column("dining_table", "shape")),
            ("column:dining_table.placement", has_column("dining_table", "placement")),
            ("column:dining_table.pos_col", has_column("dining_table", "pos_col")),
            ("column:dining_table.width", has_column("dining_table", "width")),
        ],
    )

    classify(
        "008_table_choice",
        [
            ("procedure:book_table_at", has_procedure("book_table_at")),
            ("procedure:group_create_at", has_procedure("group_create_at")),
        ],
    )

    return detected, partial


def detect_existing_migrations(cursor, db_name):
    """Inspect information_schema to detect which known migrations are completely present."""
    detected, _ = inspect_schema_migrations(cursor, db_name)
    return detected


def find_partial_blockers(all_migrations, recorded, partial):
    """Return list of (version, missing_list) for migrations partially present in schema."""
    blockers = []
    for version, _ in all_migrations:
        if version in partial and version not in recorded:
            blockers.append((version, partial[version]))
    return blockers


def plan_apply(all_migrations, recorded, detected):
    """Determine which migrations to apply and whether baselining is required first."""
    unbaselined = []
    pending = []
    for version, path in all_migrations:
        if version in recorded:
            continue
        if version in detected:
            unbaselined.append(version)
        else:
            pending.append((version, path))
    return unbaselined, pending


def connect_db(user_override=None):
    import mysql.connector

    user = user_override or os.getenv("GATHERSEAT_DB_USER", "root")
    password = (
        os.getenv("GATHERSEAT_DB_ROOT_PASSWORD")
        if user == "root"
        else os.getenv("GATHERSEAT_DB_PASSWORD")
    )
    if not password:
        env_var = "GATHERSEAT_DB_ROOT_PASSWORD" if user == "root" else "GATHERSEAT_DB_PASSWORD"
        raise SystemExit(f"Missing required environment variable: {env_var}")

    db_name = os.getenv("GATHERSEAT_DB_NAME", "gatherseat")
    conn = mysql.connector.connect(
        host=os.getenv("GATHERSEAT_DB_HOST", "127.0.0.1"),
        port=int(os.getenv("GATHERSEAT_DB_PORT", "3307")),
        user=user,
        password=password,
        database=db_name,
        connection_timeout=10,
    )
    return conn, db_name


def get_recorded_migrations(cursor, db_name):
    cursor.execute(
        "SELECT COUNT(*) FROM information_schema.TABLES "
        "WHERE TABLE_SCHEMA = %s AND TABLE_NAME = 'schema_migrations'",
        (db_name,),
    )
    if cursor.fetchone()[0] == 0:
        return set()
    cursor.execute("SELECT version FROM schema_migrations")
    return {row[0] for row in cursor.fetchall()}


def main(argv=None):
    parser = argparse.ArgumentParser(description="GatherSeat controlled MySQL migration runner")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--status", action="store_true", help="Show recorded and detected migration status")
    group.add_argument("--baseline", action="store_true", help="Record already-present migrations without executing SQL")
    group.add_argument("--apply", action="store_true", help="Apply pending unapplied migrations in numeric order")
    parser.add_argument("--user", default=None, help="MySQL user override (default: gatherseat for --status, root for writes)")
    args = parser.parse_args(argv)

    default_user = "gatherseat" if args.status else "root"
    conn, db_name = connect_db(args.user or default_user)
    try:
        cur = conn.cursor()
        migrations = discover_migrations()
        recorded = get_recorded_migrations(cur, db_name)
        detected, partial = inspect_schema_migrations(cur, db_name)
        partial_blockers = find_partial_blockers(migrations, recorded, partial)

        if args.status:
            print(f"Database: {db_name}")
            for version, _ in migrations:
                if version in partial and version in recorded:
                    missing = ", ".join(partial[version])
                    state = f"APPLIED (recorded) — WARNING: INCOMPLETE (missing: {missing})"
                elif version in partial:
                    missing = ", ".join(partial[version])
                    state = f"PARTIAL (missing: {missing}; manual recovery required)"
                elif version in recorded:
                    state = "APPLIED (recorded)"
                elif version in detected:
                    state = "PRESENT IN SCHEMA (run --baseline before --apply)"
                else:
                    state = "PENDING"
                print(f"  {version}: {state}")
            return 0

        cur.execute(SCHEMA_MIGRATIONS_DDL)
        conn.commit()
        recorded = get_recorded_migrations(cur, db_name)
        partial_blockers = find_partial_blockers(migrations, recorded, partial)

        if partial_blockers:
            print(
                "REFUSED: Partial / incomplete migration installation detected in schema:",
                file=sys.stderr,
            )
            for version, missing in partial_blockers:
                print(f"  {version}: missing {', '.join(missing)}", file=sys.stderr)
            print(
                "MySQL DDL statements commit implicitly; do not blindly rerun or baseline an "
                "incomplete migration. Back up the database, restore or complete missing objects "
                "manually, then re-check with `python db/migrate.py --status`.",
                file=sys.stderr,
            )
            return 2

        if args.baseline:
            added = 0
            for version, _ in migrations:
                if version in detected and version not in recorded:
                    cur.execute(
                        "INSERT IGNORE INTO schema_migrations (version, description) VALUES (%s, %s)",
                        (version, "Baselined from existing schema"),
                    )
                    added += 1
                    print(f"Baselined: {version}")
            conn.commit()
            print(f"Baseline complete ({added} migration(s) recorded).")
            return 0

        if args.apply:
            unbaselined, pending = plan_apply(migrations, recorded, detected)
            if unbaselined:
                print(
                    "REFUSED: The following migrations already exist in the schema but are not recorded "
                    "in schema_migrations:\n  " + ", ".join(unbaselined),
                    file=sys.stderr,
                )
                print("Run `python db/migrate.py --baseline` first to avoid rerunning DDL.", file=sys.stderr)
                return 2

            if not pending:
                print("All migrations are already applied.")
                return 0

            for version, path in pending:
                print(f"Applying {version} ({path.name})...")
                sql_text = path.read_text(encoding="utf-8")
                for stmt in split_sql_statements(sql_text):
                    cur.execute(stmt)
                cur.execute(
                    "INSERT INTO schema_migrations (version, description) VALUES (%s, %s)",
                    (version, f"Applied from {path.name}"),
                )
                conn.commit()
                print(f"Applied: {version}")
            return 0
    finally:
        conn.close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
