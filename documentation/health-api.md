# Health API

A lightweight FastAPI service that exposes cluster health as JSON. It **auto-discovers** all replicas by querying `pg_replication_slots` on the master — no configuration changes are needed when replicas are added or removed.

## Overview

| Property | Value |
|----------|-------|
| Framework | FastAPI + Uvicorn |
| Language | Python 3.13 |
| Port | `8080` (configurable via `HEALTH_API_PORT` in `.env`) |
| Image | Custom build from `health-api/Dockerfile` |
| Discovery | Automatic via `pg_replication_slots` |

## Endpoints

### `GET /` — API Info

Returns available endpoints.

```bash
curl http://localhost:8080/
```

```json
{
  "service": "P.O.D.S. Health API",
  "version": "2.0.0",
  "endpoints": {
    "/health": "Full cluster health (auto-discovers all replicas)",
    "/health/master": "Master node status",
    "/health/{replica_name}": "Specific replica status (e.g., /health/replica3)",
    "/health/replication": "Replication streams, lag, and slot details"
  }
}
```

### `GET /health` — Full Cluster Health

Returns the status of every node, replication streams, and slots. This is the primary endpoint for monitoring and load balancer health checks.

```bash
curl http://localhost:8080/health
```

**Response (200 = healthy, 503 = degraded):**

```json
{
  "cluster_status": "healthy",
  "total_nodes": 4,
  "healthy_nodes": 4,
  "master": {
    "status": "healthy",
    "role": "primary",
    "server_version": "18.3 (Debian 18.3-1.pgdg13+1)",
    "io_method": "io_uring",
    "db_size": "7678 kB",
    "started_at": "2026-03-25 10:32:34.492072+00:00",
    "latency_ms": 6.53
  },
  "replicas": {
    "replica1": {
      "status": "healthy",
      "role": "replica",
      "server_version": "18.3 (Debian 18.3-1.pgdg13+1)",
      "io_method": "io_uring",
      "db_size": "7678 kB",
      "started_at": "2026-03-25 10:20:46.175449+00:00",
      "latency_ms": 5.32
    },
    "replica2": { "..." : "..." },
    "replica3": { "..." : "..." }
  },
  "replication": [
    {
      "client_addr": "172.18.0.3/32",
      "state": "streaming",
      "sent_lsn": "0/7000060",
      "write_lsn": "0/7000060",
      "flush_lsn": "0/7000060",
      "replay_lsn": "0/7000060",
      "replay_lag": "0 bytes",
      "write_lag": "0 bytes"
    }
  ],
  "replication_slots": [
    {
      "slot_name": "replica1_slot",
      "active": true,
      "retained_wal": "0 bytes"
    }
  ]
}
```

**Field reference:**

| Field | Meaning |
|-------|---------|
| `cluster_status` | `healthy` if all nodes are up, `degraded` if any node is unreachable |
| `total_nodes` | Master + all discovered replicas |
| `healthy_nodes` | Count of nodes responding to health checks |
| `status` | Per-node: `healthy` or `unhealthy` |
| `role` | `primary` (master) or `replica` (standby) |
| `io_method` | PostgreSQL I/O method (`io_uring`, `worker`, or `sync`) |
| `latency_ms` | Round-trip time to query the node from the health API container |
| `replay_lag` | How far behind the replica is from the master (0 bytes = fully caught up) |
| `write_lag` | WAL data sent but not yet written to disk on the replica |
| `retained_wal` | WAL data retained on master for this slot (grows if replica is offline) |

### `GET /health/master` — Master Status

```bash
curl http://localhost:8080/health/master
```

Returns the same node object as in `/health` but for the master only. Returns **200** if healthy, **503** if unreachable.

### `GET /health/{replica_name}` — Specific Replica

```bash
curl http://localhost:8080/health/replica1
curl http://localhost:8080/health/replica3   # Works for dynamically added replicas too
```

Returns **200** if healthy, **503** if unhealthy, **404** if the replica doesn't exist (with a list of active replicas in the error).

```json
{
  "error": "Unknown replica: replica9. Active replicas: ['replica1', 'replica2', 'replica3']"
}
```

### `GET /health/replication` — Replication Details

```bash
curl http://localhost:8080/health/replication
```

Returns replication streams and slot status without per-node health checks. Useful for lightweight monitoring of replication lag.

## Auto-Discovery

The health API does **not** maintain a static list of replicas. On every request, it queries the master:

```sql
SELECT slot_name FROM pg_replication_slots WHERE slot_type = 'physical'
```

It derives the service name from the slot name (`replica3_slot` → `replica3`) and connects to it via Docker's internal DNS. This means:

- Adding a replica with `./pods.sh add` makes it instantly visible in the health API
- Removing a replica with `./pods.sh remove` removes it from health API responses
- No restart or config reload needed

## Environment Variables

| Variable | Default | Purpose |
|----------|---------|---------|
| `MASTER_HOST` | `master` | Docker service name of the master |
| `MASTER_PORT` | `5432` | Internal port of the master |
| `POSTGRES_USER` | `postgres` | Database user for health queries |
| `POSTGRES_PASSWORD` | `postgres123` | Database password |
| `POSTGRES_DB` | `appdb` | Database to connect to |

## Integration with Load Balancers

The `/health` endpoint is designed for use as a health check target:

```nginx
# Nginx upstream health check
upstream postgres_cluster {
    server master:5432;
    # Health check via health API
}
```

```yaml
# AWS ALB / ECS health check
healthcheck:
  path: /health
  interval: 10s
  healthy_threshold: 2
  unhealthy_threshold: 3
```

**Status codes:**
- `200` — All nodes healthy, cluster fully operational
- `503` — One or more nodes unhealthy, cluster degraded

## Docker Configuration

```yaml
health-api:
  build: ./health-api
  container_name: pg_health_api
  restart: unless-stopped
  ports:
    - "${HEALTH_API_PORT:-8080}:8080"
  environment:
    MASTER_HOST: master
    MASTER_PORT: 5432
    POSTGRES_USER: ${POSTGRES_USER}
    POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
    POSTGRES_DB: ${POSTGRES_DB}
  depends_on:
    master:
      condition: service_healthy
  networks:
    - pg_network
```

The health API only needs connectivity to the master (for discovery and replication queries) and to each replica (for health checks). All communication happens over the `pg_network` Docker bridge.

## Source Files

| File | Purpose |
|------|---------|
| `health-api/main.py` | FastAPI application with all endpoints and auto-discovery logic |
| `health-api/Dockerfile` | Python 3.13 slim image, installs deps, runs uvicorn |
| `health-api/requirements.txt` | `fastapi`, `uvicorn`, `psycopg2-binary` |
