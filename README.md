
<h1 align="center">P.O.D.S.</h1>
<p align="center"><strong>Postgres Orchestrated Docker Stack</strong></p>
<p align="center">
  High availability PostgreSQL cluster with 1 primary (R/W) and 2 read replicas,<br/>
  using native streaming replication and PgBouncer connection pooling — all in Docker.
</p>

<p align="center">
  <img src="documentation/pods.png" alt="P.O.D.S. - Postgres Orchestrated Docker Stack" width="100%" />
</p>

<p align="center">
  <img src="https://img.shields.io/badge/PostgreSQL-18-336791?logo=postgresql&logoColor=white" alt="PostgreSQL 18" />
  <img src="https://img.shields.io/badge/io__method-io__uring-ff6600" alt="io_uring" />
  <img src="https://img.shields.io/badge/PgBouncer-1.25-blue" alt="PgBouncer" />
  <img src="https://img.shields.io/badge/Docker-Compose-2496ED?logo=docker&logoColor=white" alt="Docker Compose" />
  <img src="https://img.shields.io/badge/Replication-Streaming-green" alt="Streaming Replication" />
  <img src="https://img.shields.io/badge/Prometheus-Monitoring-E6522C?logo=prometheus&logoColor=white" alt="Prometheus" />
  <img src="https://img.shields.io/badge/Grafana-Dashboard-F46800?logo=grafana&logoColor=white" alt="Grafana" />
</p>

---

## Quick Start

```bash
# Launch the entire stack
docker compose up -d

# Check all services are running
docker compose ps

# Verify replication is streaming
docker exec pg_master psql -U postgres -d appdb \
  -c "SELECT client_addr, state, sent_lsn, replay_lsn FROM pg_stat_replication;"

# Tear down (data is preserved in ./data/)
docker compose down
```

## Architecture

| Component | Role | Host Port | Details |
|-----------|------|-----------|---------|
| **Master** | Primary (R/W) | `5440` | Accepts all writes, streams WAL to replicas |
| **Replica 1** | Standby (R/O) | `5433` | Hot standby, receives WAL via `replica1_slot` |
| **Replica 2** | Standby (R/O) | `5434` | Hot standby, receives WAL via `replica2_slot` |
| **Replica N** | Standby (R/O) | `5435+` | Dynamically added via `./pods.sh add` |
| **PgBouncer** | Connection Pooler | `6432` | Transaction-mode pooling with named read/write pools |
| **Health API** | Monitoring | `8080` | REST API exposing cluster health, replication lag, node status |
| **Prometheus** | Metrics | `9090` | Scrapes all exporters, stores time-series data |
| **Grafana** | Dashboards | `3000` | Pre-built dashboards for cluster, replication, resources |
| **cAdvisor** | Resources | `8081` | Container CPU, RAM, and network metrics |

### Data Flow

```
Client App
    │
    ▼
PgBouncer (:6432)
    │
    ├── appdb_write ──→ Master (:5440)  ── R/W
    ├── appdb_read1 ──→ Replica1 (:5433) ── R/O
    ├── appdb_read2 ──→ Replica2 (:5434) ── R/O
    └── appdb ────────→ Master (:5440)  ── default

Master ──── WAL Stream ───→ Replica1
       ├─── WAL Stream ───→ Replica2
       └─── WAL Stream ───→ ReplicaN...  (dynamically scaled)

Health API (:8080)
    │
    ├── /health            ──→ Full cluster overview (auto-discovers all replicas)
    ├── /health/master     ──→ Master node status
    ├── /health/replicaN   ──→ Specific replica status
    └── /health/replication──→ Replication lag & slot details
```

## Connection Details

```bash
# Direct connections
psql -h localhost -p 5440 -U postgres -d appdb        # Master (R/W)
psql -h localhost -p 5433 -U postgres -d appdb        # Replica 1 (R/O)
psql -h localhost -p 5434 -U postgres -d appdb        # Replica 2 (R/O)

# Via PgBouncer (pooled)
psql -h localhost -p 6432 -U postgres -d appdb_write  # → Master
psql -h localhost -p 6432 -U postgres -d appdb_read1  # → Replica 1
psql -h localhost -p 6432 -U postgres -d appdb_read2  # → Replica 2
psql -h localhost -p 6432 -U postgres -d appdb        # → Master (default)
```

## Replica Scaling

Dynamically add or remove read replicas without editing any config files.

```bash
./pods.sh add              # Auto-adds replica3 (next available)
./pods.sh add replica5     # Adds a specific replica
./pods.sh remove replica3  # Removes a dynamic replica
./pods.sh list             # Lists all replicas with status
./pods.sh status           # Full cluster health overview
```

Each `add` automatically: creates a replication slot, generates a compose override, adds a PgBouncer read pool, spins up a postgres_exporter, updates Prometheus targets, starts the container, and waits for streaming confirmation. See [Scaling Documentation](documentation/scaling.md) for details.

## Health API

REST API on port `8080` for monitoring cluster health. Auto-discovers all replicas — no config changes needed when scaling.

```bash
curl http://localhost:8080/health          # Full cluster status (200 = healthy, 503 = degraded)
curl http://localhost:8080/health/master   # Master node only
curl http://localhost:8080/health/replica1 # Specific replica
curl http://localhost:8080/health/replication # Replication lag & slots
```

