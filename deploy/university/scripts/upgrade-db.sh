#!/usr/bin/env bash
# Controlled migration upgrade script for an EXISTING populated GatherSeat database (Ubuntu 24.04).
#
# SAFETY GUARANTEES:
#   * Refuses if the target database is empty (use init-fresh-db.sh for fresh installs).
#   * Inspects `db/migrate.py --status` first and aborts immediately on PARTIAL states.
#   * Checks local systemd services (gatherseat-web / gatherseat-worker) to avoid MySQL DDL
#     metadata lock hangs while app connections are open.
#   * Requires explicit operator confirmation (`--confirm-upgrade` or interactive prompt).
#   * Takes and verifies a compressed backup BEFORE running `--baseline` or `--apply`.
#
# Usage:
#   ./deploy/university/scripts/upgrade-db.sh --env-file /etc/gatherseat/db-admin.env [--baseline-only] [--dry-run]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

ENV_FILE=""
BASELINE_ONLY=0
CONFIRM_UPGRADE=0
SKIP_SERVICE_CHECK=0
DRY_RUN=0

usage() {
    cat <<'EOF'
Usage: upgrade-db.sh [OPTIONS]

Safely back up and migrate an EXISTING populated GatherSeat database via db/migrate.py.

Options:
  --env-file PATH        Load GATHERSEAT_DB_* variables from PATH (chmod 600 env file)
  --baseline-only        Record already-present migrations (`db/migrate.py --baseline`) without applying DDL
  --confirm-upgrade      Explicit operator confirmation (required in non-interactive runs)
  --skip-service-check   Skip checking local systemd gatherseat-web/worker active status
  --dry-run              Show planned status check, backup, and migration steps without mutating MySQL
  -h, --help             Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --env-file) ENV_FILE="${2:-}"; shift 2 ;;
        --baseline-only) BASELINE_ONLY=1; shift ;;
        --confirm-upgrade) CONFIRM_UPGRADE=1; shift ;;
        --skip-service-check) SKIP_SERVICE_CHECK=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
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
fi

DB_HOST="${GATHERSEAT_DB_HOST:-127.0.0.1}"
DB_PORT="${GATHERSEAT_DB_PORT:-3306}"
DB_NAME="${GATHERSEAT_DB_NAME:-gatherseat}"
DB_ADMIN_USER="${GATHERSEAT_DB_ADMIN_USER:-root}"
DB_ROOT_PASS="${GATHERSEAT_DB_ROOT_PASSWORD:-}"
PYTHON_BIN="${GATHERSEAT_PYTHON:-python3}"

ACTION_FLAG="--apply"
if [[ "$BASELINE_ONLY" -eq 1 ]]; then
    ACTION_FLAG="--baseline"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] Target MySQL: ${DB_ADMIN_USER}@${DB_HOST}:${DB_PORT}/${DB_NAME}"
    echo "[dry-run] Would verify database '${DB_NAME}' is NON-EMPTY (refuses if 0 tables)."
    echo "[dry-run] Would check local systemd services (gatherseat-web, gatherseat-worker) are stopped."
    echo "[dry-run] Would run: ${PYTHON_BIN} ${REPO_ROOT}/db/migrate.py --status --user ${DB_ADMIN_USER}"
    echo "[dry-run] Would require explicit operator approval (--confirm-upgrade or interactive prompt)."
    echo "[dry-run] Would create & verify backup via ${SCRIPT_DIR}/backup-db.sh before any DB write."
    echo "[dry-run] Would run: ${PYTHON_BIN} ${REPO_ROOT}/db/migrate.py ${ACTION_FLAG} --user ${DB_ADMIN_USER}"
    echo "[dry-run] Would re-verify with: ${PYTHON_BIN} ${REPO_ROOT}/db/migrate.py --status --user ${DB_ADMIN_USER}"
    exit 0
fi

if [[ -z "$DB_ROOT_PASS" || "$DB_ROOT_PASS" == REPLACE_WITH_* ]]; then
    echo "ERROR: Set GATHERSEAT_DB_ROOT_PASSWORD in environment or --env-file." >&2
    exit 2
fi

for cmd in mysql "$PYTHON_BIN" gzip; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: Required command not found: $cmd" >&2
        exit 1
    fi
done

TABLE_COUNT="$(MYSQL_PWD="$DB_ROOT_PASS" mysql -N -B -h "$DB_HOST" -P "$DB_PORT" -u "$DB_ADMIN_USER" \
    -e "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '${DB_NAME}';")"

if [[ "$TABLE_COUNT" == "0" ]]; then
    echo "REFUSED: Database '${DB_NAME}' has 0 tables (looks like a fresh empty database)." >&2
    echo "Use ./deploy/university/scripts/init-fresh-db.sh for fresh initialization." >&2
    exit 2
fi

