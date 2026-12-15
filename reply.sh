#!/bin/zsh
# 以用户身份回复并记下消息 id，让 poll.sh 不把 agent 代发当成「用户本人正在私聊」而跳过对方后续消息。
# 用法：printf '%s' "$TEXT" | reply.sh <om_xxx> [lark-cli +messages-reply 的其它参数，如 --reply-in-thread --idempotency-key k]
set -u
STATE="${LARK_WATCH_STATE_DIR:-$HOME/.local/state/lark-watch}"
MID="$1"; shift
OUT=$(lark-cli im +messages-reply --as user --message-id "$MID" --text - "$@")
print -r -- "$OUT"
NEW_ID=$(print -r -- "$OUT" | jq -r 'select(.ok == true) | .data.message_id // empty' 2>/dev/null)
[[ -n "$NEW_ID" ]] && print -r -- "$NEW_ID" >> "$STATE/agent_sent.txt"
[[ -n "$NEW_ID" ]]
