#!/bin/bash
set -e

# Create replication user
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    CREATE USER ${REPLICATION_USER:-replicator} WITH REPLICATION ENCRYPTED PASSWORD '${REPLICATION_PASSWORD:-replicator123}';
EOSQL

# Allow replication and client connections from Docker network only
echo "host replication ${REPLICATION_USER:-replicator} 172.16.0.0/12 md5" >> "$PGDATA/pg_hba.conf"
echo "host all all 172.16.0.0/12 md5" >> "$PGDATA/pg_hba.conf"

# Create replication slots for each replica
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    SELECT pg_create_physical_replication_slot('replica1_slot');
    SELECT pg_create_physical_replication_slot('replica2_slot');
EOSQL

# Enable pg_stat_statements for query monitoring
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    CREATE EXTENSION IF NOT EXISTS pg_stat_statements;
EOSQL
