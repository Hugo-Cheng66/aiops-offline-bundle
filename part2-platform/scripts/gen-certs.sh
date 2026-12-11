#!/usr/bin/env bash
# Generate self-signed internal CA and server cert for Part 2 platform-caddy
set -euo pipefail
cd "$(dirname "$0")/.."
CERTS=caddy/certs
mkdir -p "$CERTS"

DAYS_CA=3650
DAYS_LEAF=825

if [[ -f "$CERTS/internal-ca.key" ]]; then
  echo "[skip] Platform internal CA already exists"
else
  openssl req -x509 -newkey rsa:4096 -sha256 -days "$DAYS_CA" -nodes \
    -keyout "$CERTS/internal-ca.key" \
    -out "$CERTS/internal-ca.crt" \
    -subj "/CN=AIOps Platform Internal CA/O=AiopsPlatform" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:0" \
    -addext "keyUsage=critical,keyCertSign,cRLSign"
  chmod 600 "$CERTS/internal-ca.key"
  echo "[ok] Platform internal CA generated"
fi

cat > "$CERTS/openssl.cnf" <<'EOF'
[req]
distinguished_name = dn
req_extensions     = v3_req
prompt             = no
[dn]
CN = aiops-platform.local
O  = AiopsPlatform
[v3_req]
subjectAltName   = @alt
keyUsage         = critical,digitalSignature,keyEncipherment
extendedKeyUsage = serverAuth
[alt]
DNS.1 = aiops-platform.local
DNS.2 = localhost
DNS.3 = host.docker.internal
DNS.4 = host.containers.internal
DNS.5 = platform-caddy
IP.1  = 127.0.0.1
IP.2  = ::1
EOF

if [[ -n "${PLATFORM_EXTRA_SAN_IP:-}" ]]; then
  echo "IP.3  = ${PLATFORM_EXTRA_SAN_IP}" >> "$CERTS/openssl.cnf"
fi

openssl req -newkey rsa:2048 -sha256 -nodes \
  -keyout "$CERTS/platform.key" \
  -out "$CERTS/platform.csr" \
  -config "$CERTS/openssl.cnf"

openssl x509 -req -sha256 -days "$DAYS_LEAF" \
  -in "$CERTS/platform.csr" \
  -CA "$CERTS/internal-ca.crt" -CAkey "$CERTS/internal-ca.key" -CAcreateserial \
  -out "$CERTS/platform.crt" \
  -extfile "$CERTS/openssl.cnf" -extensions v3_req

rm -f "$CERTS/platform.csr"
chmod 600 "$CERTS/platform.key"
echo "[ok] Platform server cert generated ($CERTS/platform.crt)"
openssl x509 -in "$CERTS/platform.crt" -noout -subject -dates -ext subjectAltName
