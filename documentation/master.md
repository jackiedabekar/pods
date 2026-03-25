# Master Node

The master node is the single read-write PostgreSQL instance. All writes go through this node, and it streams WAL (Write-Ahead Log) data to the replicas.

## Docker Compose Configuration

```yaml
master:
  image: postgres:${PG_VERSION:-16}
  container_name: pg_master
  restart: unless-stopped
  environment:
    POSTGRES_USER: ${POSTGRES_USER}
    POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
    POSTGRES_DB: ${POSTGRES_DB}
  ports:
    - "5440:5432"
  volumes:
    - ./data/master:/var/lib/postgresql/data
    - ./scripts/master-init.sh:/docker-entrypoint-initdb.d/init.sh
  command: >
    postgres
      -c wal_level=replica
      -c max_wal_senders=4
      -c wal_keep_size=256MB
      -c hot_standby=on
      -c max_replication_slots=4
      -c listen_addresses='*'
  healthcheck:
    test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER}"]
    interval: 5s
    timeout: 5s
    retries: 10
```

### Parameter Breakdown

| Parameter | Value | Meaning |
|-----------|-------|---------|
| `image` | `postgres:16` | Official PostgreSQL 16 Docker image |
| `container_name` | `pg_master` | Fixed container name for easy reference |
| `restart` | `unless-stopped` | Auto-restart on crash; stays stopped if manually stopped |
| `ports: "5440:5432"` | Host 5440 → Container 5432 | Exposes master on port 5440 (avoids conflict with local PostgreSQL on 5432) |

### Volumes

| Mount | Purpose |
|-------|---------|
| `./data/master:/var/lib/postgresql/data` | Persists all PostgreSQL data (tables, indexes, WAL) to the host filesystem at `data/master/` |
| `./scripts/master-init.sh:/docker-entrypoint-initdb.d/init.sh` | Runs the init script on **first boot only** (when the data directory is empty). PostgreSQL's entrypoint executes all scripts in `/docker-entrypoint-initdb.d/` during initialization |

### PostgreSQL Command-Line Parameters

These are passed via the `command` directive and override `postgresql.conf` defaults:

| Flag | Value | Purpose |
|------|-------|---------|
| `wal_level` | `replica` | Sets WAL detail level to support streaming replication. Other options are `minimal` (no replication) and `logical` (for logical replication). `replica` is the minimum required for physical streaming replication |
| `max_wal_senders` | `4` | Maximum number of concurrent WAL sender processes. Each replica uses one sender. Set to 4 to allow 2 replicas + headroom for `pg_basebackup` operations |
| `wal_keep_size` | `256MB` | Minimum WAL data retained in `pg_wal/`. Prevents WAL segments from being recycled before replicas consume them. If a replica falls behind more than this, it must re-sync via `pg_basebackup` |
| `hot_standby` | `on` | Allows read queries on standby servers. Without this, replicas would reject all connections during recovery |
| `max_replication_slots` | `4` | Maximum number of replication slots. Each replica uses a dedicated slot to ensure its WAL data is retained. Set to 4 for 2 replicas + headroom |
| `listen_addresses` | `*` | Accept connections on all network interfaces (required for Docker networking) |

### Health Check

```yaml
healthcheck:
  test: ["CMD-SHELL", "pg_isready -U ${POSTGRES_USER}"]
  interval: 5s
  timeout: 5s
  retries: 10
```

- `pg_isready` is a PostgreSQL utility that checks if the server is accepting connections
- Checks every **5 seconds**, allows **5 seconds** per check, retries up to **10 times**
- Replicas and PgBouncer use `depends_on: master: condition: service_healthy` — they wait for the master to pass this health check before starting

## Init Script (`scripts/master-init.sh`)

This script runs **only on first boot** (when `data/master/` is empty). It sets up the replication infrastructure.

```bash
#!/bin/bash
set -e

# 1. Create the replication user
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    CREATE USER ${REPLICATION_USER:-replicator}
      WITH REPLICATION
      ENCRYPTED PASSWORD '${REPLICATION_PASSWORD:-replicator123}';
EOSQL
```

- Creates a dedicated user with the `REPLICATION` privilege
- This user can only connect for replication, not regular queries (unless explicitly granted)
- Password is encrypted in `pg_authid`

```bash
# 2. Allow replication connections from any Docker container
echo "host replication ${REPLICATION_USER:-replicator} 0.0.0.0/0 md5" >> "$PGDATA/pg_hba.conf"
echo "host all all 0.0.0.0/0 md5" >> "$PGDATA/pg_hba.conf"
```

- Appends rules to `pg_hba.conf` (PostgreSQL's host-based authentication file)
- First line: allows the replication user to connect for replication from any IP using MD5 password auth
- Second line: allows any user to connect to any database from any IP using MD5 auth
- `0.0.0.0/0` is safe here because Docker's network isolation limits access to the `pg_network` bridge

```bash
# 3. Create physical replication slots
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    SELECT pg_create_physical_replication_slot('replica1_slot');
    SELECT pg_create_physical_replication_slot('replica2_slot');
EOSQL
```

- **Replication slots** guarantee that the master retains WAL segments until each replica has consumed them
- Without slots, if a replica goes offline, the master might recycle WAL segments the replica still needs, forcing a full re-sync
- Each replica gets a named slot: `replica1_slot`, `replica2_slot`
- Slots are persistent — they survive master restarts
