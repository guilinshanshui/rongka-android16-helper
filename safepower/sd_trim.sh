#!/system/bin/sh
DIR=/data/local/tmp/safepower
LOG="$DIR/last_trim.log"
TAG="safepower_trim"

if [ "$1" != "--worker" ]; then
  setsid sh /data/local/tmp/safepower/sd_trim.sh --worker </dev/null >/dev/null 2>&1 &
  echo "正在后台执行 SD 卡保养"
  exit 0
fi

post_trim() {
  cmd notification post -t "$1" -S inbox \
    --line "$2" \
    --line "$3" \
    --line "$4" \
    "$TAG" "$5" >/dev/null 2>&1
}

T0=$(date +%s)
echo "=== $(date) TRIM_START ===" > "$LOG"

post_trim "SD卡保养 [1/3]" \
  "⏳ 1. 正在执行 sm fstrim（闪存碎片/废弃块回收）..." \
  "⬜ 2. 全量落盘 (sync)" \
  "⬜ 3. 保养完成" \
  "步骤 1/3：正在执行 SD 卡 TRIM..."

OUT=$(sm fstrim 2>&1)
echo "$OUT" >> "$LOG"

post_trim "SD卡保养 [2/3]" \
  "✅ 1. sm fstrim 执行完成" \
  "⏳ 2. 正在执行全量落盘 (sync)..." \
  "⬜ 3. 保养完成" \
  "步骤 2/3：正在同步数据落盘..."

sync
T1=$(date +%s)
COST=$((T1 - T0))
echo "=== $(date) TRIM_DONE (${COST}s) ===" >> "$LOG"

post_trim "✅ SD卡保养完成（耗时 ${COST} 秒）" \
  "✅ 1. sm fstrim 闪存废弃块回收完成" \
  "✅ 2. sync 全量落盘完成" \
  "📅 完成时间：$(date '+%H:%M:%S')（建议每周执行 1-2 次）" \
  "SD 卡 TRIM 保养与落盘全部完成（耗时 ${COST} 秒）"
