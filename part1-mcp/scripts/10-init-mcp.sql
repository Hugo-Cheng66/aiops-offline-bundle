-- =============================================================================
-- Part 1 Dedicated MCP PostgreSQL Init (aiops asset_cache DB ONLY, no litellm DB)
-- =============================================================================

CREATE ROLE asset_cache_rw NOLOGIN;
CREATE ROLE asset_cache_ro NOLOGIN;

CREATE ROLE glpi_sync LOGIN PASSWORD :'SYNC_WORKER_PASSWORD';
GRANT asset_cache_rw TO glpi_sync;

CREATE ROLE glpi_mcp LOGIN PASSWORD :'GLPI_MCP_PASSWORD';
GRANT asset_cache_ro TO glpi_mcp;

CREATE DATABASE aiops OWNER asset_cache_rw;

REVOKE CONNECT ON DATABASE aiops FROM PUBLIC;
GRANT CONNECT ON DATABASE aiops TO asset_cache_rw, asset_cache_ro, glpi_sync, glpi_mcp;

REVOKE CREATE ON SCHEMA public FROM PUBLIC;

CREATE ROLE monitor_ro LOGIN PASSWORD :'PG_MONITOR_PASSWORD';
GRANT pg_monitor TO monitor_ro;
GRANT CONNECT ON DATABASE postgres TO monitor_ro;
REVOKE CONNECT ON DATABASE aiops FROM monitor_ro;
