# Dynamic Replica Scaling

The `pods.sh` script lets you add or remove read replicas on a running cluster without editing any configuration files manually.

## Commands

### `./pods.sh add [name]`

Adds a new read replica to the cluster.

```bash
./pods.sh add              # Auto-names: replica3, replica4, ...
./pods.sh add replica5     # Adds a specific replica
```

**What happens behind the scenes:**

```
Step 1: Create replication slot on master
        └─ psql: SELECT pg_create_physical_replication_slot('replica3_slot')

Step 2: Create data directory
        └─ mkdir -p data/replica3/

Step 3: Generate docker-compose.override.yml
        └─ Adds replica3 service definition

Step 4: Add PgBouncer read pool
        └─ Adds "appdb_replica3 = host=replica3 ..." to pgbouncer.ini
        └─ Sends HUP signal to reload PgBouncer

Step 5: Start container
        └─ docker compose up -d replica3
        └─ Container runs replica-init.sh → pg_basebackup → starts streaming

Step 6: Wait for confirmation
        └─ Polls pg_replication_slots until the slot is active
```

**Port assignment:** Dynamic replicas get ports starting at `5435` — each new replica gets the next available port (5435, 5436, 5437, ...).

**Output:**

```
Auto-assigned name: replica3
Adding replica3...
  Creating replication slot replica3_slot... done
  Creating data directory data/replica3/... done
  Updating compose override... done
  Adding PgBouncer read pool appdb_replica3... done
  Starting replica3 container... done
  Reloading PgBouncer... PgBouncer reloaded
  Waiting for replica3 to start streaming... streaming

replica3 added successfully!
  Host port:     5435
  Direct:        psql -h localhost -p 5435 -U postgres -d appdb
  PgBouncer:     psql -h localhost -p 6432 -U postgres -d appdb_replica3
  Slot:          replica3_slot
```

### `./pods.sh remove <name>`

Removes a dynamically added replica.

```bash
./pods.sh remove replica3
```

**What happens:**

```
Step 1: Stop and remove container
        └─ docker compose stop replica3 && docker compose rm -f replica3

Step 2: Drop replication slot on master
        └─ psql: SELECT pg_drop_replication_slot('replica3_slot')

Step 3: Update docker-compose.override.yml
        └─ Removes replica3 service (deletes file if no dynamic replicas remain)

Step 4: Remove PgBouncer pool and reload
        └─ Removes "appdb_replica3" line from pgbouncer.ini
        └─ Sends HUP signal to reload
```

**Data preservation:** The data directory `data/replica3/` is intentionally **NOT** deleted. To clean it up:

```bash
docker run --rm -v ./data:/data alpine rm -rf /data/replica3
```

**Protection:** Base replicas (replica1, replica2) defined in `docker-compose.yml` cannot be removed with this script. Only dynamically added replicas can be removed.

### `./pods.sh list`

Shows all replicas with their port, running status, type, and streaming state.

```bash
./pods.sh list
```

```
  NAME         PORT   STATUS     TYPE       SLOT            STREAMING
  ----         ----   ------     ----       ----            ---------
  replica1     5433   running    base       replica1_slot   yes
  replica2     5434   running    base       replica2_slot   yes
  replica3     5435   running    dynamic    replica3_slot   yes

  Total replicas: 3 (3 streaming)
```

| Column | Meaning |
|--------|---------|
| `NAME` | Replica service name |
| `PORT` | Host port mapped to the replica |
| `STATUS` | `running` or `stopped` (based on Docker container state) |
| `TYPE` | `base` (in docker-compose.yml) or `dynamic` (in override) |
| `SLOT` | Replication slot name on the master |
| `STREAMING` | Whether the slot is actively streaming WAL |

### `./pods.sh status`

Shows detailed cluster health including PostgreSQL version, io_method, replication lag, and slot retention.

```bash
./pods.sh status
```

