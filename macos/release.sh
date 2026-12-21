#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -z "${1:-}" ]]; then
  echo '请指定发布版本，例如 v1.1.0 或 v1.1.0-beta-1。' >&2
  exit 1
fi
bash macos/package.sh release "$1" "${2:-}"
