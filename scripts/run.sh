#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
env_file="${OPENWORDS_ENV_FILE:-$HOME/.config/openwords/openwords.env}"

if [[ -f "$env_file" ]]; then
  set -a
  # shellcheck source=/dev/null
  source "$env_file"
  set +a
fi

battery_summary() {
  pmset -g batt 2>/dev/null || true
}

is_on_battery() {
  if [[ -n "${OPENWORDS_ON_BATTERY_OVERRIDE:-}" ]]; then
    [[ "$OPENWORDS_ON_BATTERY_OVERRIDE" == "1" ]]
    return
  fi
  battery_summary | grep -q "Battery Power"
}

battery_percent() {
  if [[ -n "${OPENWORDS_BATTERY_PERCENT_OVERRIDE:-}" ]]; then
    echo "$OPENWORDS_BATTERY_PERCENT_OVERRIDE"
    return
  fi
  battery_summary | awk -F';' '/InternalBattery/ { gsub(/[^0-9]/, "", $1); print $1; exit }'
}

apply_battery_saver() {
  local enabled="${OPENWORDS_BATTERY_AUTO_SAVER:-1}"
  local threshold="${OPENWORDS_BATTERY_SAVER_THRESHOLD:-20}"
  local percent

  [[ "$threshold" =~ ^[0-9]+$ ]] || threshold=20

  case "$enabled" in
    1|true|TRUE|yes|YES|on|ON) ;;
    *) return ;;
  esac

  if ! is_on_battery; then
    return
  fi

  percent="$(battery_percent)"
  [[ "$percent" =~ ^[0-9]+$ ]] || return
  if [[ -z "$percent" || "$percent" -ge "$threshold" ]]; then
    return
  fi

  export OPENWORDS_BACKEND=parakeet
  export OPENWORDS_MODEL_PRESET=parakeet-110m
  export OPENWORDS_PARAKEET_VERSION=110m
  export OPENWORDS_POWER_MODE=saver
  echo "OpenWords battery saver: using parakeet-110m because battery is ${percent}% (< ${threshold}%)."
}

apply_battery_saver

cd "$repo_dir"
exec swift run openwords "$@"
