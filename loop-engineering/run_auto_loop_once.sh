#!/usr/bin/env bash
# run_auto_loop_once.sh - 自動調度入口 v1.0
# 固定流程：watcher -> orchestrator -> aixin_bridge
# 每層最多執行一次，本輪最多處理一個任務
# Codex 最多 1 次，verifier 最多 1 次，失敗立即停止

set -euo pipefail

WATCHER="$HOME/loop-engineering/loop_watcher.sh"
ORCHESTRATOR="$HOME/loop-engineering/loop_orchestrator.sh"
AIXIN_BRIDGE="$HOME/.hermes/skills/technical-status-reporting/loop-report-interpreter/aixin_queue_bridge.sh"
STATE_FILE="$HOME/loop-engineering/logs/auto_loop_state.json"
LOG="$HOME/loop-engineering/logs/auto_loop.log"

mkdir -p "$(dirname "$STATE_FILE")"

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [auto_loop] $*" | tee -a "$LOG" >&2; }

TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)
log "===== run_auto_loop_once 開始 $TS ====="

# 初始狀態
WATCHER_CREATED_TASK=false
TASK_ID=""
ORCHESTRATOR_STATUS="not_run"
CODEX_CALLS=0
VERIFIER_RUNS=0
AIXIN_INTERPRETED=false
NEXT_TASK_CREATED=false
WAITING_APPROVAL_CREATED=false
STOP_REASON=""

save_state() {
  jq -n \
    --arg ts "$TS" \
    --argjson wct "$WATCHER_CREATED_TASK" \
    --arg tid "$TASK_ID" \
    --arg os "$ORCHESTRATOR_STATUS" \
    --argjson cc "$CODEX_CALLS" \
    --argjson vr "$VERIFIER_RUNS" \
    --argjson ai "$AIXIN_INTERPRETED" \
    --argjson ntc "$NEXT_TASK_CREATED" \
    --argjson wac "$WAITING_APPROVAL_CREATED" \
    --arg sr "$STOP_REASON" \
    '{
      run_at: $ts,
      watcher_created_task: $wct,
      task_id: $tid,
      orchestrator_status: $os,
      codex_calls: $cc,
      verifier_runs: $vr,
      aixin_interpreted: $ai,
      next_task_created: $ntc,
      waiting_approval_created: $wac,
      stop_reason: $sr
    }' > "$STATE_FILE"
}

# ===== 層一：watcher =====
log "--- 層一：loop_watcher.sh ---"
WATCHER_OUTPUT=""
if WATCHER_OUTPUT=$(bash "$WATCHER" 2>>"$LOG"); then
  TASKS_CREATED="${WATCHER_OUTPUT##*$'\n'}"
  TASKS_CREATED="${TASKS_CREATED//[^0-9]/}"
  TASKS_CREATED="${TASKS_CREATED:-0}"
  if [[ "$TASKS_CREATED" -gt 0 ]]; then
    WATCHER_CREATED_TASK=true
    log "watcher 建立 $TASKS_CREATED 個任務"
  else
    log "watcher：無新問題"
  fi
else
  STOP_REASON="watcher_failed"
  log "watcher 失敗，立即停止"
  save_state
  exit 1
fi

# ===== 層二：orchestrator =====
log "--- 層二：loop_orchestrator.sh ---"
ORCH_OUTPUT=""
if ORCH_OUTPUT=$(bash "$ORCHESTRATOR" 2>>"$LOG"); then
  ORCHESTRATOR_STATUS="$ORCH_OUTPUT"
  log "orchestrator 結果: $ORCH_OUTPUT"

  # 解析 task_id（從 orchestrator log 或 completed 目錄）
  LATEST_COMPLETED=$(find "$HOME/loop-engineering/queue/completed" \
    -name "*.json" ! -name "*.aixin.txt" | sort -r | head -1)
  if [[ -n "$LATEST_COMPLETED" ]]; then
    TASK_ID=$(jq -r '.task_id' "$LATEST_COMPLETED" 2>/dev/null || echo "")
    CODEX_CALLS=$(jq -r '.codex_calls // 0' "$LATEST_COMPLETED" 2>/dev/null || echo "0")
    VERIFIER_RUNS=$(jq -r '.verifier_runs // 0' "$LATEST_COMPLETED" 2>/dev/null || echo "0")
  fi

  # 確認是否建立了 waiting-approval
  LATEST_WAITING=$(find "$HOME/loop-engineering/queue/waiting-approval" \
    -name "*.json" | sort -r | head -1)
  if [[ -n "$LATEST_WAITING" ]]; then
    WAITING_APPROVAL_CREATED=true
  fi

  if echo "$ORCH_OUTPUT" | grep -q "^no_task"; then
    STOP_REASON="no_pending_task"
    log "無 pending 任務，停止"
    save_state
    exit 0
  elif echo "$ORCH_OUTPUT" | grep -q "^failed:"; then
    STOP_REASON="orchestrator_$(echo "$ORCH_OUTPUT" | cut -d: -f2)"
    log "orchestrator 失敗: $STOP_REASON，立即停止"
    save_state
    exit 1
  fi
else
  STOP_REASON="orchestrator_error"
  log "orchestrator 執行失敗，立即停止"
  save_state
  exit 1
fi

# ===== 層三：aixin_bridge =====
log "--- 層三：aixin_queue_bridge.sh ---"
BRIDGE_OUTPUT=""
if BRIDGE_OUTPUT=$(bash "$AIXIN_BRIDGE" 2>>"$LOG"); then
  log "bridge 輸出: $BRIDGE_OUTPUT"

  AIXIN_INTERPRETED=$(echo "$BRIDGE_OUTPUT" | jq -r '.aixin_interpreted // false' 2>/dev/null || echo "false")

  NEXT_PENDING=$(echo "$BRIDGE_OUTPUT" | jq -r '.next_pending_id // ""' 2>/dev/null || echo "")
  WAITING_ID=$(echo "$BRIDGE_OUTPUT" | jq -r '.waiting_approval_id // ""' 2>/dev/null || echo "")

  [[ -n "$NEXT_PENDING" ]] && NEXT_TASK_CREATED=true
  [[ -n "$WAITING_ID" ]] && WAITING_APPROVAL_CREATED=true
else
  STOP_REASON="aixin_bridge_failed"
  log "aixin_bridge 失敗，立即停止"
  save_state
  exit 1
fi

STOP_REASON="completed_normally"
log "===== run_auto_loop_once 完成 ====="

save_state
log "狀態已寫入: $STATE_FILE"

cat "$STATE_FILE"
