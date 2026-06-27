#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
config_dir="${OPENWORDS_CONFIG_DIR:-$HOME/.config/openwords}"
env_file="${OPENWORDS_ENV_FILE:-$config_dir/openwords.env}"

ensure_config() {
  mkdir -p "$config_dir"
  if [[ ! -f "$env_file" ]]; then
    cat > "$env_file" <<'EOF'
OPENWORDS_BACKEND=parakeet
OPENWORDS_MODEL_PRESET=parakeet-v3
OPENWORDS_PARAKEET_VERSION=v3
OPENWORDS_LANGUAGE=en
OPENWORDS_POWER_MODE=balanced
OPENWORDS_BATTERY_AUTO_SAVER=1
OPENWORDS_BATTERY_SAVER_THRESHOLD=20
EOF
  fi

  grep -q '^OPENWORDS_BATTERY_AUTO_SAVER=' "$env_file" || printf '%s\n' 'OPENWORDS_BATTERY_AUTO_SAVER=1' >> "$env_file"
  grep -q '^OPENWORDS_BATTERY_SAVER_THRESHOLD=' "$env_file" || printf '%s\n' 'OPENWORDS_BATTERY_SAVER_THRESHOLD=20' >> "$env_file"
}

set_config_value() {
  local key="$1"
  local value="$2"
  ensure_config
  if grep -q "^${key}=" "$env_file"; then
    sed -i '' "s|^${key}=.*|${key}=${value}|" "$env_file"
  else
    printf '%s=%s\n' "$key" "$value" >> "$env_file"
  fi
}

show_help() {
  cat <<'EOF'
OpenWords commands:
  openwords run                         Run the listener in the foreground
  openwords start                       Start the background listener
  openwords stop                        Stop the background listener
  openwords restart                     Restart the background listener
  openwords status                      Show listener status
  openwords update                      Pull, rebuild, and restart if needed
  openwords version                     Print the app version
  openwords doctor                      Check install, config, model, and permissions

Model commands:
  openwords models list                 Show supported batch model presets
  openwords models current              Show current model config
  openwords models use <preset>         Switch model preset
  openwords models use recommended      Pick a preset from local hardware and battery
  openwords recommend                   Show the recommended preset and why

Batch model presets:
  parakeet-v3             Default. Best quality/speed/battery balance for Apple Silicon.
  parakeet-v2             English-only Parakeet; try for English recall.
  parakeet-110m           Lightest Parakeet option; best battery/memory profile.
  apple-speech            Apple on-device Speech; macOS 26+.
  whisper-large-v3        WhisperKit high-accuracy fallback; heavier.
  whisper-large-v3-turbo  WhisperKit speed-oriented fallback; heavier than Parakeet.
EOF
}

hardware_profile_json() {
  system_profiler SPHardwareDataType -json 2>/dev/null || true
}

memory_gb() {
  if [[ -n "${OPENWORDS_MEMORY_GB_OVERRIDE:-}" ]]; then
    echo "$OPENWORDS_MEMORY_GB_OVERRIDE"
    return
  fi

  hardware_profile_json \
    | awk -F'"' '/"physical_memory"/ { print $4; exit }' \
    | awk '{ print int($1) }'
}

chip_name() {
  hardware_profile_json \
    | awk -F'"' '/"chip_type"/ { print $4; exit }'
}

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

battery_saver_threshold() {
  local value
  value="${OPENWORDS_BATTERY_SAVER_THRESHOLD:-}"
  if [[ -z "$value" && -f "$env_file" ]]; then
    value="$(awk -F= '/^OPENWORDS_BATTERY_SAVER_THRESHOLD=/ { print $2; exit }' "$env_file")"
  fi
  echo "${value:-20}"
}

recommended_preset() {
  local ram_gb="${1:-}"
  local on_battery="${2:-0}"
  local percent="${3:-100}"
  local threshold="${4:-$(battery_saver_threshold)}"

  [[ "$threshold" =~ ^[0-9]+$ ]] || threshold=20
  [[ "$percent" =~ ^[0-9]+$ ]] || percent=100

  if [[ -n "$ram_gb" && "$ram_gb" -le 8 ]]; then
    echo "parakeet-110m"
    return
  fi

  if [[ "$on_battery" == "1" && -n "$percent" && "$percent" -lt "$threshold" ]]; then
    echo "parakeet-110m"
    return
  fi

  echo "parakeet-v3"
}

minimum_ram_for_preset() {
  case "$1" in
    parakeet-110m|apple-speech)
      echo 0
      ;;
    parakeet-v3|parakeet-v2)
      echo 8
      ;;
    whisper-large-v3|whisper-large-v3-turbo)
      echo 24
      ;;
    *)
      echo 999
      ;;
  esac
}

