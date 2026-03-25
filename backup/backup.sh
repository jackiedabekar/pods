#!/bin/bash
set -euo pipefail

# ============================================================================
# P.O.D.S. Backup Script
# Supports: full backup, WAL archiving, S3/local storage
# Naming format: full_DD-MM-YYYY_HH-MM-SS / wal_DD-MM-YYYY_HH-MM-SS_<walname>
# ============================================================================

# Load environment from /etc/environment (for cron)
if [ -f /etc/environment ]; then
    set -a
    source /etc/environment
    set +a
fi

MASTER_HOST="${MASTER_HOST:-master}"
MASTER_PORT="${MASTER_PORT:-5432}"
PG_USER="${POSTGRES_USER:-postgres}"
PG_DB="${POSTGRES_DB:-appdb}"
REPL_USER="${REPLICATION_USER:-replicator}"
REPL_PASS="${REPLICATION_PASSWORD:-replicator123}"
RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-7}"
COMPRESSION="${BACKUP_COMPRESSION:-gzip}"

BACKUP_DIR="/backup"
FULL_DIR="${BACKUP_DIR}/full"
WAL_DIR="${BACKUP_DIR}/wal"
LOG_DIR="${BACKUP_DIR}/logs"

# S3 settings
S3_BUCKET="${AWS_S3_BUCKET:-}"
S3_PREFIX="${AWS_S3_PREFIX:-pods-backup}"
USE_S3=false
if [ -n "${AWS_ACCESS_KEY_ID:-}" ] && [ -n "${S3_BUCKET}" ]; then
    USE_S3=true
fi

# Timestamp format: DD-MM-YYYY_HH-MM-SS
timestamp() {
    date +"%d-%m-%Y_%H-%M-%S"
}

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

ensure_dirs() {
    mkdir -p "$FULL_DIR" "$WAL_DIR" "$LOG_DIR"
}

# ── Full Backup ──────────────────────────────────────────────────────────────

