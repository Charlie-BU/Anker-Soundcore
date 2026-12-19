#!/usr/bin/env bash
# 使用上次成功安装的本机快照续签 7 天免费描述文件并无线/有线覆盖安装
set -euo pipefail
ROOT="$(cd "$(dirname "$0")" && pwd -P)"
exec /bin/bash "$ROOT/install-ios.sh" --renew
