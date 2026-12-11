#!/usr/bin/env bash
# Save/Load Part 2 (Open WebUI + Caddy + Optional LiteLLM/Postgres/Redis) images
# Usage:
#   bash scripts/bundle-images-part2.sh list
#   bash scripts/bundle-images-part2.sh save [dir] [--webui-only]
#   bash scripts/bundle-images-part2.sh load [dir]
set -euo pipefail
cd "$(dirname "$0")/.."

source scripts/_engine.sh
eng_detect

DIR="${2:-./images}"

WEBUI_IMAGES=(
  caddy:2.8.4-alpine
  ghcr.io/open-webui/open-webui:v0.6.36
)
LITELLM_IMAGES=(
  ghcr.io/berriai/litellm:v1.84.2
  postgres:16.4-alpine
  redis:7.4.1-alpine
)

sanitize() { printf '%s' "$1" | tr '/:' '__'; }

case "${1:-}" in
  list)
    echo "Mode A (WebUI + Caddy only, reusing existing LiteLLM):"
    printf '  %s\n' "${WEBUI_IMAGES[@]}"
    echo "Mode B (+ bundled LiteLLM / Postgres / Redis):"
    printf '  %s\n' "${LITELLM_IMAGES[@]}"
    ;;
  save)
    mkdir -p "$DIR"
    echo "Engine: $ENG_KIND  Output: $DIR"
    : > "$DIR/images.txt"
    LIST=("${WEBUI_IMAGES[@]}")
    if [[ " $* " != *" --webui-only "* ]]; then
      LIST+=("${LITELLM_IMAGES[@]}")
    fi
    for img in "${LIST[@]}"; do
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
    echo "Verifying Mode A required images (WebUI + Caddy):"
    bad=0
    for img in "${WEBUI_IMAGES[@]}"; do
      if $CE image inspect "$img" >/dev/null 2>&1; then
        echo "  OK  $img"
      else
        echo "  MISSING  $img"
        bad=1
      fi
    done
    [[ "$bad" -eq 0 ]] || exit 1
    echo "All required Part 2 images ready."
    ;;
  *)
    echo "Usage: bash scripts/bundle-images-part2.sh {list|save|load} [dir] [--webui-only]"
    exit 1
    ;;
esac
