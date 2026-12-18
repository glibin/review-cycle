#!/usr/bin/env bash
# Copy the shared review-cycle core from the Claude Code plugin to the Codex plugin.
#   bash tools/sync-shared.sh          copy
#   bash tools/sync-shared.sh --check  fail if the copies differ (CI)
# Host-specific code lives in each plugin's scripts/host.sh and is never copied.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/plugins/review-cycle"
DST="$ROOT/codex-plugins/review-cycle"
SHARED=(
  scripts/lib.sh scripts/stop-hook.sh scripts/supervisor.sh scripts/start.sh scripts/set.sh
  scripts/watchdog.pl
  prompts/review.md prompts/supervisor.md
  schemas/review.schema.json schemas/supervisor.schema.json
  LICENSE
)
rc=0
for f in "${SHARED[@]}"; do
  if [ "${1:-}" = --check ]; then
    cmp -s "$SRC/$f" "$DST/$f" || { echo "out of sync: $f (run: bash tools/sync-shared.sh)"; rc=1; }
  else
    mkdir -p "$(dirname "$DST/$f")"
    cp "$SRC/$f" "$DST/$f"
  fi
done
[ "${1:-}" = --check ] && [ "$rc" -eq 0 ] && echo "shared files in sync (${#SHARED[@]})"
exit "$rc"
