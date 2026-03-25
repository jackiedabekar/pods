#!/bin/bash
set -e

MASTER_HOST="master"
MASTER_PORT=5432
REPL_USER="${PGUSER:-replicator}"
REPL_PASS="${PGPASSWORD:-replicator123}"

# PG 18+ uses pg_ctlcluster-style path: /var/lib/postgresql/data/<major>/main
PG_MAJOR=$(postgres --version | grep -oP '\d+' | head -1)
PGDATA="/var/lib/postgresql/data/${PG_MAJOR}/main"

# Slot name must be passed via REPLICATION_SLOT env var
SLOT_NAME="${REPLICATION_SLOT:?REPLICATION_SLOT env var is required}"

# If data directory is empty or missing PG_VERSION, do a base backup
if [ ! -s "$PGDATA/PG_VERSION" ]; then
    echo "Replica: No data found. Running pg_basebackup from master..."

    # Wait for master to accept replication connections
    until PGPASSWORD="$REPL_PASS" pg_isready -h "$MASTER_HOST" -p "$MASTER_PORT" -U "$REPL_USER"; do
        echo "Waiting for master to be ready..."
        sleep 2
    done

    # Small extra wait for replication user to be created
    sleep 3

    # Ensure target directory exists and is clean
    mkdir -p "$PGDATA"
    rm -rf "$PGDATA"/*

    PGPASSWORD="$REPL_PASS" pg_basebackup \
        -h "$MASTER_HOST" \
        -p "$MASTER_PORT" \
        -U "$REPL_USER" \
        -D "$PGDATA" \
        -Fp -Xs -P -R \
        -S "$SLOT_NAME"

    # Ensure standby signal exists
    touch "$PGDATA/standby.signal"

    # Configure replication in postgresql.auto.conf
    cat >> "$PGDATA/postgresql.auto.conf" <<EOF
primary_conninfo = 'host=${MASTER_HOST} port=${MASTER_PORT} user=${REPL_USER} password=${REPL_PASS}'
primary_slot_name = '${SLOT_NAME}'
EOF

    echo "Replica: Base backup complete. Starting as standby."
fi

# Ensure correct ownership
chown -R postgres:postgres /var/lib/postgresql
chmod 700 "$PGDATA"

# Start postgres as the postgres user
exec gosu postgres "$@"
