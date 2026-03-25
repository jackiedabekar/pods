# Environment Variables

All configuration is managed through the `.env` file in the project root. This file is gitignored to prevent credentials from being committed.

## Variables Reference

| Variable | Default | Used By | Purpose |
|----------|---------|---------|---------|
| `POSTGRES_USER` | `postgres` | Master | Superuser name for the PostgreSQL instance |
| `POSTGRES_PASSWORD` | `postgres123` | Master | Superuser password |
| `POSTGRES_DB` | `appdb` | Master | Default database created on first boot |
| `REPLICATION_USER` | `replicator` | Master, Replicas | Dedicated user for WAL streaming replication |
| `REPLICATION_PASSWORD` | `replicator123` | Master, Replicas | Password for the replication user |
| `PGBOUNCER_PORT` | `6432` | PgBouncer | Host port PgBouncer is exposed on |
| `PG_VERSION` | `16` | Master, Replicas | PostgreSQL Docker image tag |

## Default `.env` File

```env
POSTGRES_USER=postgres
POSTGRES_PASSWORD=postgres123
POSTGRES_DB=appdb
REPLICATION_USER=replicator
REPLICATION_PASSWORD=replicator123
PGBOUNCER_PORT=6432
PG_VERSION=16
```

## How Variables Flow

```
.env
 ├─→ docker-compose.yml
 │    ├─→ master container (POSTGRES_USER, POSTGRES_PASSWORD, POSTGRES_DB)
 │    ├─→ replica containers (REPLICATION_USER, REPLICATION_PASSWORD)
 │    └─→ pgbouncer container (PGBOUNCER_PORT)
 │
 ├─→ master-init.sh (via master container's environment)
 │    Uses POSTGRES_USER, REPLICATION_USER, REPLICATION_PASSWORD
 │
 └─→ replica-init.sh (via replica container's environment)
      Uses PGUSER (=REPLICATION_USER), PGPASSWORD (=REPLICATION_PASSWORD)
```

## Important Notes

- **Changing passwords after first boot** requires manual intervention — the replication user is created by `master-init.sh` which only runs when `data/master/` is empty
- **Changing `PG_VERSION`** on an existing setup requires a full data wipe or a PostgreSQL upgrade procedure — you cannot simply change the version and restart
- If you need to add application users, create them via `psql` on the master and add them to `config/pgbouncer/userlist.txt`

## Production Recommendations

For production deployments, change all default passwords:

```env
POSTGRES_USER=postgres
POSTGRES_PASSWORD=<strong-random-password>
POSTGRES_DB=appdb
REPLICATION_USER=replicator
REPLICATION_PASSWORD=<strong-random-password>
PGBOUNCER_PORT=6432
PG_VERSION=16
```

Also update `config/pgbouncer/userlist.txt` to match the new credentials.
