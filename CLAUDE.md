## Project Overview

P.O.D.S. (Postgres Orchestrated Docker Stack) — A high-availability PostgreSQL 18 cluster using native streaming replication, PgBouncer connection pooling, and full observability (Prometheus + Grafana).

## Architecture

**Topology:** 1 Master (write) + 2 base replicas (read) + N dynamic replicas, all using physical replication with dedicated WAL slots.

```
Client → PgBouncer (port 6432, transaction mode)
           ├── appdb_write / appdb  → Master (port 5440)
           ├── appdb_read1          → Replica1 (port 5433)
           └── appdb_read2          → Replica2 (port 5434)

Master  ──WAL streaming──→  Replica1, Replica2, ReplicaN (via replication slots)
```

**Docker Compose pattern:** `docker-compose.yml` defines the base stack (master, replica1, replica2, pgbouncer, health-api, backup, exporters, prometheus, grafana, cadvisor). Dynamic replicas (replica3+) are managed via auto-generated `docker-compose.override.yml`.

**Key design choices:**
- Native physical replication (no Patroni) — fixed primary topology, no leader election
- `io_uring` async I/O enabled on all PostgreSQL instances
- Bind-mount volumes under `./data/` for portability
- Health API auto-discovers replicas from `pg_replication_slots` (no manual config)

## Commands

```bash
# Start the full stack
docker compose up -d

# Replica scaling (main management script)
./pods.sh add              # Add next replica (auto-named replica3, replica4, ...)
./pods.sh add replica5     # Add a specific replica
./pods.sh remove replica3  # Remove a dynamic replica
./pods.sh list             # List all replicas with status
./pods.sh status           # Detailed cluster health (replication lag, WAL, slots)

# Backups
./pods.sh backup           # Immediate full backup
./pods.sh backup-list      # List available backups
./pods.sh restore <name>   # Restore a backup to master (stops cluster)

# Database management
./pods.sh create-db <dbname> <user> <password>  # Create DB with isolated user

# Logs
docker compose logs -f master
docker compose logs -f replica1
```

## Key Files

| Path | Role |
|------|------|
| `pods.sh` | Central management script: scaling, backup, restore, DB creation |
| `scripts/master-init.sh` | Master bootstrap: creates replication user, slots, pg_hba rules |
| `scripts/replica-init.sh` | Replica bootstrap: pg_basebackup, standby.signal config |
| `backup/backup.sh` | Full backup (pg_basebackup), WAL archiving, retention, S3 support |
| `health-api/main.py` | FastAPI health endpoints with auto-discovery from replication slots |
| `config/pgbouncer/pgbouncer.ini` | Pool definitions and connection settings |
| `config/pgbouncer/userlist.txt` | PgBouncer auth file (plaintext user/password pairs) |
| `config/prometheus/prometheus.yml` | Static scrape targets + file-based service discovery |
| `config/prometheus/pg_targets.json` | Auto-generated dynamic replica exporter targets |
| `.env` | All credentials, ports, backup schedule, Grafana login, S3 config |

## How pods.sh Scaling Works

When `pods.sh add` runs, it:
1. Creates a physical replication slot on master
2. Creates `data/<name>/` directory
3. Writes/updates `docker-compose.override.yml` with the new replica service
4. Adds a PgBouncer read pool in `pgbouncer.ini`
5. Adds a postgres_exporter sidecar to the override file
6. Updates `config/prometheus/pg_targets.json` for Prometheus file SD
7. Starts the replica + exporter containers
8. Reloads PgBouncer and Prometheus

`pods.sh remove` reverses all of these steps. Base replicas (replica1, replica2) cannot be removed via the script.

## Config Interdependencies

When adding a new service or replica, these files must stay in sync:
- `docker-compose.override.yml` — service definition
- `config/pgbouncer/pgbouncer.ini` — database pool entry
- `config/pgbouncer/userlist.txt` — user credentials (if new user)
- `config/prometheus/pg_targets.json` — exporter target
- Master's `pg_replication_slots` — physical slot must exist

## Ports

| Service | Port |
|---------|------|
| Master | 5440 |
| Replica1 | 5433 |
| Replica2 | 5434 |
| Dynamic replicas | 5435+ |
| PgBouncer | 6432 |
| Health API | 8080 |
| Prometheus | 9090 |
| Grafana | 3000 |
| cAdvisor | 8081 |
