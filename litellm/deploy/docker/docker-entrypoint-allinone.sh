#!/bin/sh
# All-in-one entrypoint for air-gapped single-container deployments:
# starts the bundled PostgreSQL, then hands off to /app/docker-entrypoint.sh.
#
# Env:
#   POSTGRES_USER (default litellm)  POSTGRES_DB (default litellm)
#   POSTGRES_PASSWORD                required, also used for DATABASE_URL
#   PGDATA (default /var/lib/litellm-pg/data)  PG_PORT (default 5432)
set -eu

PGDATA="${PGDATA:-/var/lib/litellm-pg/data}"
PGPORT="${PG_PORT:-5432}"
PGUSER="${POSTGRES_USER:-litellm}"
PGPASS="${POSTGRES_PASSWORD:?POSTGRES_PASSWORD is required by the all-in-one image}"
PGDB="${POSTGRES_DB:-litellm}"
PGSOCK="/tmp"

mkdir -p "$PGDATA"

if [ ! -f "$PGDATA/PG_VERSION" ]; then
    initdb -D "$PGDATA" -U "$PGUSER" --auth-local=trust --auth-host=scram-sha-256 >/dev/null
fi

if ! grep -q "litellm-overrides.conf" "$PGDATA/postgresql.conf"; then
    cat > "$PGDATA/litellm-overrides.conf" <<EOF
listen_addresses = '127.0.0.1'
port = ${PGPORT}
unix_socket_directories = '${PGSOCK}'
EOF
    printf "include '%s'\n" "$PGDATA/litellm-overrides.conf" >> "$PGDATA/postgresql.conf"
fi

pg_ctl -D "$PGDATA" -l "$PGDATA/server.log" -w -t 60 start

psql -h "$PGSOCK" -U "$PGUSER" -d postgres -tAc \
    "SELECT 1 FROM pg_database WHERE datname = '${PGDB}'" | grep -q 1 ||
    createdb -h "$PGSOCK" -U "$PGUSER" "$PGDB"
psql -h "$PGSOCK" -U "$PGUSER" -d postgres -v pass="$PGPASS" -q \
    -c "ALTER USER ${PGUSER} PASSWORD :'pass'"

export DATABASE_URL="postgresql://${PGUSER}:${PGPASS}@127.0.0.1:${PGPORT}/${PGDB}"

exec /app/docker-entrypoint.sh "$@"
