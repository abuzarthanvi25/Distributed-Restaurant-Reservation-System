"""Offline unit tests for db/migrate.py (no running MySQL required)."""

import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MIGRATE_PATH = ROOT / "db" / "migrate.py"
spec = importlib.util.spec_from_file_location("gatherseat_migrate", MIGRATE_PATH)
migrate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(migrate)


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
            ],
            versions[:5],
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
        self.assertEqual(["003_seed_slots", "005_group_outbox"], [v for v, _ in pending])

    def test_plan_apply_skips_recorded_migrations(self):
        all_m = migrate.discover_migrations()
        recorded = {v for v, _ in all_m[:4]}
        unbaselined, pending = migrate.plan_apply(all_m, recorded=recorded, detected=recorded)
        self.assertEqual([], unbaselined)
        self.assertEqual(["005_group_outbox"], [v for v, _ in pending])


if __name__ == "__main__":
    unittest.main()