is_model_supported() {
  local preset="$1"
  local ram_gb="${2:-}"
  local minimum
  minimum="$(minimum_ram_for_preset "$preset")"

  if [[ -z "$ram_gb" ]]; then
    return 0
  fi

  [[ "$ram_gb" -ge "$minimum" ]]
}

support_note() {
  local preset="$1"
  local ram_gb="${2:-unknown}"
  local minimum
  minimum="$(minimum_ram_for_preset "$preset")"

  if [[ "$minimum" == "0" ]]; then
    echo "available"
  elif [[ "$ram_gb" == "unknown" ]]; then
    echo "requires ${minimum}GB RAM; unable to verify"
  elif [[ "$ram_gb" -ge "$minimum" ]]; then
    echo "available"
  else
    echo "blocked: requires ${minimum}GB RAM, found ${ram_gb}GB"
  fi
}

recommend_model() {
  local ram_gb chip percent on_battery preset threshold
  ram_gb="$(memory_gb)"
  chip="$(chip_name)"
  percent="$(battery_percent)"
  threshold="$(battery_saver_threshold)"
  on_battery=0
  if is_on_battery; then
    on_battery=1
  fi
  preset="$(recommended_preset "$ram_gb" "$on_battery" "${percent:-100}" "$threshold")"

  echo "Recommended preset: $preset"
  echo "Chip: ${chip:-unknown}"
  echo "Memory: ${ram_gb:-unknown} GB"
  echo "Battery saver threshold: ${threshold}%"
  if [[ "$on_battery" == "1" ]]; then
    echo "Power: battery (${percent:-unknown}%)"
  else
    echo "Power: AC or unknown"
  fi
  echo

  case "$preset" in
    parakeet-110m)
      echo "Why: this machine or current battery state favors the lightest local batch model."
      ;;
    parakeet-v3)
      echo "Why: this machine can use the balanced default without starting from a heavier Whisper preset."
      ;;
  esac
}

list_models() {
  local ram_gb
  ram_gb="$(memory_gb)"
  printf "%-24s %-12s %-10s %s\n" "Preset" "Backend" "Power" "Availability"
  printf "%-24s %-12s %-10s %s\n" "parakeet-v3" "parakeet" "balanced" "$(support_note parakeet-v3 "$ram_gb")"
  printf "%-24s %-12s %-10s %s\n" "parakeet-v2" "parakeet" "balanced" "$(support_note parakeet-v2 "$ram_gb")"
  printf "%-24s %-12s %-10s %s\n" "parakeet-110m" "parakeet" "saver" "$(support_note parakeet-110m "$ram_gb")"
  printf "%-24s %-12s %-10s %s\n" "apple-speech" "apple" "saver" "$(support_note apple-speech "$ram_gb")"
  printf "%-24s %-12s %-10s %s\n" "whisper-large-v3" "whisperkit" "high" "$(support_note whisper-large-v3 "$ram_gb")"
  printf "%-24s %-12s %-10s %s\n" "whisper-large-v3-turbo" "whisperkit" "high" "$(support_note whisper-large-v3-turbo "$ram_gb")"
}

use_model() {
  local preset="${1:-}"
  if [[ -z "$preset" ]]; then
    echo "Usage: openwords models use <preset>" >&2
    exit 1
  fi

  if [[ "$preset" == "recommended" ]]; then
    local ram_gb percent on_battery
    ram_gb="$(memory_gb)"
    percent="$(battery_percent)"
    on_battery=0
    if is_on_battery; then
      on_battery=1
    fi
    preset="$(recommended_preset "$ram_gb" "$on_battery" "${percent:-100}" "$(battery_saver_threshold)")"
    echo "Recommended preset is $preset."
  fi

  local ram_gb
  ram_gb="$(memory_gb)"
  if ! is_model_supported "$preset" "$ram_gb"; then
    echo "Refusing to select $preset: $(support_note "$preset" "$ram_gb")." >&2
    echo "Use parakeet-110m or apple-speech on this Mac." >&2
    exit 1
  fi

  case "$preset" in
    parakeet-v3)
      set_config_value OPENWORDS_BACKEND parakeet
      set_config_value OPENWORDS_MODEL_PRESET parakeet-v3
      set_config_value OPENWORDS_PARAKEET_VERSION v3
      set_config_value OPENWORDS_POWER_MODE balanced
      ;;
    parakeet-v2)
      set_config_value OPENWORDS_BACKEND parakeet
      set_config_value OPENWORDS_MODEL_PRESET parakeet-v2
      set_config_value OPENWORDS_PARAKEET_VERSION v2
      set_config_value OPENWORDS_POWER_MODE balanced
      ;;
    parakeet-110m)
      set_config_value OPENWORDS_BACKEND parakeet
      set_config_value OPENWORDS_MODEL_PRESET parakeet-110m
      set_config_value OPENWORDS_PARAKEET_VERSION 110m
      set_config_value OPENWORDS_POWER_MODE saver
      ;;
    apple-speech)
      set_config_value OPENWORDS_BACKEND apple
      set_config_value OPENWORDS_MODEL_PRESET apple-speech
      set_config_value OPENWORDS_POWER_MODE saver
      ;;
    whisper-large-v3)
      set_config_value OPENWORDS_BACKEND whisperkit
      set_config_value OPENWORDS_MODEL_PRESET whisper-large-v3
      set_config_value OPENWORDS_MODEL large-v3-v20240930_626MB
      set_config_value OPENWORDS_POWER_MODE high
      ;;
    whisper-large-v3-turbo)
      set_config_value OPENWORDS_BACKEND whisperkit
      set_config_value OPENWORDS_MODEL_PRESET whisper-large-v3-turbo
      set_config_value OPENWORDS_MODEL large-v3-v20240930_turbo_632MB
      set_config_value OPENWORDS_POWER_MODE high
      ;;
    *)
      echo "Unknown model preset: $preset" >&2
      list_models >&2
      exit 1
      ;;
  esac

  echo "OpenWords model preset set to $preset."
  echo "Run 'openwords restart' for the running listener to pick it up."
}

