#!/bin/zsh
# 用机器人身份私信用户本人（手机飞书推送），不依赖任何 agent App 的推送。
# 用法：notify.sh "正文"          或   echo "正文" | notify.sh -
#       notify.sh --urgent "正文"   额外在本机响铃（用户在电脑旁时能听到）
#       notify.sh --buzz "正文"     额外发飞书「应用内加急」，让用户手机上的飞书响铃（仅用户授权的真紧急）
#       notify.sh --emergency "正文" 免打扰时段（LARK_WATCH_QUIET）也照发；不带它时免打扰期间只进队列
set -u
HERE="${0:A:h}"
[[ -f "$HERE/config.env" ]] && source "$HERE/config.env"
STATE="${LARK_WATCH_STATE_DIR:-$HOME/.local/state/lark-watch}"; mkdir -p "$STATE"
source "$HERE/quiet.sh"

URGENT=0; BUZZ=0; EMERGENCY=0
while [[ "${1:-}" == --* && "${1:-}" != "-" ]]; do
  case "$1" in
    --urgent) URGENT=1 ;;
    --emergency) EMERGENCY=1 ;;
    --buzz) BUZZ=1 ;;   # 只让手机飞书响，不触发本机响铃（用户不在电脑旁时本机响只会吵）
    *) echo "notify: 未知参数 $1"; exit 2 ;;
  esac
  shift
done
TEXT="${1:--}"
[[ "$TEXT" == "-" ]] && TEXT=$(cat)
[[ -z "$TEXT" ]] && { echo "notify: 正文为空"; exit 2; }
(( URGENT || BUZZ || EMERGENCY )) && TEXT="【紧急】$TEXT"

if (( ! EMERGENCY )) && in_quiet_hours; then
  queue_quiet "$TEXT"; echo "notify: 免打扰时段（$LARK_WATCH_QUIET），已入队，结束后汇总发"; exit 0
fi

ME="${LARK_WATCH_ME:-$(lark-cli auth status 2>/dev/null | jq -r '.identities.user.openId // empty')}"
[[ -z "$ME" ]] && { echo "notify: 拿不到自己的 open_id，先 lark-cli auth login"; exit 2; }

KEY="lark-watch-$(printf '%s' "$TEXT" | shasum | cut -c1-16)-$(date +%Y%m%d%H%M)"
RES=$(printf '%s' "$TEXT" | lark-cli im +messages-send --as bot --user-id "$ME" --text - --idempotency-key "$KEY" 2>&1)
if ! printf '%s\n' "$RES" | jq -e '.ok == true' >/dev/null 2>&1; then
  echo "notify: 发送失败: $(printf '%s' "$RES" | head -c 300)"; exit 1
fi
CHAT=$(printf '%s\n' "$RES" | jq -r '.data.chat_id // empty')
[[ -n "$CHAT" ]] && printf '%s' "$CHAT" > "$STATE/botchat"   # watch.sh 靠它认出用户的回复
MID=$(printf '%s\n' "$RES" | jq -r '.data.message_id')
echo "notify: sent $MID"

if (( BUZZ )); then
  BRES=$(lark-cli im messages urgent_app --as bot --params "{\"message_id\":\"$MID\",\"user_id_type\":\"open_id\"}" \
    --data "{\"user_id_list\":[\"$ME\"]}" 2>&1)
  if printf '%s\n' "$BRES" | jq -e '.ok == true or .code == 0' >/dev/null 2>&1; then
    echo "notify: buzz sent"
  else
    echo "notify: 加急失败（消息已发出）: $(printf '%s' "$BRES" | head -c 300)"
  fi
fi

(( URGENT )) && "$HERE/alarm.sh" "有紧急飞书消息，看手机" >/dev/null 2>&1 &!
exit 0
