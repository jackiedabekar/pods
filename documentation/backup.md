# Backup & Restore

P.O.D.S. includes an automated backup system with scheduled full backups, continuous WAL archiving, and flexible storage (local or S3).

## Architecture

```
Master ──archive_command──> backup.sh archive-wal ──> /backup/wal/ (or S3)
                                  │
                cron (BACKUP_SCHEDULE)
                                  │
                          backup.sh full ──> pg_basebackup ──> /backup/full/ (or S3)
```

- **Full backups**: `pg_basebackup` snapshots compressed as `.tar.gz`
- **WAL archiving**: Continuous archiving via PostgreSQL's `archive_command`
- **Storage**: Auto-detects S3 when `AWS_ACCESS_KEY_ID` and `AWS_S3_BUCKET` are set; otherwise stores locally in a Docker volume

## Configuration

All backup settings are in `.env`:

| Variable | Default | Description |
|----------|---------|-------------|
| `BACKUP_SCHEDULE` | `0 2 * * *` | Cron schedule for full backups (default: 2 AM daily) |
| `BACKUP_RETENTION_DAYS` | `7` | Days to keep old backups before cleanup |
| `BACKUP_COMPRESSION` | `gzip` | Compression format |

### S3 Storage (Optional)

Uncomment and set these in `.env` to enable S3 storage:

| Variable | Description |
|----------|-------------|
| `AWS_ACCESS_KEY_ID` | AWS access key |
| `AWS_SECRET_ACCESS_KEY` | AWS secret key |
| `AWS_DEFAULT_REGION` | AWS region (default: `us-east-1`) |
| `AWS_S3_BUCKET` | S3 bucket name |
| `AWS_S3_PREFIX` | S3 key prefix (default: `pods-backup`) |

When S3 is configured, backups are uploaded to `s3://<bucket>/<prefix>/full/` and `s3://<bucket>/<prefix>/wal/`. Local copies are removed after upload.

## Naming Format

- **Full backups**: `full_DD-MM-YYYY_HH-MM-SS.tar.gz`
- **WAL files**: `wal_DD-MM-YYYY_HH-MM-SS_<wal_filename>`

Example: `full_25-03-2026_14-30-00.tar.gz`

## Usage

### Via pods.sh

```bash
# Run immediate full backup
./pods.sh backup

# List all backups
./pods.sh backup-list

# Restore a backup
./pods.sh restore full_25-03-2026_14-30-00.tar.gz
```

### Direct Container Commands

```bash
# Immediate full backup
docker exec pg_backup backup.sh full

# List backups
docker exec pg_backup backup.sh list

# Manual cleanup
docker exec pg_backup backup.sh cleanup

# Restore
docker exec pg_backup restore.sh full_25-03-2026_14-30-00.tar.gz /restore
```

## How It Works

### Full Backup

1. `pg_basebackup` connects to master using the replication user
2. Creates a physical backup in `/backup/full/<backup_name>/`
3. Compresses to `.tar.gz`
4. Uploads to S3 (if configured) and removes local copy
5. Writes metadata to `/backup/logs/last_backup.json`
6. Runs retention cleanup

### WAL Archiving

PostgreSQL's `archive_command` calls `backup.sh archive-wal %p %f` for every completed WAL segment. This copies/uploads the WAL file with a timestamped name, enabling point-in-time recovery.

### Retention Cleanup

After each full backup, files older than `BACKUP_RETENTION_DAYS` are removed (both full backups and WAL files). For S3, this uses the S3 object date; for local, it uses file modification time.

### Restore Process

The `./pods.sh restore` command:

1. Stops all replicas and the master
2. Downloads and extracts the backup
3. Replaces master's data directory
4. Starts master and waits for it to be ready
5. Starts replicas (they re-sync automatically)

## Backup Container

The backup container (`pg_backup`) runs as a sidecar:

- Based on `postgres:18` (includes `pg_basebackup`)
- Installs `cron` and `awscli`
- Shares the `backup_data` volume with the master for WAL archiving
- Cron runs the scheduled backup; logs to `/var/log/backup.log`

## Shared Volume

The `backup_data` Docker volume is shared between master and the backup container:

- **Master** mounts it at `/backup` (for `archive_command` to write WAL files)
- **Backup container** mounts it at `/backup` (for `pg_basebackup` output and WAL storage)
