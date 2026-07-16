#!/usr/bin/env bash
# aixin_queue_bridge.sh - 愛芯自動交接層 v1.0
# 讀取最新 completed 任務 -> 解讀 -> 建立 pending 或 waiting-approval
# 不直接執行可芯，不修改 Loop 核心，不呼叫 Codex

set -euo pipefail

QUEUE_COMPLETED="$HOME/loop-engineering/queue/completed"
QUEUE_PENDING="$HOME/loop-engineering/queue/pending"
QUEUE_WAITING="$HOME/loop-engineering/queue/waiting-approval"
INTERPRETER="$HOME/loop-engineering/run_interpreter.sh"
LOG="$HOME/loop-engineering/logs/aixin_bridge.log"

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [aixin_bridge] $*" | tee -a "$LOG" >&2; }

# 取得最新 completed 任務（最後修改時間）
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
TASK_SEV=$(jq -r '.severity // "info"' "$TASK_FILE")

log "解讀任務: $TASK_ID"

# 確認報告存在
if [[ -z "$REPORT_PATH" || ! -f "$REPORT_PATH" ]]; then
  log "報告檔案不存在: $REPORT_PATH，跳過"
  echo '{"aixin_interpreted":false,"reason":"report_not_found"}'
  exit 0
fi

# 確認尚未解讀過（避免重複）
AIXIN_TXT="$QUEUE_COMPLETED/${TASK_ID}.aixin.txt"
if [[ -f "$AIXIN_TXT" ]]; then
  log "任務 $TASK_ID 已解讀過，跳過"
  echo '{"aixin_interpreted":false,"reason":"already_interpreted"}'
  exit 0
fi

log "執行 run_interpreter.sh"

# 執行解讀，寫入 .aixin.txt
INTERP_JSON=""
if INTERP_JSON=$(bash "$INTERPRETER" "$REPORT_PATH" "$AIXIN_TXT" 2>>"$LOG"); then
  log "解讀完成，輸出: $AIXIN_TXT"
else
  log "ERROR: run_interpreter.sh 執行失敗"
  echo '{"aixin_interpreted":false,"reason":"interpreter_error"}'
  exit 1
fi

# 讀取解讀結果
NEXT_TASK_TYPE=$(echo "$INTERP_JSON" | jq -r '.next_task_type // ""' 2>/dev/null || echo "")
REQUIRES_APPROVAL=$(echo "$INTERP_JSON" | jq -r '.requires_approval // false' 2>/dev/null || echo "false")
NEXT_READONLY=$(echo "$INTERP_JSON" | jq -r '.next_readonly // false' 2>/dev/null || echo "false")

log "解讀結果: next_task_type=$NEXT_TASK_TYPE requires_approval=$REQUIRES_APPROVAL"

TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
NEXT_TASK_ID=""
WAITING_APPROVAL_ID=""

# 建立下一步任務（愛芯決策，不直接執行）
if [[ "$REQUIRES_APPROVAL" == "true" || "$NEXT_TASK_TYPE" == "waiting-approval" ]]; then
  WAITING_APPROVAL_ID="task-$(date -u +%Y%m%d%H%M%S)-human"
  jq -n \
    --arg id "$WAITING_APPROVAL_ID" \
    --arg ts "$TS" \
    --arg parent "$TASK_ID" \
    --arg issue "$TASK_ISSUE" \
    --arg sev "$TASK_SEV" \
    '{
      task_id: $id,
      created_at: $ts,
      source: "aixin",
      type: "human-approval-required",
      goal: "OpenAI OAuth 需要永華人工重新授權。請執行 OpenAI OAuth 登入流程後通知可芯繼續。",
      detected_issue: $issue,
      severity: $sev,
      status: "waiting-approval",
      parent_task_id: $parent,
      max_codex_calls: 0,
      max_verifier_runs: 0,
      next_task: null,
      requires_approval: true,
      approval_instructions: "1. 執行 OpenAI OAuth 重新授權\n2. 確認兩個 profile 均已更新\n3. 通知可芯重新執行唯讀驗證"
    }' > "$QUEUE_WAITING/${WAITING_APPROVAL_ID}.json"
  log "建立 waiting-approval 任務 (from aixin): $WAITING_APPROVAL_ID"

elif [[ "$NEXT_TASK_TYPE" == "pending" || "$NEXT_READONLY" == "true" ]]; then
  NEXT_TASK_ID="task-$(date -u +%Y%m%d%H%M%S)-aixin-next"
  jq -n \
    --arg id "$NEXT_TASK_ID" \
    --arg ts "$TS" \
    --arg parent "$TASK_ID" \
    --arg issue "$TASK_ISSUE" \
    '{
      task_id: $id,
      created_at: $ts,
      source: "aixin",
      type: "openclaw-readonly",
      goal: "愛芯建議的下一個唯讀深入檢查（承接 '"$TASK_ID"' 解讀結果）",
      detected_issue: $issue,
      severity: "info",
      status: "pending",
      parent_task_id: $parent,
      max_codex_calls: 1,
      max_verifier_runs: 1,
      next_task: null,
      requires_approval: false
    }' > "$QUEUE_PENDING/${NEXT_TASK_ID}.json"
  log "建立 pending 任務 (from aixin): $NEXT_TASK_ID"
fi

# 附加 aixin 摘要到 .aixin.txt
{
  echo ""
  echo "==== 愛芯建立任務 ===="
  [[ -n "$WAITING_APPROVAL_ID" ]] && echo "waiting-approval: $WAITING_APPROVAL_ID"
  [[ -n "$NEXT_TASK_ID" ]] && echo "next-pending: $NEXT_TASK_ID"
  [[ -z "$WAITING_APPROVAL_ID" && -z "$NEXT_TASK_ID" ]] && echo "無後續任務建立"
} >> "$AIXIN_TXT"

RESULT=$(jq -n \
  --arg tid "$TASK_ID" \
  --arg txt "$AIXIN_TXT" \
  --arg nt "$NEXT_TASK_TYPE" \
  --arg waid "${WAITING_APPROVAL_ID:-}" \
  --arg ntid "${NEXT_TASK_ID:-}" \
  --argjson ra "$REQUIRES_APPROVAL" \
  '{
    aixin_interpreted: true,
    task_id: $tid,
    aixin_txt: $txt,
    next_task_type: $nt,
    waiting_approval_id: $waid,
    next_pending_id: $ntid,
    requires_approval: $ra
  }')

log "bridge 完成"
echo "$RESULT"
