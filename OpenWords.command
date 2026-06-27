#!/bin/zsh
set -e

repo_dir="$(cd "$(dirname "$0")" && pwd)"
cd "$repo_dir"
exec ./scripts/run.sh
