#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
session_name="${OPENWORDS_SCREEN_SESSION:-openwords}"
was_running=0

cd "$repo_dir"

if (screen -ls || true) | grep -q "[.]${session_name}[[:space:]]"; then
  was_running=1
  ./scripts/stop.sh
fi

if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  git pull --ff-only --tags
else
  echo "Not inside a git checkout; rebuilding the current source tree."
fi

swift package resolve
swift build --product openwords

if [[ "$was_running" == "1" ]]; then
  ./scripts/start-background.sh
fi

swift run openwords --diagnose version
echo "OpenWords update complete."
