#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
bin_dir="${OPENWORDS_BIN_DIR:-$HOME/.local/bin}"
config_dir="${OPENWORDS_CONFIG_DIR:-$HOME/.config/openwords}"
state_dir="${OPENWORDS_STATE_DIR:-$HOME/Library/Application Support/OpenWords}"

cd "$repo_dir"
./scripts/stop.sh || true

rm -f \
  "$bin_dir/openwords" \
  "$bin_dir/openwords-start" \
  "$bin_dir/openwords-stop" \
  "$bin_dir/openwords-update" \
  "$bin_dir/openwords-uninstall"

if [[ "${1:-}" == "--purge" ]]; then
  rm -rf "$config_dir" "$state_dir"
  echo "Removed OpenWords commands, config, logs, and state."
else
  echo "Removed OpenWords commands. Config and logs were left in place."
  echo "Run ./scripts/uninstall.sh --purge to remove $config_dir and $state_dir."
fi
