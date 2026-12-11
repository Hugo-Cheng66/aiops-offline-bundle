#!/usr/bin/env bash
# Generate random secrets for Part 1 (MCP + sync-worker) .env and env/*.env
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ! -f .env ]]; then
  cp env/.env.example .env
  sed -i 's/\r$//' .env 2>/dev/null || true
  echo "Created .env from env/.env.example"
fi

for ex in env/*.env.example; do
  [[ -e "$ex" ]] || continue
  tgt="${ex%.example}"
  if [[ ! -f "$tgt" ]]; then
    cp "$ex" "$tgt"
    sed -i 's/\r$//' "$tgt" 2>/dev/null || true
    echo "Created $tgt from $ex"
  fi
done

python3 - .env env/wazuh-mcp.env <<'PY'
import base64, io, os, re, secrets, sys

ALPHABET = "abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789"
CRED = re.compile(r"^(?:[A-Z0-9_]*PASSWORD|[A-Z0-9_]*SECRET|[A-Z0-9_]*_KEY|GLPI_MCP_GATEWAY_TOKEN)$")
KEEP = {"GLPI_APP_TOKEN", "GLPI_USER_TOKEN", "WAZUH_PASS"}

for path in sys.argv[1:]:
    if not os.path.isfile(path):
        continue
    raw = io.open(path, encoding="utf-8", newline="").read().replace("\r\n", "\n")
    lines = raw.split("\n")
    changed = []
    for i, ln in enumerate(lines):
        m = re.match(r"^([A-Z][A-Z0-9_]*)=(.*)$", ln)
        if not m:
            continue
        name, val = m.group(1), m.group(2).strip()
        if name in KEEP or not CRED.match(name) or val:
            continue
        if name == "MCP_API_KEY":
            new = "wazuh_" + base64.urlsafe_b64encode(secrets.token_bytes(32)).decode().rstrip("=")
        else:
            new = "".join(secrets.choice(ALPHABET) for _ in range(28))
        lines[i] = f"{name}={new}"
        changed.append(name)
    out = "\n".join(lines)
    if not out.endswith("\n"):
        out += "\n"
    io.open(path, "w", encoding="utf-8", newline="").write(out)
    print(f"{path}: generated {len(changed)} secrets" + (f" ({', '.join(changed)})" if changed else ""))
PY

chmod 600 .env env/*.env
echo "Done. Next: edit .env (GLPI_HOST_NAME/IP, MCP_EXTRA_SAN_IP, GLPI_CA_BUNDLE) and env/glpi-mcp.env (GLPI_BASE_URL, tokens)."
