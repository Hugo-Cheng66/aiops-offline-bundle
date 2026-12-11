#!/bin/bash
# Part 1 Postgres Init Wrapper: injects passwords safely via psql -v
set -u

fail() {
    echo "FATAL(mcp-init): $*" >&2
    exit 1
}

: "${SYNC_WORKER_DB_PASSWORD:?missing SYNC_WORKER_DB_PASSWORD}"
: "${GLPI_MCP_DB_PASSWORD:?missing GLPI_MCP_DB_PASSWORD}"
: "${PG_MONITOR_PASSWORD:?missing PG_MONITOR_PASSWORD}"

for var in SYNC_WORKER_DB_PASSWORD GLPI_MCP_DB_PASSWORD PG_MONITOR_PASSWORD; do
    val="${!var}"
    if [ "${#val}" -lt 12 ]; then
        fail "$var length < 12"
    fi
done

echo "==> 10-init-mcp.sql (aiops DB + 5 isolated roles)"
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "${POSTGRES_DB:-postgres}" --no-psqlrc \
    -v SYNC_WORKER_PASSWORD="$SYNC_WORKER_DB_PASSWORD" \
    -v GLPI_MCP_PASSWORD="$GLPI_MCP_DB_PASSWORD" \
    -v PG_MONITOR_PASSWORD="$PG_MONITOR_PASSWORD" \
    -f /opt/init/10-init-mcp.sql || fail "10-init-mcp.sql failed"

echo "==> Verify roles & aiops database"
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "${POSTGRES_DB:-postgres}" --no-psqlrc -tAc "
DO \$\$
DECLARE n_roles INT; n_db INT;
BEGIN
    SELECT count(*) INTO n_roles FROM pg_roles
     WHERE rolname IN ('asset_cache_rw','asset_cache_ro','glpi_sync','glpi_mcp','monitor_ro');
    SELECT count(*) INTO n_db FROM pg_database WHERE datname = 'aiops';
    IF n_roles <> 5 OR n_db <> 1 THEN
        RAISE EXCEPTION 'Init verification failed: roles=% (expect 5), db=% (expect 1)', n_roles, n_db;
    END IF;
END
\$\$;
" || fail "post-init check failed"

echo "==> 10-init completed: 5 roles + aiops DB ready"
