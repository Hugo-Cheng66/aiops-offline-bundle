#!/usr/bin/env bash
# Generate random secrets for Part 2 (Platform) .env
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ ! -f .env ]]; then
  cp env/.env.example .env
  sed -i 's/\r$//' .env 2>/dev/null || true
  echo "Created .env from env/.env.example"
fi

python3 - .env <<'PY'
import io, re, secrets, sys

ALPHABET = "abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789"
CRED = re.compile(r"^(?:[A-Z0-9_]*PASSWORD|[A-Z0-9_]*SECRET|[A-Z0-9_]*_KEY)$")
EXTERNAL = {"OPENAI_API_KEY", "LLM_API_KEY"}

path = sys.argv[1]
raw = io.open(path, encoding="utf-8", newline="").read().replace("\r\n", "\n")
lines = raw.split("\n")
changed = []
for i, ln in enumerate(lines):
    m = re.match(r"^([A-Z][A-Z0-9_]*)=(.*)$", ln)
    if not m:
        continue
    name, val = m.group(1), m.group(2).strip()
    if name in EXTERNAL or not CRED.match(name) or val:
        continue
    new = "".join(secrets.choice(ALPHABET) for _ in range(28))
    if name == "LITELLM_MASTER_KEY":
        new = "sk-" + new
    lines[i] = f"{name}={new}"
    changed.append(name)

out = "\n".join(lines)
if not out.endswith("\n"):
    out += "\n"
io.open(path, "w", encoding="utf-8", newline="").write(out)
print(f"{path}: generated {len(changed)} secrets" + (f" ({', '.join(changed)})" if changed else ""))
PY

chmod 600 .env
echo "Done. Mode A (reuse existing LiteLLM): set OPENAI_API_BASE_URL and OPENAI_API_KEY in .env."