do_full_backup() {
    ensure_dirs
    local ts
    ts=$(timestamp)
    local backup_name="full_${ts}"
    local backup_path="${FULL_DIR}/${backup_name}"
    local archive_name="${backup_name}.tar.gz"
    local archive_path="${FULL_DIR}/${archive_name}"

    log "Starting full backup: ${backup_name}"
    log "  Master: ${MASTER_HOST}:${MASTER_PORT}"
    log "  Storage: $([ "$USE_S3" = true ] && echo "S3 (s3://${S3_BUCKET}/${S3_PREFIX}/full/)" || echo "Local (${FULL_DIR}/)")"

    # Run pg_basebackup
    PGPASSWORD="$REPL_PASS" pg_basebackup \
        -h "$MASTER_HOST" \
        -p "$MASTER_PORT" \
        -U "$REPL_USER" \
        -D "$backup_path" \
        -Fp -Xs -P \
        --checkpoint=fast \
        --label="$backup_name" \
        2>&1 | while read -r line; do log "  pg_basebackup: $line"; done

    # Compress
    log "Compressing backup..."
    tar -czf "$archive_path" -C "$FULL_DIR" "$backup_name"
    rm -rf "$backup_path"

    local size
    size=$(du -sh "$archive_path" | cut -f1)
    log "Backup compressed: ${archive_name} (${size})"

    # Upload to S3 if configured
    if [ "$USE_S3" = true ]; then
        log "Uploading to S3: s3://${S3_BUCKET}/${S3_PREFIX}/full/${archive_name}"
        aws s3 cp "$archive_path" "s3://${S3_BUCKET}/${S3_PREFIX}/full/${archive_name}" --quiet
        log "S3 upload complete. Removing local copy."
        rm -f "$archive_path"
    fi

    # Write backup metadata
    cat > "${LOG_DIR}/last_backup.json" <<EOF
{
    "type": "full",
    "name": "${backup_name}",
    "file": "${archive_name}",
    "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
    "size": "${size}",
    "storage": "$([ "$USE_S3" = true ] && echo "s3://${S3_BUCKET}/${S3_PREFIX}/full/${archive_name}" || echo "${archive_path}")",
    "master": "${MASTER_HOST}:${MASTER_PORT}"
}
EOF

    log "Full backup complete: ${archive_name}"
}

# ── WAL Archive ──────────────────────────────────────────────────────────────

do_archive_wal() {
    local wal_path="$1"   # %p — path to WAL file (may be relative to PGDATA)
    local wal_name="$2"   # %f — WAL filename

    # Resolve relative paths (PostgreSQL passes %p relative to PGDATA)
    if [[ "$wal_path" != /* ]]; then
        wal_path="${PGDATA:-/var/lib/postgresql/18/docker}/${wal_path}"
    fi

    ensure_dirs
    local ts
    ts=$(timestamp)
    local dest_name="wal_${ts}_${wal_name}"

    if [ "$USE_S3" = true ]; then
        aws s3 cp "$wal_path" "s3://${S3_BUCKET}/${S3_PREFIX}/wal/${dest_name}" --quiet
    else
        cp "$wal_path" "${WAL_DIR}/${dest_name}"
    fi

    log "WAL archived: ${dest_name}"
}

# ── Cleanup (retention) ─────────────────────────────────────────────────────

do_cleanup() {
    log "Cleaning up backups older than ${RETENTION_DAYS} days..."

    if [ "$USE_S3" = true ]; then
        # List and delete old S3 objects
        local cutoff_date
        cutoff_date=$(date -d "-${RETENTION_DAYS} days" +%Y-%m-%d 2>/dev/null || date -v-${RETENTION_DAYS}d +%Y-%m-%d)

        log "  S3: Deleting objects older than ${cutoff_date} from s3://${S3_BUCKET}/${S3_PREFIX}/"
        # List full backups and delete old ones
        aws s3 ls "s3://${S3_BUCKET}/${S3_PREFIX}/full/" 2>/dev/null | while read -r line; do
            local file_date file_name
            file_date=$(echo "$line" | awk '{print $1}')
            file_name=$(echo "$line" | awk '{print $4}')
            if [ -n "$file_name" ] && [[ "$file_date" < "$cutoff_date" ]]; then
                aws s3 rm "s3://${S3_BUCKET}/${S3_PREFIX}/full/${file_name}" --quiet
                log "  Deleted: s3://.../${file_name}"
            fi
        done

        # Clean old WAL files
        aws s3 ls "s3://${S3_BUCKET}/${S3_PREFIX}/wal/" 2>/dev/null | while read -r line; do
            local file_date file_name
            file_date=$(echo "$line" | awk '{print $1}')
            file_name=$(echo "$line" | awk '{print $4}')
            if [ -n "$file_name" ] && [[ "$file_date" < "$cutoff_date" ]]; then
                aws s3 rm "s3://${S3_BUCKET}/${S3_PREFIX}/wal/${file_name}" --quiet
                log "  Deleted: s3://.../${file_name}"
            fi
        done
    else
        # Delete old local backups
        local count
        count=$(find "$FULL_DIR" -name "full_*.tar.gz" -mtime +"$RETENTION_DAYS" 2>/dev/null | wc -l)
        find "$FULL_DIR" -name "full_*.tar.gz" -mtime +"$RETENTION_DAYS" -delete 2>/dev/null || true
        log "  Deleted ${count} old full backups"

        count=$(find "$WAL_DIR" -name "wal_*" -mtime +"$RETENTION_DAYS" 2>/dev/null | wc -l)
        find "$WAL_DIR" -name "wal_*" -mtime +"$RETENTION_DAYS" -delete 2>/dev/null || true
        log "  Deleted ${count} old WAL files"
    fi

    log "Cleanup complete."
}

# ── List Backups ─────────────────────────────────────────────────────────────

do_list() {
    echo ""
    echo "=== Full Backups ==="

    if [ "$USE_S3" = true ]; then
        echo "  Storage: s3://${S3_BUCKET}/${S3_PREFIX}/full/"
        aws s3 ls "s3://${S3_BUCKET}/${S3_PREFIX}/full/" 2>/dev/null | while read -r line; do
            local size name
            size=$(echo "$line" | awk '{print $3}')
            name=$(echo "$line" | awk '{print $4}')
            if [ -n "$name" ]; then
                printf "  %-45s %s\n" "$name" "$(numfmt --to=iec-i --suffix=B "$size" 2>/dev/null || echo "${size} bytes")"
            fi
        done
    else
        echo "  Storage: ${FULL_DIR}/"
        if ls "$FULL_DIR"/full_*.tar.gz 1>/dev/null 2>&1; then
            for f in "$FULL_DIR"/full_*.tar.gz; do
                local name size
                name=$(basename "$f")
                size=$(du -sh "$f" | cut -f1)
                printf "  %-45s %s\n" "$name" "$size"
            done
        else
            echo "  (no backups found)"
        fi
    fi

    echo ""
    echo "=== WAL Archive ==="

    if [ "$USE_S3" = true ]; then
        local wal_count
        wal_count=$(aws s3 ls "s3://${S3_BUCKET}/${S3_PREFIX}/wal/" 2>/dev/null | wc -l)
        echo "  ${wal_count} WAL files archived to S3"
    else
        local wal_count
        wal_count=$(find "$WAL_DIR" -name "wal_*" 2>/dev/null | wc -l)
        echo "  ${wal_count} WAL files in ${WAL_DIR}/"
    fi

    echo ""
    if [ -f "${LOG_DIR}/last_backup.json" ]; then
        echo "=== Last Backup ==="
        cat "${LOG_DIR}/last_backup.json"
        echo ""
    fi
}

# ── Main ─────────────────────────────────────────────────────────────────────

case "${1:-help}" in
    full)
        do_full_backup
        do_cleanup
        ;;
    archive-wal)
        do_archive_wal "${2:-}" "${3:-}"
        ;;
    cleanup)
        do_cleanup
        ;;
    list)
        do_list
        ;;
    help|*)
        echo "P.O.D.S. Backup Script"
        echo ""
        echo "Usage: backup.sh <command>"
        echo ""
        echo "Commands:"
        echo "  full          Run a full backup (pg_basebackup + compress)"
        echo "  archive-wal   Archive a WAL file (called by PostgreSQL)"
        echo "  cleanup       Remove backups older than BACKUP_RETENTION_DAYS"
        echo "  list          List all backups"
        echo ""
        ;;
esac
