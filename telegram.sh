#!/bin/zsh
# 紧急通知走 Telegram 机器人：和飞书隔离，用户只在手机上放行 Telegram，平时飞书消息不打扰。
# 用法：telegram.sh "正文"           发一条（免打扰时段只进队列）
#       telegram.sh --emergency "正文"  免打扰时段也照发（只用于真紧急）
#       telegram.sh --setup          用户给机器人发过任意消息后，自动取 chat_id 写进配置
# 配置：~/.ai-tools/lark-watch/telegram.env（不进 git）
#   TELEGRAM_BOT_TOKEN=123456:ABC...   ← 用户从 @BotFather 拿到后自己填
#   TELEGRAM_CHAT_ID=...               ← --setup 自动写入
set -u
HERE="${0:A:h}"
CONF="${TELEGRAM_ENV:-$HERE/telegram.env}"
[[ -f "$HERE/config.env" ]] && source "$HERE/config.env"
source "$HERE/quiet.sh"

fail() { print -u2 -- "telegram: $1"; exit 1; }
[[ -r "$CONF" ]] || fail "缺配置 $CONF"
read_var() { /usr/bin/sed -nE "s/^$1=[\"']?([^\"']*)[\"']?\$/\\1/p" "$CONF" | head -1; }
TOKEN=$(read_var TELEGRAM_BOT_TOKEN)
[[ "$TOKEN" =~ '^[0-9]+:[A-Za-z0-9_-]{30,}$' ]] || fail "TELEGRAM_BOT_TOKEN 没填或格式不对"

# token 在 URL 路径里，经 stdin 交给 curl，不出现在进程参数里
api() {  # api <method> [curl 参数...]
  local method="$1"; shift
  print -r -- "url = \"https://api.telegram.org/bot${TOKEN}/${method}\"" | /usr/bin/curl -sS --max-time 15 -K - "$@"
}

if [[ "${1:-}" == "--setup" ]]; then
  res=$(api getUpdates)
  chat=$(print -r -- "$res" | jq -r '[.result[]? | (.message // .edited_message // .my_chat_member) | .chat | select(.type=="private") | .id] | last // empty')
  [[ -n "$chat" ]] || fail "没找到私聊：先在 Telegram 里给你的机器人发一条任意消息（比如 /start），再跑 --setup"
  if grep -q '^TELEGRAM_CHAT_ID=' "$CONF"; then
    /usr/bin/sed -i '' "s/^TELEGRAM_CHAT_ID=.*/TELEGRAM_CHAT_ID=${chat}/" "$CONF"
  else
    print -- "TELEGRAM_CHAT_ID=${chat}" >> "$CONF"
  fi
  print -- "telegram: chat_id 已写入配置"
  exit 0
fi

CHAT=$(read_var TELEGRAM_CHAT_ID)
[[ -n "$CHAT" ]] || fail "TELEGRAM_CHAT_ID 为空，先跑 telegram.sh --setup"

# --poll：取用户发给机器人的新消息（只认配置里的 chat_id，别人发的丢弃），输出 JSON 数组并推进 offset。
if [[ "${1:-}" == "--poll" ]]; then
  STATE="${LARK_WATCH_STATE_DIR:-$HOME/.local/state/lark-watch}"; mkdir -p "$STATE"
  OFFF="$STATE/telegram_offset"
  off=$(cat "$OFFF" 2>/dev/null || print 0)
  res=$(api getUpdates --data-urlencode "offset=${off}" --data-urlencode "timeout=0")
  print -r -- "$res" | jq -e '.ok == true' >/dev/null 2>&1 || { print -- '[]'; exit 1; }
  last=$(print -r -- "$res" | jq '[.result[].update_id] | max // empty')
  [[ -n "$last" ]] && print -- $(( last + 1 )) > "$OFFF"
  print -r -- "$res" | jq --arg chat "$CHAT" '[.result[] | .message // empty
    | select((.chat.id | tostring) == $chat and .chat.type == "private")
    | {message_id: ("tg:" + (.message_id|tostring)), chat_name: "Telegram", chat_type: "telegram_reply",
       create_time: (.date | localtime | strftime("%Y-%m-%d %H:%M")), sender: (.from.first_name // "user"),
       content: (.text // .caption // "[非文本消息]")}]'
  exit 0
fi
EMERGENCY=0
[[ "${1:-}" == "--emergency" ]] && { EMERGENCY=1; shift; }
TEXT="${1:--}"
[[ "$TEXT" == "-" ]] && TEXT=$(cat)
[[ -n "$TEXT" ]] || fail "正文为空"
if (( ! EMERGENCY )) && in_quiet_hours; then
  queue_quiet "[Telegram] $TEXT"; print -- "telegram: 免打扰时段，已入队"; exit 0
fi

res=$(api sendMessage --data-urlencode "chat_id=${CHAT}" --data-urlencode "text=${TEXT}")
print -r -- "$res" | jq -e '.ok == true' >/dev/null 2>&1 || fail "发送失败：$(print -r -- "$res" | jq -c '{error_code, description}' 2>/dev/null)"
print -- "telegram: sent"