```
  Cluster Status

  Master:     PostgreSQL 18.3 (Debian 18.3-1.pgdg13+1) | io_method: io_uring

  Replication:
     Client    | State     | Replay Lag | Write Lag
    -----------+-----------+------------+----------
     172.18.0.3 | streaming | 0 bytes    | 0 bytes
     172.18.0.4 | streaming | 0 bytes    | 0 bytes

  Replication Slots:
     Slot           | Active | Retained WAL
    ----------------+--------+-------------
     replica1_slot  | t      | 0 bytes
     replica2_slot  | t      | 0 bytes
```

## How It Works: docker-compose.override.yml

Docker Compose automatically merges `docker-compose.yml` and `docker-compose.override.yml` when both exist. The `pods.sh` script uses this to keep dynamic replicas separate from the base stack.

**Base stack** (`docker-compose.yml`) — version-controlled, contains:
- master, replica1, replica2, pgbouncer, health-api

**Override** (`docker-compose.override.yml`) — auto-generated, contains:
- replica3, replica4, replica5, ...

Example generated override:

```yaml
services:
  replica3:
    image: postgres:${PG_VERSION:-18}
    container_name: pg_replica3
    restart: unless-stopped
    security_opt:
      - seccomp:unconfined
    environment:
      PGUSER: ${REPLICATION_USER}
      PGPASSWORD: ${REPLICATION_PASSWORD}
      REPLICATION_SLOT: replica3_slot
    ports:
      - "5435:5432"
    volumes:
      - ./data/replica3:/var/lib/postgresql
      - ./scripts/replica-init.sh:/replica-init.sh
    entrypoint: /replica-init.sh
    command: ["postgres", "-c", "hot_standby=on", "-c", "io_method=io_uring"]
    depends_on:
      master:
        condition: service_healthy
    networks:
      - pg_network
```

Each dynamic replica:
- Uses the same `replica-init.sh` script as base replicas
- Gets its own replication slot on the master
- Gets its own PgBouncer read pool (`appdb_replicaN`)
- Gets its own data directory (`data/replicaN/`)
- Runs with `io_uring` and `seccomp:unconfined` matching the base config
- Is immediately discoverable by the health API (no restart needed)

## PgBouncer Integration

When a replica is added, the script inserts a new pool line into `config/pgbouncer/pgbouncer.ini`:

```ini
appdb_replica3 = host=replica3 port=5432 dbname=appdb
```

It then sends a `HUP` signal to PgBouncer to reload the config without dropping existing connections:

```bash
docker exec pg_bouncer kill -HUP 1
```

When a replica is removed, the pool line is deleted and PgBouncer is reloaded.

**Connecting to a dynamic replica via PgBouncer:**

```bash
psql -h localhost -p 6432 -U postgres -d appdb_replica3
```

## Capacity Limits

The base configuration supports up to **10 replicas** (set by `max_wal_senders` and `max_replication_slots` in `docker-compose.yml`). To increase:

```yaml
# In docker-compose.yml, master command section:
-c max_wal_senders=20
-c max_replication_slots=20
```

After changing, restart the master:

```bash
docker compose up -d master
```

## Naming Rules

- Replica names must follow the `replicaN` pattern (e.g., `replica3`, `replica10`)
- Numbers don't need to be sequential — you can have replica3, replica7, replica12
- Base replicas (replica1, replica2) are protected and cannot be removed via the script
- The `add` command auto-assigns the lowest available number when no name is given

## Example: Scaling for Peak Load

```bash
# Scale up before peak hours
./pods.sh add    # replica3
./pods.sh add    # replica4
./pods.sh add    # replica5

# Verify all are streaming
./pods.sh list

# Scale down after peak
./pods.sh remove replica5
./pods.sh remove replica4
./pods.sh remove replica3

# Clean up data directories
docker run --rm -v ./data:/data alpine sh -c \
  "rm -rf /data/replica3 /data/replica4 /data/replica5"
```
