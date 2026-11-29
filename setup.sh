#!/usr/bin/env bash
# BB 启动器入口：只负责把 uv 准备好，然后交给 TUI。
set -euo pipefail

cd "$(dirname "$0")"

if ! command -v uv >/dev/null 2>&1; then
  echo "BB 启动器需要 uv（Python 包管理器）。"
  echo "官方安装脚本会把它装到 ~/.local/bin："
  echo "  curl -LsSf https://astral.sh/uv/install.sh | sh"
  echo
  read -r -p "现在要装吗？[y/N] " answer
  case "${answer:-n}" in
    y|Y) curl -LsSf https://astral.sh/uv/install.sh | sh
         export PATH="$HOME/.local/bin:$PATH" ;;
    *) echo "装好 uv 后再跑一次 ./setup.sh"; exit 1 ;;
  esac
fi

exec uv run --quiet scripts/bb_setup.py "$@"
