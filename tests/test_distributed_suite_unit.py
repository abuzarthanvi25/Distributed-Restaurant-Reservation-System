"""Offline unit tests for tests/distributed/* (no university servers or running DB required)."""

import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest import mock

from tests.distributed.client import DbInspector, HttpApiReply, evaluate_slot_invariants, extract_csrf_token
from tests.distributed.config import ClusterConfig
from tests.distributed.runner import main as runner_main, render_markdown_report, select_tests
from tests.distributed.scenarios import (
    ScenarioResult,
    classify_stress_replies,
    run_t1_e2e_dual_node,
    run_t3_stress_10_25_50_100,
    run_t4_idempotency,
    run_t5_erlang_consumer_crash,
    run_t6_t7_node_offline_and_recovery,
    run_t9_rabbitmq_disconnect_reconnect,
    run_t10a_group_bookings,
    run_t10b_waitlist_concurrency,
    validate_cross_node_conflict_outcomes,
    validate_idempotent_replay_replies,
    validate_stress_tier_outcomes,
)


class DistributedSuiteUnitTests(unittest.TestCase):
    def test_requires_explicit_profile_selection(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            with self.assertRaises(ValueError):
                ClusterConfig.for_profile(None)
            self.assertEqual(2, runner_main(["--suite", "safe", "--dry-run"]))

    def test_local_profile_keeps_local_docker_defaults_unchanged(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("local")
            self.assertEqual("local", cfg.profile)
            self.assertEqual("http://127.0.0.1:8080", cfg.web_base_url)
            self.assertEqual("127.0.0.1", cfg.db_host)
            self.assertEqual(3307, cfg.db_port)
            self.assertEqual("gatherseat", cfg.db_name)
            self.assertEqual("gatherseat", cfg.db_user)
            self.assertEqual("GATHERSEAT_DB_PASSWORD", cfg.db_password_env_var)
            self.assertEqual("127.0.0.1", cfg.amqp_host)
            self.assertEqual(5672, cfg.amqp_port)
            self.assertEqual("gatherseat", cfg.amqp_user)
            self.assertEqual("/", cfg.amqp_vhost)
            self.assertEqual("GATHERSEAT_AMQP_PASSWORD", cfg.amqp_password_env_var)
            self.assertEqual([10, 25, 50, 100], cfg.stress_tiers)

    def test_university_profile_uses_exact_five_server_config_and_safe_2_request_default(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            self.assertEqual("university", cfg.profile)
            self.assertEqual("http://10.2.1.30:8080", cfg.web_base_url)
            self.assertEqual("10.2.1.29", cfg.db_host)
            self.assertEqual(3306, cfg.db_port)
            self.assertEqual("gatherseat", cfg.db_name)
            self.assertEqual("gatherseat_app", cfg.db_user)
            self.assertEqual("GATHERSEAT_UNIPI_DB_PASSWORD", cfg.db_password_env_var)
            self.assertEqual("10.2.1.28", cfg.amqp_host)
            self.assertEqual(5672, cfg.amqp_port)
            self.assertEqual("gatherseat_app", cfg.amqp_user)
            self.assertEqual("gatherseat", cfg.amqp_vhost)
            self.assertEqual("GATHERSEAT_UNIPI_AMQP_PASSWORD", cfg.amqp_password_env_var)
            self.assertEqual("http://10.2.1.31:8090/health", cfg.node_a_health_url)
            self.assertEqual([1, 2, 3], cfg.node_a_restaurants)
            self.assertEqual("http://10.2.1.32:8090/health", cfg.node_b_health_url)
            self.assertEqual([4, 5, 6], cfg.node_b_restaurants)
            # University starts safely at 2 concurrent booking requests
            self.assertEqual([2], cfg.stress_tiers)
            self.assertEqual(2, cfg.concurrent_table_racers)
            self.assertEqual(2, cfg.group_competitors)
            self.assertFalse(cfg.allow_large_stress)
            self.assertFalse(cfg.allow_fault_injection)

    def test_profile_isolation_blocks_accidental_cross_environment_targeting(self):
        with mock.patch.dict(os.environ, {"GATHERSEAT_LOCAL_DB_HOST": "10.2.1.29"}, clear=True):
            with self.assertRaises(ValueError):
                ClusterConfig.for_profile("local")
        with mock.patch.dict(os.environ, {"GATHERSEAT_UNIPI_DB_HOST": "127.0.0.1"}, clear=True):
            with self.assertRaises(ValueError):
                ClusterConfig.for_profile("university")
        # CLI also blocks mismatched --web-url override
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(2, runner_main(["--profile", "local", "--web-url", "http://10.2.1.30:8080", "--dry-run"]))
            self.assertEqual(2, runner_main(["--profile", "university", "--web-url", "http://127.0.0.1:8080", "--dry-run"]))

    def test_university_large_stress_requires_explicit_approval(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            cfg.stress_tiers = [10, 25]
            with self.assertRaises(PermissionError):
                cfg.validate_stress_approval()
            self.assertEqual(2, runner_main(["--profile", "university", "--tests", "T3", "--tiers", "10,25"]))

            # With --allow-large-stress, validation succeeds
            cfg.allow_large_stress = True
            cfg.validate_stress_approval()
            self.assertEqual(
                0,
                runner_main(["--profile", "university", "--tests", "T3", "--tiers", "10,25", "--allow-large-stress", "--dry-run"]),
            )

    def test_extracts_csrf_from_meta_and_hidden_input(self):
        self.assertEqual(
            "abc123token",
            extract_csrf_token('<head><meta name="csrf" content="abc123token"></head>'),
        )
        self.assertEqual(
            "form987token",
            extract_csrf_token('<form><input type="hidden" name="csrf" value="form987token"></form>'),
        )
        self.assertIsNone(extract_csrf_token("<html><body>no token</body></html>"))

    def test_safe_summary_never_exposes_passwords(self):
        with mock.patch.dict(
            os.environ,
            {
                "GATHERSEAT_UNIPI_DB_PASSWORD": "SuperSecretDbPassword!",
                "GATHERSEAT_UNIPI_AMQP_PASSWORD": "SuperSecretAmqpPassword!",
            },
            clear=True,
        ):
            cfg = ClusterConfig.for_profile("university")
            text = json.dumps(cfg.safe_summary())
            self.assertNotIn("SuperSecretDbPassword!", text)
            self.assertNotIn("SuperSecretAmqpPassword!", text)
            self.assertNotIn("SuperSecretDbPassword!", repr(cfg))
            self.assertTrue(cfg.safe_summary()["db_password_configured"])
            self.assertTrue(cfg.safe_summary()["amqp_password_configured"])

    def test_multi_table_distinct_bookings_are_not_false_double_bookings(self):
        allocs = [
            (1, 100, None, None, 10),
            (2, 101, None, None, 11),
            (3, 102, None, None, 12),
        ]
        confirmed = [
            (100, 1, 10, 2, 2),
            (101, 2, 11, 4, 4),
            (102, 3, 12, 2, 6),
        ]
        self.assertEqual([], evaluate_slot_invariants(allocs, confirmed, max_fitting_tables=4))

    def test_detects_physical_table_double_booking(self):
        allocs = [(1, 100, None, None, 10), (2, 101, None, None, 10)]
        confirmed = [(100, 1, 10, 2, 4), (101, 2, 10, 2, 4)]
        violations = evaluate_slot_invariants(allocs, confirmed, expected_single_table_id=10)
        self.assertTrue(any("Double-booked physical table_id" in v for v in violations))
        self.assertTrue(any("Single-table double booking" in v for v in violations))

    def test_detects_same_customer_cross_restaurant_double_booking_and_orphans(self):
        allocs = [(1, 100, None, None, 10)]
        confirmed = [(100, 7, 10, 2, 4), (101, 7, 20, 6, 4)]
        violations = evaluate_slot_invariants(allocs, confirmed)
        self.assertTrue(any("Customer holds multiple CONFIRMED" in v for v in violations))
        self.assertTrue(any("Mismatch between table_allocation" in v for v in violations))
        self.assertTrue(any("guests > table" in v for v in violations))

    def test_fault_injection_tests_refuse_without_explicit_flag(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            with self.assertRaises(PermissionError):
                run_t5_erlang_consumer_crash(cfg, None, None)
            with self.assertRaises(PermissionError):
                run_t6_t7_node_offline_and_recovery(cfg, None, None, None)
            with self.assertRaises(PermissionError):
                run_t9_rabbitmq_disconnect_reconnect(cfg, None, None)
            self.assertEqual(2, runner_main(["--profile", "university", "--suite", "fault"]))

    def test_dry_run_and_suite_selection(self):
        self.assertEqual(["T1", "T2", "T3", "T4", "T8", "T10"], select_tests("safe", ""))
        self.assertEqual(["T1", "T3"], select_tests("safe", "t1, t3"))
        with mock.patch.dict(os.environ, {}, clear=True):
            self.assertEqual(0, runner_main(["--profile", "local", "--suite", "safe", "--dry-run"]))
            self.assertEqual(0, runner_main(["--profile", "university", "--suite", "safe", "--dry-run"]))

    def test_university_db_ssh_tunnel_mode_targets_13306_and_preserves_other_hosts(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            cfg.enable_db_ssh_tunnel()
            self.assertTrue(cfg.db_ssh_tunnel)
            self.assertEqual("127.0.0.1", cfg.db_host)
            self.assertEqual(13306, cfg.db_port)
            self.assertEqual("10.2.1.29:3306", cfg.db_tunnel_origin)
            # Non-DB university endpoints remain strictly on 10.2.1.x
            self.assertEqual("10.2.1.28", cfg.amqp_host)
            self.assertEqual("http://10.2.1.30:8080", cfg.web_base_url)
            self.assertEqual("10.2.1.31", cfg.node_a_host)
            self.assertEqual("10.2.1.32", cfg.node_b_host)
            summary = cfg.safe_summary()
            self.assertEqual("ssh-tunnel", summary["db_connection_mode"])
            self.assertEqual("10.2.1.29:3306", summary["db_tunnel_origin"])
            self.assertEqual("gatherseat_app@127.0.0.1:13306/gatherseat", summary["db_target"])
            self.assertEqual(
                0,
                runner_main(["--profile", "university", "--db-ssh-tunnel", "--tests", "T8", "--dry-run"]),
            )

    def test_db_ssh_tunnel_refuses_local_profile_and_reserved_mysql_ports(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            local_cfg = ClusterConfig.for_profile("local")
            with self.assertRaises(ValueError):
                local_cfg.enable_db_ssh_tunnel()
            self.assertEqual(2, runner_main(["--profile", "local", "--db-ssh-tunnel", "--dry-run"]))

            uni_cfg = ClusterConfig.for_profile("university")
            for bad_port in (3306, 3307):
                with self.assertRaises(ValueError):
                    uni_cfg.enable_db_ssh_tunnel(local_port=bad_port)
                self.assertEqual(
                    2,
                    runner_main([
                        "--profile", "university", "--db-ssh-tunnel",
                        "--db-tunnel-port", str(bad_port), "--tests", "T8", "--dry-run",
                    ]),
                )

            # --db-tunnel-port without --db-ssh-tunnel is refused
            self.assertEqual(
                2,
                runner_main(["--profile", "university", "--db-tunnel-port", "13306", "--tests", "T8", "--dry-run"]),
            )
            # Even in DB tunnel mode, non-DB endpoints still cannot point to loopback
            self.assertEqual(
                2,
                runner_main([
                    "--profile", "university", "--db-ssh-tunnel",
                    "--web-url", "http://127.0.0.1:8080", "--tests", "T8", "--dry-run",
                ]),
            )

    def test_db_readonly_mode_uses_dedicated_account_and_blocks_write_tests_and_sql(self):
        with mock.patch.dict(
            os.environ,
            {"GATHERSEAT_UNIPI_DB_RO_PASSWORD": "SecretReadOnlyPass!"},
            clear=True,
        ):
            cfg = ClusterConfig.for_profile("university")
            cfg.enable_db_ssh_tunnel()
            cfg.enable_db_readonly()
            self.assertTrue(cfg.db_readonly)
            self.assertEqual("gatherseat_ro", cfg.db_user)
            self.assertEqual("GATHERSEAT_UNIPI_DB_RO_PASSWORD", cfg.db_password_env_var)
            summary = cfg.safe_summary()
            self.assertTrue(summary["db_readonly_mode"])
            self.assertTrue(summary["db_password_configured"])
            self.assertEqual("gatherseat_ro@127.0.0.1:13306/gatherseat", summary["db_target"])
            self.assertNotIn("SecretReadOnlyPass!", json.dumps(summary))

            # Defense-in-depth: DbInspector refuses writes and skips cleanup DELETEs under db_readonly
            db = DbInspector(cfg, "rotest0001")
            with self.assertRaises(PermissionError):
                db.execute("DELETE FROM dining_slot WHERE id = -1")
            with self.assertRaises(PermissionError):
                db.create_isolated_slot([1])
            ro_cleanup = db.cleanup_test_run_only()
            self.assertEqual("SKIPPED_READONLY", ro_cleanup["status"])
            self.assertTrue(ro_cleanup["verified"])
            self.assertEqual(0, ro_cleanup["cleaned_users"])
            self.assertEqual(0, ro_cleanup["cleaned_slots"])

            # CLI allows T8 and refuses any write test (e.g. T1 or safe suite)
            self.assertEqual(
                0,
                runner_main(["--profile", "university", "--db-ssh-tunnel", "--db-readonly", "--tests", "T8", "--dry-run"]),
            )
            self.assertEqual(
                2,
                runner_main(["--profile", "university", "--db-ssh-tunnel", "--db-readonly", "--tests", "T1", "--dry-run"]),
            )
            self.assertEqual(
                2,
                runner_main(["--profile", "university", "--db-ssh-tunnel", "--db-readonly", "--suite", "safe", "--dry-run"]),
            )

    def test_t1_verifies_login_dual_node_booking_and_post_cancel_db_state(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")

        created_slot_calls = []
        slot_seq = iter([9001, 9002])
        res_states = {}

        class FakeDb:
            def create_isolated_slot(self, rids):
                created_slot_calls.append(list(rids))
                return next(slot_seq)

            def check_slot_invariants(self, slot_id, restaurant_id=None):
                active = [
                    s for s in res_states.values()
                    if s["slot_id"] == slot_id and s["restaurant_id"] == restaurant_id and s["status"] == "CONFIRMED"
                ]
                allocs = sum(s["allocation_count"] for s in res_states.values() if s["slot_id"] == slot_id and s["restaurant_id"] == restaurant_id)
                return [], {"confirmed_reservations": len(active), "table_allocations": allocs, "distinct_physical_tables": len(active)}

            def get_reservation_state(self, res_id):
                return dict(res_states[res_id])

        class FakeHttpClient:
            logged_in = []

            def __init__(self, base_url, timeout=15.0):
                self.base_url = base_url
                self.email = None

            def get_json(self, path_or_url):
                if path_or_url == "/api/health":
                    return HttpApiReply(200, {"data": {"status": "UP", "database": {"up": True}}}, "", 5.0)
                if path_or_url == cfg.node_a_health_url:
                    return HttpApiReply(200, {"status": "UP", "node": "node_a"}, "", 5.0)
                if path_or_url == cfg.node_b_health_url:
                    return HttpApiReply(200, {"status": "UP", "node": "node_b"}, "", 5.0)
                raise AssertionError(f"Unexpected URL: {path_or_url}")

            def login(self, email, password):
                self.email = email
                FakeHttpClient.logged_in.append((email, password))

            def book(self, restaurant_id, slot_id, guests=2, table_id=None, request_id=None):
                rid = 700 + restaurant_id
                res_states[rid] = {
                    "id": rid, "customer_id": 10 + restaurant_id, "table_id": restaurant_id,
                    "restaurant_id": restaurant_id, "slot_id": slot_id, "guests": guests,
                    "status": "CONFIRMED", "allocation_count": 1,
                }
                return HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": rid}}, "", 12.0)

            def my_bookings(self):
                data = [{"id": s["id"], "owned": True, "status": s["status"]} for s in res_states.values()]
                return HttpApiReply(200, {"data": data}, "", 4.0)

            def cancel_booking(self, reservation_id, request_id=None):
                res_states[reservation_id]["status"] = "CANCELLED"
                res_states[reservation_id]["allocation_count"] = 0
                return HttpApiReply(200, {"data": {"outcome": "CANCELLED", "reservationId": reservation_id}}, "", 9.0)

        user_a_reg = FakeHttpClient(cfg.web_base_url)
        user_a_reg.email = "dist-test-abc-0@example.test"
        user_b = FakeHttpClient(cfg.web_base_url)
        user_b.email = "dist-test-abc-1@example.test"

        class FakePool:
            password = "DistTest#abc12345"

            def ensure(self, count):
                assert count == 2
                return [user_a_reg, user_b]

        with mock.patch("tests.distributed.scenarios.GatherSeatHttpClient", FakeHttpClient):
            res = run_t1_e2e_dual_node(cfg, FakeDb(), FakePool())

        self.assertEqual("PASS", res.status)
        self.assertEqual([[1], [4]], created_slot_calls)
        self.assertEqual([("dist-test-abc-0@example.test", "DistTest#abc12345")], FakeHttpClient.logged_in)
        self.assertEqual(701, res.details["node_a_reservation_id"])
        self.assertEqual(704, res.details["node_b_reservation_id"])

    def test_t1_fails_if_table_allocation_remains_after_cancel(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")

        res_states = {}

        class FakeDb:
            def create_isolated_slot(self, rids):
                return 9100 + rids[0]

            def check_slot_invariants(self, slot_id, restaurant_id=None):
                return [], {"confirmed_reservations": 1, "table_allocations": 1, "distinct_physical_tables": 1}

            def get_reservation_state(self, res_id):
                return dict(res_states[res_id])

        class LeakingCancelClient:
            def __init__(self, base_url, timeout=15.0):
                self.email = "dist-test-leak-0@example.test"

            def get_json(self, path_or_url):
                if path_or_url == "/api/health":
                    return HttpApiReply(200, {"data": {"status": "UP", "database": {"up": True}}}, "", 1.0)
                return HttpApiReply(200, {"status": "UP", "node": "node"}, "", 1.0)

            def login(self, email, password):
                self.email = email

            def book(self, restaurant_id, slot_id, guests=2, table_id=None, request_id=None):
                res_states[801] = {
                    "id": 801, "customer_id": 1, "table_id": 1,
                    "restaurant_id": restaurant_id, "slot_id": slot_id, "guests": guests,
                    "status": "CONFIRMED", "allocation_count": 1,
                }
                return HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": 801}}, "", 5.0)

            def my_bookings(self):
                return HttpApiReply(200, {"data": [{"id": 801, "owned": True, "status": "CONFIRMED"}]}, "", 2.0)

            def cancel_booking(self, reservation_id, request_id=None):
                # Simulates a broken cancel that marks CANCELLED but leaks table_allocation!
                res_states[reservation_id]["status"] = "CANCELLED"
                return HttpApiReply(200, {"data": {"outcome": "CANCELLED", "reservationId": reservation_id}}, "", 5.0)

        class FakePool:
            password = "DistTest#leak"

            def ensure(self, count):
                return [LeakingCancelClient(cfg.web_base_url), LeakingCancelClient(cfg.web_base_url)]

        with mock.patch("tests.distributed.scenarios.GatherSeatHttpClient", LeakingCancelClient):
            with self.assertRaises(AssertionError) as ctx:
                run_t1_e2e_dual_node(cfg, FakeDb(), FakePool())
        self.assertIn("table_allocation still present after cancel", str(ctx.exception))

    def test_t5_verifies_pid_change_node_b_isolation_and_post_crash_book_cancel(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            cfg.allow_fault_injection = True

        killed = [False]
        res_state = {}

        class FakeDb:
            def create_isolated_slot(self, rids):
                assert rids == [1]
                return 9801

            def check_slot_invariants(self, slot_id, restaurant_id=None):
                active = 1 if res_state.get("status") == "CONFIRMED" else 0
                return [], {"confirmed_reservations": active, "table_allocations": active, "distinct_physical_tables": active}

            def get_reservation_state(self, res_id):
                return dict(res_state)

        class FakeProbeAndUser:
            def __init__(self, base_url, timeout=15.0):
                self.base_url = base_url

            def get_json(self, path_or_url):
                if path_or_url == "/api/health":
                    return HttpApiReply(200, {"data": {"status": "UP", "database": {"up": True}}}, "", 2.0)
                if path_or_url == cfg.node_a_health_url:
                    restarts = 2 if killed[0] else 1
                    pid = "<0.777777.0>" if killed[0] else "<0.553940.0>"
                    return HttpApiReply(
                        200,
                        {
                            "status": "UP",
                            "workers": {
                                "restarts_total": restarts,
                                "details": [
                                    {"restaurant_id": 1, "pid": pid, "restarts": restarts, "ready": True, "consuming": True},
                                    {"restaurant_id": 2, "pid": "<0.672.0>", "restarts": 0, "ready": True, "consuming": True},
                                    {"restaurant_id": 3, "pid": "<0.676.0>", "restarts": 0, "ready": True, "consuming": True},
                                ],
                            },
                        },
                        "",
                        2.0,
                    )
                if path_or_url == cfg.node_b_health_url:
                    return HttpApiReply(200, {"status": "UP", "workers": {"restarts_total": 0, "details": []}}, "", 2.0)
                raise AssertionError(f"Unexpected URL: {path_or_url}")

            def book(self, restaurant_id, slot_id, guests=2):
                res_state.update({
                    "id": 950, "customer_id": 1, "table_id": 1,
                    "restaurant_id": restaurant_id, "slot_id": slot_id, "guests": guests,
                    "status": "CONFIRMED", "allocation_count": 1,
                })
                return HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": 950}}, "", 8.0)

            def cancel_booking(self, res_id):
                res_state["status"] = "CANCELLED"
                res_state["allocation_count"] = 0
                return HttpApiReply(200, {"data": {"outcome": "CANCELLED", "reservationId": res_id}}, "", 5.0)

        class FakePool:
            def ensure(self, count):
                assert count == 1
                return [FakeProbeAndUser(cfg.web_base_url)]

        def fake_remote(c, host, cmd, label):
            assert c.ssh_user == "root"
            assert host == "10.2.1.31"
            assert cmd.startswith("cd /opt/gatherseat-worker && sudo -u gatherseat HOME=/var/lib/gatherseat-worker ")
            assert "gw_consumer_1" in cmd
            assert "baseline pid=<0.553940.0>, consumer_restarts=1, restarts_total=1" in label
            killed[0] = True

        with (
            mock.patch("tests.distributed.scenarios.GatherSeatHttpClient", FakeProbeAndUser),
            mock.patch("tests.distributed.scenarios._run_remote_action", side_effect=fake_remote),
        ):
            res = run_t5_erlang_consumer_crash(cfg, FakeDb(), FakePool())

        self.assertEqual("PASS", res.status)
        self.assertEqual("<0.553940.0>", res.details["pid_before"])
        self.assertEqual("<0.777777.0>", res.details["pid_after"])
        self.assertEqual(1, res.details["restarts_before"])
        self.assertEqual(2, res.details["restarts_after"])

    def test_t6_t7_prompts_node_a_restoration_if_t6_fails_while_stopped(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            cfg.allow_fault_injection = True

        remote_cmds = []
        stopped = [False]

        class FakeDb:
            def create_isolated_slot(self, rids):
                return 9900 + rids[0]

        class FakeAmqp:
            def queue_message_count(self, rid):
                return 0

        class PreFlightOkThenFailNodeBProbe:
            def __init__(self, base_url, timeout=15.0):
                pass

            def get_json(self, url):
                if url == "/api/health":
                    return HttpApiReply(200, {"data": {"status": "UP"}}, "", 1.0)
                if url == cfg.node_a_health_url:
                    return HttpApiReply(200, {"status": "UP", "workers": {"restarts_total": 2}}, "", 1.0)
                # Node B is UP in pre-flight, then fails after Node A is stopped to trigger finally restoration!
                if stopped[0]:
                    return HttpApiReply(503, {"status": "DOWN"}, "", 1.0)
                return HttpApiReply(200, {"status": "UP", "workers": {"restarts_total": 0}}, "", 1.0)

        class FakePool:
            def ensure(self, count):
                return [PreFlightOkThenFailNodeBProbe(cfg.web_base_url), PreFlightOkThenFailNodeBProbe(cfg.web_base_url)]

        def record_remote(c, host, cmd, label):
            remote_cmds.append((host, cmd))
            if "systemctl stop" in cmd:
                stopped[0] = True
            elif "systemctl start" in cmd:
                stopped[0] = False

        with (
            mock.patch("tests.distributed.scenarios.GatherSeatHttpClient", PreFlightOkThenFailNodeBProbe),
            mock.patch("tests.distributed.scenarios._run_remote_action", side_effect=record_remote),
            mock.patch("tests.distributed.scenarios._wait_worker_offline", return_value=None),
            mock.patch("tests.distributed.scenarios._wait_worker_health", return_value={"status": "UP"}),
        ):
            with self.assertRaises(AssertionError):
                run_t6_t7_node_offline_and_recovery(cfg, FakeDb(), FakePool(), FakeAmqp())

        # Verify Node A was stopped AND then explicitly restored in finally!
        self.assertEqual(2, len(remote_cmds))
        self.assertEqual("10.2.1.31", remote_cmds[0][0])
        self.assertIn("systemctl stop gatherseat-worker", remote_cmds[0][1])
        self.assertEqual("10.2.1.31", remote_cmds[1][0])
        self.assertIn("systemctl start gatherseat-worker", remote_cmds[1][1])

    def test_t6_t7_full_flow_with_t5_restarts_and_preflight_amqp_gate(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            cfg.allow_fault_injection = True

        # 1. Missing AMQP password fails fast in pre-flight BEFORE stopping Node A
        stop_calls = []

        class FailingAmqp:
            def queue_message_count(self, rid):
                raise RuntimeError("GATHERSEAT_UNIPI_AMQP_PASSWORD is required")

        class UpProbe:
            def __init__(self, base_url, timeout=15.0):
                pass

            def get_json(self, url):
                if url == "/api/health":
                    return HttpApiReply(200, {"data": {"status": "UP"}}, "", 1.0)
                return HttpApiReply(200, {"status": "UP", "workers": {"restarts_total": 2}}, "", 1.0)

        with (
            mock.patch("tests.distributed.scenarios.GatherSeatHttpClient", UpProbe),
            mock.patch("tests.distributed.scenarios._run_remote_action", side_effect=lambda *a: stop_calls.append(a)),
        ):
            with self.assertRaises(RuntimeError):
                run_t6_t7_node_offline_and_recovery(cfg, None, None, FailingAmqp())
        self.assertEqual([], stop_calls)

        # 2. Full T6 + T7 flow starting from Node A restarts_total=2 (after T5)
        node_a_up = [True]
        q_depth = [0]
        res_by_slot = {}

        class FakeDb:
            def create_isolated_slot(self, rids):
                return 9950 + rids[0]

            def check_slot_invariants(self, slot_id, restaurant_id=None):
                active = 1 if slot_id in res_by_slot else 0
                return [], {"confirmed_reservations": active, "table_allocations": active, "distinct_physical_tables": active}

            def get_reservation_state(self, res_id):
                for s in res_by_slot.values():
                    if s["id"] == res_id:
                        return dict(s)
                return None

        class FakeAmqp:
            def queue_message_count(self, rid):
                return q_depth[0]

        class FullProbeAndUser:
            def __init__(self, base_url, timeout=15.0):
                pass

            def get_json(self, url):
                if url == "/api/health":
                    return HttpApiReply(200, {"data": {"status": "UP" if node_a_up[0] else "DEGRADED"}}, "", 1.0)
                if url == cfg.node_a_health_url:
                    if not node_a_up[0]:
                        raise ConnectionRefusedError("Node A stopped")
                    return HttpApiReply(200, {"status": "UP", "workers": {"restarts_total": 2}}, "", 1.0)
                return HttpApiReply(200, {"status": "UP", "workers": {"restarts_total": 0}}, "", 1.0)

            def book(self, restaurant_id, slot_id, guests=2, request_id=None):
                if restaurant_id == 4:
                    res_by_slot[slot_id] = {"id": 884, "status": "CONFIRMED", "allocation_count": 1}
                    return HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": 884}}, "", 10.0)
                if not node_a_up[0]:
                    q_depth[0] = 1
                    return HttpApiReply(202, {"data": {"outcome": "UNKNOWN"}}, "", 5000.0)
                res_by_slot[slot_id] = {"id": 881, "status": "CONFIRMED", "allocation_count": 1}
                return HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": 881}}, "", 8.0)

        class FakePool:
            def ensure(self, count):
                return [FullProbeAndUser(cfg.web_base_url), FullProbeAndUser(cfg.web_base_url)]

        def fake_remote(c, host, cmd, label):
            if "systemctl stop" in cmd:
                node_a_up[0] = False
            elif "systemctl start" in cmd:
                node_a_up[0] = True
                q_depth[0] = 0

        with (
            mock.patch("tests.distributed.scenarios.GatherSeatHttpClient", FullProbeAndUser),
            mock.patch("tests.distributed.scenarios._run_remote_action", side_effect=fake_remote),
        ):
            r6, r7 = run_t6_t7_node_offline_and_recovery(cfg, FakeDb(), FakePool(), FakeAmqp())

        self.assertEqual("PASS", r6.status)
        self.assertEqual("PASS", r7.status)
        self.assertEqual(881, r7.details["recovered_reservation_id"])

    def test_t9_preflight_blocks_if_pending_messages_exist_without_stopping_rabbitmq(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            cfg.allow_fault_injection = True

        stop_calls = []

        class DirtyQueueAmqp:
            def queue_message_count(self, rid):
                return 2 if rid == 1 else 0

        class UpProbe:
            def __init__(self, base_url, timeout=15.0):
                pass

            def get_json(self, url):
                if url == "/api/health":
                    return HttpApiReply(200, {"data": {"status": "UP"}}, "", 1.0)
                return HttpApiReply(
                    200,
                    {"status": "UP", "outbox": {"ready": True}, "workers": {"details": [{"amqp_connected": True, "consuming": True}]}},
                    "",
                    1.0,
                )

        with (
            mock.patch("tests.distributed.scenarios.GatherSeatHttpClient", UpProbe),
            mock.patch("tests.distributed.scenarios._run_remote_action", side_effect=lambda *a: stop_calls.append(a)),
        ):
            with self.assertRaises(AssertionError) as ctx:
                run_t9_rabbitmq_disconnect_reconnect(cfg, None, None, DirtyQueueAmqp())
        self.assertIn("Pending messages exist in RabbitMQ before T9", str(ctx.exception))
        self.assertEqual([], stop_calls)

    def test_t9_full_outage_reconnect_and_tunnel_origin_host_display(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            cfg.enable_amqp_ssh_tunnel()
            cfg.allow_fault_injection = True

        rmq_up = [True]
        remote_calls = []
        slot_seq = iter([9961, 9962, 9963])
        res_by_id = {}
        res_by_slot = {}
        next_rid = [770]

        class FakeDb:
            def create_isolated_slot(self, rids):
                return next(slot_seq)

            def check_slot_invariants(self, slot_id, restaurant_id=None):
                active = [r for r in res_by_slot.get(slot_id, []) if r["status"] == "CONFIRMED"]
                allocs = sum(r["allocation_count"] for r in res_by_slot.get(slot_id, []))
                return [], {"confirmed_reservations": len(active), "table_allocations": allocs, "distinct_physical_tables": len(active)}

            def get_reservation_state(self, res_id):
                return dict(res_by_id[res_id])

        class FakeAmqp:
            def queue_message_count(self, rid):
                return 0

        class FakeClient:
            def __init__(self, base_url, timeout=15.0):
                pass

            def get_json(self, url):
                if url == "/api/health":
                    return HttpApiReply(200, {"data": {"status": "UP" if rmq_up[0] else "DEGRADED"}}, "", 1.0)
                if rmq_up[0]:
                    return HttpApiReply(
                        200,
                        {
                            "status": "UP",
                            "outbox": {"ready": True},
                            "workers": {"details": [{"restaurant_id": 1, "amqp_connected": True, "consuming": True}]},
                        },
                        "",
                        1.0,
                    )
                return HttpApiReply(
                    503,
                    {
                        "status": "DOWN",
                        "outbox": {"ready": False},
                        "workers": {"details": [{"restaurant_id": 1, "amqp_connected": False, "consuming": False}]},
                    },
                    "",
                    1.0,
                )

            def book(self, restaurant_id, slot_id, guests=2):
                if not rmq_up[0]:
                    return HttpApiReply(503, {"message": "Booking is temporarily unavailable."}, "", 5.0)
                rid = next_rid[0]
                next_rid[0] += 1
                row = {"id": rid, "status": "CONFIRMED", "allocation_count": 1}
                res_by_id[rid] = row
                res_by_slot.setdefault(slot_id, []).append(row)
                return HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": rid}}, "", 8.0)

            def cancel_booking(self, res_id):
                res_by_id[res_id]["status"] = "CANCELLED"
                res_by_id[res_id]["allocation_count"] = 0
                return HttpApiReply(200, {"data": {"outcome": "CANCELLED", "reservationId": res_id}}, "", 5.0)

        class FakePool:
            def ensure(self, count):
                return [FakeClient(cfg.web_base_url), FakeClient(cfg.web_base_url)]

        def fake_remote(c, host, cmd, label):
            remote_calls.append((host, cmd))
            if "systemctl stop rabbitmq-server" in cmd:
                rmq_up[0] = False
            elif "systemctl start rabbitmq-server" in cmd:
                rmq_up[0] = True

        with (
            mock.patch("tests.distributed.scenarios.GatherSeatHttpClient", FakeClient),
            mock.patch("tests.distributed.scenarios._run_remote_action", side_effect=fake_remote),
        ):
            res = run_t9_rabbitmq_disconnect_reconnect(cfg, FakeDb(), FakePool(), FakeAmqp())

        self.assertEqual("PASS", res.status)
        self.assertEqual(2, len(remote_calls))
        # Even with --amqp-ssh-tunnel active, target host is 10.2.1.28 (NOT 127.0.0.1) and ONLY rabbitmq-server is stopped/started
        self.assertEqual("10.2.1.28", remote_calls[0][0])
        self.assertIn("systemctl stop rabbitmq-server", remote_calls[0][1])
        self.assertEqual("10.2.1.28", remote_calls[1][0])
        self.assertIn("systemctl start rabbitmq-server", remote_calls[1][1])

    def test_t9_prompts_rabbitmq_restoration_if_outage_check_fails(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            cfg.allow_fault_injection = True

        rmq_up = [True]
        remote_calls = []

        class FakeDb:
            def create_isolated_slot(self, rids):
                return 9970 + rids[0]

        class FakeAmqp:
            def queue_message_count(self, rid):
                return 0

        class Unexpected201DuringOutageClient:
            def __init__(self, base_url, timeout=15.0):
                pass

            def get_json(self, url):
                if url == "/api/health":
                    return HttpApiReply(200, {"data": {"status": "UP"}}, "", 1.0)
                if rmq_up[0]:
                    return HttpApiReply(
                        200,
                        {"status": "UP", "outbox": {"ready": True}, "workers": {"details": [{"amqp_connected": True, "consuming": True}]}},
                        "",
                        1.0,
                    )
                return HttpApiReply(
                    503,
                    {"status": "DOWN", "outbox": {"ready": False}, "workers": {"details": [{"amqp_connected": False, "consuming": False}]}},
                    "",
                    1.0,
                )

            def book(self, restaurant_id, slot_id, guests=2):
                # Force assertion failure while RabbitMQ is stopped!
                return HttpApiReply(201, {"data": {"outcome": "CONFIRMED"}}, "", 5.0)

        class FakePool:
            def ensure(self, count):
                return [Unexpected201DuringOutageClient(cfg.web_base_url), Unexpected201DuringOutageClient(cfg.web_base_url)]

        def fake_remote(c, host, cmd, label):
            remote_calls.append((host, cmd))
            if "systemctl stop rabbitmq-server" in cmd:
                rmq_up[0] = False
            elif "systemctl start rabbitmq-server" in cmd:
                rmq_up[0] = True

        with (
            mock.patch("tests.distributed.scenarios.GatherSeatHttpClient", Unexpected201DuringOutageClient),
            mock.patch("tests.distributed.scenarios._run_remote_action", side_effect=fake_remote),
        ):
            with self.assertRaises(AssertionError):
                run_t9_rabbitmq_disconnect_reconnect(cfg, FakeDb(), FakePool(), FakeAmqp())

        # Verify RabbitMQ was stopped AND then restored in finally!
        self.assertEqual(2, len(remote_calls))
        self.assertEqual("10.2.1.28", remote_calls[0][0])
        self.assertIn("systemctl stop rabbitmq-server", remote_calls[0][1])
        self.assertEqual("10.2.1.28", remote_calls[1][0])
        self.assertIn("systemctl start rabbitmq-server", remote_calls[1][1])

    def test_amqp_ssh_tunnel_mode_and_safety_gates(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            cfg.enable_amqp_ssh_tunnel()
            self.assertTrue(cfg.amqp_ssh_tunnel)
            self.assertEqual("127.0.0.1", cfg.amqp_host)
            self.assertEqual(25672, cfg.amqp_port)
            self.assertEqual("10.2.1.28:5672", cfg.amqp_tunnel_origin)
            self.assertEqual("ssh-tunnel", cfg.safe_summary()["amqp_connection_mode"])

            # Valid university dry-runs for T10A, T10B, and T10
            self.assertEqual(
                0,
                runner_main(["--profile", "university", "--db-ssh-tunnel", "--db-user", "gatherseat_test", "--tests", "T10A", "--dry-run"]),
            )
            self.assertEqual(
                0,
                runner_main([
                    "--profile", "university", "--db-ssh-tunnel", "--db-user", "gatherseat_test",
                    "--amqp-ssh-tunnel", "--tests", "T10", "--dry-run",
                ]),
            )

            # Refusals
            self.assertEqual(2, runner_main(["--profile", "local", "--amqp-ssh-tunnel", "--dry-run"]))
            self.assertEqual(2, runner_main(["--profile", "university", "--amqp-tunnel-port", "25672", "--tests", "T10", "--dry-run"]))
            for bad_port in (5672, 15672):
                self.assertEqual(
                    2,
                    runner_main([
                        "--profile", "university", "--amqp-ssh-tunnel",
                        "--amqp-tunnel-port", str(bad_port), "--tests", "T10", "--dry-run",
                    ]),
                )
            self.assertEqual(
                2,
                runner_main([
                    "--profile", "university", "--db-ssh-tunnel", "--db-readonly",
                    "--allow-deadline-backdate", "--tests", "T8", "--dry-run",
                ]),
            )

    def test_t10a_dual_node_group_lifecycle_and_outbox_drain_offline(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")

        created_slots = []
        slot_seq = iter([9601, 9602, 9603])
        groups = {}
        reservations = {}
        outbox_waits = []
        next_gid = [100]
        next_rid = [700]
        lock = __import__("threading").Lock()

        class FakeDb:
            def execute(self, *args, **kwargs):
                raise AssertionError("T10A must not execute UPDATE/write SQL directly")

            def get_tables(self, rid):
                return [(rid * 10 + 1, 1, 2), (rid * 10 + 2, 2, 4)]

            def create_isolated_slot(self, rids):
                created_slots.append(list(rids))
                return next(slot_seq)

            def get_group_state(self, gid):
                return dict(groups[gid])

            def get_reservation_state(self, rid):
                return dict(reservations[rid])

            def check_slot_invariants(self, slot_id, restaurant_id=None, expected_single_table_id=None):
                active = [r for r in reservations.values() if r["slot_id"] == slot_id and r["status"] == "CONFIRMED"]
                g_holds = [g for g in groups.values() if g["slot_id"] == slot_id and g["group_allocation_count"] > 0]
                return [], {
                    "confirmed_reservations": len(active),
                    "table_allocations": len(active) + len(g_holds),
                    "distinct_physical_tables": len(active),
                }

            def wait_for_outbox_published(self, group_id, min_events=1, timeout_sec=15.0):
                outbox_waits.append(group_id)
                return {"total": max(2, min_events), "pending": 0}

        class FakeGroupClient:
            def __init__(self, idx):
                self.email = f"dist-test-t10a-{idx}@example.test"

            def create_group(self, restaurant_id, slot_id, invitees, table_id=None, request_id=None):
                with lock:
                    gid = next_gid[0]
                    next_gid[0] += 1
                    groups[gid] = {
                        "id": gid, "restaurant_id": restaurant_id, "slot_id": slot_id, "organizer_id": 1,
                        "table_id": table_id, "guests": 1 + len(invitees), "status": "PENDING",
                        "reservation_id": None, "deadline_in_future": True, "group_allocation_count": 1,
                        "member_counts": {"ACCEPTED": 1, "INVITED": len(invitees)},
                        "outbox_total": 1, "outbox_pending": 0, "_accepted": 0,
                    }
                    return HttpApiReply(201, {"data": {"outcome": "GROUP_CREATED", "groupId": gid}}, "", 10.0)

            def book(self, restaurant_id, slot_id, guests=2, table_id=None, request_id=None):
                return HttpApiReply(409, {"data": {"outcome": "TABLE_TAKEN"}}, "", 8.0)

            def respond_group(self, group_id, response, request_id=None):
                with lock:
                    g = groups[group_id]
                    if response == "decline":
                        g["status"] = "CANCELLED"
                        g["group_allocation_count"] = 0
                        g["member_counts"] = {"ACCEPTED": 1, "DECLINED": 1, "INVITED": 1}
                        return HttpApiReply(200, {"data": {"outcome": "RESPONDED"}}, "", 6.0)
                    g["_accepted"] += 1
                    if g["_accepted"] == 1:
                        return HttpApiReply(200, {"data": {"outcome": "RESPONDED"}}, "", 6.0)
                    rid = next_rid[0]
                    next_rid[0] += 1
                    g["status"] = "CONFIRMED"
                    g["reservation_id"] = rid
                    g["group_allocation_count"] = 0
                    g["member_counts"] = {"ACCEPTED": 3}
                    reservations[rid] = {
                        "id": rid, "customer_id": 1, "table_id": g["table_id"],
                        "restaurant_id": g["restaurant_id"], "slot_id": g["slot_id"],
                        "guests": g["guests"], "status": "CONFIRMED", "allocation_count": 1,
                    }
                    return HttpApiReply(200, {"data": {"outcome": "GROUP_CONFIRMED", "reservationId": rid}}, "", 9.0)

            def get_group(self, group_id):
                g = groups[group_id]
                return HttpApiReply(200, {"data": {"status": g["status"], "reservationId": g["reservation_id"]}}, "", 4.0)

            def my_bookings(self):
                data = [{"id": rid, "owned": False, "shared": True, "canCancel": False} for rid in reservations]
                return HttpApiReply(200, {"data": data}, "", 4.0)

            def cancel_booking(self, res_id, request_id=None):
                if self.email != "dist-test-t10a-0@example.test":
                    return HttpApiReply(404, {"message": "Booking not found."}, "", 4.0)
                reservations[res_id]["status"] = "CANCELLED"
                reservations[res_id]["allocation_count"] = 0
                for g in groups.values():
                    if g["reservation_id"] == res_id:
                        g["status"] = "CANCELLED"
                return HttpApiReply(200, {"data": {"outcome": "CANCELLED"}}, "", 6.0)

            def cancel_group(self, group_id, request_id=None):
                groups[group_id]["status"] = "CANCELLED"
                groups[group_id]["group_allocation_count"] = 0
                return HttpApiReply(200, {"data": {"outcome": "GROUP_CANCELLED"}}, "", 6.0)

        class FakePool:
            def ensure(self, count):
                return [FakeGroupClient(i) for i in range(count)]

        res = run_t10a_group_bookings(cfg, FakeDb(), FakePool())
        self.assertEqual("PASS", res.status)
        self.assertEqual([[1], [4], [4]], created_slots)
        self.assertEqual([100, 101, 102], outbox_waits)

    def test_t10b_dual_node_waitlist_runs_without_update_privilege_by_default(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            self.assertFalse(cfg.allow_deadline_backdate)

        slot_seq = iter([9701, 9702])
        entries = {}
        offers = {}
        reservations = {}
        queues = {}
        next_ids = {"entry": 10, "offer": 50, "res": 800}

        class FakeDb:
            def execute(self, *args, **kwargs):
                raise AssertionError("Default T10B must not require UPDATE privilege!")

            def get_tables(self, rid):
                return [(21, 1, 4)] if rid == 2 else [(41, 1, 2), (42, 2, 4)]

            def create_isolated_slot(self, rids):
                return next(slot_seq)

            def lookup_user_id(self, email):
                return 100 + int(email.split("-")[-1].split("@")[0])

            def query(self, sql, params=()):
                if "FROM waitlist_offer WHERE entry_id" in sql:
                    eid = params[0]
                    return [(oid,) for oid, o in offers.items() if o["entry_id"] == eid and o["status"] == "OFFERED"]
                if "SELECT status FROM waitlist_entry WHERE id" in sql:
                    return [(entries[params[0]]["status"],)]
                raise AssertionError(f"Unexpected SQL: {sql}")

            def get_waitlist_offer_state(self, oid):
                o = offers[oid]
                return {**o, "entry_status": entries[o["entry_id"]]["status"]}

            def get_reservation_state(self, rid):
                return dict(reservations[rid])

            def check_slot_invariants(self, slot_id, restaurant_id=None):
                active = [r for r in reservations.values() if r["slot_id"] == slot_id and r["status"] == "CONFIRMED"]
                return [], {"confirmed_reservations": len(active), "table_allocations": len(active), "distinct_physical_tables": len(active)}

        def promote_next(rest_id, slot_id, table_id):
            q = queues.get((rest_id, slot_id), [])
            for eid in q:
                if entries[eid]["status"] == "WAITING":
                    entries[eid]["status"] = "OFFERED"
                    oid = next_ids["offer"]
                    next_ids["offer"] += 1
                    offers[oid] = {
                        "id": oid, "entry_id": eid, "restaurant_id": rest_id, "slot_id": slot_id,
                        "table_id": table_id, "customer_id": entries[eid]["customer_id"], "guests": 2,
                        "status": "OFFERED", "reservation_id": None, "deadline_in_future": True,
                        "offer_allocation_count": 1,
                    }
                    return oid
            return None

        class FakeWlHttpClient:
            def __init__(self, idx):
                self.email = f"dist-test-t10b-{idx}@example.test"

            def book(self, restaurant_id, slot_id, guests=2, table_id=None, request_id=None):
                # If table is actively offered, block ordinary HTTP booking
                if any(o["slot_id"] == slot_id and o["table_id"] == table_id and o["offer_allocation_count"] == 1 for o in offers.values()):
                    return HttpApiReply(409, {"data": {"outcome": "TABLE_TAKEN"}}, "", 5.0)
                rid = next_ids["res"]
                next_ids["res"] += 1
                reservations[rid] = {
                    "id": rid, "customer_id": 1, "table_id": table_id,
                    "restaurant_id": restaurant_id, "slot_id": slot_id, "guests": guests,
                    "status": "CONFIRMED", "allocation_count": 1,
                }
                return HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": rid}}, "", 6.0)

            def cancel_booking(self, res_id, request_id=None):
                r = reservations[res_id]
                r["status"] = "CANCELLED"
                r["allocation_count"] = 0
                promote_next(r["restaurant_id"], r["slot_id"], r["table_id"])
                return HttpApiReply(200, {"data": {"outcome": "CANCELLED"}}, "", 6.0)

        class FakeAmqp:
            def rpc(self, rest_id, cmd):
                op = cmd["operation"]
                if op == "waitlist_join":
                    eid = next_ids["entry"]
                    next_ids["entry"] += 1
                    entries[eid] = {"id": eid, "customer_id": cmd["actor_id"], "status": "WAITING"}
                    queues.setdefault((rest_id, cmd["slot_id"]), []).append(eid)
                    return {"code": "WAITLIST_JOINED", "entry_id": eid}
                if op == "waitlist_respond":
                    o = offers[cmd["offer_id"]]
                    if cmd["response"] == "decline":
                        o["status"] = "DECLINED"
                        o["offer_allocation_count"] = 0
                        entries[o["entry_id"]]["status"] = "CANCELLED"
                        promote_next(o["restaurant_id"], o["slot_id"], o["table_id"])
                        return {"code": "OFFER_DECLINED"}
                    rid = next_ids["res"]
                    next_ids["res"] += 1
                    o["status"] = "ACCEPTED"
                    o["reservation_id"] = rid
                    o["offer_allocation_count"] = 0
                    entries[o["entry_id"]]["status"] = "ACCEPTED"
                    reservations[rid] = {
                        "id": rid, "customer_id": o["customer_id"], "table_id": o["table_id"],
                        "restaurant_id": o["restaurant_id"], "slot_id": o["slot_id"], "guests": 2,
                        "status": "CONFIRMED", "allocation_count": 1,
                    }
                    return {"code": "OFFER_ACCEPTED", "reservation_id": rid}
                if op == "waitlist_leave":
                    entries[cmd["entry_id"]]["status"] = "CANCELLED"
                    return {"code": "WAITLIST_LEFT"}
                raise AssertionError(f"Unexpected op: {op}")

        class FakePool:
            def ensure(self, count):
                return [FakeWlHttpClient(i) for i in range(count)]

        res = run_t10b_waitlist_concurrency(cfg, FakeDb(), FakePool(), FakeAmqp())
        self.assertEqual("PASS", res.status)
        self.assertEqual(2, res.details["node_a_restaurant"])
        self.assertEqual(4, res.details["node_b_restaurant"])
        self.assertIn("decline-fifo-cascade", res.details["cascade_mode"])

    def test_cleanup_incomplete_on_leftover_outbox_forces_nonzero_exit(self):
        fake_t10a_pass = ScenarioResult(
            test_id="T10A",
            title="Group Booking Lifecycle & Outbox",
            scope="full-distributed-e2e",
            status="PASS",
            duration_sec=0.5,
            summary="T10A passed.",
        )
        leftover_outbox_cleanup = {
            "status": "INCOMPLETE",
            "verified": False,
            "attempted_users": 5,
            "deleted_users": 5,
            "remaining_users": 0,
            "attempted_slots": 3,
            "deleted_slots": 3,
            "remaining_slots": 0,
            "remaining_outbox_events": 1,
            "cleaned_users": 5,
            "cleaned_slots": 3,
            "error": "Residual current-run test records remain after cleanup: outbox_events=1",
        }
        with (
            mock.patch.dict(os.environ, {"GATHERSEAT_UNIPI_DB_PASSWORD": "dummy"}, clear=True),
            mock.patch("tests.distributed.runner.DbInspector.snapshot_existing_counts", return_value={}),
            mock.patch("tests.distributed.runner.run_t10a_group_bookings", return_value=fake_t10a_pass),
            mock.patch("tests.distributed.runner.DbInspector.cleanup_test_run_only", return_value=leftover_outbox_cleanup),
        ):
            rc = runner_main([
                "--profile", "university", "--db-ssh-tunnel", "--db-user", "gatherseat_test",
                "--tests", "T10A",
            ])
        self.assertEqual(1, rc)

    def test_t3_reply_classification_and_validation_rules(self):
        ok = HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": 10}}, "", 25.0)
        taken = HttpApiReply(409, {"data": {"outcome": "TABLE_TAKEN"}}, "", 30.0)
        unk = HttpApiReply(202, {"data": {"outcome": "UNKNOWN"}}, "", 5005.0)
        err_403 = HttpApiReply(403, {}, "", 12.0)
        err_503 = HttpApiReply(503, {}, "", 15.0)
        unsuitable = HttpApiReply(409, {"data": {"outcome": "TABLE_UNSUITABLE"}}, "", 18.0)
        timeout_rep = HttpApiReply(0, {"data": {"outcome": "CLIENT_TIMEOUT"}}, "timed out", 15000.0)
        db_ok = {"confirmed_reservations": 1, "table_allocations": 1, "distinct_physical_tables": 1}

        # Baseline N=2 clean race -> PASS
        c_base = classify_stress_replies([ok, taken])
        validate_stress_tier_outcomes(2, c_base, [], db_ok)

        # High tier N=10 with 202 UNKNOWN -> PASS if DB invariants hold and no unexpected errors
        c_high = classify_stress_replies([ok] + [taken] * 7 + [unk] * 2)
        validate_stress_tier_outcomes(10, c_high, [], db_ok)

        # Baseline N=2 with 202 UNKNOWN -> FAIL
        with self.assertRaises(AssertionError):
            validate_stress_tier_outcomes(2, classify_stress_replies([ok, unk]), [], db_ok)

        # Unexpected 403 / 503 / TABLE_UNSUITABLE / CLIENT_TIMEOUT -> FAIL
        for bad_pair in ([ok, err_403], [ok, err_503], [ok, unsuitable], [ok, timeout_rep], [ok, ok]):
            with self.assertRaises(AssertionError):
                validate_stress_tier_outcomes(2, classify_stress_replies(bad_pair), [], db_ok)

    def test_t3_default_2_request_tier_tests_both_node_a_and_node_b_and_skips_capacity_1_table(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")

        created_slots = []
        slot_seq = iter([9401, 9402])
        lock = __import__("threading").Lock()
        booked_by_slot = {}

        class FakeDb:
            def get_tables(self, rid):
                # Restaurant 1 starts with a 1-seat table that T3 must skip for guests=2
                return [(10, 1, 1), (11, 2, 2)] if rid == 1 else [(41, 1, 2), (42, 2, 4)]

            def create_isolated_slot(self, rids):
                created_slots.append(list(rids))
                return next(slot_seq)

            def check_slot_invariants(self, slot_id, restaurant_id=None, expected_single_table_id=None):
                winner = booked_by_slot.get(slot_id)
                cnt = 1 if winner else 0
                return [], {"confirmed_reservations": cnt, "table_allocations": cnt, "distinct_physical_tables": cnt}

            def get_reservation_state(self, res_id):
                for slot_id, info in booked_by_slot.items():
                    if info["id"] == res_id:
                        return dict(info)
                return None

        class FakeClient:
            def __init__(self, idx):
                self.email = f"dist-test-t3-{idx}@example.test"

            def book(self, restaurant_id, slot_id, guests=2, table_id=None, request_id=None):
                with lock:
                    if slot_id not in booked_by_slot:
                        rid = 800 + slot_id
                        booked_by_slot[slot_id] = {
                            "id": rid, "customer_id": 1, "table_id": table_id,
                            "restaurant_id": restaurant_id, "slot_id": slot_id, "guests": guests,
                            "status": "CONFIRMED", "allocation_count": 1,
                        }
                        return HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": rid, "tableId": table_id}}, "", 20.0)
                    return HttpApiReply(409, {"data": {"outcome": "TABLE_TAKEN"}}, "", 25.0)

        class FakePool:
            def ensure(self, count):
                assert count == 2
                return [FakeClient(0), FakeClient(1)]

        with mock.patch("tests.distributed.scenarios._worker_processed_count", return_value=10):
            res = run_t3_stress_10_25_50_100(cfg, FakeDb(), FakePool())

        self.assertEqual("PASS", res.status)
        self.assertEqual([[1], [4]], created_slots)
        self.assertEqual(["Node A", "Node B"], res.details["nodes_tested"])
        self.assertEqual(2, len(res.details["tiers"]))
        # Confirmed table 11 (capacity 2) was picked on Node A instead of table 10 (capacity 1)
        self.assertEqual(11, res.details["tiers"][0]["table_id"])
        self.assertEqual(41, res.details["tiers"][1]["table_id"])
        self.assertIn("Tiers: [2]", res.title)

    def test_t3_drains_worker_on_202_unknown_and_catches_client_timeout(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            cfg.allow_large_stress = True
            cfg.stress_tiers = [10]

        drain_calls = []

        class FakeDb:
            def get_tables(self, rid):
                return [(rid * 10 + 1, 1, 4)]

            def create_isolated_slot(self, rids):
                return 9500 + rids[0]

            def check_slot_invariants(self, slot_id, restaurant_id=None, expected_single_table_id=None):
                return [], {"confirmed_reservations": 1, "table_allocations": 1, "distinct_physical_tables": 1}

            def get_reservation_state(self, res_id):
                return {
                    "id": res_id, "customer_id": 1, "table_id": 11,
                    "restaurant_id": 1, "slot_id": 9501, "guests": 2,
                    "status": "CONFIRMED", "allocation_count": 1,
                }

        class TimeoutClient:
            def __init__(self, idx):
                self.idx = idx

            def book(self, restaurant_id, slot_id, guests=2, table_id=None, request_id=None):
                if self.idx == 0:
                    return HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": 901, "tableId": table_id}}, "", 20.0)
                if self.idx == 1:
                    raise TimeoutError("read operation timed out")
                return HttpApiReply(409, {"data": {"outcome": "TABLE_TAKEN"}}, "", 25.0)

        class FakePool:
            def ensure(self, count):
                return [TimeoutClient(i) for i in range(count)]

        def fake_drain(url, rid, expected_min, timeout_sec=20.0):
            drain_calls.append((url, rid, expected_min))
            return 0.5

        with (
            mock.patch("tests.distributed.scenarios._worker_processed_count", return_value=50),
            mock.patch("tests.distributed.scenarios._wait_for_worker_drain", side_effect=fake_drain),
        ):
            with self.assertRaises(AssertionError) as ctx:
                run_t3_stress_10_25_50_100(cfg, FakeDb(), FakePool())

        self.assertIn("client HTTP timeout", str(ctx.exception))
        # Worker drain ran BEFORE invariant assertion failed!
        self.assertEqual([(cfg.node_a_health_url, 1, 60)], drain_calls)

    def test_cleanup_retries_transient_error_but_not_permission_denied(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")
            db = DbInspector(cfg, "retry001")

        # Transient error on attempt 1 -> succeeds on attempt 2
        verified_ok = {
            "status": "VERIFIED", "verified": True,
            "attempted_users": 2, "deleted_users": 2, "remaining_users": 0,
            "attempted_slots": 2, "deleted_slots": 2, "remaining_slots": 0,
            "cleaned_users": 2, "cleaned_slots": 2,
        }
        with mock.patch.object(db, "_cleanup_once", side_effect=[RuntimeError("Lock wait timeout"), verified_ok]) as m:
            res = db.cleanup_test_run_only(max_attempts=3, retry_delay_sec=0.0)
        self.assertTrue(res["verified"])
        self.assertEqual(2, res["cleanup_attempts"])
        self.assertEqual(2, m.call_count)

        # Permission denied (errno 1142) -> fails immediately on attempt 1 without retrying
        perm_err = RuntimeError("DELETE command denied")
        perm_err.errno = 1142
        with mock.patch.object(db, "_cleanup_once", side_effect=perm_err) as m2:
            with self.assertRaises(RuntimeError):
                db.cleanup_test_run_only(max_attempts=3, retry_delay_sec=0.0)
        self.assertEqual(1, m2.call_count)

    def test_t4_idempotent_replay_validator_rejects_partial_failures_and_mismatched_ids(self):
        ok1 = HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": 42, "tableId": 7}}, "", 10.0)
        ok2 = HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": 42, "tableId": 7}}, "", 11.0)
        self.assertEqual((42, 7), validate_idempotent_replay_replies([ok1, ok2], expected_count=2))

        err_503 = HttpApiReply(503, {}, "", 10.0)
        err_409 = HttpApiReply(409, {"data": {"outcome": "CONFLICT"}}, "", 10.0)
        diff_res = HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": 43, "tableId": 7}}, "", 10.0)
        diff_tbl = HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": 42, "tableId": 8}}, "", 10.0)

        for bad_replies in ([ok1, err_503], [ok1, err_409], [ok1, diff_res], [ok1, diff_tbl]):
            with self.assertRaises(AssertionError):
                validate_idempotent_replay_replies(bad_replies, expected_count=2)

    def test_t4_verifies_dual_node_sequential_tamper_concurrent_and_cancel_idempotency(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")

        created_slot_calls = []
        slot_seq = iter([9201, 9202, 9203, 9204])
        res_states = {}
        command_store = {}
        next_res_id = [500]
        lock = __import__("threading").Lock()

        class FakeDb:
            def create_isolated_slot(self, rids):
                created_slot_calls.append(list(rids))
                return next(slot_seq)

            def check_slot_invariants(self, slot_id, restaurant_id=None):
                active = [
                    s for s in res_states.values()
                    if s["slot_id"] == slot_id and s["restaurant_id"] == restaurant_id and s["status"] == "CONFIRMED"
                ]
                allocs = sum(
                    s["allocation_count"] for s in res_states.values()
                    if s["slot_id"] == slot_id and s["restaurant_id"] == restaurant_id
                )
                return [], {
                    "confirmed_reservations": len(active),
                    "table_allocations": allocs,
                    "distinct_physical_tables": len(active),
                }

            def get_reservation_state(self, res_id):
                return dict(res_states[res_id])

        class FakeIdempotentClient:
            email = "dist-test-t4-0@example.test"

            def book(self, restaurant_id, slot_id, guests=2, table_id=None, request_id=None):
                with lock:
                    fp = (restaurant_id, slot_id, guests, table_id)
                    if request_id in command_store:
                        stored_fp, stored_res_id, stored_tid = command_store[request_id]
                        if stored_fp != fp:
                            return HttpApiReply(409, {"data": {"outcome": "REJECTED"}}, "", 4.0)
                        return HttpApiReply(
                            201,
                            {"data": {"outcome": "CONFIRMED", "reservationId": stored_res_id, "tableId": stored_tid}},
                            "",
                            4.0,
                        )
                    rid = next_res_id[0]
                    next_res_id[0] += 1
                    tid = 10 + restaurant_id
                    command_store[request_id] = (fp, rid, tid)
                    res_states[rid] = {
                        "id": rid, "customer_id": 1, "table_id": tid,
                        "restaurant_id": restaurant_id, "slot_id": slot_id, "guests": guests,
                        "status": "CONFIRMED", "allocation_count": 1,
                    }
                    return HttpApiReply(
                        201,
                        {"data": {"outcome": "CONFIRMED", "reservationId": rid, "tableId": tid}},
                        "",
                        8.0,
                    )

            def cancel_booking(self, reservation_id, request_id=None):
                with lock:
                    if res_states[reservation_id]["status"] == "CANCELLED":
                        return HttpApiReply(200, {"data": {"outcome": "ALREADY_CANCELLED"}}, "", 3.0)
                    res_states[reservation_id]["status"] = "CANCELLED"
                    res_states[reservation_id]["allocation_count"] = 0
                    return HttpApiReply(200, {"data": {"outcome": "CANCELLED"}}, "", 5.0)

        class FakePool:
            def ensure(self, count):
                assert count == 1
                return [FakeIdempotentClient()]

        res = run_t4_idempotency(cfg, FakeDb(), FakePool())
        self.assertEqual("PASS", res.status)
        self.assertEqual([[1], [1], [4], [4]], created_slot_calls)
        self.assertEqual(2, res.details["replay_threads"])
        self.assertIn("2-way concurrent replay", res.summary)
        self.assertEqual(1, res.details["node_a"]["restaurant_id"])
        self.assertEqual(4, res.details["node_b"]["restaurant_id"])
        self.assertEqual(8, len(res.assertions))

    def test_t4_fails_if_tampered_payload_is_not_rejected(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            cfg = ClusterConfig.for_profile("university")

        class FakeDb:
            def create_isolated_slot(self, rids):
                return 9300 + rids[0]

            def check_slot_invariants(self, slot_id, restaurant_id=None):
                return [], {"confirmed_reservations": 1, "table_allocations": 1, "distinct_physical_tables": 1}

            def get_reservation_state(self, res_id):
                return {
                    "id": res_id, "customer_id": 1, "table_id": 11,
                    "restaurant_id": 1, "slot_id": 9301, "guests": 2,
                    "status": "CONFIRMED", "allocation_count": 1,
                }

        class BrokenTamperClient:
            email = "dist-test-t4-bad@example.test"

            def book(self, restaurant_id, slot_id, guests=2, table_id=None, request_id=None):
                # Buggy server ignores guests mismatch and returns 201 CONFIRMED!
                return HttpApiReply(201, {"data": {"outcome": "CONFIRMED", "reservationId": 601, "tableId": 11}}, "", 5.0)

        class FakePool:
            def ensure(self, count):
                return [BrokenTamperClient()]

        with self.assertRaises(AssertionError) as ctx:
            run_t4_idempotency(cfg, FakeDb(), FakePool())
        self.assertIn("tampered replay not refused with 409 REJECTED", str(ctx.exception))

    def test_t2c_validates_cross_node_losing_conflict_outcome_strictly(self):
        # Primary expected contract: 1 x (201, CONFIRMED) and 1 x (409, MEMBER_SLOT_CONFLICT)
        w, l = validate_cross_node_conflict_outcomes([(201, "CONFIRMED"), (409, "MEMBER_SLOT_CONFLICT")])
        self.assertEqual((201, "CONFIRMED"), w)
        self.assertEqual((409, "MEMBER_SLOT_CONFLICT"), l)
        # Reversed order also valid
        w2, l2 = validate_cross_node_conflict_outcomes([(409, "MEMBER_SLOT_CONFLICT"), (201, "CONFIRMED")])
        self.assertEqual((201, "CONFIRMED"), w2)
        self.assertEqual((409, "MEMBER_SLOT_CONFLICT"), l2)
        # Contract-permitted 1062 duplicate-key race fallback from gw_db.erl:45
        w3, l3 = validate_cross_node_conflict_outcomes([(201, "CONFIRMED"), (409, "CONFLICT")])
        self.assertEqual((409, "CONFLICT"), l3)

        # Reject unexpected losing status/codes (503, 500, 202, unrelated 409, double confirm, double reject)
        for bad_pair in (
            [(201, "CONFIRMED"), (503, None)],
            [(201, "CONFIRMED"), (500, None)],
            [(201, "CONFIRMED"), (202, "UNKNOWN")],
            [(201, "CONFIRMED"), (409, "TABLE_TAKEN")],
            [(201, "CONFIRMED"), (409, "NO_TABLE")],
            [(201, "CONFIRMED"), (201, "CONFIRMED")],
            [(409, "MEMBER_SLOT_CONFLICT"), (409, "MEMBER_SLOT_CONFLICT")],
        ):
            with self.assertRaises(AssertionError, msg=f"Should reject {bad_pair}"):
                validate_cross_node_conflict_outcomes(bad_pair)

    def test_runner_returns_nonzero_and_records_cleanup_fail_on_cleanup_exception(self):
        fake_t2_pass = ScenarioResult(
            test_id="T2",
            title="Concurrent Same-Table & Cross-Node Isolation",
            scope="full-distributed-e2e",
            status="PASS",
            duration_sec=0.5,
            summary="T2 passed.",
        )
        with tempfile.TemporaryDirectory() as tmpdir:
            md_path = Path(tmpdir) / "report.md"
            json_path = Path(tmpdir) / "report.json"
            with (
                mock.patch.dict(os.environ, {"GATHERSEAT_UNIPI_DB_PASSWORD": "dummy"}, clear=True),
                mock.patch("tests.distributed.runner.DbInspector.snapshot_existing_counts", return_value={}),
                mock.patch("tests.distributed.runner.run_t2_concurrent_table_and_cross_node", return_value=fake_t2_pass),
                mock.patch(
                    "tests.distributed.runner.DbInspector.cleanup_test_run_only",
                    side_effect=RuntimeError("DELETE command denied to user"),
                ),
            ):
                rc = runner_main([
                    "--profile", "university", "--db-ssh-tunnel", "--db-user", "gatherseat_test",
                    "--tests", "T2", "--report-md", str(md_path), "--report-json", str(json_path),
                ])
            self.assertEqual(1, rc)
            report = json.loads(json_path.read_text(encoding="utf-8"))
            self.assertEqual("FAILED", report["cleanup"]["status"])
            self.assertFalse(report["cleanup"]["verified"])
            ids_and_statuses = [(r["test_id"], r["status"]) for r in report["results"]]
            self.assertEqual([("T2", "PASS"), ("CLEANUP", "FAIL")], ids_and_statuses)
            md_text = md_path.read_text(encoding="utf-8")
            self.assertIn("**`FAILED` (NOT VERIFIED)**", md_text)
            self.assertIn("| **CLEANUP** |", md_text)

    def test_runner_returns_nonzero_and_records_cleanup_fail_when_residue_remains(self):
        fake_t2_pass = ScenarioResult(
            test_id="T2",
            title="Concurrent Same-Table & Cross-Node Isolation",
            scope="full-distributed-e2e",
            status="PASS",
            duration_sec=0.4,
            summary="T2 passed.",
        )
        incomplete_cleanup = {
            "status": "INCOMPLETE",
            "verified": False,
            "attempted_users": 2,
            "deleted_users": 1,
            "remaining_users": 1,
            "attempted_slots": 3,
            "deleted_slots": 3,
            "remaining_slots": 0,
            "remaining_restaurant_slots": 0,
            "remaining_reservations": 0,
            "remaining_command_results": 0,
            "cleaned_users": 1,
            "cleaned_slots": 3,
            "error": "Residual current-run test records remain after cleanup: users=1",
        }
        with tempfile.TemporaryDirectory() as tmpdir:
            md_path = Path(tmpdir) / "report.md"
            json_path = Path(tmpdir) / "report.json"
            with (
                mock.patch.dict(os.environ, {"GATHERSEAT_UNIPI_DB_PASSWORD": "dummy"}, clear=True),
                mock.patch("tests.distributed.runner.DbInspector.snapshot_existing_counts", return_value={}),
                mock.patch("tests.distributed.runner.run_t2_concurrent_table_and_cross_node", return_value=fake_t2_pass),
                mock.patch("tests.distributed.runner.DbInspector.cleanup_test_run_only", return_value=incomplete_cleanup),
            ):
                rc = runner_main([
                    "--profile", "university", "--db-ssh-tunnel", "--db-user", "gatherseat_test",
                    "--tests", "T2", "--report-md", str(md_path), "--report-json", str(json_path),
                ])
            self.assertEqual(1, rc)
            report = json.loads(json_path.read_text(encoding="utf-8"))
            self.assertEqual("FAILED", report["cleanup"]["status"])
            self.assertFalse(report["cleanup"]["verified"])
            self.assertEqual([("T2", "PASS"), ("CLEANUP", "FAIL")], [(r["test_id"], r["status"]) for r in report["results"]])
            md_text = md_path.read_text(encoding="utf-8")
            self.assertIn("attempted `2`, deleted `1`, remaining `1`", md_text)

    def test_markdown_report_renders_profile_summary_and_stress_table(self):
        with mock.patch.dict(os.environ, {"GATHERSEAT_UNIPI_DB_PASSWORD": "secret_should_not_appear"}, clear=True):
            cfg = ClusterConfig.for_profile("university")
        res = [
            ScenarioResult(
                test_id="T3",
                title="Double-Booking Stress Test",
                scope="full-distributed-e2e",
                status="PASS",
                duration_sec=4.2,
                summary="Zero double-bookings across tiers [2].",
                details={
                    "tiers": [
                        {
                            "concurrency": 2,
                            "node": "Node A",
                            "restaurant_id": 1,
                            "table_id": 1,
                            "slot_id": 999,
                            "wall_sec": 0.4,
                            "http_breakdown": {"201:CONFIRMED": 1, "409:TABLE_TAKEN": 1},
                            "latency": {"min_ms": 20.0, "median_ms": 45.0, "p95_ms": 60.0, "max_ms": 60.0},
                            "db_metrics": {"confirmed_reservations": 1, "table_allocations": 1},
                        }
                    ]
                },
                assertions=["N=2: DB confirmed=1, allocations=1"],
            )
        ]
        md = render_markdown_report(
            "abc123",
            "2026-12-27T14:00:00Z",
            cfg,
            res,
            {
                "status": "VERIFIED",
                "verified": True,
                "attempted_users": 2,
                "deleted_users": 2,
                "remaining_users": 0,
                "attempted_slots": 1,
                "deleted_slots": 1,
                "remaining_slots": 0,
                "cleaned_users": 2,
                "cleaned_slots": 1,
            },
        )
        self.assertIn("- **Profile:** `university`", md)
        self.assertIn("`VERIFIED` — users: attempted `2`, deleted `2`, remaining `0`", md)
        self.assertIn("| **T3** |", md)
        self.assertIn("'201:CONFIRMED': 1", md)
        self.assertIn("'409:TABLE_TAKEN': 1", md)
        self.assertNotIn("secret_should_not_appear", md)


if __name__ == "__main__":
    unittest.main()