See [Health API Documentation](documentation/health-api.md) for response schemas and integration guide.

## Monitoring (Prometheus + Grafana)

Full observability with a pre-built dashboard. Open **http://localhost:3000** (default: `admin` / `pods_admin`).

**Dashboard panels:**
- **Cluster Overview** — UP/DOWN status per node, active connections, database size
- **Replication** — Lag in bytes over time, WAL retained per slot
- **Queries & Throughput** — TPS per node, active/idle queries, row operations (insert/update/delete rates)
- **Connections per Node** — Connection state breakdown for master and each replica
- **PgBouncer** — Client/server connections, waiting clients, queries per second per pool
- **Container CPU** — CPU usage over time + current snapshot per container
- **Container Memory** — RAM usage over time + current snapshot per container
- **Resource Summary** — Total CPU/RAM for PG nodes and full stack

Exporters auto-scale with replicas — `./pods.sh add` creates a postgres_exporter and updates Prometheus targets automatically.

See [Monitoring Documentation](documentation/monitoring.md) for metrics reference, PromQL queries, and configuration.

## Project Structure

```
pods/
├── docker-compose.yml              # Service orchestration (base stack)
├── docker-compose.override.yml     # Dynamic replicas (auto-generated by pods.sh)
├── .env                            # Credentials & config (gitignored)
├── .gitignore
├── pods.sh                         # Replica scaling management script
├── config/
│   ├── pgbouncer/
│   │   ├── pgbouncer.ini           # Pool definitions & settings
│   │   └── userlist.txt            # PgBouncer auth credentials
│   ├── prometheus/
│   │   ├── prometheus.yml          # Scrape targets & jobs
│   │   └── pg_targets.json         # Dynamic replica targets (auto-managed)
│   └── grafana/
│       ├── provisioning/           # Auto-provisioned datasource & dashboard config
│       └── dashboards/
│           └── pods-cluster.json   # Pre-built cluster overview dashboard
├── scripts/
│   ├── master-init.sh              # Creates replication user & slots
│   └── replica-init.sh             # Runs pg_basebackup & configures standby
├── health-api/
│   ├── Dockerfile                  # Python 3.13 slim image
│   ├── requirements.txt            # FastAPI, uvicorn, psycopg2
│   └── main.py                     # Health API with auto-discovery
├── data/                           # Persistent PostgreSQL data (gitignored)
│   ├── master/
│   ├── replica1/
│   ├── replica2/
│   └── replicaN/                   # Created dynamically by pods.sh
└── documentation/
    ├── pods.png                    # Architecture diagram
    ├── master.md                   # Master node deep-dive
    ├── replication.md              # Streaming replication explained
    ├── pgbouncer.md                # Connection pooling config
    ├── environment.md              # Environment variables reference
    ├── operations.md               # Ops, monitoring & troubleshooting
    ├── health-api.md               # Health API endpoints & responses
    ├── scaling.md                  # Dynamic replica scaling guide
    └── monitoring.md              # Prometheus, Grafana, exporters, metrics
```

## Documentation

| Module | What's Inside |
|--------|---------------|
| [Master Node](documentation/master.md) | WAL parameters, `pg_hba.conf` rules, replication user & slot creation, health checks |
| [Replication](documentation/replication.md) | How streaming replication works, `pg_basebackup` flags, `standby.signal`, slot mechanics, why not Patroni |
| [PgBouncer](documentation/pgbouncer.md) | Pool modes (session/transaction/statement), every `pgbouncer.ini` parameter, monitoring commands |
| [Environment](documentation/environment.md) | All `.env` variables, defaults, how they flow through the stack, production recommendations |
| [Operations](documentation/operations.md) | Start/stop, log viewing, replication monitoring queries, data reset, troubleshooting guide |
| [Health API](documentation/health-api.md) | REST endpoints, response schemas, auto-discovery, integration with load balancers |
| [Scaling](documentation/scaling.md) | `pods.sh` commands, how dynamic replicas work, override file, PgBouncer auto-config |
| [Monitoring](documentation/monitoring.md) | Prometheus config, Grafana dashboards, all exporters, metrics reference, PromQL queries |

## Key Design Decisions

| Decision | Reasoning |
|----------|-----------|
| **Native streaming replication** over Patroni | Fixed topology (1 primary + 2 replicas) — no need for automatic leader election. Simpler, fewer dependencies |
| **Physical replication slots** | Guarantees WAL retention per replica — prevents data loss if a replica goes offline temporarily |
| **PgBouncer in transaction mode** | Best connection reuse for web workloads without sacrificing transaction safety |
| **Bind-mount volumes** over Docker volumes | Data lives in `./data/` — visible, portable, easy to backup and inspect |
| **PostgreSQL 18 + `io_uring`** | Native async I/O reduces syscall overhead — measurable throughput gains on read-heavy replicas |
| **Auto-discovery in Health API** | Queries `pg_replication_slots` to find replicas — no config changes needed when scaling |
| **`docker-compose.override.yml`** for scaling | Dynamic replicas live in an auto-generated override — base compose stays clean and version-controlled |

---

<p align="center">
  <sub>Built with ❤️ PostgreSQL, PgBouncer, and Docker Compose</sub>
</p>
