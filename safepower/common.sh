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
    "⏳ 1. 正在停止运行中的第三方应用与分身用户..." \
    "⬜ 2. 全量落盘 (sync)" \
    "⬜ 3. 干净卸载 SD 卡私有卷 (写 CP_UMOUNT_FLAG)" \
    "⬜ 4. 执行系统${ACTION_NAME}" \
    "步骤 1/4：停止第三方应用与分身..."

  # 1a. 动态停止所有运行中的第三方应用（含全部分身），跳过 Shizuku 自身与摩托罗拉系统件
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
    echo "  stopped app: $p" >> "$LOG"
  done
  am kill-all 2>/dev/null

  # 1b. 动态停止所有非主用户（如应用分身 900/901/902/903/905），解除对 SD 卡的 FUSE 占用
  STOPPED_USERS=0
  SUB_USERS=$(pm list users 2>/dev/null | sed -n 's/.*UserInfo{\([0-9][0-9]*\):.*/\1/p')
  for u in $SUB_USERS; do
    if [ "$u" != "0" ]; then
      am stop-user -f "$u" >> "$LOG" 2>&1
      STOPPED_USERS=$((STOPPED_USERS + 1))
      echo "  stopped user: $u" >> "$LOG"
    fi
  done
  echo "[1/4] Stopped $STOPPED apps + $STOPPED_USERS sub-users" >> "$LOG"

  notify_steps "${ACTION_NAME} [2/4]" \
    "✅ 1. 已停止 ${STOPPED} 个应用与 ${STOPPED_USERS} 个分身用户" \
    "⏳ 2. 正在全量落盘 (sync)..." \
    "⬜ 3. 干净卸载 SD 卡私有卷 (写 CP_UMOUNT_FLAG)" \
    "⬜ 4. 执行系统${ACTION_NAME}" \
    "步骤 2/4：正在把缓存刷入 SD 卡..."

  sync
  sleep 2
  echo "[2/4] Pre-unmount sync done" >> "$LOG"

  notify_steps "${ACTION_NAME} [3/4]" \
    "✅ 1. 已停止 ${STOPPED} 个应用与 ${STOPPED_USERS} 个分身用户" \
    "✅ 2. 全量落盘 (sync) 完成" \
    "⏳ 3. 正在干净卸载 SD 卡私有卷 (sm unmount)..." \
    "⬜ 4. 执行系统${ACTION_NAME}" \
    "步骤 3/4：尝试干净卸载 SD 卡..."

  # 3. 动态查找外置融卡私有卷（例如 private:179,2）及其对应的 dm-N 内核设备号
  #    执行干净卸载，并通过内核级三重校验（sm 状态 + /proc/mounts + f2fs_ckpt 内核线程彻底退出）
  #    确认不是懒卸载 (MNT_DETACH)，确保真正写入 f2fs CP_UMOUNT_FLAG=1
  PVOLS=$(sm list-volumes private 2>/dev/null | awk '/^private:[0-9]+,[0-9]+[[:space:]]+mounted/ {print $1}')
  DM_MINOR=$(mount 2>/dev/null | sed -n 's|^/dev/block/dm-\([0-9][0-9]*\) on /mnt/expand/.*|\1|p' | head -n 1)
  echo "  pre-unmount mount: $(mount 2>/dev/null | grep '/mnt/expand/')" >> "$LOG"
  echo "  pre-unmount f2fs_ckpt: $(ps -A -o PID,NAME 2>/dev/null | grep f2fs_ckpt | tr '\n' ';')" >> "$LOG"

  UNMOUNT_STATUS="无已挂载的外置融卡卷"
  if [ -n "$PVOLS" ]; then
    ALL_OK=1
    for pv in $PVOLS; do
      TRY=1
      TRUE_UNMOUNTED=0
      while [ "$TRY" -le 2 ]; do
        echo "  [attempt $TRY] trying sm unmount $pv ..." >> "$LOG"
        UM_OUT=$(sm unmount "$pv" 2>&1)
        echo "  [attempt $TRY] sm unmount $pv out: $UM_OUT" >> "$LOG"
        WAIT_I=0
        STATE=""
        MNT_LEFT=""
        CKPT_LEFT=""
        while [ "$WAIT_I" -lt 8 ]; do
          STATE=$(sm list-volumes private 2>/dev/null | awk -v v="$pv" '$1==v {print $2}')
          MNT_LEFT=$(mount 2>/dev/null | grep '/mnt/expand/')
          if [ -n "$DM_MINOR" ]; then
            CKPT_LEFT=$(ps -A -o PID,NAME 2>/dev/null | grep -F "[f2fs_ckpt-254:${DM_MINOR}]")
          else
            CKPT_LEFT=""
          fi
          if [ "$STATE" = "unmounted" ] && [ -z "$MNT_LEFT" ] && [ -z "$CKPT_LEFT" ]; then
            TRUE_UNMOUNTED=1
            break
          fi
          sleep 1
          WAIT_I=$((WAIT_I + 1))
        done
        echo "  [attempt $TRY] state=$STATE | mnt_left=$( [ -n "$MNT_LEFT" ] && echo YES || echo NO ) | ckpt_left=$( [ -n "$CKPT_LEFT" ] && echo "$CKPT_LEFT" || echo GONE )" >> "$LOG"
        if [ "$TRUE_UNMOUNTED" -eq 1 ]; then
          break
        fi
        if [ "$TRY" -eq 1 ]; then
          echo "  unmount incomplete or lazy-detached, killing bg and retrying..." >> "$LOG"
          am kill-all 2>/dev/null
          sync
          sleep 2
        fi
        TRY=$((TRY + 1))
      done
      if [ "$TRUE_UNMOUNTED" -ne 1 ]; then
        ALL_OK=0
      fi
    done
    if [ "$ALL_OK" -eq 1 ]; then
      UNMOUNT_STATUS="✅ 3. SD 卡内核级真卸载成功（f2fs 线程已退出）"
    else
      UNMOUNT_STATUS="⚠️ 3. SD 卡存在残留占用未完全卸载（已落盘）"
    fi
  else
    UNMOUNT_STATUS="✅ 3. 无挂载中的外置融卡卷"
  fi

  # 冷关机 (shutdown) 会直接切断 SD 卡槽 3.3V 供电，卸载后额外给 SD 卡主控留足 6 秒刷盘时间
  if [ "$POWER_CMD" = "shutdown" ]; then
    sync
    sleep 4
    sync
    sleep 2
  else
    sync
    sleep 2
  fi
  echo "[3/4] Unmount phase done: $UNMOUNT_STATUS" >> "$LOG"

  notify_steps "${ACTION_NAME} [4/4]" \
    "✅ 1. 已停止 ${STOPPED} 个应用与 ${STOPPED_USERS} 个分身用户" \
    "✅ 2. 全量落盘 (sync) 完成" \
    "$UNMOUNT_STATUS" \
    "⚡ 4. 正在执行系统${ACTION_NAME}！" \
    "准备完毕，正在${ACTION_NAME}..."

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
