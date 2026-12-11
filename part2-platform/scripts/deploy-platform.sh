#!/usr/bin/env bash
# =============================================================================
# Part 2 One-Step Deployer: Open WebUI + Caddy (+ Optional --with-litellm)
#
# Default mode (NO flags):
#   Starts ONLY open-webui + platform-caddy, connecting to your ALREADY-DEPLOYED
#   customized LiteLLM via OPENAI_API_BASE_URL and OPENAI_API_KEY in .env.
#
# Full mode (--with-litellm):
#   Also starts bundled litellm:v1.84.2 + platform-postgres + platform-redis.
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

source scripts/_engine.sh
eng_detect

WITH_LITELLM=0
[[ " $* " == *" --with-litellm "* ]] && WITH_LITELLM=1

echo "==> [1/5] Pre-flight checks"
eng_banner
eng_selinux_note

[[ -f .env ]] || { echo "ERROR: missing .env. Run: bash scripts/gen-env-secrets.sh" >&2; exit 1; }
if LC_ALL=C grep -q $'\r' .env 2>/dev/null; then
  sed -i 's/\r$//' .env
  echo "  [fix] Converted CRLF -> LF in .env"
fi

set -a; source .env; set +a
chmod 600 .env
[[ -n "${WEBUI_SECRET_KEY:-}" ]] || { echo "ERROR: .env missing WEBUI_SECRET_KEY" >&2; exit 1; }

if [[ "$WITH_LITELLM" == "0" ]]; then
  echo "  Mode A: Reusing your existing customized LiteLLM (bundled litellm/pg/redis SKIPPED)"
  [[ -n "${OPENAI_API_BASE_URL:-}" ]] || { echo "ERROR: set OPENAI_API_BASE_URL in .env to your existing LiteLLM URL (e.g. http://10.x.x.x:4000/v1)" >&2; exit 1; }
  [[ -n "${OPENAI_API_KEY:-}" ]] || { echo "ERROR: set OPENAI_API_KEY in .env to your existing LiteLLM API key" >&2; exit 1; }
else
  echo "  Mode B: Full stack (--with-litellm)"
  for k in LITELLM_MASTER_KEY LITELLM_SALT_KEY LITELLM_DB_PASSWORD POSTGRES_ADMIN_PASSWORD REDIS_PASSWORD LLM_BASE_URL LLM_API_KEY LLM_MODEL; do
    [[ -n "${!k:-}" ]] || { echo "ERROR: --with-litellm requires $k in .env" >&2; exit 1; }
  done
fi

echo "==> [2/5] Generate TLS certs & merged CA bundle for Open WebUI"
PLATFORM_EXTRA_SAN_IP="${PLATFORM_EXTRA_SAN_IP:-}" bash scripts/gen-certs.sh >/dev/null

mkdir -p ca
SYS_CA=""
for c in /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/certs/ca-certificates.crt /etc/ssl/cert.pem; do
  if [[ -f "$c" ]]; then SYS_CA="$c"; break; fi
done

: > ca/webui-bundle.crt
if [[ -n "$SYS_CA" ]]; then
  cat "$SYS_CA" >> ca/webui-bundle.crt
fi
# Merge any extra CA certs placed in ./ca/ (e.g. Part 1 mcp-caddy internal-ca.crt or corp CA)
for extra in ca/*.crt; do
  [[ -e "$extra" ]] || continue
  [[ "$(basename "$extra")" == "webui-bundle.crt" ]] && continue
  cat "$extra" >> ca/webui-bundle.crt
  echo "  Merged CA: $extra -> ca/webui-bundle.crt"
done
if [[ -f caddy/certs/internal-ca.crt ]]; then
  cat caddy/certs/internal-ca.crt >> ca/webui-bundle.crt
fi
if [[ -s ca/webui-bundle.crt ]]; then
  if grep -qE '^WEBUI_CA_BUNDLE=' .env; then
    sed -i 's|^WEBUI_CA_BUNDLE=.*|WEBUI_CA_BUNDLE=/opt/ca/webui-bundle.crt|' .env
  else
    printf '\nWEBUI_CA_BUNDLE=/opt/ca/webui-bundle.crt\n' >> .env
  fi
fi

echo "==> [3/5] Verify compose syntax & local images"
$COMPOSE -f compose.yml config -q

wait_healthy() {
  local svc="$1" timeout="$2" i=0 cid="" st="missing"
  cid=$(eng_cid "$svc")
  [[ -n "$cid" ]] || { echo "  FAIL: container for $svc not found" >&2; return 1; }
  while (( i < timeout )); do
    st=$($CE inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || echo missing)
    [[ "$st" == "healthy" || "$st" == "running" ]] && { echo "  OK: $svc ($st)"; return 0; }
    [[ "$st" == "unhealthy" ]] && { echo "  FAIL: $svc unhealthy" >&2; $CE logs --tail 40 "$cid" >&2; return 1; }
    sleep 2; (( i += 2 ))
  done
  echo "  FAIL: $svc timeout (${timeout}s), state=$st" >&2
  $CE logs --tail 50 "$cid" >&2 || true
  return 1
}

echo "==> [4/5] Start services"
if [[ "$WITH_LITELLM" == "1" ]]; then
  $COMPOSE -f compose.yml --profile litellm up -d platform-postgres platform-redis
  wait_healthy platform-postgres 120
  wait_healthy platform-redis 60
  $COMPOSE -f compose.yml --profile litellm up -d litellm
  wait_healthy litellm 240
  $COMPOSE -f compose.yml --profile litellm up -d open-webui platform-caddy
else
  $COMPOSE -f compose.yml up -d open-webui platform-caddy
fi

wait_healthy platform-caddy 60
echo "  Waiting for open-webui (first startup runs alembic migrations, 1-5 min)..."
wait_healthy open-webui 300

echo "==> [5/5] Summary"
$COMPOSE -f compose.yml ps
PORT="${PLATFORM_HTTPS_PORT:-8443}"
echo
echo "================================================================="
echo "Part 2 (Platform) deployed successfully!"
echo "  Open WebUI : https://${PLATFORM_EXTRA_SAN_IP:-<THIS_HOST_IP>}:${PORT}/"
echo "  LiteLLM    : ${OPENAI_API_BASE_URL:-http://litellm:4000/v1}"
echo "  Next: Register first Admin account, then set ENABLE_SIGNUP=false in .env,"
echo "        and add Part 1 MCP Server (https://<MCP_HOST_IP>:9443/glpi/mcp) in"
echo "        Admin Panel -> Settings -> External Tools."
echo "================================================================="
