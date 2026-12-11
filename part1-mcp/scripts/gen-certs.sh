#!/usr/bin/env bash
# Generate self-signed internal CA and server cert for Part 1 mcp-caddy
set -euo pipefail
cd "$(dirname "$0")/.."
CERTS=caddy/certs
mkdir -p "$CERTS"

DAYS_CA=3650
DAYS_LEAF=825

if [[ -f "$CERTS/internal-ca.key" ]]; then
  echo "[skip] MCP internal CA already exists"
else
  openssl req -x509 -newkey rsa:4096 -sha256 -days "$DAYS_CA" -nodes \
    -keyout "$CERTS/internal-ca.key" \
    -out "$CERTS/internal-ca.crt" \
    -subj "/CN=AIOps MCP Internal CA/O=AiopsMCP" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
    -addext "keyUsage=critical,keyCertSign,cRLSign"
  chmod 600 "$CERTS/internal-ca.key"
  echo "[ok] MCP internal CA generated"
fi

cat > "$CERTS/openssl.cnf" <<'EOF'
[req]
distinguished_name = dn
req_extensions     = v3_req
prompt             = no
[dn]
CN = aiops-mcp.local
O  = AiopsMCP
[v3_req]
subjectAltName   = @alt
keyUsage         = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
[alt]
DNS.1 = aiops-mcp.local
DNS.2 = localhost
DNS.3 = host.docker.internal
DNS.4 = host.containers.internal
DNS.5 = mcp-caddy
IP.1  = 127.0.0.1
IP.2  = ::1
EOF

if [[ -n "${MCP_EXTRA_SAN_IP:-}" ]]; then
  echo "IP.3  = ${MCP_EXTRA_SAN_IP}" >> "$CERTS/openssl.cnf"
fi

openssl req -newkey rsa:2048 -sha256 -nodes \
  -keyout "$CERTS/mcp.key" \
  -out "$CERTS/mcp.csr" \
  -config "$CERTS/openssl.cnf"

openssl x509 -req -sha256 -days "$DAYS_LEAF" \
  -in "$CERTS/mcp.csr" \
  -CA "$CERTS/internal-ca.crt" -CAkey "$CERTS/internal-ca.key" -CAcreateserial \
  -out "$CERTS/mcp.crt" \
  -extfile "$CERTS/openssl.cnf" -extensions v3_req

rm -f "$CERTS/mcp.csr"
chmod 600 "$CERTS/mcp.key"
echo "[ok] MCP server cert generated ($CERTS/mcp.crt)"
openssl x509 -in "$CERTS/mcp.crt" -noout -subject -dates -ext subjectAltName
