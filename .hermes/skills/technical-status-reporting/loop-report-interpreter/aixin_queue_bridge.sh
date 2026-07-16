#!/usr/bin/env bash
# aixin_queue_bridge.sh - 愛芯自動交接層 v1.1
# 讀取最新 completed 任務 -> 解讀 -> 附加說明
# waiting-approval 只由 orchestrator 建立，此處只解讀，不建立任何任務

set -euo pipefail

QUEUE_COMPLETED="$HOME/loop-engineering/queue/completed"
QUEUE_PENDING="$HOME/loop-engineering/queue/pending"
QUEUE_WAITING="$HOME/loop-engineering/queue/waiting-approval"
INTERPRETER="$HOME/loop-engineering/run_interpreter.sh"
LOG="$HOME/loop-engineering/logs/aixin_bridge.log"

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [aixin_bridge] $*" | tee -a "$LOG" >&2; }

# 取得最新 completed 任務（排除 .aixin.txt）
TASK_FILE=$(find "$QUEUE_COMPLETED" -name "*.json" \
  ! -name "*.aixin.txt" | sort -r | head -1)

if [[ -z "$TASK_FILE" ]]; then
  log "queue/completed 無任務可解讀"
  echo '{"aixin_interpreted":false,"reason":"no_completed_task"}'
  exit 0
fi

TASK_ID=$(jq -r '.task_id' "$TASK_FILE")
REPORT_PATH=$(jq -r '.report_path // ""' "$TASK_FILE")
TASK_ISSUE=$(jq -r '.detected_issue // ""' "$TASK_FILE")

log "解讀任務: $TASK_ID"

if [[ -z "$REPORT_PATH" || ! -f "$REPORT_PATH" ]]; then
  log "報告檔案不存在: $REPORT_PATH，跳過"
  echo '{"aixin_interpreted":false,"reason":"report_not_found"}'
  exit 0
fi

AIXIN_TXT="$QUEUE_COMPLETED/${TASK_ID}.aixin.txt"
if [[ -f "$AIXIN_TXT" ]]; then
  log "任務 $TASK_ID 已解讀過，跳過"
  echo '{"aixin_interpreted":false,"reason":"already_interpreted"}'
  exit 0
fi

log "執行 run_interpreter.sh"

INTERP_JSON=""
if INTERP_JSON=$(bash "$INTERPRETER" "$REPORT_PATH" "$AIXIN_TXT" 2>>"$LOG"); then
  log "解讀完成"
else
  log "ERROR: run_interpreter.sh 執行失敗"
  echo '{"aixin_interpreted":false,"reason":"interpreter_error"}'
  exit 1
fi

NEXT_TASK_TYPE=$(echo "$INTERP_JSON" | jq -r '.next_task_type // ""' 2>/dev/null || echo "")
REQUIRES_APPROVAL=$(echo "$INTERP_JSON" | jq -r '.requires_approval // false' 2>/dev/null || echo "false")

log "解讀結果: next_task_type=$NEXT_TASK_TYPE requires_approval=$REQUIRES_APPROVAL"

# ---- 愛芯只附加說明，不建立 waiting-approval ----
# waiting-approval 由 orchestrator 統一管理（含 fingerprint 去重）
{
  echo ""
  echo "==== 愛芯交接說明 ===="
  if [[ "$REQUIRES_APPROVAL" == "true" ]]; then
    # 找到 orchestrator 建立的對應 waiting-approval 任務
    WA_TASK=$(find "$QUEUE_WAITING" -name "*.json" | \
      xargs grep -l "\"detected_issue\": \"${TASK_ISSUE}\"" 2>/dev/null | \
      sort | head -1) || WA_TASK=""
    if [[ -n "$WA_TASK" ]]; then
      WA_ID=$(jq -r '.task_id' "$WA_TASK" 2>/dev/null || echo "")
      echo "waiting-approval 任務（由 orchestrator 建立）: $WA_ID"
    else
      echo "waiting-approval 已由 orchestrator 處理（fingerprint 去重生效）"
    fi
    echo "愛芯不重複建立 waiting-approval"
  else
    echo "無需 waiting-approval"
  fi
} >> "$AIXIN_TXT"

RESULT=$(jq -n \
  --arg tid "$TASK_ID" \
  --arg txt "$AIXIN_TXT" \
  --arg nt "$NEXT_TASK_TYPE" \
  --argjson ra "$REQUIRES_APPROVAL" \
  '{
    aixin_interpreted: true,
    task_id: $tid,
    aixin_txt: $txt,
    next_task_type: $nt,
    waiting_approval_id: "",
    next_pending_id: "",
    requires_approval: $ra,
    note: "waiting-approval 由 orchestrator 統一建立，aixin 不重複建立"
  }')

log "bridge 完成（無 waiting-approval 建立）"
echo "$RESULT"
