#!/bin/bash
set -euo pipefail

# ============================================================================
# P.O.D.S. — Postgres Orchestrated Docker Stack
# Replica scaling management script
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Load environment
if [ -f .env ]; then
    set -a
    source .env
    set +a
fi

PG_VERSION="${PG_VERSION:-18}"
POSTGRES_USER="${POSTGRES_USER:-postgres}"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-postgres123}"
POSTGRES_DB="${POSTGRES_DB:-appdb}"
REPLICATION_USER="${REPLICATION_USER:-replicator}"
REPLICATION_PASSWORD="${REPLICATION_PASSWORD:-replicator123}"
OVERRIDE_FILE="docker-compose.override.yml"
PGBOUNCER_INI="config/pgbouncer/pgbouncer.ini"
PROMETHEUS_TARGETS="config/prometheus/pg_targets.json"

# Base port for dynamic replicas (replica3 = 5435, replica4 = 5436, ...)
BASE_PORT=5435

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

print_header() {
    echo -e "${CYAN}"
    echo "  ____   ___  ____  ____  "
    echo " |  _ \\ / _ \\|  _ \\/ ___| "
    echo " | |_) | | | | | | \\___ \\ "
    echo " |  __/| |_| | |_| |___) |"
    echo " |_|    \\___/|____/|____/ "
    echo -e "${NC}"
    echo " Postgres Orchestrated Docker Stack"
    echo " -----------------------------------"
}

# ── Helper: get the next available host port ──────────────────────────────────

get_next_port() {
    local port=$BASE_PORT
    # Check ports used by existing dynamic replicas in override file
    if [ -f "$OVERRIDE_FILE" ]; then
        while grep -q "\"$port:5432\"" "$OVERRIDE_FILE" 2>/dev/null; do
            port=$((port + 1))
        done
    fi
    # Also check base compose for conflicts
    while grep -q "\"$port:5432\"" docker-compose.yml 2>/dev/null; do
        port=$((port + 1))
    done
    echo "$port"
}

# ── Helper: get port assigned to a replica ────────────────────────────────────

get_replica_port() {
    local name="$1"
    # Check base compose first
    local port
    port=$(grep -A 20 "^  ${name}:" docker-compose.yml 2>/dev/null | grep -oP '"\K\d+(?=:5432")' | head -1)
    if [ -n "$port" ]; then
        echo "$port"
        return
    fi
    # Check override
    if [ -f "$OVERRIDE_FILE" ]; then
        port=$(grep -A 20 "^  ${name}:" "$OVERRIDE_FILE" 2>/dev/null | grep -oP '"\K\d+(?=:5432")' | head -1)
        if [ -n "$port" ]; then
            echo "$port"
            return
        fi
    fi
    echo "?"
}

# ── Helper: check if replica is defined in base compose ───────────────────────

is_base_replica() {
    grep -q "^  ${1}:" docker-compose.yml 2>/dev/null
}

# ── Generate/update override file ────────────────────────────────────────────

