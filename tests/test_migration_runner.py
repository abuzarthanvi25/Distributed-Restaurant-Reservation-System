"""Offline unit tests for db/migrate.py (no running MySQL required)."""

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MIGRATE_PATH = ROOT / "db" / "migrate.py"
spec = importlib.util.spec_from_file_location("gatherseat_migrate", MIGRATE_PATH)
migrate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(migrate)


class _FakeSchemaCursor:
    """Minimal cursor stub for unit-testing inspect_schema_migrations without MySQL."""

    def __init__(self, tables=(), columns=(), triggers=(), procedures=(), has_3way_check=False, future_slots=0):
        self.tables = set(tables)
        self.columns = set(columns)
        self.triggers = set(triggers)
        self.procedures = set(procedures)
        self.has_3way_check = has_3way_check
        self.future_slots = future_slots
        self._result = (0,)

    def execute(self, sql, params=None):
        s = " ".join(sql.split()).upper()
        if "INFORMATION_SCHEMA.COLUMNS" in s:
            _, table, col = params
            self._result = (1 if (table, col) in self.columns else 0,)
        elif "INFORMATION_SCHEMA.TABLES" in s:
            _, table = params
            self._result = (1 if table in self.tables else 0,)
        elif "INFORMATION_SCHEMA.TRIGGERS" in s:
            _, trigger = params
            self._result = (1 if trigger in self.triggers else 0,)
        elif "INFORMATION_SCHEMA.ROUTINES" in s:
            _, proc = params
            self._result = (1 if proc in self.procedures else 0,)
        elif "INFORMATION_SCHEMA.CHECK_CONSTRAINTS" in s:
            self._result = (1 if self.has_3way_check else 0,)
        elif "FROM DINING_SLOT" in s:
            self._result = (self.future_slots,)
        else:
            raise AssertionError(f"Unexpected SQL in test stub: {sql}")

    def fetchone(self):
        return self._result


