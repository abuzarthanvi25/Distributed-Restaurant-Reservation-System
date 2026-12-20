#!/usr/bin/env bash
# Safe, verified MySQL backup script for GatherSeat (Ubuntu 24.04).
#
# Creates a consistent gzipped SQL dump including stored procedures, triggers, and events,
# verifies archive integrity (`gzip -t` + mysqldump completion footer), and rotates old backups
# so small university VM disks (~3.4 GB free) do not fill up.
#
# Usage:
#   ./deploy/university/scripts/backup-db.sh --env-file /etc/gatherseat/db-admin.env [--dry-run]

set -euo pipefail

ENV_FILE=""
OUTPUT_PATH=""
KEEP_OVERRIDE=""
DRY_RUN=0
MIN_FREE_MB=256

usage() {
    cat <<'EOF'
Usage: backup-db.sh [OPTIONS]

Options:
  --env-file PATH   Load GATHERSEAT_DB_* variables from PATH (chmod 600 env file)
  --output PATH     Explicit output .sql.gz file path (default: <BACKUP_DIR>/<db>_<timestamp>.sql.gz)
  --keep N          Number of recent backups to retain in BACKUP_DIR (default: 3)
  --dry-run         Print planned commands and checks without touching disk or MySQL
  -h, --help        Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --env-file) ENV_FILE="${2:-}"; shift 2 ;;
        --output) OUTPUT_PATH="${2:-}"; shift 2 ;;
        --keep) KEEP_OVERRIDE="${2:-}"; shift 2 ;;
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
DB_USER="${GATHERSEAT_DB_ADMIN_USER:-root}"
DB_PASS="${GATHERSEAT_DB_ROOT_PASSWORD:-}"
BACKUP_DIR="${GATHERSEAT_BACKUP_DIR:-/var/backups/gatherseat}"
BACKUP_KEEP="${KEEP_OVERRIDE:-${GATHERSEAT_BACKUP_KEEP:-3}}"

if [[ -z "$DB_PASS" || "$DB_PASS" == REPLACE_WITH_* ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
        echo "[dry-run] NOTE: GATHERSEAT_DB_ROOT_PASSWORD is unset or placeholder (required for real run)."
    else
        echo "ERROR: Set GATHERSEAT_DB_ROOT_PASSWORD in environment or --env-file (not placeholder)." >&2
        exit 2
    fi
fi

if ! [[ "$BACKUP_KEEP" =~ ^[1-9][0-9]*$ ]]; then
    echo "ERROR: --keep must be a positive integer, got: $BACKUP_KEEP" >&2
    exit 2
fi

TIMESTAMP="$(date -u +%Y%m%d_%H%M%S)"
if [[ -z "$OUTPUT_PATH" ]]; then
    OUTPUT_PATH="${BACKUP_DIR}/${DB_NAME}_${TIMESTAMP}.sql.gz"
fi
TARGET_DIR="$(dirname "$OUTPUT_PATH")"

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[dry-run] Would ensure directory exists: ${TARGET_DIR} (mode 700)"
    echo "[dry-run] Would check >= ${MIN_FREE_MB} MB free disk space on ${TARGET_DIR}"
    echo "[dry-run] Would run mysqldump -h ${DB_HOST} -P ${DB_PORT} -u ${DB_USER} --single-transaction --routines --triggers --events --hex-blob --set-gtid-purged=OFF ${DB_NAME} | gzip -c > ${OUTPUT_PATH}"
    echo "[dry-run] Would verify gzip integrity (gzip -t) and mysqldump completion footer"
    echo "[dry-run] Would retain newest ${BACKUP_KEEP} backups matching ${TARGET_DIR}/${DB_NAME}_*.sql.gz"
    echo "BACKUP_FILE=${OUTPUT_PATH}"
    exit 0
fi

for cmd in mysqldump gzip df; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: Required command not found: $cmd" >&2
        exit 1
    fi
done

mkdir -p -m 700 "$TARGET_DIR"

FREE_MB="$(df -Pm "$TARGET_DIR" | awk 'NR==2 {print $4}')"
if [[ -n "$FREE_MB" && "$FREE_MB" -lt "$MIN_FREE_MB" ]]; then
    echo "ERROR: Insufficient free disk space in ${TARGET_DIR}: ${FREE_MB} MB free (< ${MIN_FREE_MB} MB required)." >&2
    exit 1
fi

TMP_FILE="${OUTPUT_PATH}.tmp.$$"
trap 'rm -f "$TMP_FILE"' EXIT

echo "Backing up MySQL database '${DB_NAME}' (${DB_HOST}:${DB_PORT}) -> ${OUTPUT_PATH}..."
MYSQL_PWD="$DB_PASS" mysqldump \
    -h "$DB_HOST" \
    -P "$DB_PORT" \
    -u "$DB_USER" \
    --single-transaction \
    --routines \
    --triggers \
    --events \
    --hex-blob \
    --set-gtid-purged=OFF \
    "$DB_NAME" | gzip -c > "$TMP_FILE"

if [[ ! -s "$TMP_FILE" ]]; then
    echo "ERROR: Backup archive is empty: $TMP_FILE" >&2
    exit 1
fi

gzip -t "$TMP_FILE"

if ! gzip -dc "$TMP_FILE" | tail -n 20 | grep -q -- "-- Dump completed"; then
    echo "ERROR: Backup verification failed (missing mysqldump completion footer)." >&2
    exit 1
fi

chmod 600 "$TMP_FILE"
mv "$TMP_FILE" "$OUTPUT_PATH"
trap - EXIT

SIZE_BYTES="$(wc -c < "$OUTPUT_PATH" | tr -d ' ')"
echo "Verified backup: ${OUTPUT_PATH} (${SIZE_BYTES} bytes, gzip OK, dump footer OK)."

# Rotate old timestamped backups in TARGET_DIR to protect small disks
mapfile -t EXISTING < <(ls -1t "${TARGET_DIR}/${DB_NAME}_"*.sql.gz 2>/dev/null || true)
if [[ "${#EXISTING[@]}" -gt "$BACKUP_KEEP" ]]; then
    for old in "${EXISTING[@]:$BACKUP_KEEP}"; do
        echo "Pruning old backup: ${old}"
        rm -f "$old"
    done
fi

echo "BACKUP_FILE=${OUTPUT_PATH}"
