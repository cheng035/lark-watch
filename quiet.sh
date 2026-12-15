# 免打扰时段（被 notify.sh / telegram.sh / watch.sh source）。
# LARK_WATCH_QUIET="19:00-10:00"（本机时区，可跨零点）；留空 = 不启用。
# 免打扰内的提醒先进队列，结束后由 watch.sh 汇总成一条发出；只有 --emergency 才穿透。

QUIET_QUEUE="${LARK_WATCH_STATE_DIR:-$HOME/.local/state/lark-watch}/quiet_queue.txt"

# 当前是否在免打扰时段：返回 0 = 是
in_quiet_hours() {
  local spec="${LARK_WATCH_QUIET:-}"
  [[ "$spec" =~ '^([0-9]{1,2}):([0-9]{2})-([0-9]{1,2}):([0-9]{2})$' ]] || return 1
  local start=$(( 10#${match[1]} * 60 + 10#${match[2]} ))
  local end=$(( 10#${match[3]} * 60 + 10#${match[4]} ))
  local now=$(( 10#$(date +%H) * 60 + 10#$(date +%M) ))
  if (( start <= end )); then
    (( now >= start && now < end ))
  else
    (( now >= start || now < end ))   # 跨零点，如 19:00-10:00
  fi
}

# 把一条提醒放进队列（带时间戳，多行压成一行）
queue_quiet() {
  mkdir -p "${QUIET_QUEUE:h}"
  print -r -- "$(date '+%m-%d %H:%M') ${1//$'\n'/ ⏎ }" >> "$QUIET_QUEUE"
}
