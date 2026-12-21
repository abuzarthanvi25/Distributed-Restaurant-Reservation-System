#!/usr/bin/env bash
# Fresh GatherSeat database initialization script (Ubuntu 24.04).
#
# SAFETY GUARANTEES:
#   * Refuses to run if the target database already contains any tables (use upgrade-db.sh instead).
#   * Requires explicit operator approval (`--confirm-init` or interactive confirmation).
#   * Loads schema, stored procedures, default sample data, outbox triggers, and baseline
#     schema_migrations (001-008) in the exact order verified in compose.yaml.
#   * Verifies migration status via db/migrate.py --status.
#
# Usage:
#   ./deploy/university/scripts/init-fresh-db.sh --env-file /etc/gatherseat/db-admin.env [--with-demo-seed] [--dry-run]

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

ENV_FILE=""
WITH_DEMO_SEED=0
CONFIRM_INIT=0
DRY_RUN=0

usage() {
    cat <<'EOF'
Usage: init-fresh-db.sh [OPTIONS]

Initialize a brand-new, EMPTY GatherSeat database. Refuses if tables already exist.

Options:
  --env-file PATH     Load GATHERSEAT_DB_* variables from PATH (chmod 600 env file)
  --with-demo-seed    Also load non-destructive 6-restaurant demo catalogue (db/seed_demo_restaurants.sql)
  --confirm-init      Explicit operator confirmation (required in non-interactive runs)
  --dry-run           Show planned initialization steps without modifying MySQL
  -h, --help          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --env-file) ENV_FILE="${2:-}"; shift 2 ;;
        --with-demo-seed) WITH_DEMO_SEED=1; shift ;;
        --confirm-init) CONFIRM_INIT=1; shift ;;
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
DB_APP_USER="${GATHERSEAT_DB_USER:-gatherseat}"
DB_APP_PASS="${GATHERSEAT_DB_PASSWORD:-}"
PYTHON_BIN="${GATHERSEAT_PYTHON:-python3}"

INIT_FILES=(
    "${REPO_ROOT}/db/gatherseat_schema.sql"
    "${REPO_ROOT}/db/booking_commands.sql"
    "${REPO_ROOT}/db/sample_data.sql"
    "${REPO_ROOT}/db/migrations/005_group_outbox.sql"
    "${REPO_ROOT}/db/migrations/007_floor_plan.sql"
    "${REPO_ROOT}/db/migrations/008_table_choice.sql"
    "${REPO_ROOT}/db/record_baseline_migrations.sql"
)
if [[ "$WITH_DEMO_SEED" -eq 1 ]]; then
    INIT_FILES+=("${REPO_ROOT}/db/seed_demo_restaurants.sql")
fi

for f in "${INIT_FILES[@]}"; do
    if [[ ! -r "$f" ]]; then
        echo "ERROR: Required SQL file missing or unreadable: $f" >&2
        exit 1
    fi
done

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] Target MySQL: ${DB_ADMIN_USER}@${DB_HOST}:${DB_PORT}/${DB_NAME}"
    echo "[dry-run] Would verify database '${DB_NAME}' has 0 existing tables (refuses if non-empty)."
    echo "[dry-run] Would require explicit operator confirmation (--confirm-init or interactive prompt)."
    echo "[dry-run] Would apply SQL files in order:"
    for f in "${INIT_FILES[@]}"; do
        echo "  - ${f}"
    done
    echo "[dry-run] Would run: ${PYTHON_BIN} ${REPO_ROOT}/db/migrate.py --status"
    exit 0
fi

if [[ -z "$DB_ROOT_PASS" || "$DB_ROOT_PASS" == REPLACE_WITH_* ]]; then
    echo "ERROR: Set GATHERSEAT_DB_ROOT_PASSWORD in environment or --env-file." >&2
    exit 2
fi

for cmd in mysql "$PYTHON_BIN"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: Required command not found: $cmd" >&2
        exit 1
    fi
done

# Ensure database exists, then check that it is completely empty (0 tables).
MYSQL_PWD="$DB_ROOT_PASS" mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_ADMIN_USER" \
    -e "CREATE DATABASE IF NOT EXISTS \`${DB_NAME}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;"

TABLE_COUNT="$(MYSQL_PWD="$DB_ROOT_PASS" mysql -N -B -h "$DB_HOST" -P "$DB_PORT" -u "$DB_ADMIN_USER" \
    -e "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '${DB_NAME}';")"

if [[ "$TABLE_COUNT" != "0" ]]; then
    echo "REFUSED: Database '${DB_NAME}' already contains ${TABLE_COUNT} table(s)." >&2
    echo "This script is strictly for FRESH empty databases. For an existing database, use:" >&2
    echo "  ./deploy/university/scripts/upgrade-db.sh --env-file <env-file>" >&2
    exit 2
fi

if [[ "$CONFIRM_INIT" -ne 1 ]]; then
    if [[ ! -t 0 ]]; then
        echo "REFUSED: Non-interactive shell requires --confirm-init for fresh database initialization." >&2
        exit 2
    fi
    echo "About to initialize EMPTY database '${DB_NAME}' on ${DB_HOST}:${DB_PORT}."
    read -r -p "Type 'INIT ${DB_NAME}' to proceed: " ANSWER
    if [[ "$ANSWER" != "INIT ${DB_NAME}" ]]; then
        echo "Aborted by operator." >&2
        exit 1
    fi
fi

for f in "${INIT_FILES[@]}"; do
    echo "Loading $(basename "$f")..."
    MYSQL_PWD="$DB_ROOT_PASS" mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_ADMIN_USER" "$DB_NAME" < "$f"
done

echo "Verifying migration status..."
STATUS_USER="$DB_ADMIN_USER"
if [[ -n "$DB_APP_PASS" && "$DB_APP_PASS" != REPLACE_WITH_* ]]; then
    STATUS_USER="$DB_APP_USER"
fi

GATHERSEAT_DB_HOST="$DB_HOST" \
GATHERSEAT_DB_PORT="$DB_PORT" \
GATHERSEAT_DB_NAME="$DB_NAME" \
GATHERSEAT_DB_USER="$STATUS_USER" \
GATHERSEAT_DB_PASSWORD="$DB_APP_PASS" \
GATHERSEAT_DB_ROOT_PASSWORD="$DB_ROOT_PASS" \
    "$PYTHON_BIN" "${REPO_ROOT}/db/migrate.py" --status --user "$STATUS_USER"

echo "Fresh database initialization complete for '${DB_NAME}'."
