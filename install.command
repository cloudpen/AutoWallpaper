#!/bin/bash
# 明暗壁纸 · 一键安装（双击运行）
set -euo pipefail

BASE="$(cd "$(dirname "$0")" && pwd)"
BIN="$BASE/bin/AutoWallpaper"
SUPPORT="$HOME/Library/Application Support/AutoWallpaper"
LABEL="cn.ntvu.autowallpaper"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

echo ""
echo "明暗壁纸 · 安装"
echo "────────────────────────────────"

echo "[1/6] 编译原生程序"
swiftc -O -swift-version 5 -parse-as-library \
    -o "$BIN" "$BASE/src/AutoWallpaper.swift" \
    -framework AppKit -framework Foundation \
    -framework ImageIO -framework UniformTypeIdentifiers

echo "      同步到可双击运行的 App"
APP="$BASE/AutoWallpaper.app"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/AutoWallpaper"
chmod +x "$APP/Contents/MacOS/AutoWallpaper"
if [ -f "$BASE/AppIcon.icns" ]; then
    mkdir -p "$APP/Contents/Resources"
    cp "$BASE/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
    /usr/libexec/PlistBuddy -c "Delete :CFBundleIconFile" "$APP/Contents/Info.plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon.icns" "$APP/Contents/Info.plist"
    echo "      应用图标已安装"
fi
/usr/bin/xattr -cr "$APP" 2>/dev/null || true

echo "[2/6] 准备默认壁纸"
if [ ! -f "$BASE/wallpapers/宣纸·昼.png" ] || [ ! -f "$BASE/wallpapers/墨蓝·夜.png" ]; then
    python3 "$BASE/tools/make_wallpapers.py" "$BASE/wallpapers"
fi
mkdir -p "$SUPPORT/wallpapers"
cp "$BASE/wallpapers/宣纸·昼.png" "$SUPPORT/wallpapers/"
cp "$BASE/wallpapers/墨蓝·夜.png" "$SUPPORT/wallpapers/"

echo "[3/6] 记录安装前的原壁纸"
if [ -f "$SUPPORT/previous-wallpapers.json" ]; then
    echo "      已有记录，保留不动"
else
    "$BIN" snapshot
fi

echo "[4/6] 写入配置并按当前外观应用"
if [ -f "$SUPPORT/config.json" ]; then
    echo "      已有自定义壁纸配置，保留不动"
    "$BIN" once
else
    "$BIN" setup "$SUPPORT/wallpapers/宣纸·昼.png" "$SUPPORT/wallpapers/墨蓝·夜.png"
fi

echo "[5/6] 自检壁纸设置接口"
"$BIN" verify

echo "[6/6] 安装开机自启"
mkdir -p "$HOME/Library/LaunchAgents"
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$LABEL</string>
    <key>ProgramArguments</key>
    <array>
        <string>$BIN</string>
        <string>daemon</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
    <key>ProcessType</key>
    <string>Background</string>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>StandardErrorPath</key>
    <string>$HOME/Library/Logs/AutoWallpaper.error.log</string>
</dict>
</plist>
PLIST_EOF
/usr/bin/xattr -c "$PLIST" 2>/dev/null || true
if launchctl bootstrap "gui/$(id -u)" "$PLIST" >/dev/null 2>&1 \
   || launchctl load -w "$PLIST" >/dev/null 2>&1; then
    launchctl enable "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
    echo "      启动项已注册，后台自动运行"
else
    echo "      当前终端无法注册启动项（系统返回 error 5），配置已写入："
    echo "      $PLIST"
    echo "      下次登录时通常会自动加载；也可在本机「终端」重新双击本脚本，"
    echo "      或直接双击 AutoWallpaper.app 立即启用。"
fi

echo ""
echo "────────────────────────────────"
/bin/sleep 1
"$BIN" status
echo "安装完成。系统外观切换时，壁纸会自动更换。"
echo "· 立即启用：双击 AutoWallpaper.app（菜单栏显示「昼／夜」）"
echo "· 更换背景：双击 AutoWallpaper.app，或菜单栏「昼／夜」→「选择背景…」"
echo "            图形窗口可为浅色/深色分别选图片或纯色（含莫兰迪色板与自定义取色）"
echo "            图片可预览、拖入、恢复默认；两侧设置可对调；保存后即时应用"
echo "· 退出运行：菜单栏「昼／夜」→「退出（本次）」或「退出并停用开机自启」"
echo "· 命令行换图：\"$BIN\" setup <浅色图> <深色图>"
echo "· 卸载并恢复原桌面：双击 uninstall.command"
echo ""
