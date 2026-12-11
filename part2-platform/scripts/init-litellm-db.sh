#!/bin/bash
# Part 2 Optional LiteLLM Postgres Init (ONLY litellm DB + litellm_rw role)
set -u

: "${LITELLM_DB_PASSWORD:?missing LITELLM_DB_PASSWORD}"
if [ "${#LITELLM_DB_PASSWORD}" -lt 12 ]; then
  echo "FATAL: LITELLM_DB_PASSWORD length < 12" >&2
  exit 1
fi

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "${POSTGRES_DB:-postgres}" --no-psqlrc \
  -v LITELLM_DB_PASSWORD="$LITELLM_DB_PASSWORD" <<'SQL'
CREATE ROLE litellm_rw LOGIN PASSWORD :'LITELLM_DB_PASSWORD';
CREATE DATABASE litellm OWNER litellm_rw;
REVOKE CONNECT ON DATABASE litellm FROM PUBLIC;
GRANT CONNECT ON DATABASE litellm TO litellm_rw;
REVOKE CREATE ON SCHEMA public FROM PUBLIC;
SQL
echo "==> litellm DB and litellm_rw role initialized"
