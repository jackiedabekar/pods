# Operations

## Starting and Stopping

```bash
# Start all services (detached)
docker compose up -d

# Start and follow logs
docker compose up

# Stop all services (data is preserved)
docker compose down

# Stop and remove volumes (data is preserved in ./data/ since we use bind mounts)
docker compose down -v
```

## Viewing Logs

```bash
# All services
docker compose logs -f

# Specific service
docker compose logs -f master
docker compose logs -f replica1
docker compose logs -f replica2
docker compose logs -f pgbouncer

# Last 50 lines with timestamps
docker compose logs -tf --tail=50
```

## Monitoring Replication

### Check Replication Status

```bash
docker exec pg_master psql -U postgres -d appdb \
  -c "SELECT client_addr, state, sent_lsn, write_lsn, replay_lsn
      FROM pg_stat_replication;"
```

Expected output — both replicas should show `streaming` state:

```
 client_addr |   state   | sent_lsn  | write_lsn | replay_lsn
-------------+-----------+-----------+-----------+------------
 172.18.0.3  | streaming | 0/403BAF0 | 0/403BAF0 | 0/403BAF0
 172.18.0.4  | streaming | 0/403BAF0 | 0/403BAF0 | 0/403BAF0
```

### Check Replication Lag

```bash
docker exec pg_master psql -U postgres -d appdb \
  -c "SELECT client_addr,
      pg_size_pretty(pg_wal_lsn_diff(sent_lsn, replay_lsn)) AS replay_lag
      FROM pg_stat_replication;"
```

### Check Replication Slot Health

```bash
docker exec pg_master psql -U postgres -d appdb \
  -c "SELECT slot_name, active,
      pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS retained_wal
      FROM pg_replication_slots;"
```

If `retained_wal` grows large for an inactive slot, the replica is down and WAL is accumulating.

### Confirm a Node is a Replica

```bash
docker exec pg_replica1 psql -U postgres -d appdb -c "SELECT pg_is_in_recovery();"
# Returns: t (true = replica), f (false = primary)
```

## Data Management

### Data Location

All PostgreSQL data is stored in bind-mounted directories:

```
data/
├── master/      # Master's PGDATA
├── replica1/    # Replica 1's PGDATA
└── replica2/    # Replica 2's PGDATA
```

### Full Reset (Wipe All Data)

When you need to start fresh:

```bash
# Stop all containers
docker compose down

# Remove data (may need elevated permissions since PostgreSQL writes as uid 999)
docker run --rm -v ./data:/data alpine sh -c "rm -rf /data/master/* /data/replica1/* /data/replica2/*"

# Start fresh
docker compose up -d
```

### Reset a Single Replica

If a replica gets corrupted or falls too far behind:

```bash
# Stop the replica
docker compose stop replica1

# Clear its data
docker run --rm -v ./data:/data alpine sh -c "rm -rf /data/replica1/*"

# Restart — it will automatically run pg_basebackup from master
docker compose start replica1
```

## Troubleshooting

### Replica Keeps Restarting

**Symptom:** `docker compose ps` shows replica restarting in a loop.

**Common causes:**
1. **Replication slot not found** — check that the slot names in `REPLICATION_SLOT` env var match the slots created in `master-init.sh`
2. **Master not ready** — the replica might be starting before the master's init script finishes. The 3-second sleep in `replica-init.sh` handles this, but on slow systems, increase it
3. **Permission issues** — the data directory must be owned by `postgres:postgres` with mode `700`

**Debug:**
```bash
docker compose logs replica1
```

### PgBouncer Can't Connect

**Symptom:** `ERROR: could not open auth_file`

**Fix:** Ensure the volume mount path matches the `auth_file` path in `pgbouncer.ini`. Both should point to `/etc/pgbouncer/userlist.txt`.

### Replica Says "database does not exist"

**Symptom:** Master logs show `FATAL: database "replicator" does not exist`

**Cause:** `pg_isready` uses `PGUSER` as the database name by default. This is harmless — the readiness check still works. The actual replication connection uses the correct parameters.

### WAL Accumulation

**Symptom:** Master disk usage grows continuously.

**Cause:** An inactive replication slot prevents WAL cleanup.

**Fix:**
```bash
# Check which slots are inactive
docker exec pg_master psql -U postgres -d appdb \
  -c "SELECT slot_name, active FROM pg_replication_slots;"

# Drop an inactive slot (if the replica is permanently removed)
docker exec pg_master psql -U postgres -d appdb \
  -c "SELECT pg_drop_replication_slot('replica1_slot');"
```

## Testing Replication

Quick test to verify writes on master appear on replicas:

```bash
# Write on master
docker exec pg_master psql -U postgres -d appdb \
  -c "CREATE TABLE IF NOT EXISTS test(id serial, msg text);
      INSERT INTO test(msg) VALUES ('hello from master');"

# Read from replica1
docker exec pg_replica1 psql -U postgres -d appdb \
  -c "SELECT * FROM test;"

# Read from replica2
docker exec pg_replica2 psql -U postgres -d appdb \
  -c "SELECT * FROM test;"

# Verify replica is read-only (this should fail)
docker exec pg_replica1 psql -U postgres -d appdb \
  -c "INSERT INTO test(msg) VALUES ('should fail');"
# Expected: ERROR: cannot execute INSERT in a read-only transaction
```
