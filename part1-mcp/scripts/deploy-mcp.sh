#!/usr/bin/env bash
# =============================================================================
# Part 1 One-Step Deployer: Standalone MCP + sync-worker Stack
# Safe to run alongside an already-deployed customized LiteLLM / Open WebUI.
# Usage: bash scripts/deploy-mcp.sh [--rebuild]
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

source scripts/_engine.sh
eng_detect

echo "==> [1/6] Pre-flight checks"
eng_banner
eng_selinux_note

[[ -f .env ]] || { echo "ERROR: missing .env. Run: bash scripts/gen-env-secrets.sh" >&2; exit 1; }
[[ -f env/glpi-mcp.env ]] || { echo "ERROR: missing env/glpi-mcp.env" >&2; exit 1; }

for _f in .env env/*.env; do
  [[ -f "$_f" ]] || continue
  if LC_ALL=C grep -q $'\r' "$_f" 2>/dev/null; then
    sed -i 's/\r$//' "$_f"
    echo "  [fix] Converted CRLF -> LF in $_f"
  fi
done

set -a; source .env; set +a
chmod 600 .env env/*.env

for k in POSTGRES_ADMIN_PASSWORD SYNC_WORKER_DB_PASSWORD GLPI_MCP_DB_PASSWORD PG_MONITOR_PASSWORD GLPI_MCP_GATEWAY_TOKEN; do
  [[ -n "${!k:-}" ]] || { echo "ERROR: .env missing $k" >&2; exit 1; }
done
[[ "$SYNC_WORKER_DB_PASSWORD" != "$GLPI_MCP_DB_PASSWORD" ]] || { echo "ERROR: SYNC_WORKER_DB_PASSWORD and GLPI_MCP_DB_PASSWORD must differ" >&2; exit 1; }
[[ "$POSTGRES_ADMIN_PASSWORD" != "$SYNC_WORKER_DB_PASSWORD" ]] || { echo "ERROR: POSTGRES_ADMIN_PASSWORD must differ from business roles" >&2; exit 1; }

GLPI_URL=$(grep -E '^GLPI_BASE_URL=' env/glpi-mcp.env | head -1 | cut -d= -f2-)
GLPI_ALIAS="${GLPI_HOST_NAME:-glpi}"
if [[ -z "$GLPI_URL" || ! "$GLPI_URL" =~ ^https?://${GLPI_ALIAS}[:/] ]]; then
  echo "ERROR: env/glpi-mcp.env GLPI_BASE_URL ($GLPI_URL) hostname must match .env GLPI_HOST_NAME ($GLPI_ALIAS)" >&2
  exit 1
fi
echo "  OK: secrets, DB role separation, and GLPI hostname alias verified"

echo "==> [2/6] Generate TLS certs & reports directory"
MCP_EXTRA_SAN_IP="${MCP_EXTRA_SAN_IP:-}" bash scripts/gen-certs.sh >/dev/null
REPORTS_DIR="${GLPI_REPORTS_HOST_PATH:-./volumes/glpi-reports}"
mkdir -p "$REPORTS_DIR"
chmod 777 "$REPORTS_DIR" 2>/dev/null || true
echo "  OK: certs and reports dir ($REPORTS_DIR) ready"

echo "==> [3/6] Verify compose syntax & local images (offline-friendly)"
$COMPOSE -f compose.yml config -q
for img in caddy:2.8.4-alpine postgres:16.4-alpine glpi-asset-mcp:0.2.0; do
  if ! $CE image inspect "$img" >/dev/null 2>&1; then
    if [[ "$img" == "glpi-asset-mcp:0.2.0" ]]; then
      echo "  Building glpi-asset-mcp:0.2.0..."
      $COMPOSE -f compose.yml build glpi-mcp
    else
      echo "  Pulling $img..."
      $CE pull "$img"
    fi
  fi
done
if [[ " $* " == *" --rebuild "* ]]; then
  $COMPOSE -f compose.yml build glpi-mcp
fi
echo "  OK: all Part 1 images present"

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

echo "==> [4/6] Start mcp-postgres (aiops asset_cache DB)"
$COMPOSE -f compose.yml up -d mcp-postgres
wait_healthy mcp-postgres 120

echo "==> [5/6] Start glpi-mcp, sync-worker, mcp-caddy (and optional wazuh-mcp)"
WAZUH_ON=0
if [[ -f env/wazuh-mcp.env ]] && grep -qE '^WAZUH_PASS=.+' env/wazuh-mcp.env 2>/dev/null; then
  WAZUH_ON=1
fi
if [[ "$WAZUH_ON" == "1" ]]; then
  $COMPOSE -f compose.yml --profile wazuh up -d mcp-redis wazuh-mcp glpi-mcp sync-worker mcp-caddy
else
  echo "  [skip] env/wazuh-mcp.env WAZUH_PASS is empty -> skipping wazuh-mcp & mcp-redis"
  $COMPOSE -f compose.yml up -d glpi-mcp sync-worker mcp-caddy
fi

wait_healthy glpi-mcp 120
wait_healthy mcp-caddy 60

CADDY_CID=$(eng_cid mcp-caddy)
if [[ -n "$CADDY_CID" ]]; then
  $CE exec "$CADDY_CID" caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null 2>&1 \
    || $CE restart "$CADDY_CID" >/dev/null 2>&1 || true
fi

echo "==> [6/6] Post-deploy live verification"
PORT="${MCP_HTTPS_PORT:-9443}"
CODE=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 10 \
  --resolve "aiops-mcp.local:${PORT}:127.0.0.1" "https://aiops-mcp.local:${PORT}/glpi/mcp")
if [[ "$CODE" == "401" ]]; then
  echo "  OK: mcp-caddy -> glpi-mcp auth gate active (HTTP 401 without Bearer)"
else
  echo "  FAIL: expected HTTP 401 on /glpi/mcp without token, got $CODE" >&2
  exit 1
fi

sleep 5
METRICS_PORT="${SYNC_METRICS_HOST_PORT:-9101}"
if curl -sf --max-time 5 "http://127.0.0.1:${METRICS_PORT}/metrics" 2>/dev/null | grep -q 'glpi_sync_lag_seconds'; then
  echo "  OK: sync-worker metrics active on 127.0.0.1:${METRICS_PORT}/metrics"
else
  echo "  WARN: sync-worker metrics not yet ready on 127.0.0.1:${METRICS_PORT}/metrics (check logs)" >&2
fi

if $CE image inspect alpine:3.20 >/dev/null 2>&1; then
  if $CE run --rm --pull=never --network aiops_mcp_data --entrypoint sh alpine:3.20 \
       -c 'nc -z -w2 glpi-mcp 8000' >/dev/null 2>&1; then
    echo "  FAIL: aiops_mcp_data can reach glpi-mcp:8000 (bypass!)" >&2
    exit 1
  else
    echo "  OK: aiops_mcp_data cannot bypass mcp-caddy to reach glpi-mcp:8000"
  fi
fi

$COMPOSE -f compose.yml ps
echo
echo "================================================================="
echo "Part 1 (MCP + sync-worker) deployed successfully!"
echo "  MCP Endpoint : https://${MCP_EXTRA_SAN_IP:-<THIS_HOST_IP>}:${PORT}/glpi/mcp"
echo "  Auth Type    : Bearer (token in .env -> GLPI_MCP_GATEWAY_TOKEN)"
echo "  Internal CA  : $(pwd)/caddy/certs/internal-ca.crt"
echo "  Sync Metrics : http://127.0.0.1:${METRICS_PORT}/metrics"
echo "================================================================="
