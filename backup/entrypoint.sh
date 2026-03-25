#!/bin/bash
set -e

SCHEDULE="${BACKUP_SCHEDULE:-0 2 * * *}"

# Ensure backup directories exist and are writable by postgres user (UID 999)
mkdir -p /backup/full /backup/wal /backup/logs
chmod 777 /backup /backup/full /backup/wal /backup/logs

echo "P.O.D.S. Backup Service starting..."
echo "  Schedule: ${SCHEDULE}"
echo "  Storage:  $([ -n "$AWS_ACCESS_KEY_ID" ] && echo "S3 (${AWS_S3_BUCKET}/${AWS_S3_PREFIX})" || echo "Local (/backup)")"
echo ""

# Export all env vars for cron (cron runs in a clean environment)
# Quote values to handle spaces (e.g., BACKUP_SCHEDULE)
printenv | grep -vE '^(HOME|PWD|SHLVL|_)=' | while IFS='=' read -r key value; do
    echo "${key}=\"${value}\""
done > /etc/environment

# Create cron job
echo "${SCHEDULE} root /usr/local/bin/backup.sh full >> /var/log/backup.log 2>&1" > /etc/cron.d/backup
chmod 0644 /etc/cron.d/backup
crontab /etc/cron.d/backup

# Create log file
touch /var/log/backup.log

echo "Cron scheduled. Waiting for first run at: ${SCHEDULE}"
echo "Run 'docker exec pg_backup backup.sh full' for immediate backup."
echo ""

# Run cron in foreground and tail the log
cron && tail -f /var/log/backup.log
