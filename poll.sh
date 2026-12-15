#!/bin/zsh
# 常驻轮询进程（launchd 托管，install.sh 安装）：捞飞书消息写进队列，不依赖任何 agent 会话。
# 捞的范围：@我 + 私聊 + 我最近回过话的话题里别人的后续回复（没 @ 我也算）+ 我在通知机器人私聊 / Telegram 里给 agent 的指令。
# 新消息追加到 $STATE/queue.jsonl（一行一条），由会话里的 watch.sh 取走分诊。
# 另外负责：免打扰结束后汇总发提醒；队列积压太久（会话停了）私信提醒用户；用户 token 失效时写状态。
# 依赖：lark-cli（已 auth login 用户身份）、jq；macOS（date -v）。
set -u
HERE="${0:A:h}"
[[ -f "$HERE/config.env" ]] && source "$HERE/config.env"

STATE="${LARK_WATCH_STATE_DIR:-$HOME/.local/state/lark-watch}"
INTERVAL="${LARK_WATCH_INTERVAL:-60}"          # 秒
MAX_FAILS="${LARK_WATCH_MAX_FAILS:-10}"       # 连续查询失败多少次算 SEARCH_FAILING（约 10 分钟）
LOOKBACK="${LARK_WATCH_LOOKBACK_MIN:-90}"      # 每轮至少回看多少分钟（已见过的靠 seen 去重）
MAX_CATCHUP_MIN="${LARK_WATCH_MAX_CATCHUP_MIN:-720}"  # 断开（休眠 / token 失效）后最多往回补多少分钟
ACTIVE_MIN="${LARK_WATCH_ACTIVE_MIN:-10}"      # 已不再用于跳过私聊（2026-12-13 改为「用户本人在这条之后回过才跳过」），仅保留 CUTOFF 计算
STALL_MIN="${LARK_WATCH_STALL_MIN:-10}"        # 队列里最早一条等了这么久还没被取走 = 监控会话停了
SETTLE="${LARK_WATCH_SETTLE_SEC:-90}"          # 发现新消息后攒批等待秒数；用户自己的指令不等
FOLLOW_HOURS="${LARK_WATCH_FOLLOW_HOURS:-24}"  # 跟进我最近 N 小时内在群里回过话的话题
FOLLOW_MAX="${LARK_WATCH_FOLLOW_MAX:-20}"      # 最多跟进多少个话题（每个话题每轮一次 API 调用）
KNOWN_FILE="${LARK_WATCH_KNOWN_ALERTS:-$HERE/known_alerts.txt}"
# 关键词通道：这些群里没 @ 我、但说到我负责的服务的消息也捞（chat_type=topic_match）。两项任一为空 = 关闭
TOPIC_CHATS="${LARK_WATCH_TOPIC_CHATS:-}"     # 群 chat_id，逗号分隔
TOPIC_RE="${LARK_WATCH_TOPIC_RE:-}"           # 正文匹配的正则（jq / Oniguruma 语法）

mkdir -p "$STATE"
SEEN="$STATE/seen_ids.txt"; touch "$SEEN"
# agent 以用户身份发出的消息 id（reply.sh 记录）：不算「用户本人正在线上聊」
AGENT_SENT="$STATE/agent_sent.txt"; touch "$AGENT_SENT"
QUEUE="$STATE/queue.jsonl"
STATUS="$STATE/daemon_status"   # "<状态> <epoch>"：ok / AUTH_FAILED / SEARCH_FAILING，watch.sh 读
LAST_OK="$STATE/last_ok"        # 上次查询成功的 epoch，断开后据此补漏
STALL_SENT="$STATE/stall_alerted"
OFF="$STATE/off"                # watch.sh --stop 写入：用户不要监控了，暂停轮询
KNOWN_LOG="$STATE/known_alert_counts.log"

source "$HERE/quiet.sh"
source "$HERE/queue_lock.sh"

log() { print -r -- "$(date '+%m-%d %H:%M:%S') $*"; }
set_status() { print -r -- "$1 $(date +%s)" > "$STATUS"; }
iso() { date -r "$1" "+%Y-%m-%dT%H:%M:%S%z" | sed -E 's/([0-9]{2})([0-9]{2})$/\1:\2/'; }

# 本轮查询起点：至少回看 LOOKBACK 分钟；上次成功更早（休眠、断网、token 失效）就从那里补，最多补 MAX_CATCHUP_MIN
query_start() {
  local now=$(date +%s) from last
  from=$(( now - LOOKBACK * 60 ))
  last=$(cat "$LAST_OK" 2>/dev/null || print 0)
  if (( last > 0 && last - 300 < from )); then
    from=$(( last - 300 ))
    (( from < now - MAX_CATCHUP_MIN * 60 )) && from=$(( now - MAX_CATCHUP_MIN * 60 ))
  fi
  iso "$from"
}

