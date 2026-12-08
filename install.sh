#!/bin/bash
set -e

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DEST="/Applications/HP66Display.app"
PLIST_DEST="$HOME/Library/LaunchAgents/com.local.hp66display.plist"
BD_CLI="/Applications/BetterDisplay.app/Contents/MacOS/BetterDisplay"

echo "==> 1. 安装 HP66Display.app 到 /Applications ..."
if [ -f "$SCRIPT_DIR/release/HP66Display.app.zip" ]; then
    rm -rf "$APP_DEST"
    ditto -x -k "$SCRIPT_DIR/release/HP66Display.app.zip" /Applications/
elif [ -f "$SCRIPT_DIR/HP66Display.app.zip" ]; then
    rm -rf "$APP_DEST"
    ditto -x -k "$SCRIPT_DIR/HP66Display.app.zip" /Applications/
elif [ -d "$SCRIPT_DIR/HP66Display.app" ]; then
    rm -rf "$APP_DEST"
    cp -R "$SCRIPT_DIR/HP66Display.app" "$APP_DEST"
else
    echo "错误：未找到 release/HP66Display.app.zip 或 HP66Display.app"
    exit 1
fi
codesign --force --deep --sign - "$APP_DEST" >/dev/null 2>&1 || true

echo "==> 2. 配置 BetterDisplay 虚拟屏 (HP Engage 6.6, 1440x720 HiDPI) ..."
if [ -x "$BD_CLI" ]; then
    if ! pgrep -x BetterDisplay >/dev/null 2>&1; then
        open -g -a BetterDisplay
        sleep 3
    fi
    if ! "$BD_CLI" get -name="HP Engage 6.6" -connected >/dev/null 2>&1; then
        "$BD_CLI" create -type=VirtualScreen -virtualScreenName="HP Engage 6.6" \
            -aspectWidth=2 -aspectHeight=1 -useResolutionList=on \
            -resolutionList="720x360,1440x720" -hiDPI=on >/dev/null 2>&1 || true
    fi
    "$BD_CLI" set -name="HP Engage 6.6" -connected=on >/dev/null 2>&1 || true
    "$BD_CLI" set -name="HP Engage 6.6" -resolution=720x360 -hiDPI=on >/dev/null 2>&1 || true
else
    echo "提示：未检测到 /Applications/BetterDisplay.app，请先安装 BetterDisplay 后再运行本脚本。"
fi

echo "==> 3. 安装开机自启 LaunchAgent ..."
mkdir -p "$HOME/Library/LaunchAgents"
cat << 'EOF' > "$PLIST_DEST"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.local.hp66display</string>
    <key>ProgramArguments</key>
    <array>
        <string>/Applications/HP66Display.app/Contents/MacOS/HP66Display</string>
        <string>--rotate</string>
        <string>90</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>5</integer>
    <key>StandardOutPath</key>
    <string>/tmp/hp66display.log</string>
    <key>StandardErrorPath</key>
    <string>/tmp/hp66display.log</string>
</dict>
</plist>
EOF

UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/com.local.hp66display" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NUM" "$PLIST_DEST"

echo ""
echo "安装完成！请在「系统设置 → 隐私与安全性」中为 /Applications/HP66Display.app 勾选："
echo "  1. 录屏与系统录音"
echo "  2. 辅助功能"
echo "授权完成后执行：launchctl kickstart -k gui/$UID_NUM/com.local.hp66display"
