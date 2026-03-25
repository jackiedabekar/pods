# Streaming Replication

This project uses PostgreSQL's **native physical streaming replication**. The master continuously streams WAL (Write-Ahead Log) records to replicas, which replay them to stay in sync.

## How It Works

```
Master                          Replica
┌──────────┐                    ┌──────────┐
│  Client  │                    │  Client  │
│  writes  │                    │  reads   │
│    ↓     │                    │    ↑     │
│  Tables  │                    │  Tables  │
│    ↓     │    WAL Stream      │    ↑     │
│   WAL    │ ──────────────────→│   WAL    │
│  Writer  │  (continuous)      │  Replay  │
└──────────┘                    └──────────┘
```

1. Client writes data to the master
2. Master writes changes to WAL (Write-Ahead Log) before applying to tables
3. WAL sender process streams these records to connected replicas
4. Replica's WAL receiver accepts the stream and writes to local WAL
5. Replica's recovery process replays WAL records, applying changes to local tables
6. Clients can read the replayed data from replicas

This is **asynchronous replication** by default — the master does not wait for replicas to confirm receipt before committing transactions. This means there can be a small lag (typically milliseconds) between a write on the master and its visibility on replicas.

## Why Not Patroni?

Patroni provides **automatic failover with leader election** using a distributed consensus store (etcd, ZooKeeper, or Consul). It is valuable when:
- You need automatic promotion of a replica to master if the master fails
- You have a dynamic topology where the primary can change

This project uses a **fixed topology** — the master is always the master, replicas are always replicas. If the master goes down, manual intervention is required. For this use case, native streaming replication is simpler, has fewer dependencies, and is easier to reason about.

## Replica Configuration in Docker Compose

```yaml
replica1:
  image: postgres:${PG_VERSION:-16}
  container_name: pg_replica1
  restart: unless-stopped
  environment:
    PGUSER: ${REPLICATION_USER}
    PGPASSWORD: ${REPLICATION_PASSWORD}
    REPLICATION_SLOT: replica1_slot
  ports:
    - "5433:5432"
  volumes:
    - ./data/replica1:/var/lib/postgresql/data
    - ./scripts/replica-init.sh:/replica-init.sh
  entrypoint: /replica-init.sh
  command: ["postgres", "-c", "hot_standby=on"]
  depends_on:
    master:
      condition: service_healthy
```

### Parameter Breakdown

| Parameter | Value | Meaning |
|-----------|-------|---------|
| `PGUSER` | `replicator` | The replication user created by the master's init script |
| `PGPASSWORD` | `replicator123` | Password for the replication user |
| `REPLICATION_SLOT` | `replica1_slot` / `replica2_slot` | Named replication slot on the master assigned to this replica |
| `entrypoint` | `/replica-init.sh` | Overrides the default PostgreSQL entrypoint to run our custom init script first |
| `command` | `postgres -c hot_standby=on` | Passed as arguments to the init script, which eventually starts postgres with hot_standby enabled |
| `depends_on` | `master: service_healthy` | Waits for the master's health check to pass before starting |

### Ports

| Replica | Host Port | Container Port |
|---------|-----------|----------------|
| replica1 | 5433 | 5432 |
| replica2 | 5434 | 5432 |

## Replica Init Script (`scripts/replica-init.sh`)

The script handles first-boot initialization and subsequent restarts.

### Step 1: Configuration

```bash
MASTER_HOST="master"       # Docker service name (resolved via Docker DNS)
MASTER_PORT=5432           # Internal port (not the host-mapped port)
REPL_USER="${PGUSER:-replicator}"
REPL_PASS="${PGPASSWORD:-replicator123}"
PGDATA="/var/lib/postgresql/data"
SLOT_NAME="${REPLICATION_SLOT:?REPLICATION_SLOT env var is required}"
```

- `MASTER_HOST="master"` uses the Docker Compose service name, which Docker's internal DNS resolves to the master container's IP
- `REPLICATION_SLOT` is required — the script exits with an error if it's not set

### Step 2: First-Boot Detection

```bash
if [ ! -s "$PGDATA/PG_VERSION" ]; then
```

