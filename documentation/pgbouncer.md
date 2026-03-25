# PgBouncer - Connection Pooling

PgBouncer sits between your application and PostgreSQL, pooling and reusing database connections. Without it, each application connection opens a new PostgreSQL backend process (which is expensive — ~10MB RAM each).

## Docker Compose Configuration

```yaml
pgbouncer:
  image: edoburu/pgbouncer:latest
  container_name: pg_bouncer
  restart: unless-stopped
  ports:
    - "${PGBOUNCER_PORT:-6432}:6432"
  volumes:
    - ./config/pgbouncer/pgbouncer.ini:/etc/pgbouncer/pgbouncer.ini
    - ./config/pgbouncer/userlist.txt:/etc/pgbouncer/userlist.txt
  depends_on:
    master:
      condition: service_healthy
```

| Parameter | Meaning |
|-----------|---------|
| `image` | `edoburu/pgbouncer` — a lightweight, well-maintained PgBouncer Docker image |
| `ports: 6432:6432` | PgBouncer's standard port, configurable via `PGBOUNCER_PORT` in `.env` |
| Volume mounts | Maps the local config files into the container at `/etc/pgbouncer/` |
| `depends_on` | Waits for master to be healthy before starting (PgBouncer needs at least one backend available) |

## Configuration File (`config/pgbouncer/pgbouncer.ini`)

### [databases] Section

Defines named connection pools. Each pool maps a client-facing database name to a backend PostgreSQL server.

```ini
[databases]
appdb_write = host=master port=5432 dbname=appdb
appdb_read1 = host=replica1 port=5432 dbname=appdb
appdb_read2 = host=replica2 port=5432 dbname=appdb
appdb = host=master port=5432 dbname=appdb
```

| Pool Name | Backend | Purpose |
|-----------|---------|---------|
| `appdb_write` | master:5432 | Dedicated pool for write operations (INSERT, UPDATE, DELETE) |
| `appdb_read1` | replica1:5432 | Read-only queries routed to replica 1 |
| `appdb_read2` | replica2:5432 | Read-only queries routed to replica 2 |
| `appdb` | master:5432 | Default pool — connects to master for mixed workloads |

**How to use from your application:**
- Connect to PgBouncer on port 6432
- Use the pool name as the database name in your connection string
- Example: `postgresql://postgres:postgres123@localhost:6432/appdb_read1` routes reads to replica1

**Note:** PgBouncer does not do automatic read/write splitting. Your application must choose the correct pool name. Use `appdb_write` or `appdb` for writes, and `appdb_read1`/`appdb_read2` for reads.

### [pgbouncer] Section

```ini
[pgbouncer]
listen_addr = 0.0.0.0
listen_port = 6432
auth_type = md5
auth_file = /etc/pgbouncer/userlist.txt
pool_mode = transaction
max_client_conn = 200
default_pool_size = 20
min_pool_size = 5
reserve_pool_size = 5
server_reset_query = DISCARD ALL
log_connections = 1
log_disconnections = 1
admin_users = postgres
stats_users = postgres
```

| Parameter | Value | Meaning |
|-----------|-------|---------|
| `listen_addr` | `0.0.0.0` | Accept connections on all interfaces |
| `listen_port` | `6432` | Port PgBouncer listens on |
| `auth_type` | `md5` | Use MD5 password hashing for client authentication |
| `auth_file` | `/etc/pgbouncer/userlist.txt` | File containing username/password pairs |
| `pool_mode` | `transaction` | Connections are returned to the pool after each transaction completes (see below) |
| `max_client_conn` | `200` | Maximum total client connections PgBouncer will accept |
| `default_pool_size` | `20` | Number of server connections per pool (per user/database pair) |
| `min_pool_size` | `5` | Minimum server connections kept open even when idle |
| `reserve_pool_size` | `5` | Extra connections allowed when the pool is exhausted |
| `server_reset_query` | `DISCARD ALL` | Cleans session state when a connection is returned to the pool. Resets temp tables, prepared statements, session variables |
| `log_connections` | `1` | Log each client connection |
| `log_disconnections` | `1` | Log each client disconnection |
| `admin_users` | `postgres` | Users allowed to connect to the special `pgbouncer` admin database |
| `stats_users` | `postgres` | Users allowed to run `SHOW` stats commands |

### Pool Modes Explained

| Mode | Behavior | Use When |
|------|----------|----------|
| `session` | Connection held for the entire client session | You use prepared statements or session-level features |
| `transaction` (current) | Connection held only during a transaction, then returned to pool | Most web applications — best balance of efficiency and compatibility |
| `statement` | Connection returned after every single statement | Only simple, single-statement queries with no transactions |

`transaction` mode is the default here because it provides the best connection reuse for typical web application workloads.

## Authentication (`config/pgbouncer/userlist.txt`)

```
"postgres" "postgres123"
```

- Format: `"username" "password"` (one per line)
- Passwords are in plain text in this file (PgBouncer hashes them for wire protocol)
- Add additional users as needed:
  ```
  "postgres" "postgres123"
  "appuser" "apppassword"
  ```
- The user must also exist in PostgreSQL — PgBouncer authenticates the client, then uses these credentials to connect to the backend

## Connecting via PgBouncer

```bash
# Default pool (master)
psql -h localhost -p 6432 -U postgres -d appdb

# Write pool (master)
psql -h localhost -p 6432 -U postgres -d appdb_write

# Read pool (replica 1)
psql -h localhost -p 6432 -U postgres -d appdb_read1

# Read pool (replica 2)
psql -h localhost -p 6432 -U postgres -d appdb_read2
```

## Monitoring PgBouncer

```bash
# Connect to PgBouncer admin console
psql -h localhost -p 6432 -U postgres -d pgbouncer

# Useful commands inside the admin console:
SHOW POOLS;       -- Active pools, connections in use, waiting clients
SHOW STATS;       -- Query counts, bytes transferred, timing
SHOW SERVERS;     -- Backend PostgreSQL connections
SHOW CLIENTS;     -- Connected clients
SHOW DATABASES;   -- Configured database pools
```
