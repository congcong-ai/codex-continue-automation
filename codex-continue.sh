#!/bin/bash
set -euo pipefail
umask 077
unset TZ
ROOT="$(cd "$(dirname "$0")" && pwd)"
if [[ ! -r "$ROOT/scripts/runtime.sh" ]]; then
  echo "[未通过] 项目文件不完整，缺少 scripts/runtime.sh。请重新获取完整仓库：$ROOT"
  exit 2
fi
source "$ROOT/scripts/runtime.sh"
detect_mac
PYTHON="$(command -v python3)" || { echo '需要 Python 3.9 或更新版本。' >&2; exit 2; }
"$PYTHON" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 2)' || {
  echo '需要 Python 3.9 或更新版本。' >&2
  exit 2
}
case "${1:-}" in
  --help|--status|--cancel|--reschedule|--follow|--history|--config|--config-edit|--config-reset)
    exec "$PYTHON" -B "$ROOT/schedule.py" "$@" ;;
esac
if ! mkdir -p "$ROOT/logs"; then
  echo "[未通过] 无法创建日志目录：$ROOT/logs。请将项目放在你拥有写入权限的目录。" >&2
  exit 2
fi
if ! LOG_PROBE="$(mktemp "$ROOT/logs/.preflight.XXXXXX")"; then
  echo "[未通过] 日志目录不可写：$ROOT/logs。请检查目录的所有者和写入权限。" >&2
  exit 2
fi
rm -f "$LOG_PROBE"
REBUILD=false
for source in "$ROOT"/Sources/main.swift "$ROOT"/Sources/*/*.swift "$ROOT"/tests/swift/*.swift "$ROOT/install.sh" "$ROOT/scripts/runtime.sh"; do
  [[ -r "$source" ]] || { echo "项目文件缺失：$source" >&2; exit 2; }
  if [[ "$source" -nt "$ROOT/bin/codex-continue" ]]; then REBUILD=true; fi
done
if [[ ! -x "$ROOT/bin/codex-continue" ]] || ! /usr/bin/lipo "$ROOT/bin/codex-continue" -verify_arch "$NATIVE_ARCH" >/dev/null 2>&1; then
  REBUILD=true
fi
if $REBUILD; then
  echo "[检查] 需要构建或更新 $NATIVE_ARCH 辅助程序。"
  "$ROOT/install.sh"
fi
if ! /usr/bin/lipo "$ROOT/bin/codex-continue" -verify_arch "$NATIVE_ARCH" >/dev/null 2>&1 || ! /usr/bin/codesign --verify "$ROOT/bin/codex-continue"; then
  echo '[未通过] 辅助程序架构或签名校验失败。请执行项目中的 ./install.sh 重新构建，再从同一个终端重试。'
  exit 2
fi
export CODEX_CONTINUE_MACHINE="$MACHINE_LABEL / macOS $MACOS_VERSION"
exec "$PYTHON" -B "$ROOT/schedule.py" "$@"