- Checks if the `PG_VERSION` file exists and is non-empty
- If missing, this is a fresh replica that needs a base backup from the master

### Step 3: Wait for Master

```bash
until PGPASSWORD="$REPL_PASS" pg_isready -h "$MASTER_HOST" -p "$MASTER_PORT" -U "$REPL_USER"; do
    echo "Waiting for master to be ready..."
    sleep 2
done
sleep 3
```

- Polls the master until it accepts connections
- Extra 3-second wait ensures the master's init script has finished creating the replication user and slots

### Step 4: Base Backup

```bash
PGPASSWORD="$REPL_PASS" pg_basebackup \
    -h "$MASTER_HOST" \
    -p "$MASTER_PORT" \
    -U "$REPL_USER" \
    -D "$PGDATA" \
    -Fp -Xs -P -R \
    -S "$SLOT_NAME"
```

`pg_basebackup` creates a full copy of the master's data directory:

| Flag | Meaning |
|------|---------|
| `-Fp` | Output format: plain (a direct file copy, not a tar archive) |
| `-Xs` | WAL method: stream. Streams WAL in parallel with the backup to ensure consistency |
| `-P` | Progress reporting: shows percentage complete |
| `-R` | Creates `standby.signal` and writes connection info to `postgresql.auto.conf`, configuring this instance as a replica |
| `-S "$SLOT_NAME"` | Use the named replication slot to stream WAL during backup |

### Step 5: Configure Replication

```bash
touch "$PGDATA/standby.signal"

cat >> "$PGDATA/postgresql.auto.conf" <<EOF
primary_conninfo = 'host=${MASTER_HOST} port=${MASTER_PORT} user=${REPL_USER} password=${REPL_PASS}'
primary_slot_name = '${SLOT_NAME}'
EOF
```

- `standby.signal` tells PostgreSQL to start in standby (replica) mode
- `primary_conninfo` tells the replica how to connect to the master for WAL streaming
- `primary_slot_name` ensures the replica uses its dedicated replication slot

### Step 6: Start PostgreSQL

```bash
chown -R postgres:postgres "$PGDATA"
chmod 700 "$PGDATA"
exec gosu postgres "$@"
```

- Fixes ownership (the script runs as root, but PostgreSQL must run as the `postgres` user)
- `chmod 700` is required by PostgreSQL — it refuses to start if the data directory is world-readable
- `gosu postgres "$@"` drops privileges and executes the `command` from docker-compose (`postgres -c hot_standby=on`)

### On Subsequent Restarts

When the data directory already exists (contains `PG_VERSION`), the script skips the base backup entirely and jumps straight to starting PostgreSQL. The replica reconnects to the master's WAL stream using the configuration in `postgresql.auto.conf` and catches up from where it left off.

## Replication Slots

Each replica has a dedicated **physical replication slot** on the master:

| Slot Name | Used By |
|-----------|---------|
| `replica1_slot` | replica1 |
| `replica2_slot` | replica2 |

**Why slots matter:**
- Without slots, the master might delete WAL segments before a replica has consumed them (e.g., if a replica is offline for maintenance)
- Slots tell the master "do not recycle WAL until this consumer has confirmed receipt"
- Trade-off: if a replica goes offline permanently, its slot will cause WAL to accumulate indefinitely on the master, consuming disk space. Monitor with:

```sql
SELECT slot_name, active, pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_wal
FROM pg_replication_slots;
```

## Verifying Replication

```bash
# Check replication status from master
docker exec pg_master psql -U postgres -d appdb \
  -c "SELECT client_addr, state, sent_lsn, write_lsn, replay_lsn FROM pg_stat_replication;"

# Check replication lag
docker exec pg_master psql -U postgres -d appdb \
  -c "SELECT client_addr,
      pg_size_pretty(pg_wal_lsn_diff(sent_lsn, replay_lsn)) AS replay_lag
      FROM pg_stat_replication;"

# Confirm replica is in recovery mode
docker exec pg_replica1 psql -U postgres -d appdb -c "SELECT pg_is_in_recovery();"
# Should return: t (true)
```
