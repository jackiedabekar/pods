#!/bin/bash
set -euo pipefail

# ============================================================================
# P.O.D.S. Restore Script
# Restores a full backup to a target directory
# ============================================================================

if [ -f /etc/environment ]; then
    set -a
    source /etc/environment
    set +a
fi

BACKUP_DIR="/backup"
FULL_DIR="${BACKUP_DIR}/full"

S3_BUCKET="${AWS_S3_BUCKET:-}"
S3_PREFIX="${AWS_S3_PREFIX:-pods-backup}"
USE_S3=false
if [ -n "${AWS_ACCESS_KEY_ID:-}" ] && [ -n "${S3_BUCKET}" ]; then
    USE_S3=true
fi

BACKUP_NAME="${1:-}"
RESTORE_DIR="${2:-/restore}"

if [ -z "$BACKUP_NAME" ]; then
    echo "Usage: restore.sh <backup_name> [restore_dir]"
    echo ""
    echo "Example:"
    echo "  restore.sh full_25-03-2026_14-30-00.tar.gz /restore"
    echo ""
    echo "Available backups:"
    if [ "$USE_S3" = true ]; then
        aws s3 ls "s3://${S3_BUCKET}/${S3_PREFIX}/full/" 2>/dev/null | awk '{print "  " $4}'
    else
        ls "$FULL_DIR"/full_*.tar.gz 2>/dev/null | xargs -I{} basename {} | sed 's/^/  /'
    fi
    exit 1
fi

echo "Restoring backup: ${BACKUP_NAME}"
echo "  Target: ${RESTORE_DIR}"

mkdir -p "$RESTORE_DIR"

if [ "$USE_S3" = true ]; then
    echo "  Downloading from S3..."
    aws s3 cp "s3://${S3_BUCKET}/${S3_PREFIX}/full/${BACKUP_NAME}" "/tmp/${BACKUP_NAME}" --quiet
    tar -xzf "/tmp/${BACKUP_NAME}" -C "$RESTORE_DIR"
    rm -f "/tmp/${BACKUP_NAME}"
else
    tar -xzf "${FULL_DIR}/${BACKUP_NAME}" -C "$RESTORE_DIR"
fi

echo "Restore complete: ${RESTORE_DIR}"
echo ""
echo "To use this restore:"
echo "  1. Stop the master: docker compose stop master"
echo "  2. Replace data:    rm -rf data/master/* && cp -r ${RESTORE_DIR}/* data/master/"
echo "  3. Start master:    docker compose start master"
