#!/bin/bash
# 明暗壁纸 · 一键卸载并恢复安装前的壁纸（双击运行）
set -euo pipefail

BASE="$(cd "$(dirname "$0")" && pwd)"
BIN="$BASE/bin/AutoWallpaper"
LABEL="cn.ntvu.autowallpaper"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

echo ""
echo "明暗壁纸 · 卸载"
echo "────────────────────────────────"

echo "[1/3] 停止后台守护进程"
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
launchctl disable "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
# 同时结束双击 App 常驻的实例（未注册启动项时也可能在运行）
/usr/bin/pkill -x AutoWallpaper >/dev/null 2>&1 || true

echo "[2/3] 备份并移除启动项配置（不删除，留档备查）"
if [ -f "$PLIST" ]; then
    mv "$PLIST" "$BASE/LaunchAgent.backup.$(date +%Y%m%d%H%M%S).plist"
fi

echo "[3/3] 恢复安装前的桌面壁纸"
"$BIN" restore

echo ""
echo "已卸载。配置、壁纸与日志保留在："
echo "  $HOME/Library/Application Support/AutoWallpaper"
echo "  $HOME/Library/Logs/AutoWallpaper.log"
echo ""
