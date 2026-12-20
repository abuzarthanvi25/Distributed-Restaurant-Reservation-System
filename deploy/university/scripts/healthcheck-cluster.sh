#!/usr/bin/env bash
# Cluster health-check script for GatherSeat (works with any single-host or multi-VM layout).
#
# Checks:
#   1. Java web application GET /api/health (status UP, database.up=true, erlang.reachable=true)
#   2. Every configured Erlang worker GET /health (status UP, ready==expected, outbox.ready=true)
#   3. Optional: MySQL migration status via db/migrate.py --status (--check-db)
#
# Usage:
#   ./deploy/university/scripts/healthcheck-cluster.sh \
#       --web-url http://10.2.1.28:8080/api/health \
#       --worker-urls http://10.2.1.28:8090/health,http://10.2.1.29:8090/health \
#       [--check-db --env-file /etc/gatherseat/db-admin.env]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

WEB_URL="${GATHERSEAT_WEB_HEALTH_URL:-http://127.0.0.1:8080/api/health}"
WORKER_URLS="${GATHERSEAT_WORKER_HEALTH_URLS:-http://127.0.0.1:8090/health}"
TIMEOUT_SEC="${GATHERSEAT_HEALTH_TIMEOUT_SEC:-5}"
CHECK_DB=0
ENV_FILE=""
PYTHON_BIN="${GATHERSEAT_PYTHON:-python3}"

usage() {
    cat <<'EOF'
Usage: healthcheck-cluster.sh [OPTIONS]

Options:
  --web-url URL         Web /api/health URL (default: $GATHERSEAT_WEB_HEALTH_URL or http://127.0.0.1:8080/api/health)
  --worker-urls CSV     Comma-separated Erlang /health URLs (default: $GATHERSEAT_WORKER_HEALTH_URLS or http://127.0.0.1:8090/health)
  --timeout SEC         HTTP timeout in seconds (default: 5)
  --check-db            Also run db/migrate.py --status and fail if any migration is PARTIAL or PENDING
  --env-file PATH       Optional env file for --check-db
  -h, --help            Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --web-url) WEB_URL="${2:-}"; shift 2 ;;
        --worker-urls) WORKER_URLS="${2:-}"; shift 2 ;;
        --timeout) TIMEOUT_SEC="${2:-}"; shift 2 ;;
        --check-db) CHECK_DB=1; shift ;;
        --env-file) ENV_FILE="${2:-}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ -n "$ENV_FILE" ]]; then
    if [[ ! -r "$ENV_FILE" ]]; then
        echo "ERROR: Cannot read env file: $ENV_FILE" >&2
        exit 2
    fi
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE"
    set +a
    PYTHON_BIN="${GATHERSEAT_PYTHON:-$PYTHON_BIN}"
fi

for cmd in curl "$PYTHON_BIN"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: Required command not found: $cmd" >&2
        exit 1
    fi
done

FAILURES=0

echo "=== Checking Java Web Health: ${WEB_URL} ==="
if WEB_BODY="$(curl -fsS --max-time "$TIMEOUT_SEC" -H 'Accept: application/json' "$WEB_URL")"; then
    if ! "$PYTHON_BIN" -c '
import json, sys
doc = json.loads(sys.stdin.read())
data = doc.get("data", {})
status = data.get("status")
db_up = data.get("database", {}).get("up")
erl_ok = data.get("erlang", {}).get("reachable")
print(f"  status={status} database.up={db_up} erlang.reachable={erl_ok}")
sys.exit(0 if status == "UP" and db_up is True and erl_ok is True else 1)
' <<<"$WEB_BODY"; then
        echo "  FAIL: Web health is not fully UP." >&2
        FAILURES=$((FAILURES + 1))
    else
        echo "  PASS"
    fi
else
    echo "  FAIL: Could not reach ${WEB_URL}" >&2
    FAILURES=$((FAILURES + 1))
fi

IFS=',' read -r -a WORKER_LIST <<<"$WORKER_URLS"
for raw_url in "${WORKER_LIST[@]}"; do
    w_url="$(echo "$raw_url" | xargs)"
    [[ -z "$w_url" ]] && continue
    echo "=== Checking Erlang Worker Health: ${w_url} ==="
    if W_BODY="$(curl -fsS --max-time "$TIMEOUT_SEC" -H 'Accept: application/json' "$w_url")"; then
        if ! "$PYTHON_BIN" -c '
import json, sys
doc = json.loads(sys.stdin.read())
status = doc.get("status")
node = doc.get("node")
otp = doc.get("otp_release")
w = doc.get("workers", {})
ready, expected = w.get("ready"), w.get("expected")
outbox_ready = doc.get("outbox", {}).get("ready")
print(f"  node={node} otp={otp} status={status} workers={ready}/{expected} outbox.ready={outbox_ready}")
sys.exit(0 if status == "UP" and ready == expected and expected and outbox_ready is True else 1)
' <<<"$W_BODY"; then
            echo "  FAIL: Erlang worker is not fully UP." >&2
            FAILURES=$((FAILURES + 1))
        else
            echo "  PASS"
        fi
    else
        echo "  FAIL: Could not reach ${w_url}" >&2
        FAILURES=$((FAILURES + 1))
    fi
done

if [[ "$CHECK_DB" -eq 1 ]]; then
    echo "=== Checking Database Migration Status ==="
    if DB_OUT="$("$PYTHON_BIN" "${REPO_ROOT}/db/migrate.py" --status)"; then
        echo "$DB_OUT"
        if grep -Eq "PARTIAL|PENDING|PRESENT IN SCHEMA" <<<"$DB_OUT"; then
            echo "  FAIL: Database has pending, unbaselined, or partial migrations." >&2
            FAILURES=$((FAILURES + 1))
        else
            echo "  PASS"
        fi
    else
        echo "  FAIL: db/migrate.py --status failed." >&2
        FAILURES=$((FAILURES + 1))
    fi
fi

if [[ "$FAILURES" -gt 0 ]]; then
    echo "Cluster health check FAILED (${FAILURES} check(s) failed)." >&2
    exit 1
fi

echo "Cluster health check PASSED."
