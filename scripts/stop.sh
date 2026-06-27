#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
state_dir="${OPENWORDS_STATE_DIR:-$HOME/Library/Application Support/OpenWords}"
pid_file="$state_dir/openwords.pid"
session_name="${OPENWORDS_SCREEN_SESSION:-openwords}"

cd "$repo_dir"
screen_output="$(screen -ls || true)"
stopped=0

if grep -q "[.]${session_name}[[:space:]]" <<< "$screen_output"; then
  screen -S "$session_name" -X quit
  rm -f "$pid_file"
  echo "Stopped OpenWords screen session '$session_name'."
  stopped=1
fi

sleep 0.2

if command -v pkill >/dev/null 2>&1; then
  pkill -f "$repo_dir/.build/.*/openwords" >/dev/null 2>&1 || true
  pkill -f "cd '?$repo_dir'? && ./scripts/run.sh" >/dev/null 2>&1 || true
fi

if [[ "$stopped" == "0" ]]; then
  echo "No OpenWords screen session is running."
fi