# 输出 {"data":{"messages":[...]}}：我回过话的话题里，在我最后一条之后、别人（真人）发的消息。
# 只看话题（thread）；群主聊天里引用回复我的消息拿不到，不在此列。失败时输出空列表，不影响其它通道。
follow_threads() {
  local start="$1" fstart mine threads t tid r acc='[]'
  fstart=$(iso $(( $(date +%s) - FOLLOW_HOURS * 3600 )))
  mine=$(lark-cli im +messages-search --as user --sender "$ME" --chat-type group --start "$fstart" \
    --no-reactions --page-size 50 --page-limit 2 --format json 2>>"$STATE/stderr.log")
  if ! printf "%s\n" "$mine" | jq -e '.ok == true' >/dev/null 2>&1; then
    print '{"data":{"messages":[]}}'; return
  fi
  threads=$(printf "%s\n" "$mine" | jq -c --argjson n "$FOLLOW_MAX" \
    '[.data.messages[] | select(.thread_id != null)] | group_by(.thread_id)
     | map({thread_id: .[0].thread_id, chat_name: .[0].chat_name, mine_at: (map(.create_time) | max)})
     | sort_by(.mine_at) | reverse | .[0:$n] | .[]')
  while IFS= read -r t; do
    [[ -z "$t" ]] && continue
    tid=$(printf "%s\n" "$t" | jq -r .thread_id)
    r=$(lark-cli im +threads-messages-list --as user --thread "$tid" --no-reactions --order desc \
      --page-size 10 --format json 2>>"$STATE/stderr.log")
    printf "%s\n" "$r" | jq -e '.ok == true' >/dev/null 2>&1 || continue
    # 时间只到分钟，用 >= 宁多勿漏；早于本轮回看窗口的不要（首次启动不翻旧账）
    acc=$(jq -n --argjson acc "$acc" --argjson t "$t" --arg me "$ME" --arg start "${start[1,10]} ${start[12,16]}" \
      --argjson r "$r" \
      '$acc + [$r.data.messages[] | select(.sender.id != $me and .sender.sender_type == "user")
               | select(.create_time >= $t.mine_at and .create_time >= $start)
               | . + {chat_name: $t.chat_name, chat_type: "thread_followup"}]' 2>/dev/null || printf '%s' "$acc")
  done <<< "$threads"
  jq -n --argjson m "$acc" '{data: {messages: $m}}'
}

# 输出 {"data":{"messages":[...]}}：TOPIC_CHATS 里别人（真人）发的、正文命中 TOPIC_RE 的消息。
# 同一条若也 @ 了我，合并时 RES1 排在前、unique_by 是稳定排序，保留的是 @我 那份。失败时输出空列表，不影响其它通道。
topic_match() {
  local start="$1" r
  if [[ -z "$TOPIC_CHATS" || -z "$TOPIC_RE" ]]; then print '{"data":{"messages":[]}}'; return; fi
  r=$(lark-cli im +messages-search --as user --chat-id "$TOPIC_CHATS" --sender-type user --start "$start" \
    --no-reactions --page-size 50 --page-limit 3 --format json 2>>"$STATE/stderr.log")
  if ! printf "%s\n" "$r" | jq -e '.ok == true' >/dev/null 2>&1; then
    print '{"data":{"messages":[]}}'; return
  fi
  printf "%s\n" "$r" | jq -c --arg me "$ME" --arg re "$TOPIC_RE" \
    '{data: {messages: [.data.messages[] | select(.sender.id != $me)
       | select((.content|tostring) | test($re))
       | . + {chat_type: "topic_match"}]}}' 2>/dev/null || print '{"data":{"messages":[]}}'
}

# 免打扰结束后，把期间攒下的提醒汇总成一条私信发出
flush_quiet() {
  [[ -s "$QUIET_QUEUE" ]] && ! in_quiet_hours || return 0
  { print -- "免打扰期间（${LARK_WATCH_QUIET:-}）攒下的提醒："; cat "$QUIET_QUEUE"; } \
    | "$HERE/notify.sh" - >/dev/null 2>>"$STATE/stderr.log" && : > "$QUIET_QUEUE"
}