if [[ "$SKIP_SERVICE_CHECK" -ne 1 ]] && command -v systemctl >/dev/null 2>&1; then
    for svc in gatherseat-web gatherseat-worker; do
        if systemctl is-active --quiet "$svc" 2>/dev/null; then
            echo "REFUSED: Local service '${svc}' is running." >&2
            echo "Stop gatherseat-web and gatherseat-worker on ALL hosts before running DDL upgrades" >&2
            echo "to avoid MySQL 'Waiting for table metadata lock' hangs (or pass --skip-service-check)." >&2
            exit 2
        fi
    done
fi

echo "=== Current migration status ==="
STATUS_OUT="$(
    GATHERSEAT_DB_HOST="$DB_HOST" \
    GATHERSEAT_DB_PORT="$DB_PORT" \
    GATHERSEAT_DB_NAME="$DB_NAME" \
    GATHERSEAT_DB_USER="$DB_ADMIN_USER" \
    GATHERSEAT_DB_ROOT_PASSWORD="$DB_ROOT_PASS" \
        "$PYTHON_BIN" "${REPO_ROOT}/db/migrate.py" --status --user "$DB_ADMIN_USER"
)"
echo "$STATUS_OUT"

if grep -q "PARTIAL" <<<"$STATUS_OUT"; then
    echo "REFUSED: Partial migration detected. Do not run automated upgrade; perform manual recovery from backup." >&2
    exit 2
fi

if [[ "$BASELINE_ONLY" -eq 0 ]] && grep -q "PRESENT IN SCHEMA" <<<"$STATUS_OUT"; then
    echo "REFUSED: Unbaselined migrations exist in schema. Run with --baseline-only first." >&2
    exit 2
fi

if [[ "$BASELINE_ONLY" -eq 0 ]] && ! grep -q "PENDING" <<<"$STATUS_OUT"; then
    echo "No pending migrations to apply. Exiting cleanly."
    exit 0
fi

if [[ "$CONFIRM_UPGRADE" -ne 1 ]]; then
    if [[ ! -t 0 ]]; then
        echo "REFUSED: Non-interactive shell requires --confirm-upgrade before modifying database '${DB_NAME}'." >&2
        exit 2
    fi
    echo "REMINDER: Confirm gatherseat-web and gatherseat-worker are stopped on ALL GatherSeat VMs."
    read -r -p "Type 'UPGRADE ${DB_NAME}' to take a verified backup and run ${ACTION_FLAG}: " ANSWER
    if [[ "$ANSWER" != "UPGRADE ${DB_NAME}" ]]; then
        echo "Aborted by operator." >&2
        exit 1
    fi
fi

echo "=== Creating mandatory pre-upgrade backup ==="
BACKUP_ARGS=()
if [[ -n "$ENV_FILE" ]]; then
    BACKUP_ARGS+=(--env-file "$ENV_FILE")
fi
BACKUP_OUT="$("${SCRIPT_DIR}/backup-db.sh" "${BACKUP_ARGS[@]}")"
echo "$BACKUP_OUT"

BACKUP_FILE="$(awk -F= '/^BACKUP_FILE=/{print $2}' <<<"$BACKUP_OUT" | tail -n 1)"
if [[ -z "$BACKUP_FILE" || ! -s "$BACKUP_FILE" ]]; then
    echo "ERROR: Pre-upgrade backup file missing or empty; aborting before any DB mutation." >&2
    exit 1
fi
gzip -t "$BACKUP_FILE"
if ! gzip -dc "$BACKUP_FILE" | tail -n 20 | grep -q -- "-- Dump completed"; then
    echo "ERROR: Pre-upgrade backup verification failed; aborting before any DB mutation." >&2
    exit 1
fi
echo "Pre-upgrade backup verified: ${BACKUP_FILE}"

echo "=== Executing db/migrate.py ${ACTION_FLAG} ==="
GATHERSEAT_DB_HOST="$DB_HOST" \
GATHERSEAT_DB_PORT="$DB_PORT" \
GATHERSEAT_DB_NAME="$DB_NAME" \
GATHERSEAT_DB_USER="$DB_ADMIN_USER" \
GATHERSEAT_DB_ROOT_PASSWORD="$DB_ROOT_PASS" \
    "$PYTHON_BIN" "${REPO_ROOT}/db/migrate.py" "$ACTION_FLAG" --user "$DB_ADMIN_USER"

echo "=== Post-upgrade migration status ==="
GATHERSEAT_DB_HOST="$DB_HOST" \
GATHERSEAT_DB_PORT="$DB_PORT" \
GATHERSEAT_DB_NAME="$DB_NAME" \
GATHERSEAT_DB_USER="$DB_ADMIN_USER" \
GATHERSEAT_DB_ROOT_PASSWORD="$DB_ROOT_PASS" \
    "$PYTHON_BIN" "${REPO_ROOT}/db/migrate.py" --status --user "$DB_ADMIN_USER"

echo "Upgrade complete. Rollback backup retained at: ${BACKUP_FILE}"