current_model() {
  ensure_config
  grep -E '^(OPENWORDS_BACKEND|OPENWORDS_MODEL_PRESET|OPENWORDS_PARAKEET_VERSION|OPENWORDS_MODEL|OPENWORDS_LANGUAGE|OPENWORDS_POWER_MODE|OPENWORDS_BATTERY_AUTO_SAVER|OPENWORDS_BATTERY_SAVER_THRESHOLD)=' "$env_file" || true
}

status() {
  local session_name="${OPENWORDS_SCREEN_SESSION:-openwords}"
  if (screen -ls || true) | grep -q "[.]${session_name}[[:space:]]"; then
    echo "OpenWords is running in screen session '$session_name'."
  else
    echo "OpenWords is not running."
  fi
}

doctor() {
  local bin_path recommended

  recommended="$(
    local ram_gb percent on_battery
    ram_gb="$(memory_gb)"
    percent="$(battery_percent)"
    on_battery=0
    if is_on_battery; then
      on_battery=1
    fi
    recommended_preset "$ram_gb" "$on_battery" "${percent:-100}" "$(battery_saver_threshold)"
  )"

  echo "OpenWords Doctor"
  echo
  echo "Install:"
  bin_path="$(command -v openwords || true)"
  if [[ -n "$bin_path" ]]; then
    echo "  CLI: $bin_path"
  else
    echo "  CLI: not on PATH"
    echo "  Next: run ./scripts/install.sh, then add ~/.local/bin to PATH if needed."
  fi

  echo
  echo "Config:"
  echo "  File: $env_file"
  current_model | sed 's/^/  /'

  echo
  echo "Recommendation:"
  recommend_model | sed 's/^/  /'
  echo "  Apply: openwords models use recommended && openwords restart"

  echo
  echo "Listener:"
  status | sed 's/^/  /'
  echo "  Start: openwords start"
  echo "  Stop: openwords stop"

  echo
  echo "Permissions:"
  echo "  Required in System Settings > Privacy & Security:"
  echo "  - Microphone"
  echo "  - Accessibility"
  echo "  - Input Monitoring, if macOS asks for it"
  echo "  Check: swift run openwords --diagnose permissions"

  echo
  echo "Behavior:"
  echo "  Battery saver can auto-use parakeet-110m at listener startup below the configured threshold."
  echo "  It does not switch in the middle of an active dictation."
  echo "  Reason: changing models can trigger a reload/download and surprise an active dictation."
}

ensure_config

case "${1:-help}" in
  run)
    shift
    exec "$repo_dir/scripts/run.sh" "$@"
    ;;
  start)
    exec "$repo_dir/scripts/start-background.sh"
    ;;
  stop)
    exec "$repo_dir/scripts/stop.sh"
    ;;
  restart)
    "$repo_dir/scripts/stop.sh"
    exec "$repo_dir/scripts/start-background.sh"
    ;;
  status)
    status
    ;;
  update)
    exec "$repo_dir/scripts/update.sh"
    ;;
  version)
    cd "$repo_dir"
    exec swift run openwords --diagnose version
    ;;
  doctor)
    doctor
    ;;
  recommend)
    recommend_model
    ;;
  models)
    case "${2:-}" in
      list)
        list_models
        ;;
      current)
        current_model
        ;;
      use)
        use_model "${3:-}"
        ;;
      *)
        echo "Usage: openwords models list|current|use <preset|recommended>" >&2
        exit 1
        ;;
    esac
    ;;
  help|--help|-h)
    show_help
    ;;
  *)
    echo "Unknown command: $1" >&2
    show_help >&2
    exit 1
    ;;
esac
