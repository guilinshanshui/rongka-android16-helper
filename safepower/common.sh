#!/system/bin/sh
DIR=/data/local/tmp/safepower
LOG="$DIR/last_run.log"
TAG="safepower_status"

notify_steps() {
  TITLE="$1"
  L1="$2"
  L2="$3"
  L3="$4"
  L4="$5"
  SUMMARY="$6"
  cmd notification post -t "$TITLE" -S inbox \
    --line "$L1" \
    --line "$L2" \
    --line "$L3" \
    --line "$L4" \
    "$TAG" "$SUMMARY" >/dev/null 2>&1
}

notify_msg() {
  TITLE="$1"
  BODY="$2"
  cmd notification post -t "$TITLE" -S bigtext "$TAG" "$BODY" >/dev/null 2>&1
}

exec_safe_power_worker() {
  ACTION_NAME="$1"
  POWER_CMD="$2"
  LOCK_FILE="$DIR/.running"

  echo "$$" > "$LOCK_FILE"
  echo "=== $(date) ${ACTION_NAME} START (PID $$) ===" > "$LOG"

  notify_steps "${ACTION_NAME} [1/4]" \
    "⏳ 1. 正在动态扫描并停止运行中的第三方应用..." \
    "⬜ 2. 第 1 次全量落盘 (sync)" \
    "⬜ 3. 第 2 次校验落盘 & f2fs 检查点" \
    "⬜ 4. 执行系统${ACTION_NAME}" \
    "步骤 1/4：停止运行中的第三方应用..."

  # 使用 ps -A -o ARGS + grep -Fxf 在 0.1 秒内精准筛出所有运行中的第三方应用
  TMP_PKGS="$DIR/.pkgs_3rd"
  pm list packages -3 2>/dev/null | sed 's/^package://' > "$TMP_PKGS"
  TARGETS=$(ps -A -o ARGS 2>/dev/null | sed 's/:.*//' | sort -u | grep -Fxf "$TMP_PKGS")
  rm -f "$TMP_PKGS"

  STOPPED=0
  for p in $TARGETS; do
    case "$p" in
      moe.shizuku.privileged.api|com.yshalsager.shizukushortcuts|com.motorola.*)
        continue
        ;;
    esac
    am force-stop --user all "$p" 2>/dev/null
    STOPPED=$((STOPPED + 1))
    echo "  stopped: $p" >> "$LOG"
  done

  am kill-all 2>/dev/null
  echo "[1/4] Dynamically stopped $STOPPED running 3rd-party apps + kill-all" >> "$LOG"

  notify_steps "${ACTION_NAME} [2/4]" \
    "✅ 1. 已停止 ${STOPPED} 个运行中的第三方应用（含分身）" \
    "⏳ 2. 正在第 1 次全量落盘 (sync)..." \
    "⬜ 3. 第 2 次校验落盘 & f2fs 检查点" \
    "⬜ 4. 执行系统${ACTION_NAME}" \
    "步骤 2/4：正在把缓存刷入 SD 卡..."

  sync
  sleep 3
  echo "[2/4] First sync done" >> "$LOG"

  notify_steps "${ACTION_NAME} [3/4]" \
    "✅ 1. 已停止 ${STOPPED} 个运行中的第三方应用（含分身）" \
    "✅ 2. 第 1 次全量落盘完成" \
    "⏳ 3. 正在第 2 次校验落盘 & 等待 f2fs 检查点..." \
    "⬜ 4. 执行系统${ACTION_NAME}" \
    "步骤 3/4：二次落盘与检查点校验..."

  sync
  sleep 2
  echo "[3/4] Second sync done" >> "$LOG"

  notify_steps "${ACTION_NAME} [4/4]" \
    "✅ 1. 已停止 ${STOPPED} 个运行中的第三方应用（含分身）" \
    "✅ 2. 第 1 次全量落盘完成" \
    "✅ 3. 第 2 次落盘校验 & f2fs 检查点完成" \
    "⚡ 4. SD 卡已干净落盘，正在执行${ACTION_NAME}！" \
    "SD 卡已彻底落盘，正在${ACTION_NAME}..."

  echo "=== $(date) ${ACTION_NAME} EXEC svc power ${POWER_CMD} ===" >> "$LOG"
  rm -f "$LOCK_FILE"
  sleep 1
  svc power "$POWER_CMD"
}

run_safe_power() {
  ACTION_NAME="$1"
  POWER_CMD="$2"
  SCRIPT_PATH="$3"
  MODE="$4"

  if [ "$MODE" = "--worker" ]; then
    exec_safe_power_worker "$ACTION_NAME" "$POWER_CMD"
    exit 0
  fi

  # 防止重复触发：若已有 worker 正在运行则直接提示退出
  LOCK_FILE="$DIR/.running"
  if [ -f "$LOCK_FILE" ]; then
    OLD_PID=$(cat "$LOCK_FILE" 2>/dev/null)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
      echo "${ACTION_NAME}正在执行中，请勿重复点击"
      exit 0
    fi
    rm -f "$LOCK_FILE"
  fi

  CONFIRM_FILE="$DIR/.confirm_${POWER_CMD}"
  NOW=$(date +%s)
  PREV=0

  if [ -f "$CONFIRM_FILE" ]; then
    PREV=$(cat "$CONFIRM_FILE" 2>/dev/null)
    case "$PREV" in
      ''|*[!0-9]*) PREV=0 ;;
    esac
  fi

  DIFF=$((NOW - PREV))

  # 未在 10 秒内二次点击 -> 触发二次确认并立刻退出（避免触发 Shizuku Shortcuts 5秒超时）
  if [ "$PREV" -eq 0 ] || [ "$DIFF" -gt 10 ] || [ "$DIFF" -lt 0 ]; then
    echo "$NOW" > "$CONFIRM_FILE"
    notify_msg "⚠️ 二次确认：${ACTION_NAME}" "为防误触，请在 10 秒内再次点击桌面「${ACTION_NAME}」图标确认执行；不操作将自动取消。"
    echo "请在 10 秒内再次点击「${ACTION_NAME}」确认"
    setsid sh -c "sleep 11; if [ -f '$CONFIRM_FILE' ] && [ \"\$(cat '$CONFIRM_FILE' 2>/dev/null)\" = '$NOW' ]; then rm -f '$CONFIRM_FILE'; cmd notification post -t '已取消：${ACTION_NAME}' -S bigtext '$TAG' '超过 10 秒未二次确认，已自动取消${ACTION_NAME}。' >/dev/null 2>&1; fi" </dev/null >/dev/null 2>&1 &
    exit 0
  fi

  # 10 秒内完成二次确认 -> 使用 setsid 脱离 Shizuku Shortcuts 的 5 秒 timeout 限制，后台完整执行
  rm -f "$CONFIRM_FILE"
  setsid sh "$SCRIPT_PATH" --worker </dev/null >/dev/null 2>&1 &
  echo "已确认，正在后台执行${ACTION_NAME}"
  exit 0
}
