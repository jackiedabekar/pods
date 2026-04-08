import os
import time
from contextlib import contextmanager

import psycopg2
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from starlette.middleware.base import BaseHTTPMiddleware

app = FastAPI(title="P.O.D.S. Health API", version="2.0.0")

API_KEY = os.environ.get("HEALTH_API_KEY", "")


class APIKeyMiddleware(BaseHTTPMiddleware):
    async def dispatch(self, request: Request, call_next):
        if API_KEY and request.url.path != "/":
            provided = request.headers.get("X-API-Key", "")
            if provided != API_KEY:
                return JSONResponse(
                    content={"error": "Invalid or missing API key"},
                    status_code=401,
                )
        return await call_next(request)


if API_KEY:
    app.add_middleware(APIKeyMiddleware)

MASTER = {
    "host": os.environ.get("MASTER_HOST", "master"),
    "port": int(os.environ.get("MASTER_PORT", 5432)),
}
PG_USER = os.environ.get("POSTGRES_USER", "postgres")
PG_PASS = os.environ.get("POSTGRES_PASSWORD", "postgres123")
PG_DB = os.environ.get("POSTGRES_DB", "appdb")


@contextmanager
def get_connection(host, port):
    conn = None
    try:
        conn = psycopg2.connect(
            host=host, port=port, user=PG_USER, password=PG_PASS,
            dbname=PG_DB, connect_timeout=3,
        )
        conn.autocommit = True
        yield conn
    finally:
        if conn:
            conn.close()


def query_one(host, port, sql):
    with get_connection(host, port) as conn:
        cur = conn.cursor()
        cur.execute(sql)
        columns = [desc[0] for desc in cur.description]
        row = cur.fetchone()
        return dict(zip(columns, row)) if row else {}


def query_all(host, port, sql):
    with get_connection(host, port) as conn:
        cur = conn.cursor()
        cur.execute(sql)
        columns = [desc[0] for desc in cur.description]
        return [dict(zip(columns, row)) for row in cur.fetchall()]


def discover_replicas():
    """Auto-discover replicas from replication slots on master."""
    try:
        slots = query_all(MASTER["host"], MASTER["port"], """
            SELECT slot_name FROM pg_replication_slots
            WHERE slot_type = 'physical'
        """)
        replicas = {}
        for slot in slots:
            # replica3_slot -> replica3
            name = slot["slot_name"].replace("_slot", "")
            replicas[name] = {"host": name, "port": 5432}
        return replicas
    except Exception:
        return {}


def check_node(host, port):
    start = time.monotonic()
    try:
        info = query_one(host, port, """
            SELECT
                version() AS pg_version,
                pg_is_in_recovery() AS is_replica,
                pg_postmaster_start_time() AS started_at,
                current_setting('io_method') AS io_method,
                current_setting('server_version') AS server_version,
                pg_size_pretty(pg_database_size(current_database())) AS db_size
        """)
        latency_ms = round((time.monotonic() - start) * 1000, 2)
        return {
            "status": "healthy",
            "role": "replica" if info.get("is_replica") else "primary",
            "server_version": info.get("server_version"),
            "io_method": info.get("io_method"),
            "db_size": info.get("db_size"),
            "started_at": str(info.get("started_at")),
            "latency_ms": latency_ms,
        }
    except Exception as e:
        latency_ms = round((time.monotonic() - start) * 1000, 2)
        return {
            "status": "unhealthy",
            "error": str(e),
            "latency_ms": latency_ms,
        }


def get_replication_status():
    try:
        rows = query_all(MASTER["host"], MASTER["port"], """
            SELECT
                client_addr::text AS client_addr,
                state,
                sent_lsn::text AS sent_lsn,
                write_lsn::text AS write_lsn,
                flush_lsn::text AS flush_lsn,
                replay_lsn::text AS replay_lsn,
                pg_size_pretty(pg_wal_lsn_diff(sent_lsn, replay_lsn)) AS replay_lag,
                pg_size_pretty(pg_wal_lsn_diff(sent_lsn, write_lsn)) AS write_lag
            FROM pg_stat_replication
        """)
        return rows
    except Exception as e:
        return {"error": str(e)}


def get_replication_slots():
    try:
        rows = query_all(MASTER["host"], MASTER["port"], """
            SELECT
                slot_name,
                active,
                pg_size_pretty(
                    pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)
                ) AS retained_wal
            FROM pg_replication_slots
        """)
        return rows
    except Exception as e:
        return {"error": str(e)}


@app.get("/")
def root():
    return {
        "service": "P.O.D.S. Health API",
        "version": "2.0.0",
        "endpoints": {
            "/health": "Full cluster health (auto-discovers all replicas)",
            "/health/master": "Master node status",
            "/health/{replica_name}": "Specific replica status (e.g., /health/replica3)",
            "/health/replication": "Replication streams, lag, and slot details",
        },
    }


@app.get("/health")
def cluster_health():
    master = check_node(MASTER["host"], MASTER["port"])
    replicas_config = discover_replicas()
    replicas = {
        name: check_node(cfg["host"], cfg["port"])
        for name, cfg in replicas_config.items()
    }
    replication = get_replication_status()
    slots = get_replication_slots()

    healthy_count = sum(1 for r in replicas.values() if r["status"] == "healthy")
    total_replicas = len(replicas)

    all_healthy = (
        master["status"] == "healthy"
        and healthy_count == total_replicas
    )

    result = {
        "cluster_status": "healthy" if all_healthy else "degraded",
        "total_nodes": 1 + total_replicas,
        "healthy_nodes": (1 if master["status"] == "healthy" else 0) + healthy_count,
        "master": master,
        "replicas": replicas,
        "replication": replication,
        "replication_slots": slots,
    }
    status_code = 200 if all_healthy else 503
    return JSONResponse(content=result, status_code=status_code)


@app.get("/health/master")
def master_health():
    result = check_node(MASTER["host"], MASTER["port"])
    status_code = 200 if result["status"] == "healthy" else 503
    return JSONResponse(content=result, status_code=status_code)


@app.get("/health/replication")
def replication_health():
    return {
        "replication": get_replication_status(),
        "replication_slots": get_replication_slots(),
    }


@app.get("/health/{replica_name}")
def replica_health(replica_name: str):
    replicas = discover_replicas()
    if replica_name not in replicas:
        return JSONResponse(
            content={"error": f"Unknown replica: {replica_name}. Active replicas: {list(replicas.keys())}"},
            status_code=404,
        )
    cfg = replicas[replica_name]
    result = check_node(cfg["host"], cfg["port"])
    status_code = 200 if result["status"] == "healthy" else 503
    return JSONResponse(content=result, status_code=status_code)