class MigrationRunnerTests(unittest.TestCase):
    def test_discovers_numbered_migrations_in_order(self):
        versions = [v for v, _ in migrate.discover_migrations()]
        self.assertEqual(
            [
                "001_add_password_hash",
                "002_booking_rules",
                "003_seed_slots",
                "004_group_bookings",
                "005_group_outbox",
                "006_waiting_lists",
                "007_floor_plan",
                "008_table_choice",
            ],
            versions[:8],
        )

    def test_splits_all_real_migration_files_cleanly(self):
        for version, path in migrate.discover_migrations():
            stmts = migrate.split_sql_statements(path.read_text(encoding="utf-8"))
            self.assertGreater(len(stmts), 0, f"{version} produced no statements")
            for stmt in stmts:
                self.assertFalse(stmt.upper().startswith("DELIMITER "), f"Leftover DELIMITER in {version}")
                self.assertFalse(stmt.endswith("$$"), f"Leftover $$ delimiter in {version}")

    def test_split_preserves_trigger_and_procedure_bodies(self):
        p005 = ROOT / "db" / "migrations" / "005_group_outbox.sql"
        stmts = migrate.split_sql_statements(p005.read_text(encoding="utf-8"))
        # 1 CREATE TABLE + 1 DROP PROC + 1 CREATE PROC + 3*(DROP TRIGGER + CREATE TRIGGER) = 9
        self.assertEqual(9, len(stmts))
        self.assertIn("CREATE TABLE IF NOT EXISTS event_outbox", stmts[0])
        self.assertIn("CREATE PROCEDURE enqueue_group_changed", stmts[2])
        self.assertIn("CREATE TRIGGER group_status_changed_event", stmts[8])

    def test_split_006_waiting_lists_includes_ddl_helpers_and_all_procedures(self):
        p006 = ROOT / "db" / "migrations" / "006_waiting_lists.sql"
        stmts = migrate.split_sql_statements(p006.read_text(encoding="utf-8"))
        joined = "\n".join(stmts)
        for expected in [
            "CREATE PROCEDURE _mig006_check_prerequisites",
            "CREATE TABLE IF NOT EXISTS waitlist_entry",
            "CREATE TABLE IF NOT EXISTS waitlist_offer",
            "CREATE PROCEDURE _mig006_upgrade_table_allocation",
            "CREATE PROCEDURE waitlist_promote_table",
            "CREATE PROCEDURE book_table",
            "CREATE PROCEDURE cancel_booking",
            "CREATE PROCEDURE group_create",
            "CREATE PROCEDURE group_respond",
            "CREATE PROCEDURE group_confirm",
            "CREATE PROCEDURE group_cancel",
            "CREATE PROCEDURE group_expire",
            "CREATE PROCEDURE waitlist_join",
            "CREATE PROCEDURE waitlist_leave",
            "CREATE PROCEDURE waitlist_respond",
            "CREATE PROCEDURE waitlist_expire",
        ]:
            self.assertIn(expected, joined, f"Missing expected statement in 006: {expected}")

    def test_plan_apply_refuses_unbaselined_existing_migrations(self):
        all_m = migrate.discover_migrations()
        unbaselined, pending = migrate.plan_apply(
            all_m,
            recorded=set(),
            detected={"001_add_password_hash", "002_booking_rules", "004_group_bookings"},
        )
        self.assertEqual(
            ["001_add_password_hash", "002_booking_rules", "004_group_bookings"],
            unbaselined,
        )
        self.assertEqual(
            ["003_seed_slots", "005_group_outbox", "006_waiting_lists", "007_floor_plan", "008_table_choice"],
            [v for v, _ in pending],
        )

    def test_plan_apply_skips_recorded_migrations(self):
        all_m = migrate.discover_migrations()
        recorded = {v for v, _ in all_m[:5]}
        unbaselined, pending = migrate.plan_apply(all_m, recorded=recorded, detected=recorded)
        self.assertEqual([], unbaselined)
        self.assertEqual(["006_waiting_lists", "007_floor_plan", "008_table_choice"], [v for v, _ in pending])

    def test_inspect_detects_partial_006_and_never_marks_as_complete(self):
        cur = _FakeSchemaCursor(
            tables={"waitlist_entry", "waitlist_offer"},
            columns={("table_allocation", "offer_id")},
            procedures={"waitlist_join"},
            has_3way_check=False,
        )
        detected, partial = migrate.inspect_schema_migrations(cur, "gatherseat")
        self.assertNotIn("006_waiting_lists", detected)
        self.assertIn("006_waiting_lists", partial)
        self.assertIn("check:table_allocation_3way_owner", partial["006_waiting_lists"])
        self.assertIn("procedure:waitlist_promote_table", partial["006_waiting_lists"])

        blockers = migrate.find_partial_blockers(migrate.discover_migrations(), set(), partial)
        self.assertEqual(["006_waiting_lists"], [v for v, _ in blockers])

    def test_inspect_marks_complete_006_only_when_all_artifacts_present(self):
        cur = _FakeSchemaCursor(
            tables={"waitlist_entry", "waitlist_offer"},
            columns={("table_allocation", "offer_id")},
            procedures={
                "waitlist_promote_table",
                "waitlist_join",
                "waitlist_leave",
                "waitlist_respond",
                "waitlist_expire",
            },
            has_3way_check=True,
        )
        detected, partial = migrate.inspect_schema_migrations(cur, "gatherseat")
        self.assertIn("006_waiting_lists", detected)
        self.assertNotIn("006_waiting_lists", partial)

    def test_inspect_marks_007_complete_only_with_area_table_and_all_columns(self):
        columns = {("dining_table", c) for c in ("area_id", "shape", "placement", "pos_col", "width")}
        done = migrate.inspect_schema_migrations(
            _FakeSchemaCursor(tables={"dining_area"}, columns=columns), "gatherseat")
        self.assertIn("007_floor_plan", done[0])

        half = migrate.inspect_schema_migrations(
            _FakeSchemaCursor(tables={"dining_area"}, columns={("dining_table", "area_id")}), "gatherseat")
        self.assertNotIn("007_floor_plan", half[0])
        self.assertIn("column:dining_table.width", half[1]["007_floor_plan"])

    def test_inspect_marks_008_complete_only_with_both_procedures(self):
        done = migrate.inspect_schema_migrations(
            _FakeSchemaCursor(procedures={"book_table_at", "group_create_at"}), "gatherseat")
        self.assertIn("008_table_choice", done[0])
        half = migrate.inspect_schema_migrations(_FakeSchemaCursor(procedures={"book_table_at"}), "gatherseat")
        self.assertIn("procedure:group_create_at", half[1]["008_table_choice"])


if __name__ == "__main__":
    unittest.main()
