# Monitoring Stack

Full observability for the P.O.D.S. cluster using Prometheus, Grafana, postgres_exporter, pgbouncer_exporter, and cAdvisor.

## Architecture

```
┌─────────────┐     ┌──────────────────┐     ┌──────────────┐
│   Grafana   │────→│   Prometheus     │────→│  pg_exporter │──→ Master
│  :3000      │     │   :9090          │     │  (master)    │
└─────────────┘     │                  │     └──────────────┘
                    │  Scrapes every   │     ┌──────────────┐
                    │  15 seconds      │────→│  pg_exporter │──→ Replica1
                    │                  │     │  (replica1)  │
                    │                  │     └──────────────┘
                    │                  │     ┌──────────────┐
                    │                  │────→│  pg_exporter │──→ Replica2
                    │                  │     │  (replica2)  │
                    │                  │     └──────────────┘
                    │                  │     ┌──────────────┐
                    │                  │────→│  pgbouncer   │──→ PgBouncer
                    │                  │     │  _exporter   │
                    │                  │     └──────────────┘
                    │                  │     ┌──────────────┐
                    │                  │────→│  cAdvisor    │──→ Docker
                    │                  │     │  :8081       │   containers
                    └──────────────────┘     └──────────────┘
```

## Services

| Service | Image | Port | Purpose |
|---------|-------|------|---------|
| **Prometheus** | `prom/prometheus` | `9090` | Time-series database, scrapes all exporters |
| **Grafana** | `grafana/grafana` | `3000` | Dashboard visualization |
| **pg_exporter (master)** | `prometheuscommunity/postgres-exporter` | internal | PostgreSQL metrics from master |
| **pg_exporter (replica1)** | `prometheuscommunity/postgres-exporter` | internal | PostgreSQL metrics from replica1 |
| **pg_exporter (replica2)** | `prometheuscommunity/postgres-exporter` | internal | PostgreSQL metrics from replica2 |
| **pgbouncer_exporter** | `prometheuscommunity/pgbouncer-exporter` | internal | PgBouncer pool metrics |
| **cAdvisor** | `gcr.io/cadvisor/cadvisor` | `8081` | Container CPU, RAM, network I/O |

## Credentials

All monitoring credentials are stored in `.env`:

| Variable | Default | Purpose |
|----------|---------|---------|
| `GRAFANA_USER` | `admin` | Grafana admin username |
| `GRAFANA_PASSWORD` | `pods_admin` | Grafana admin password |
| `GRAFANA_PORT` | `3000` | Grafana host port |
| `PROMETHEUS_PORT` | `9090` | Prometheus host port |
| `PROMETHEUS_RETENTION` | `15d` | How long Prometheus keeps metrics data |
| `CADVISOR_PORT` | `8081` | cAdvisor host port |

## Accessing the Dashboard

1. Open Grafana at **http://localhost:3000**
2. Login with credentials from `.env` (default: `admin` / `pods_admin`)
3. Navigate to **Dashboards → P.O.D.S. → P.O.D.S. Cluster Overview**

The dashboard is **pre-provisioned** — it loads automatically on first boot. No manual import needed.

## Dashboard Panels

The **P.O.D.S. Cluster Overview** dashboard contains 7 sections:

### Row 1: Cluster Overview
| Panel | Metric | What It Shows |
|-------|--------|---------------|
| Master / Replica 1 / Replica 2 | `pg_up` | UP/DOWN status with color (green/red) |
| Total Active Connections | `pg_stat_activity_count{state="active"}` | Active queries across all nodes |
| Total Databases | `pg_database_size_bytes` | Number of databases on master |
| Database Size (Master) | `pg_database_size_bytes{datname="appdb"}` | Size of the appdb database |

### Row 2: Replication
| Panel | Metric | What It Shows |
|-------|--------|---------------|
| Replication Lag (bytes) | `pg_stat_replication_pg_wal_lsn_diff` | How far behind each replica is, over time |
| WAL Retained per Slot | `pg_replication_slots_pg_wal_lsn_diff` | WAL accumulated per slot (grows if replica offline) |

### Row 3: Queries & Throughput
| Panel | Metric | What It Shows |
|-------|--------|---------------|
| Transactions per Second | `rate(pg_stat_database_xact_commit + xact_rollback)` | TPS per node |
| Active Queries per Node | `pg_stat_activity_count` by state | Active vs idle queries per node |
| Row Operations (Master) | `rate(pg_stat_database_tup_*)` | Rows returned/fetched/inserted/updated/deleted per second |

### Row 4: Connections per Node
| Panel | Metric | What It Shows |
|-------|--------|---------------|
| Master — Connections by State | `pg_stat_activity_count{instance="master"}` | Stacked: active, idle, idle in transaction |
| Replica 1 — Connections by State | `pg_stat_activity_count{instance="replica1"}` | Same for replica1 |
| Replica 2 — Connections by State | `pg_stat_activity_count{instance="replica2"}` | Same for replica2 |

### Row 5: PgBouncer Connection Pool
| Panel | Metric | What It Shows |
|-------|--------|---------------|
| Client Connections | `pgbouncer_pools_client_active/waiting_connections` | Clients connected and waiting per pool |
| Server Connections | `pgbouncer_pools_server_active/idle_connections` | Backend connections per pool |
| Queries per Second | `rate(pgbouncer_stats_queries_total)` | Query throughput through PgBouncer |