generate_override() {
    local tmp_services=""

    # Collect all dynamic replicas from override (parse replica names)
    if [ -f "$OVERRIDE_FILE" ]; then
        local replicas
        replicas=$(grep -oP '^\s{2}(\w+):' "$OVERRIDE_FILE" | sed 's/://;s/^ *//' | grep -v '^services$' || true)
        for name in $replicas; do
            local port slot_name
            port=$(get_replica_port "$name")
            slot_name="${name}_slot"
            tmp_services+="
  ${name}:
    image: postgres:\${PG_VERSION:-18}
    container_name: pg_${name}
    restart: unless-stopped
    security_opt:
      - seccomp=config/seccomp-postgres.json
    environment:
      PGUSER: \${REPLICATION_USER}
      PGPASSWORD: \${REPLICATION_PASSWORD}
      REPLICATION_SLOT: ${slot_name}
    ports:
      - \"127.0.0.1:${port}:5432\"
    volumes:
      - ./data/${name}:/var/lib/postgresql
      - ./scripts/replica-init.sh:/replica-init.sh
    entrypoint: /replica-init.sh
    command: [\"postgres\", \"-c\", \"hot_standby=on\", \"-c\", \"io_method=io_uring\"]
    depends_on:
      master:
        condition: service_healthy
    networks:
      - pg_network"
        done
    fi

    echo "$tmp_services"
}

write_override_with_replica() {
    local name="$1"
    local port="$2"
    local slot_name="${name}_slot"

    # Read existing dynamic replicas
    local existing_replicas=""
    if [ -f "$OVERRIDE_FILE" ]; then
        existing_replicas=$(grep -oP '^\s{2}(\w+):' "$OVERRIDE_FILE" | sed 's/://;s/^ *//' || true)
    fi

    # Start building file
    local content="services:"

    # Re-add existing replicas
    for existing in $existing_replicas; do
        local existing_port
        existing_port=$(get_replica_port "$existing")
        local existing_slot="${existing}_slot"
        content+="
  ${existing}:
    image: postgres:\${PG_VERSION:-18}
    container_name: pg_${existing}
    restart: unless-stopped
    security_opt:
      - seccomp=config/seccomp-postgres.json
    environment:
      PGUSER: \${REPLICATION_USER}
      PGPASSWORD: \${REPLICATION_PASSWORD}
      REPLICATION_SLOT: ${existing_slot}
    ports:
      - \"127.0.0.1:${existing_port}:5432\"
    volumes:
      - ./data/${existing}:/var/lib/postgresql
      - ./scripts/replica-init.sh:/replica-init.sh
    entrypoint: /replica-init.sh
    command: [\"postgres\", \"-c\", \"hot_standby=on\", \"-c\", \"io_method=io_uring\"]
    depends_on:
      master:
        condition: service_healthy
    networks:
      - pg_network"
    done

    # Add the new replica
    content+="
  ${name}:
    image: postgres:\${PG_VERSION:-18}
    container_name: pg_${name}
    restart: unless-stopped
    security_opt:
      - seccomp=config/seccomp-postgres.json
    environment:
      PGUSER: \${REPLICATION_USER}
      PGPASSWORD: \${REPLICATION_PASSWORD}
      REPLICATION_SLOT: ${slot_name}
    ports:
      - \"127.0.0.1:${port}:5432\"
    volumes:
      - ./data/${name}:/var/lib/postgresql
      - ./scripts/replica-init.sh:/replica-init.sh
    entrypoint: /replica-init.sh
    command: [\"postgres\", \"-c\", \"hot_standby=on\", \"-c\", \"io_method=io_uring\"]
    depends_on:
      master:
        condition: service_healthy
    networks:
      - pg_network"

    echo "$content" > "$OVERRIDE_FILE"
}

remove_from_override() {
    local name="$1"

    if [ ! -f "$OVERRIDE_FILE" ]; then
        return
    fi

    # Get all replicas except the one being removed
    local remaining
    remaining=$(grep -oP '^\s{2}(\w+):' "$OVERRIDE_FILE" | sed 's/://;s/^ *//' | grep -v "^${name}$" || true)

    if [ -z "$remaining" ]; then
        rm -f "$OVERRIDE_FILE"
        return
    fi

    # Rebuild override with remaining replicas only
    local content="services:"
    for r in $remaining; do
        local r_port r_slot
        r_port=$(get_replica_port "$r")
        r_slot="${r}_slot"
        content+="
  ${r}:
    image: postgres:\${PG_VERSION:-18}
    container_name: pg_${r}
    restart: unless-stopped
    security_opt:
      - seccomp=config/seccomp-postgres.json
    environment:
      PGUSER: \${REPLICATION_USER}
      PGPASSWORD: \${REPLICATION_PASSWORD}
      REPLICATION_SLOT: ${r_slot}
    ports:
      - \"127.0.0.1:${r_port}:5432\"
    volumes:
      - ./data/${r}:/var/lib/postgresql
      - ./scripts/replica-init.sh:/replica-init.sh
    entrypoint: /replica-init.sh
    command: [\"postgres\", \"-c\", \"hot_standby=on\", \"-c\", \"io_method=io_uring\"]
    depends_on:
      master:
        condition: service_healthy
    networks:
      - pg_network"
    done

    echo "$content" > "$OVERRIDE_FILE"
}

# ── PgBouncer config management ──────────────────────────────────────────────

add_pgbouncer_pool() {
    local name="$1"
    local pool_line="appdb_${name} = host=${name} port=5432 dbname=${POSTGRES_DB}"

    # Check if pool already exists
    if grep -q "appdb_${name}" "$PGBOUNCER_INI" 2>/dev/null; then
        return
    fi

    # Add pool after the last read pool line
    sed -i "/^; Default/i ${pool_line}" "$PGBOUNCER_INI"
}

remove_pgbouncer_pool() {
    local name="$1"
    sed -i "/^appdb_${name} /d" "$PGBOUNCER_INI"
}

reload_pgbouncer() {
    if docker ps --format '{{.Names}}' | grep -q pg_bouncer; then
        docker exec pg_bouncer kill -HUP 1 2>/dev/null || true
        echo -e "${GREEN}PgBouncer reloaded${NC}"
    fi
}

# ── Monitoring: Prometheus targets + exporter management ─────────────────────

update_prometheus_targets() {
    # Rebuild pg_targets.json from all dynamic replicas
    local targets="["
    local first=true

    if [ -f "$OVERRIDE_FILE" ]; then
        for name in $(grep -oP '^\s{2}(replica\d+):' "$OVERRIDE_FILE" | sed 's/://;s/^ *//' || true); do
            if [ "$first" = true ]; then
                first=false
            else
                targets+=","
            fi
            targets+="
  {
    \"targets\": [\"pg-exporter-${name}:9187\"],
    \"labels\": {
      \"instance\": \"${name}\",
      \"role\": \"replica\"
    }
  }"
        done
    fi

    targets+="
]"
    echo "$targets" > "$PROMETHEUS_TARGETS"
}

add_exporter_to_override() {
    local name="$1"
    local exporter_name="pg-exporter-${name}"
    local dsn="postgresql://\${POSTGRES_USER:-postgres}:\${POSTGRES_PASSWORD:-postgres123}@${name}:5432/\${POSTGRES_DB:-appdb}?sslmode=disable"

    # Append exporter service to override file
    cat >> "$OVERRIDE_FILE" <<EOF

  ${exporter_name}:
    image: prometheuscommunity/postgres-exporter:latest
    container_name: pg_exporter_${name}
    restart: unless-stopped
    environment:
      DATA_SOURCE_NAME: "${dsn}"
    depends_on:
      master:
        condition: service_healthy
    networks:
      - pg_network
EOF
}

remove_exporter_from_override() {
    local name="$1"
    local exporter_name="pg-exporter-${name}"

    if [ ! -f "$OVERRIDE_FILE" ]; then
        return
    fi

    # Remove the exporter service block from override
    # Match from "  pg-exporter-NAME:" to the next service or end of file
    sed -i "/^  ${exporter_name}:/,/^  [a-z]/{/^  ${exporter_name}:/d;/^  [a-z]/!d}" "$OVERRIDE_FILE" 2>/dev/null || true
    # Clean up any trailing empty lines
    sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$OVERRIDE_FILE" 2>/dev/null || true
}

reload_prometheus() {
    if docker ps --format '{{.Names}}' | grep -q pg_prometheus; then
        # Prometheus reloads config on SIGHUP when --web.enable-lifecycle is set
        docker exec pg_prometheus kill -HUP 1 2>/dev/null || \
            curl -s -X POST http://localhost:${PROMETHEUS_PORT:-9090}/-/reload 2>/dev/null || true
        echo -e "${GREEN}Prometheus reloaded${NC}"
    fi
}

# ── Commands ─────────────────────────────────────────────────────────────────

cmd_add() {
    local name="${1:-}"

    if [ -z "$name" ]; then
        # Auto-generate name: find next available replicaN
        local n=3
        while true; do
            name="replica${n}"
            # Check if it exists in base compose or override
            if ! is_base_replica "$name" && ! ([ -f "$OVERRIDE_FILE" ] && grep -q "^  ${name}:" "$OVERRIDE_FILE"); then
                break
            fi
            n=$((n + 1))
        done
        echo -e "${YELLOW}Auto-assigned name: ${name}${NC}"
    fi

    # Validate name format
    if ! [[ "$name" =~ ^replica[0-9]+$ ]]; then
        echo -e "${RED}Error: Name must match 'replicaN' format (e.g., replica3, replica4)${NC}"
        exit 1
    fi

    # Check if already exists
    if is_base_replica "$name"; then
        echo -e "${RED}Error: ${name} is defined in docker-compose.yml (base replica)${NC}"
        exit 1
    fi
    if [ -f "$OVERRIDE_FILE" ] && grep -q "^  ${name}:" "$OVERRIDE_FILE"; then
        echo -e "${RED}Error: ${name} already exists in override${NC}"
        exit 1
    fi

    local slot_name="${name}_slot"
    local port
    port=$(get_next_port)

    echo -e "${CYAN}Adding ${name}...${NC}"

    # 1. Create replication slot on master
    echo -n "  Creating replication slot ${slot_name}... "
    docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
        -c "SELECT pg_create_physical_replication_slot('${slot_name}');" > /dev/null 2>&1
    echo -e "${GREEN}done${NC}"

    # 2. Create data directory
    echo -n "  Creating data directory data/${name}/... "
    mkdir -p "data/${name}"
    echo -e "${GREEN}done${NC}"

    # 3. Update docker-compose.override.yml
    echo -n "  Updating compose override... "
    write_override_with_replica "$name" "$port"
    echo -e "${GREEN}done${NC}"

    # 4. Add PgBouncer pool
    echo -n "  Adding PgBouncer read pool appdb_${name}... "
    add_pgbouncer_pool "$name"
    echo -e "${GREEN}done${NC}"

    # 5. Add postgres_exporter for this replica
    echo -n "  Adding postgres_exporter for ${name}... "
    add_exporter_to_override "$name"
    echo -e "${GREEN}done${NC}"

    # 6. Update Prometheus targets
    echo -n "  Updating Prometheus targets... "
    update_prometheus_targets
    echo -e "${GREEN}done${NC}"

    # 7. Start the replica + exporter
    echo -n "  Starting ${name} container... "
    docker compose up -d "$name" "pg-exporter-${name}" > /dev/null 2>&1
    echo -e "${GREEN}done${NC}"

    # 8. Reload PgBouncer and Prometheus
    echo -n "  Reloading PgBouncer... "
    reload_pgbouncer
    echo -n "  Reloading Prometheus... "
    reload_prometheus

    # 9. Wait for replica to be ready
    echo -n "  Waiting for ${name} to start streaming... "
    local attempts=0
    while [ $attempts -lt 30 ]; do
        if docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc \
            "SELECT 1 FROM pg_stat_replication WHERE application_name = 'walreceiver'" 2>/dev/null | grep -q 1; then
            # Check if the specific slot is active
            if docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc \
                "SELECT active FROM pg_replication_slots WHERE slot_name = '${slot_name}'" 2>/dev/null | grep -q t; then
                break
            fi
        fi
        sleep 2
        attempts=$((attempts + 1))
    done

    if [ $attempts -lt 30 ]; then
        echo -e "${GREEN}streaming${NC}"
    else
        echo -e "${YELLOW}still initializing (check logs with: docker compose logs ${name})${NC}"
    fi

    echo ""
    echo -e "${GREEN}${name} added successfully!${NC}"
    echo -e "  Host port:     ${port}"
    echo -e "  Direct:        psql -h localhost -p ${port} -U ${POSTGRES_USER} -d ${POSTGRES_DB}"
    echo -e "  PgBouncer:     psql -h localhost -p 6432 -U ${POSTGRES_USER} -d appdb_${name}"
    echo -e "  Slot:          ${slot_name}"
}

cmd_remove() {
    local name="${1:-}"

    if [ -z "$name" ]; then
        echo -e "${RED}Usage: $0 remove <replica_name>${NC}"
        echo "  Example: $0 remove replica3"
        exit 1
    fi

    # Prevent removing base replicas
    if is_base_replica "$name"; then
        echo -e "${RED}Error: ${name} is a base replica defined in docker-compose.yml${NC}"
        echo "  Only dynamically added replicas can be removed with this script."
        exit 1
    fi

    if [ ! -f "$OVERRIDE_FILE" ] || ! grep -q "^  ${name}:" "$OVERRIDE_FILE"; then
        echo -e "${RED}Error: ${name} not found in dynamic replicas${NC}"
        exit 1
    fi

    local slot_name="${name}_slot"

    echo -e "${CYAN}Removing ${name}...${NC}"

    # 1. Stop the container and its exporter
    echo -n "  Stopping ${name} and exporter... "
    docker compose stop "$name" "pg-exporter-${name}" > /dev/null 2>&1 || true
    docker compose rm -f "$name" "pg-exporter-${name}" > /dev/null 2>&1 || true
    echo -e "${GREEN}done${NC}"

    # 2. Drop replication slot
    echo -n "  Dropping replication slot ${slot_name}... "
    docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
        -c "SELECT pg_drop_replication_slot('${slot_name}');" > /dev/null 2>&1 || true
    echo -e "${GREEN}done${NC}"

    # 3. Remove from override
    echo -n "  Updating compose override... "
    remove_from_override "$name"
    echo -e "${GREEN}done${NC}"

    # 4. Remove PgBouncer pool
    echo -n "  Removing PgBouncer pool... "
    remove_pgbouncer_pool "$name"
    reload_pgbouncer

    # 5. Update Prometheus targets
    echo -n "  Updating Prometheus targets... "
    update_prometheus_targets
    reload_prometheus

    # 6. Clean data (optional prompt)
    echo ""
    echo -e "${YELLOW}  Data directory data/${name}/ was NOT deleted.${NC}"
    echo "  To remove it:  docker run --rm -v ./data:/data alpine rm -rf /data/${name}"

    echo ""
    echo -e "${GREEN}${name} removed successfully!${NC}"
}

cmd_list() {
    echo ""
    printf "  %-12s %-6s %-10s %-10s %-15s %s\n" "NAME" "PORT" "STATUS" "TYPE" "SLOT" "STREAMING"
    printf "  %-12s %-6s %-10s %-10s %-15s %s\n" "----" "----" "------" "----" "----" "---------"

    # Gather slot status from master
    local slot_info
    slot_info=$(docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc \
        "SELECT slot_name || '|' || active FROM pg_replication_slots" 2>/dev/null || echo "")

    # List base replicas
    for name in $(grep -oP '^\s{2}(replica\d+):' docker-compose.yml | sed 's/://;s/^ *//' || true); do
        local port status slot_active streaming type
        port=$(get_replica_port "$name")
        type="base"
        slot_name="${name}_slot"

        if docker ps --format '{{.Names}}' | grep -q "pg_${name}"; then
            status="${GREEN}running${NC}"
        else
            status="${RED}stopped${NC}"
        fi

        streaming="no"
        if echo "$slot_info" | grep -q "${slot_name}|t"; then
            streaming="${GREEN}yes${NC}"
        fi

        printf "  %-12s %-6s $(echo -e "%-10s") %-10s %-15s $(echo -e "%s")\n" \
            "$name" "$port" "$status" "$type" "$slot_name" "$streaming"
    done

    # List dynamic replicas
    if [ -f "$OVERRIDE_FILE" ]; then
        for name in $(grep -oP '^\s{2}(replica\d+):' "$OVERRIDE_FILE" | sed 's/://;s/^ *//' || true); do
            local port status slot_active streaming type
            port=$(get_replica_port "$name")
            type="dynamic"
            slot_name="${name}_slot"

            if docker ps --format '{{.Names}}' | grep -q "pg_${name}"; then
                status="${GREEN}running${NC}"
            else
                status="${RED}stopped${NC}"
            fi

            streaming="no"
            if echo "$slot_info" | grep -q "${slot_name}|t"; then
                streaming="${GREEN}yes${NC}"
            fi

            printf "  %-12s %-6s $(echo -e "%-10s") %-10s %-15s $(echo -e "%s")\n" \
                "$name" "$port" "$status" "$type" "$slot_name" "$streaming"
        done
    fi

    echo ""

    # Summary
    local total_slots active_slots
    total_slots=$(echo "$slot_info" | grep -c '|' 2>/dev/null || echo 0)
    active_slots=$(echo "$slot_info" | grep -c '|t' 2>/dev/null || echo 0)
    echo -e "  Total replicas: ${total_slots} (${GREEN}${active_slots} streaming${NC})"
    echo ""
}

cmd_status() {
    echo ""
    echo -e "${CYAN}Cluster Status${NC}"
    echo ""

    # Master
    local master_version io_method
    master_version=$(docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc \
        "SELECT current_setting('server_version')" 2>/dev/null || echo "unavailable")
    io_method=$(docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc \
        "SELECT current_setting('io_method')" 2>/dev/null || echo "unavailable")
    echo -e "  Master:     ${GREEN}PostgreSQL ${master_version}${NC} | io_method: ${CYAN}${io_method}${NC}"
    echo ""

    # Replication
    echo "  Replication:"
    docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c \
        "SELECT
            client_addr::text AS \"Client\",
            state AS \"State\",
            pg_size_pretty(pg_wal_lsn_diff(sent_lsn, replay_lsn)) AS \"Replay Lag\",
            pg_size_pretty(pg_wal_lsn_diff(sent_lsn, write_lsn)) AS \"Write Lag\"
        FROM pg_stat_replication;" 2>/dev/null | sed 's/^/    /'

    echo ""

    # Slots
    echo "  Replication Slots:"
    docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c \
        "SELECT
            slot_name AS \"Slot\",
            active AS \"Active\",
            pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) AS \"Retained WAL\"
        FROM pg_replication_slots;" 2>/dev/null | sed 's/^/    /'

    echo ""
}

cmd_backup() {
    echo -e "${CYAN}Running full backup...${NC}"
    docker exec pg_backup backup.sh full
}

cmd_backup_list() {
    docker exec pg_backup backup.sh list
}

cmd_restore() {
    local backup_name="${1:-}"
    if [ -z "$backup_name" ]; then
        echo -e "${RED}Usage: $0 restore <backup_name>${NC}"
        echo ""
        echo "Available backups:"
        docker exec pg_backup backup.sh list
        exit 1
    fi

    echo -e "${YELLOW}WARNING: This will restore backup '${backup_name}' to the master.${NC}"
    echo -e "${YELLOW}The master will be stopped and its data replaced.${NC}"
    read -rp "Continue? [y/N] " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "Aborted."
        exit 0
    fi

    local backup_file="backup/data/full/${backup_name}"
    if [ ! -f "$backup_file" ]; then
        echo -e "${RED}Error: Backup file not found: ${backup_file}${NC}"
        echo ""
        echo "Available backups:"
        ls backup/data/full/full_*.tar.gz 2>/dev/null | xargs -I{} basename {} | sed 's/^/  /' || echo "  (none)"
        exit 1
    fi

    echo -e "${CYAN}Restoring backup: ${backup_name}${NC}"

    # 1. Stop replicas and master
    echo -n "  Stopping replicas... "
    docker compose stop replica1 replica2 > /dev/null 2>&1 || true
    if [ -f "$OVERRIDE_FILE" ]; then
        for name in $(grep -oP '^\s{2}(replica\d+):' "$OVERRIDE_FILE" | sed 's/://;s/^ *//' || true); do
            docker compose stop "$name" > /dev/null 2>&1 || true
        done
    fi
    echo -e "${GREEN}done${NC}"

    echo -n "  Stopping master... "
    docker compose stop master > /dev/null 2>&1
    echo -e "${GREEN}done${NC}"

    # 2. Wipe master data and extract backup
    echo -n "  Replacing master data... "
    docker run --rm \
        -v ./data/master:/data \
        -v ./backup/data/full:/backup-full:ro \
        alpine sh -c "rm -rf /data/* && tar -xzf /backup-full/${backup_name} -C /data/"
    echo -e "${GREEN}done${NC}"

    # 3. Start master and replicas
    echo -n "  Starting master... "
    docker compose start master > /dev/null 2>&1
    echo -e "${GREEN}done${NC}"

    echo -n "  Waiting for master to be ready... "
    local attempts=0
    while [ $attempts -lt 30 ]; do
        if docker exec pg_master pg_isready -U "$POSTGRES_USER" > /dev/null 2>&1; then
            break
        fi
        sleep 2
        attempts=$((attempts + 1))
    done
    echo -e "${GREEN}ready${NC}"

    echo -n "  Starting replicas... "
    docker compose start replica1 replica2 > /dev/null 2>&1 || true
    echo -e "${GREEN}done${NC}"

    echo ""
    echo -e "${GREEN}Restore complete!${NC}"
    echo "  Run './pods.sh status' to verify cluster health."
}

cmd_create_db() {
    local dbname="${1:-}"
    local dbuser="${2:-}"
    local dbpass="${3:-}"

    if [ -z "$dbname" ] || [ -z "$dbuser" ] || [ -z "$dbpass" ]; then
        echo -e "${RED}Usage: $0 create-db <dbname> <username> <password>${NC}"
        echo "  Example: $0 create-db myapp myapp_user secretpass"
        exit 1
    fi

    # Validate names (alphanumeric and underscores only)
    if ! [[ "$dbname" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
        echo -e "${RED}Error: Database name must be alphanumeric (underscores allowed)${NC}"
        exit 1
    fi
    if ! [[ "$dbuser" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]]; then
        echo -e "${RED}Error: Username must be alphanumeric (underscores allowed)${NC}"
        exit 1
    fi

    # Escape single quotes in password to prevent SQL injection
    local safe_pass="${dbpass//\'/\'\'}"

    echo -e "${CYAN}Creating database '${dbname}' with user '${dbuser}'...${NC}"

    # 1. Create user on master
    echo -n "  Creating user ${dbuser}... "
    local user_exists
    user_exists=$(docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc \
        "SELECT 1 FROM pg_catalog.pg_roles WHERE rolname = '${dbuser}'" 2>/dev/null)
    if [ "$user_exists" = "1" ]; then
        docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c \
            "ALTER USER ${dbuser} WITH ENCRYPTED PASSWORD '${safe_pass}';" > /dev/null 2>&1
        echo -e "${YELLOW}already exists, password updated${NC}"
    else
        docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c \
            "CREATE USER ${dbuser} WITH ENCRYPTED PASSWORD '${safe_pass}';" > /dev/null 2>&1
        echo -e "${GREEN}done${NC}"
    fi

    # 2. Create database owned by the user
    echo -n "  Creating database ${dbname}... "
    local db_exists
    db_exists=$(docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc \
        "SELECT 1 FROM pg_database WHERE datname = '${dbname}'" 2>/dev/null)
    if [ "$db_exists" = "1" ]; then
        echo -e "${YELLOW}already exists${NC}"
    else
        docker exec pg_master psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c \
            "CREATE DATABASE ${dbname} OWNER ${dbuser};" > /dev/null 2>&1
        echo -e "${GREEN}done${NC}"
    fi

    # 3. Revoke public access, grant full privileges only to the new user
    echo -n "  Configuring permissions... "
    docker exec pg_master psql -U "$POSTGRES_USER" -d "$dbname" -c \
        "REVOKE ALL ON DATABASE ${dbname} FROM PUBLIC;
         GRANT ALL PRIVILEGES ON DATABASE ${dbname} TO ${dbuser};
         GRANT ALL ON SCHEMA public TO ${dbuser};
         ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO ${dbuser};
         ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO ${dbuser};
         ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON FUNCTIONS TO ${dbuser};" > /dev/null 2>&1
    echo -e "${GREEN}done${NC}"

    # 4. Add user to PgBouncer userlist
    echo -n "  Adding user to PgBouncer userlist... "
    if grep -q "\"${dbuser}\"" "$SCRIPT_DIR/config/pgbouncer/userlist.txt" 2>/dev/null; then
        # Update existing password
        sed -i "s/^\"${dbuser}\".*$/\"${dbuser}\" \"${dbpass}\"/" "$SCRIPT_DIR/config/pgbouncer/userlist.txt"
        echo -e "${YELLOW}updated${NC}"
    else
        echo "\"${dbuser}\" \"${dbpass}\"" >> "$SCRIPT_DIR/config/pgbouncer/userlist.txt"
        echo -e "${GREEN}done${NC}"
    fi

    # 5. Add PgBouncer database pools (write via master, read via replicas)
    echo -n "  Adding PgBouncer pools... "
    if ! grep -q "^${dbname}" "$PGBOUNCER_INI" 2>/dev/null; then
        local pool_lines="${dbname} = host=master port=5432 dbname=${dbname}"
        pool_lines+="\n${dbname}_read1 = host=replica1 port=5432 dbname=${dbname}"
        pool_lines+="\n${dbname}_read2 = host=replica2 port=5432 dbname=${dbname}"

        # Add dynamic replica pools if they exist
        if [ -f "$OVERRIDE_FILE" ]; then
            for rname in $(grep -oP '^\s{2}(replica\d+):' "$OVERRIDE_FILE" | sed 's/://;s/^ *//' || true); do
                pool_lines+="\n${dbname}_${rname} = host=${rname} port=5432 dbname=${dbname}"
            done
        fi

        sed -i "/^; Default/i ${pool_lines}" "$PGBOUNCER_INI"
        echo -e "${GREEN}done${NC}"
    else
        echo -e "${YELLOW}already exists${NC}"
    fi

    # 6. Reload PgBouncer
    echo -n "  Reloading PgBouncer... "
    reload_pgbouncer

    echo ""
    echo -e "${GREEN}Database '${dbname}' created successfully!${NC}"
    echo -e "  Owner:         ${dbuser}"
    echo -e "  Direct:        psql -h localhost -p ${MASTER_PORT:-5440} -U ${dbuser} -d ${dbname}"
    echo -e "  PgBouncer:     psql -h localhost -p 6432 -U ${dbuser} -d ${dbname}"
    echo -e "  Read pool:     psql -h localhost -p 6432 -U ${dbuser} -d ${dbname}_read1"
}

cmd_help() {
    print_header
    echo ""
    echo "Usage: ./pods.sh <command> [args]"
    echo ""
    echo "Commands:"
    echo "  add [name]            Add a new read replica (auto-names if omitted)"
    echo "  remove <name>         Remove a dynamic replica"
    echo "  list                  List all replicas and their status"
    echo "  status                Show detailed cluster status"
    echo "  backup                Run an immediate full backup"
    echo "  backup-list           List all available backups"
    echo "  create-db <db> <user> <pass>  Create a new database with dedicated user"
    echo "  restore <backup>      Restore a backup to master"
    echo "  help                  Show this help message"
    echo ""
    echo "Examples:"
    echo "  ./pods.sh add                # Adds replica3 (auto-named)"
    echo "  ./pods.sh add replica5       # Adds replica5 specifically"
    echo "  ./pods.sh remove replica3    # Removes replica3"
    echo "  ./pods.sh list               # Lists all replicas"
    echo "  ./pods.sh status             # Full cluster health"
    echo "  ./pods.sh backup             # Immediate full backup"
    echo "  ./pods.sh backup-list        # Show all backups"
    echo "  ./pods.sh create-db myapp myapp_user secretpass"
    echo "  ./pods.sh restore full_25-03-2026_14-30-00.tar.gz"
    echo ""
}

# ── Main ─────────────────────────────────────────────────────────────────────

case "${1:-help}" in
    add)         cmd_add "${2:-}" ;;
    remove)      cmd_remove "${2:-}" ;;
    list)        cmd_list ;;
    status)      cmd_status ;;
    backup)      cmd_backup ;;
    backup-list) cmd_backup_list ;;
    create-db)   cmd_create_db "${2:-}" "${3:-}" "${4:-}" ;;
    restore)     cmd_restore "${2:-}" ;;
    help|*)      cmd_help ;;
esac