# 队列最早一条等太久 = 没有会话在取（监控会话停了）：每次积压只提醒一次，队列被取空后复位
check_stall() {
  if [[ ! -s "$QUEUE" ]]; then rm -f "$STALL_SENT"; return; fi
  [[ -f "$STALL_SENT" ]] && return
  local oldest n first now=$(date +%s)
  oldest=$(head -1 "$QUEUE" | jq -r '.queued_at // 0' 2>/dev/null || print 0)
  (( now - oldest >= STALL_MIN * 60 )) || return
  n=$(wc -l < "$QUEUE" | tr -d ' ')
  first=$(head -1 "$QUEUE" | jq -r '"\(.create_time) \(.chat_name) \(.sender)"' 2>/dev/null)
  local text="监控会话停了，飞书消息积压 ${n} 条没人处理（最早：${first}）。
在手机 Claude App 里对监控会话说「继续监控」就能接上；不想盯了就忽略，这次积压不会再提醒。"
  "$HERE/notify.sh" "$text" >>"$STATE/stderr.log" 2>&1
  [[ -r "${TELEGRAM_ENV:-$HERE/telegram.env}" ]] && "$HERE/telegram.sh" "$text" >>"$STATE/stderr.log" 2>&1
  touch "$STALL_SENT"
  log "stall alert sent (queue=$n)"
}

# 把一批消息（JSON 数组）加上入队时间追加进队列，并记入 seen
enqueue() {
  local batch="$1" now=$(date +%s)
  queue_lock || { log "queue lock busy, retry next round"; return 1; }
  printf "%s\n" "$batch" | jq -c --argjson now "$now" '.[] | . + {queued_at: $now}' >> "$QUEUE"
  queue_unlock
  printf "%s\n" "$batch" | jq -r '.[].message_id' >> "$SEEN"
}

ME="${LARK_WATCH_ME:-}"
SETTLED=0
TG_ACC='[]'   # Telegram 的 offset 一取就推进，攒批期间先存在这里，别丢
FAILS=0
log "poll.sh started (pid $$)"