### Row 6: Container Resources — CPU
| Panel | Metric | What It Shows |
|-------|--------|---------------|
| CPU Usage — All Containers | `rate(container_cpu_usage_seconds_total)` | CPU usage over time for every pg_* container |
| CPU Usage — Current per Container | Same, as stat | Current CPU snapshot for master + replicas |

### Row 7: Container Resources — Memory
| Panel | Metric | What It Shows |
|-------|--------|---------------|
| Memory Usage — All Containers | `container_memory_working_set_bytes` | RAM usage over time |
| Memory Usage — Current per Container | Same, as stat | Current RAM per master + replica |

### Row 8: Resource Summary
| Panel | What It Shows |
|-------|---------------|
| Total CPU (All PG) | Combined CPU of master + all replicas |
| Total RAM (All PG) | Combined RAM of master + all replicas |
| Total CPU (Full Stack) | CPU of entire stack including exporters, PgBouncer, etc. |
| Total RAM (Full Stack) | RAM of entire stack |

## Prometheus Configuration

**File:** `config/prometheus/prometheus.yml`

### Scrape Jobs

| Job | Target | What It Scrapes |
|-----|--------|-----------------|
| `postgres-master` | `pg-exporter-master:9187` | PostgreSQL metrics from master |
| `postgres-replica1` | `pg-exporter-replica1:9187` | PostgreSQL metrics from replica1 |
| `postgres-replica2` | `pg-exporter-replica2:9187` | PostgreSQL metrics from replica2 |
| `postgres-dynamic` | `pg_targets.json` (file_sd) | Exporters for dynamically added replicas |
| `pgbouncer` | `pgbouncer-exporter:9127` | PgBouncer pool/connection metrics |
| `cadvisor` | `cadvisor:8080` | Container CPU, RAM, network metrics |

### Dynamic Replica Discovery

When `./pods.sh add` creates a new replica, it also:
1. Adds a `pg-exporter-replicaN` container to the compose override
2. Updates `config/prometheus/pg_targets.json` with the new exporter target
3. Reloads Prometheus via `/-/reload`

**Example pg_targets.json after adding replica3:**
```json
[
  {
    "targets": ["pg-exporter-replica3:9187"],
    "labels": {
      "instance": "replica3",
      "role": "replica"
    }
  }
]
```

## Key Metrics Reference

### PostgreSQL (via postgres_exporter)

| Metric | Type | Description |
|--------|------|-------------|
| `pg_up` | gauge | 1 if PostgreSQL is reachable, 0 otherwise |
| `pg_stat_activity_count` | gauge | Connections by state (active, idle, idle in transaction) |
| `pg_stat_database_xact_commit` | counter | Total committed transactions |
| `pg_stat_database_xact_rollback` | counter | Total rolled-back transactions |
| `pg_stat_database_tup_returned` | counter | Total rows returned by queries |
| `pg_stat_database_tup_fetched` | counter | Total rows fetched |
| `pg_stat_database_tup_inserted` | counter | Total rows inserted |
| `pg_stat_database_tup_updated` | counter | Total rows updated |
| `pg_stat_database_tup_deleted` | counter | Total rows deleted |
| `pg_database_size_bytes` | gauge | Database size in bytes |
| `pg_stat_replication_pg_wal_lsn_diff` | gauge | Replication lag in bytes |
| `pg_replication_slots_pg_wal_lsn_diff` | gauge | WAL retained per slot |

### PgBouncer (via pgbouncer_exporter)

| Metric | Type | Description |
|--------|------|-------------|
| `pgbouncer_pools_client_active_connections` | gauge | Active client connections per pool |
| `pgbouncer_pools_client_waiting_connections` | gauge | Clients waiting for a server connection |
| `pgbouncer_pools_server_active_connections` | gauge | Active backend connections per pool |
| `pgbouncer_pools_server_idle_connections` | gauge | Idle backend connections |
| `pgbouncer_stats_queries_total` | counter | Total queries processed |

### Container Resources (via cAdvisor)

| Metric | Type | Description |
|--------|------|-------------|
| `container_cpu_usage_seconds_total` | counter | Cumulative CPU usage (rate for %) |
| `container_memory_working_set_bytes` | gauge | Current memory usage (working set) |
| `container_network_receive_bytes_total` | counter | Network bytes received |
| `container_network_transmit_bytes_total` | counter | Network bytes transmitted |

## Useful PromQL Queries

```promql
# Replication lag per replica (bytes)
pg_stat_replication_pg_wal_lsn_diff{instance="master"}

# Transactions per second (master)
rate(pg_stat_database_xact_commit{instance="master",datname="appdb"}[5m])

# Active connections across all nodes
sum(pg_stat_activity_count{state="active"})

# CPU usage percentage per PG container
rate(container_cpu_usage_seconds_total{name=~"pg_master|pg_replica.*"}[1m])

# Memory usage per PG container (MB)
container_memory_working_set_bytes{name=~"pg_master|pg_replica.*"} / 1024 / 1024

# PgBouncer pool utilization
pgbouncer_pools_client_active_connections / pgbouncer_pools_server_active_connections

# Total database size (master)
pg_database_size_bytes{instance="master",datname="appdb"}
```

## Data Persistence

| Data | Storage | Survives `docker compose down`? |
|------|---------|--------------------------------|
| Prometheus metrics | `prometheus_data` Docker volume | Yes |
| Grafana config/dashboards | `grafana_data` Docker volume | Yes |
| Dashboard JSON | `config/grafana/dashboards/` (bind mount, read-only) | Yes (file on disk) |

To fully reset monitoring data:
```bash
docker compose down -v  # -v removes named volumes
```
