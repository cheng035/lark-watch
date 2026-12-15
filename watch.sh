#!/bin/zsh
# 会话侧：等常驻轮询进程（poll.sh，launchd 托管）攒下的新消息，取走后打印 "HH:MM:SS NEW n" + JSON 数组并退出 0，
# 交给 agent 分诊；分诊完再重新启动本脚本。轮询本身不在这里，会话停了消息也不会漏，队列会等着。
# 用法：watch.sh          前台阻塞，直到有新消息
#       watch.sh --stop   不盯了：暂停常驻轮询（下次跑 watch.sh 自动恢复）
# 退出码：0 有新消息；3 AUTH_FAILED 用户身份失效；5 DAEMON_DOWN 常驻进程没在跑
#   SEARCH_FAILING（多半是断网/DNS）不再退出：常驻进程会自己重试，这里接着等；持续超过 FAIL_ALERT_MIN 分钟提醒用户一次
set -u
HERE="${0:A:h}"
[[ -f "$HERE/config.env" ]] && source "$HERE/config.env"
STATE="${LARK_WATCH_STATE_DIR:-$HOME/.local/state/lark-watch}"
INTERVAL="${LARK_WATCH_INTERVAL:-60}"
QUEUE="$STATE/queue.jsonl"
OUT="$STATE/new.json"
STATUS="$STATE/daemon_status"
LABEL="com.$(whoami).lark-watch"
mkdir -p "$STATE"
source "$HERE/queue_lock.sh"

if [[ "${1:-}" == "--stop" ]]; then
  touch "$STATE/off"
  echo "lark-watch: 已暂停常驻轮询（下次跑 watch.sh 自动恢复）"
  exit 0
fi
rm -f "$STATE/off"

# 常驻进程在不在：launchd 里有这个服务且状态文件近期更新过
daemon_alive() {
  launchctl print "gui/$(id -u)/$LABEL" 2>/dev/null | grep -q 'state = running' || return 1
  local ts=$(cut -d' ' -f2 "$STATUS" 2>/dev/null || print 0)
  (( $(date +%s) - ${ts:-0} < INTERVAL * 5 + 180 ))
}

FAIL_ALERT_MIN="${LARK_WATCH_FAIL_ALERT_MIN:-30}"
STARTED=$(date +%s)
KICKED=0
FAIL_SINCE=0
FAIL_ALERTED=0
while true; do
  case "$(cut -d' ' -f1 "$STATUS" 2>/dev/null)" in
    AUTH_FAILED)    echo "$(date '+%H:%M:%S') AUTH_FAILED 用户身份失效，需 lark-cli auth login（常驻进程会在授权后自动补漏）"; exit 3 ;;
    SEARCH_FAILING)
      # 断网时退出会让会话侧监控整段停掉且没人拉起，所以只等不退
      if (( FAIL_SINCE == 0 )); then
        FAIL_SINCE=$(date +%s)
        echo "$(date '+%H:%M:%S') SEARCH_FAILING 连续查询失败（多半断网），继续等常驻进程恢复" >&2
      elif (( ! FAIL_ALERTED && $(date +%s) - FAIL_SINCE > FAIL_ALERT_MIN * 60 )); then
        FAIL_ALERTED=1
        text="飞书监控已连续 ${FAIL_ALERT_MIN} 分钟查询失败（多半断网/DNS），常驻进程在重试，恢复后自动补漏。看 $STATE/daemon.log"
        "$HERE/notify.sh" "$text" >>"$STATE/stderr.log" 2>&1
        [[ -r "${TELEGRAM_ENV:-$HERE/telegram.env}" ]] && "$HERE/telegram.sh" "$text" >>"$STATE/stderr.log" 2>&1
      fi ;;
    *) FAIL_SINCE=0; FAIL_ALERTED=0 ;;
  esac

  # 刚启动给常驻进程一轮的时间写状态；之后还不在就踢一次，再不行交给 agent
  if (( $(date +%s) - STARTED > INTERVAL + 30 )) && ! daemon_alive; then
    if (( ! KICKED )); then
      launchctl kickstart -k "gui/$(id -u)/$LABEL" >/dev/null 2>&1
      KICKED=1; STARTED=$(date +%s)
    else
      echo "$(date '+%H:%M:%S') DAEMON_DOWN 常驻轮询进程没在跑：先跑 $HERE/install.sh，再看 $STATE/daemon.log"
      exit 5
    fi
  fi

  if [[ -s "$QUEUE" ]] && queue_lock; then
    NEW=$(jq -s '[.[] | del(.queued_at)] | unique_by(.message_id)' "$QUEUE" 2>/dev/null)
    if [[ -n "$NEW" ]]; then
      : > "$QUEUE"
      queue_unlock
      printf "%s\n" "$NEW" > "$OUT"
      echo "$(date '+%H:%M:%S') NEW $(printf '%s\n' "$NEW" | jq 'length')"
      cat "$OUT"
      exit 0
    fi
    queue_unlock
  fi
  sleep 5
done
