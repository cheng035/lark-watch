#!/bin/zsh
# 本机叫醒铃（macOS）：取消静音、音量拉到 85，循环响铃 + 语音播报，约 3 分钟。
# 只在用户就在电脑旁（比如午睡）时有用；人不在电脑旁靠 notify.sh 的飞书私信。
HERE="${0:A:h}"
[[ -f "$HERE/config.env" ]] && source "$HERE/config.env"
MSG="${1:-有紧急飞书消息}"
NAME="${LARK_WATCH_CALL_NAME:-}"
osascript -e "set volume without output muted" -e "set volume output volume 85"
for i in {1..18}; do
  afplay /System/Library/Sounds/Sosumi.aiff
  afplay /System/Library/Sounds/Glass.aiff
  say -v Tingting "${NAME:+$NAME，}醒一醒，$MSG"
  sleep 5
done
