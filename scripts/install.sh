#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
bin_dir="${OPENWORDS_BIN_DIR:-$HOME/.local/bin}"
config_dir="${OPENWORDS_CONFIG_DIR:-$HOME/.config/openwords}"
env_file="$config_dir/openwords.env"

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Missing required command: $1" >&2
    exit 1
  fi
}

write_wrapper() {
  local name="$1"
  local target="$2"
  local path="$bin_dir/$name"

  cat > "$path" <<EOF
#!/usr/bin/env bash
set -euo pipefail
cd "$repo_dir"
exec "$target" "\$@"
EOF
  chmod +x "$path"
}

require_command swift
require_command screen

mkdir -p "$bin_dir" "$config_dir"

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

cd "$repo_dir"
swift build --product openwords

write_wrapper openwords ./scripts/openwords.sh
write_wrapper openwords-start ./scripts/start-background.sh
write_wrapper openwords-stop ./scripts/stop.sh
write_wrapper openwords-update ./scripts/update.sh
write_wrapper openwords-uninstall ./scripts/uninstall.sh

echo "OpenWords installed."
echo "Config: $env_file"
echo "Commands: openwords, openwords-start, openwords-stop, openwords-update, openwords-uninstall"

case ":$PATH:" in
  *":$bin_dir:"*) ;;
  *) echo "Add $bin_dir to PATH to run OpenWords commands from any terminal." ;;
esac
