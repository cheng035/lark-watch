#!/bin/zsh
# 安装 / 重装常驻轮询进程（launchd 用户级服务，登录即起、挂了自动拉起）。可重复跑，改了 poll.sh 后跑一次即可生效。
# 用法：install.sh            安装并启动
#       install.sh --uninstall 停止并卸载
set -eu
HERE="${0:A:h}"
LABEL="com.$(whoami).lark-watch"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
STATE="${LARK_WATCH_STATE_DIR:-$HOME/.local/state/lark-watch}"
DOMAIN="gui/$(id -u)"
mkdir -p "$STATE" "${PLIST:h}"

launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
if [[ "${1:-}" == "--uninstall" ]]; then
  rm -f "$PLIST"; echo "lark-watch: 已卸载 $LABEL"; exit 0
fi

LARK_BIN=$(command -v lark-cli) || { echo "找不到 lark-cli"; exit 1; }
JQ_BIN=$(command -v jq) || { echo "找不到 jq"; exit 1; }
# launchd 的 PATH 很短，把 lark-cli / jq 所在目录放进去
BIN_PATH="${LARK_BIN:h}:${JQ_BIN:h}:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/zsh</string><string>$HERE/poll.sh</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>30</integer>
  <key>ProcessType</key><string>Background</string>
  <key>EnvironmentVariables</key>
  <dict><key>PATH</key><string>$BIN_PATH</string></dict>
  <key>StandardOutPath</key><string>$STATE/daemon.log</string>
  <key>StandardErrorPath</key><string>$STATE/daemon.log</string>
</dict>
</plist>
PLIST

launchctl bootstrap "$DOMAIN" "$PLIST"
echo "lark-watch: 已安装并启动 $LABEL，日志 $STATE/daemon.log"