while true; do
  if [[ -f "$OFF" ]]; then sleep "$INTERVAL"; continue; fi
  flush_quiet
  check_stall

  if [[ -z "$ME" ]]; then
    ME=$(lark-cli auth status 2>/dev/null | jq -r '.identities.user.openId // empty')
    [[ -z "$ME" ]] && { set_status AUTH_FAILED; log "no user open_id, need lark-cli auth login"; sleep "$INTERVAL"; continue; }
  fi
  BOTCHAT="${LARK_WATCH_BOTCHAT:-$(cat "$STATE/botchat" 2>/dev/null)}"

  START=$(query_start)
  RES1=$(lark-cli im +messages-search --as user --is-at-me --start "$START" --no-reactions --page-size 50 --format json 2>>"$STATE/stderr.log")
  RES2=$(lark-cli im +messages-search --as user --chat-type p2p --start "$START" --no-reactions --page-size 50 --page-limit 3 --format json 2>>"$STATE/stderr.log")
  if ! printf "%s\n" "$RES1" | jq -e '.ok == true' >/dev/null 2>&1 || ! printf "%s\n" "$RES2" | jq -e '.ok == true' >/dev/null 2>&1; then
    log "search failed: $(printf '%s %s' "$RES1" "$RES2" | head -c 300)"
    # 用户 token 丢了（刷新失败会被清掉）：重试没用，等用户重新授权；会话里的 watch.sh 读到状态会退出码 3
    if printf '%s %s' "$RES1" "$RES2" | grep -qE 'need_user_authorization|token_missing|token_expired'; then
      if [[ "$(cut -d' ' -f1 "$STATUS" 2>/dev/null)" != AUTH_FAILED ]] && ! pgrep -f 'lark-watch/watch\.sh' >/dev/null; then
        # 没有会话在跑就没人发授权链接，机器人身份不受影响，直接私信提醒
        "$HERE/notify.sh" --emergency "飞书用户授权失效，代回复停了。回到电脑上跑 lark-cli auth login，或在监控会话里说「重新授权」。" \
          >>"$STATE/stderr.log" 2>&1
      fi
      set_status AUTH_FAILED
    else
      FAILS=$(( FAILS + 1 ))
      # 偶发失败会自愈，状态写 retrying（watch.sh 不当回事）；同时刷新时间戳，证明进程还活着
      if (( FAILS >= MAX_FAILS )); then set_status SEARCH_FAILING; else set_status retrying; fi
    fi
    sleep "$INTERVAL"; continue
  fi
  FAILS=0

  # 我在机器人私聊里的回复 = 给 agent 的指令
  REPLIES='[]'
  if [[ -n "$BOTCHAT" ]]; then
    RES3=$(lark-cli im +chat-messages-list --as user --chat-id "$BOTCHAT" --start "$START" --no-reactions --format json 2>>"$STATE/stderr.log")
    if printf "%s\n" "$RES3" | jq -e '.ok == true' >/dev/null 2>&1; then
      REPLIES=$(printf "%s\n" "$RES3" | jq --rawfile seen "$SEEN" --arg me "$ME" \
        '[.data.messages[] | select(.sender.id == $me) | select(.message_id as $id | ($seen | split("\n") | index($id)) | not)
          | {message_id, chat_name: "通知机器人", chat_type: "bot_reply", create_time, sender: .sender.name, content}]')
    fi
  fi

  # 用户在 Telegram 机器人里的回复 = 给 agent 的指令（配了 telegram.env 才查；只认用户本人的会话）
  if [[ -x "$HERE/telegram.sh" && -r "${TELEGRAM_ENV:-$HERE/telegram.env}" ]]; then
    TG=$("$HERE/telegram.sh" --poll 2>>"$STATE/stderr.log" || print '[]')
    TG_ACC=$(jq -n --argjson a "$TG_ACC" --argjson b "${TG:-[]}" '$a + $b' 2>/dev/null || printf '%s' "$TG_ACC")
  fi
  REPLIES=$(jq -n --argjson a "$REPLIES" --argjson b "$TG_ACC" '$a + $b' 2>/dev/null || printf '%s' "$REPLIES")

  # 我在话题里回过话之后，别人接着回、没 @ 我的消息（chat_type=thread_followup）
  RES4=$(follow_threads "$START")
  # 关键词通道（topic_match）
  RES5=$(topic_match "$START")

  KNOWN='[]'
  [[ -r "$KNOWN_FILE" ]] && KNOWN=$(grep -vE '^[[:space:]]*(#|$)' "$KNOWN_FILE" | jq -R . | jq -s . 2>/dev/null || print '[]')

  CUTOFF=$(date -v-"${ACTIVE_MIN}"M "+%Y-%m-%d %H:%M")
  ALL=$(jq -s --rawfile seen "$SEEN" --rawfile agent "$AGENT_SENT" --arg me "$ME" --arg cutoff "$CUTOFF" --arg botchat "$BOTCHAT" --argjson pats "$KNOWN" \
    '[.[].data.messages[]] as $msgs
     | [$msgs[] | select(.sender.id == $me and .chat_type == "p2p") | select(.message_id as $id | ($agent | split("\n") | index($id)) | not)] as $mine
     | [$msgs[] | select(.sender.id != $me) | select(.chat_id != $botchat)
        | select((.sender.name == "Docs Assistant" and ((.content|tostring)|contains("权限变更"))) | not)
        | select(.message_id as $id | ($seen | split("\n") | index($id)) | not)
        | ((.content|tostring|split("msg:"))[1:]) as $msgsegs
        | (if ($msgsegs|length) > 0 then $msgsegs else [.content|tostring] end) as $segs
        # 私聊里用户本人（不含 agent 代发）在这条之后已经回过 = 他自己处理了，跳过；否则照常交给 agent
        | . + {skip: (.chat_type == "p2p" and (.chat_id as $c | .create_time as $t | any($mine[]; .chat_id == $c and .create_time > $t))),
               known: (($pats|length) > 0 and ($segs|length) > 0
                       and all($segs[]; . as $seg | any($pats[]; . as $p | $seg | test($p))))}]
     | unique_by(.message_id)' <(printf "%s\n" "$RES1") <(printf "%s\n" "$RES2") <(printf "%s\n" "$RES4") <(printf "%s\n" "$RES5"))
  printf "%s\n" "$ALL" | jq -r '.[] | select(.skip or .known) | .message_id' >> "$SEEN"
  printf "%s\n" "$ALL" | jq -r '.[] | select(.known and (.skip|not)) | "\(.create_time)\t\(.chat_name)\t\((.content|tostring|split("msg:"))[1:] | map(.[0:140] | gsub("\\s+"; " ")) | join(" | "))"' >> "$KNOWN_LOG"
  ALL=$(printf "%s\n" "$ALL" | jq '[.[] | select(.known | not)]')
  NEW=$(printf "%s\n" "$ALL" | jq --argjson replies "$REPLIES" \
    '[.[] | select(.skip | not) | {message_id, chat_id, chat_name, chat_type, create_time, sender: .sender.name, content, message_app_link}] + $replies | unique_by(.message_id)')

  # 三路查询都成功才推进补漏起点
  date +%s > "$LAST_OK"
  set_status ok

  COUNT=$(printf "%s\n" "$NEW" | jq 'length')
  if [[ "$COUNT" -gt 0 ]]; then
    # 攒批：第一次发现新消息先等一会儿，把紧跟着来的一起带上；用户本人的指令马上入队
    if (( SETTLED == 0 && SETTLE > 0 )) && \
       ! printf "%s\n" "$NEW" | jq -e 'any(.[]; .chat_type == "bot_reply" or .chat_type == "telegram_reply")' >/dev/null 2>&1; then
      SETTLED=1; sleep "$SETTLE"; continue
    fi
    if enqueue "$NEW"; then
      log "queued $COUNT: $(printf '%s\n' "$NEW" | jq -r '[.[] | "\(.chat_type)/\(.chat_name)"] | join(", ")' | head -c 200)"
      SETTLED=0; TG_ACC='[]'
    fi
  fi
  sleep "$INTERVAL"
done
