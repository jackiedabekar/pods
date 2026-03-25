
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
  <img src="https://img.shields.io/badge/PostgreSQL-16-336791?logo=postgresql&logoColor=white" alt="PostgreSQL 16" />
  <img src="https://img.shields.io/badge/PgBouncer-1.25-blue" alt="PgBouncer" />
  <img src="https://img.shields.io/badge/Docker-Compose-2496ED?logo=docker&logoColor=white" alt="Docker Compose" />
  <img src="https://img.shields.io/badge/Replication-Streaming-green" alt="Streaming Replication" />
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
| **PgBouncer** | Connection Pooler | `6432` | Transaction-mode pooling with named read/write pools |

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
       └─── WAL Stream ───→ Replica2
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

## Project Structure

```
pods/
├── docker-compose.yml              # Service orchestration
├── .env                            # Credentials & config (gitignored)
├── .gitignore
├── config/
│   └── pgbouncer/
│       ├── pgbouncer.ini           # Pool definitions & settings
│       └── userlist.txt            # PgBouncer auth credentials
├── scripts/
│   ├── master-init.sh              # Creates replication user & slots
│   └── replica-init.sh             # Runs pg_basebackup & configures standby
├── data/                           # Persistent PostgreSQL data (gitignored)
│   ├── master/
│   ├── replica1/
│   └── replica2/
└── documentation/
    ├── pods.png                    # Architecture diagram
    ├── master.md                   # Master node deep-dive
    ├── replication.md              # Streaming replication explained
    ├── pgbouncer.md                # Connection pooling config
    ├── environment.md              # Environment variables reference
    └── operations.md               # Ops, monitoring & troubleshooting
```

## Documentation

| Module | What's Inside |
|--------|---------------|
| [Master Node](documentation/master.md) | WAL parameters, `pg_hba.conf` rules, replication user & slot creation, health checks |
| [Replication](documentation/replication.md) | How streaming replication works, `pg_basebackup` flags, `standby.signal`, slot mechanics, why not Patroni |
| [PgBouncer](documentation/pgbouncer.md) | Pool modes (session/transaction/statement), every `pgbouncer.ini` parameter, monitoring commands |
| [Environment](documentation/environment.md) | All `.env` variables, defaults, how they flow through the stack, production recommendations |
| [Operations](documentation/operations.md) | Start/stop, log viewing, replication monitoring queries, data reset, troubleshooting guide |

## Key Design Decisions

| Decision | Reasoning |
|----------|-----------|
| **Native streaming replication** over Patroni | Fixed topology (1 primary + 2 replicas) — no need for automatic leader election. Simpler, fewer dependencies |
| **Physical replication slots** | Guarantees WAL retention per replica — prevents data loss if a replica goes offline temporarily |
| **PgBouncer in transaction mode** | Best connection reuse for web workloads without sacrificing transaction safety |
| **Bind-mount volumes** over Docker volumes | Data lives in `./data/` — visible, portable, easy to backup and inspect |

---

<p align="center">
  <sub>Built with ❤️ PostgreSQL, PgBouncer, and Docker Compose</sub>
</p>
