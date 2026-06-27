#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
state_dir="${OPENWORDS_STATE_DIR:-$HOME/Library/Application Support/OpenWords}"
pid_file="$state_dir/openwords.pid"
session_name="${OPENWORDS_SCREEN_SESSION:-openwords}"

cd "$repo_dir"
mkdir -p "$state_dir"
swift build --product openwords

screen_output="$(screen -ls || true)"

if grep -q "[.]${session_name}[[:space:]]" <<< "$screen_output"; then
  echo "OpenWords is already running in screen session '$session_name'."
  exit 0
fi

screen -dmS "$session_name" /bin/zsh -lc "cd '$repo_dir' && ./scripts/run.sh"
(screen -ls || true) | grep "[.]${session_name}[[:space:]]" | awk '{print $1}' > "$pid_file"
echo "OpenWords started in detached screen session '$session_name'."
echo "Attach with: screen -r $session_name"
echo "Stop with: ./scripts/stop.sh"
