#!/usr/bin/env bash
# Save/Load ONLY Part 1 (MCP + sync-worker) images
# Usage:
#   bash scripts/bundle-images-part1.sh list
#   bash scripts/bundle-images-part1.sh save [dir]
#   bash scripts/bundle-images-part1.sh load [dir]
set -euo pipefail
cd "$(dirname "$0")/.."

source scripts/_engine.sh
eng_detect

DIR="${2:-./images}"

IMAGES=(
  caddy:2.8.4-alpine
  postgres:16.4-alpine
  glpi-asset-mcp:0.2.0
  alpine:3.20
)
OPTIONAL=(
  redis:7.4.1-alpine
  ghcr.io/gensecaihq/wazuh-mcp-server:5.0.0
)

sanitize() { printf '%s' "$1" | tr '/:' '__'; }

case "${1:-}" in
  list)
    echo "Required (Part 1 MCP + sync-worker):"
    printf '  %s\n' "${IMAGES[@]}"
    echo "Optional (--profile wazuh):"
    printf '  %s\n' "${OPTIONAL[@]}"
    ;;
  save)
    mkdir -p "$DIR"
    echo "Engine: $ENG_KIND  Output: $DIR"
    : > "$DIR/images.txt"
    for img in "${IMAGES[@]}" "${OPTIONAL[@]}"; do
      if ! $CE image inspect "$img" >/dev/null 2>&1; then
        echo "  [skip missing] $img"
        continue
      fi
      f="$DIR/$(sanitize "$img").tar"
      printf '  %-48s ' "$img"
      if [[ -s "$f" ]]; then echo "exists"; else
        $CE save -o "$f" "$img" && du -h "$f" | cut -f1
      fi
      echo "$img" >> "$DIR/images.txt"
    done
    echo "Total size: $(du -sh "$DIR" | cut -f1)"
    ;;
  load)
    [[ -d "$DIR" ]] || { echo "ERROR: directory not found: $DIR" >&2; exit 1; }
    echo "Engine: $ENG_KIND  Source: $DIR"
    for f in "$DIR"/*.tar; do
      [[ -e "$f" ]] || { echo "ERROR: no .tar files in $DIR" >&2; exit 1; }
      printf '  %-52s ' "$(basename "$f")"
      $CE load -i "$f" >/dev/null 2>&1 && echo "ok" || { echo "FAILED"; exit 1; }
    done
    echo "Verifying Part 1 required images:"
    bad=0
    for img in "${IMAGES[@]}"; do
      if $CE image inspect "$img" >/dev/null 2>&1; then
        echo "  OK  $img"
      else
        echo "  MISSING  $img (try: $CE tag docker.io/library/$img $img)"
        bad=1
      fi
    done
    [[ "$bad" -eq 0 ]] || exit 1
    echo "All Part 1 images ready."
    ;;
  *)
    echo "Usage: bash scripts/bundle-images-part1.sh {list|save|load} [dir]"
    exit 1
    ;;
esac
