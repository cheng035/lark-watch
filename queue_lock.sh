# 队列文件锁（被 poll.sh / watch.sh source）：poll.sh 追加、watch.sh 取走，两边都在锁内操作 queue.jsonl。
# mkdir 是原子的，拿不到就重试；锁目录超过 60 秒视为持锁进程已死，直接回收。

QUEUE_LOCK="${LARK_WATCH_STATE_DIR:-$HOME/.local/state/lark-watch}/queue.lock"

queue_lock() {
  local i
  for i in {1..50}; do
    mkdir "$QUEUE_LOCK" 2>/dev/null && return 0
    if [[ -d "$QUEUE_LOCK" ]] && (( $(date +%s) - $(stat -f %m "$QUEUE_LOCK" 2>/dev/null || print 0) > 60 )); then
      rmdir "$QUEUE_LOCK" 2>/dev/null
      continue
    fi
    sleep 0.2
  done
  return 1
}

queue_unlock() { rmdir "$QUEUE_LOCK" 2>/dev/null; }
