#!/usr/bin/env bash
# loop_orchestrator.sh - 任務狀態機 v1.1
# 每次只處理一個任務，Codex 最多 1 次，verifier 最多 1 次
# waiting-approval 只由此處建立（含 fingerprint 去重）
# 不使用無限 while

set -euo pipefail

QUEUE_PENDING="$HOME/loop-engineering/queue/pending"
QUEUE_RUNNING="$HOME/loop-engineering/queue/running"
QUEUE_COMPLETED="$HOME/loop-engineering/queue/completed"
QUEUE_FAILED="$HOME/loop-engineering/queue/failed"
QUEUE_WAITING="$HOME/loop-engineering/queue/waiting-approval"
KEXIN="$HOME/loop-engineering/kexin_loop_entry.sh"
VERIFIER="$HOME/loop-engineering/verifier.sh"
LOG="$HOME/loop-engineering/logs/orchestrator.log"

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [orchestrator] $*" | tee -a "$LOG" >&2; }

# ---- fingerprint 計算 ----
compute_fingerprint() {
  local issue="$1"
  local base_issue profiles
  # 取 issue key（冒號前的部分）
  base_issue=$(echo "$issue" | cut -d: -f1)
  # 取 profiles（冒號後，若有的話）
  profiles=$(echo "$issue" | cut -s -d: -f2- | tr ',' '\n' | sort | tr '\n' ',' | sed 's/,$//')
  echo "human-approval-required|${base_issue}|${profiles}" | sha256sum | awk '{print $1}'
}

# ---- 去重檢查 ----
has_waiting_approval_fingerprint() {
  local fp="$1"
  while IFS= read -r -d '' f; do
    local existing_fp
    existing_fp=$(jq -r '.issue_fingerprint // ""' "$f" 2>/dev/null)
    [[ "$existing_fp" == "$fp" ]] && return 0
  done < <(find "$QUEUE_WAITING" -name "*.json" -print0 2>/dev/null)
  return 1
}

# 取得最舊的 pending 任務
TASK_FILE=$(find "$QUEUE_PENDING" -name "*.json" -type f | sort | head -1)

if [[ -z "$TASK_FILE" ]]; then
  log "queue/pending 為空，無任務可處理"
  echo "no_task"
  exit 0
fi

TASK_ID=$(jq -r '.task_id' "$TASK_FILE")
TASK_TYPE=$(jq -r '.type' "$TASK_FILE")
TASK_GOAL=$(jq -r '.goal' "$TASK_FILE")
TASK_ISSUE=$(jq -r '.detected_issue' "$TASK_FILE")
TASK_SEV=$(jq -r '.severity' "$TASK_FILE")
MAX_CODEX=$(jq -r '.max_codex_calls' "$TASK_FILE")
MAX_VER=$(jq -r '.max_verifier_runs' "$TASK_FILE")

log "取得任務: $TASK_ID | type=$TASK_TYPE | severity=$TASK_SEV"

# 原子移到 running
mv "$TASK_FILE" "$QUEUE_RUNNING/${TASK_ID}.json"

jq '.status = "running" | .started_at = (now | todate)' \
  "$QUEUE_RUNNING/${TASK_ID}.json" > "/tmp/task_tmp_$$.json"
mv "/tmp/task_tmp_$$.json" "$QUEUE_RUNNING/${TASK_ID}.json"
log "任務已移至 running"

CODEX_CALLS=0
VERIFIER_RUNS=0
OVERALL_STATUS="unknown"
REPORT_FILE=""
REPORT_SHA=""
EVIDENCE_SHA=""
RUN_ID=""
STOP_REASON=""

# ---- 執行 kexin ----
if [[ "$TASK_TYPE" == "openclaw-readonly" ]]; then
  log "呼叫 kexin_loop_entry.sh openclaw-readonly"

  if REPORT_FILE=$(bash "$KEXIN" "openclaw-readonly" 2>>"$LOG"); then
    log "kexin 執行完成，報告: $REPORT_FILE"
    RUN_ID=$(jq -r '.run_id' "$REPORT_FILE" 2>/dev/null || echo "")
    CODEX_CALLS=$(jq -r '.codex_calls' "$REPORT_FILE" 2>/dev/null || echo "0")
    OVERALL_STATUS=$(jq -r '.overall_status' "$REPORT_FILE" 2>/dev/null || echo "unknown")
    REQUIRES_APPROVAL=$(jq -r '.requires_approval' "$REPORT_FILE" 2>/dev/null || echo "false")
    NEXT_READONLY=$(jq -r '.next_readonly_check_recommended // false' "$REPORT_FILE" 2>/dev/null || echo "false")
    EVIDENCE_SHA=$(jq -r '.evidence_sha256 // ""' "$REPORT_FILE" 2>/dev/null || echo "")
  else
    log "kexin 執行失敗"
    STOP_REASON="kexin_failed"
    jq --arg r "failed" --arg s "$STOP_REASON" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
      '.status=$r | .stop_reason=$s | .completed_at=$ts' \
      "$QUEUE_RUNNING/${TASK_ID}.json" > "/tmp/task_tmp_$$.json"
    mv "/tmp/task_tmp_$$.json" "$QUEUE_FAILED/${TASK_ID}.json"
    rm -f "$QUEUE_RUNNING/${TASK_ID}.json"
    log "任務移至 failed"
    echo "failed:$STOP_REASON"
    exit 1
  fi
else
  log "ERROR: 不支援的任務類型: $TASK_TYPE"
  STOP_REASON="unsupported_task_type"
  jq --arg r "failed" --arg s "$STOP_REASON" --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    '.status=$r | .stop_reason=$s | .completed_at=$ts' \
    "$QUEUE_RUNNING/${TASK_ID}.json" > "/tmp/task_tmp_$$.json"
  mv "/tmp/task_tmp_$$.json" "$QUEUE_FAILED/${TASK_ID}.json"
  rm -f "$QUEUE_RUNNING/${TASK_ID}.json"
  echo "failed:$STOP_REASON"
  exit 1
fi

# ---- verifier (最多 1 次) ----
log "執行 verifier ($((VERIFIER_RUNS + 1))/${MAX_VER})"
VERIFIER_RUNS=$((VERIFIER_RUNS + 1))

VERIFY_RESULT=$(bash "$VERIFIER" "$REPORT_FILE" 2>>"$LOG") || VERIFY_RESULT="failed"

if echo "$VERIFY_RESULT" | grep -q "^passed:"; then
  REPORT_SHA=$(echo "$VERIFY_RESULT" | cut -d: -f2)
  log "verifier PASSED | sha256=$REPORT_SHA"

  # 移至 completed
  jq \
    --arg s "completed" \
    --arg rid "$RUN_ID" \
    --arg os "$OVERALL_STATUS" \
    --arg rp "$REPORT_FILE" \
    --arg rs "$REPORT_SHA" \
    --arg esha "$EVIDENCE_SHA" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson cc "$CODEX_CALLS" \
    --argjson vr "$VERIFIER_RUNS" \
    '.status=$s | .run_id=$rid | .overall_status=$os |
     .report_path=$rp | .report_sha256=$rs | .evidence_sha256=$esha |
     .completed_at=$ts | .codex_calls=$cc | .verifier_runs=$vr' \
    "$QUEUE_RUNNING/${TASK_ID}.json" > "/tmp/task_tmp_$$.json"
  mv "/tmp/task_tmp_$$.json" "$QUEUE_COMPLETED/${TASK_ID}.json"
  rm -f "$QUEUE_RUNNING/${TASK_ID}.json"
  log "任務已移至 completed"

  TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)

  if [[ "$REQUIRES_APPROVAL" == "true" ]]; then
    # ---- fingerprint 去重 ----
    FINGERPRINT=$(compute_fingerprint "$TASK_ISSUE")
    log "waiting-approval fingerprint=$FINGERPRINT"

    if has_waiting_approval_fingerprint "$FINGERPRINT"; then
      log "相同 fingerprint 已存在，跳過建立 waiting-approval"
      echo "completed:waiting-approval-skipped:duplicate"
    else
      NEXT_ID="task-$(date -u +%Y%m%d%H%M%S%3N)-approval"
      APPROVAL_GOAL=$(jq -r '.summary' "$REPORT_FILE" 2>/dev/null || echo "需要人工授權")
      jq -n \
        --arg id "$NEXT_ID" \
        --arg ts "$TS" \
        --arg goal "人工授權: $APPROVAL_GOAL" \
        --arg issue "$TASK_ISSUE" \
        --arg sev "$TASK_SEV" \
        --arg parent "$TASK_ID" \
        --arg fp "$FINGERPRINT" \
        '{
          task_id: $id,
          created_at: $ts,
          source: "orchestrator",
          type: "human-approval-required",
          goal: $goal,
          detected_issue: $issue,
          severity: $sev,
          status: "waiting-approval",
          parent_task_id: $parent,
          issue_fingerprint: $fp,
          max_codex_calls: 0,
          max_verifier_runs: 0,
          next_task: null,
          requires_approval: true
        }' > "$QUEUE_WAITING/${NEXT_ID}.json"
      log "已建立 waiting-approval 任務: $NEXT_ID | fingerprint=$FINGERPRINT"
      echo "completed:waiting-approval:$NEXT_ID"
    fi

  elif [[ "$NEXT_READONLY" == "true" ]]; then
    NEXT_ID="task-$(date -u +%Y%m%d%H%M%S%3N)-next"
    jq -n \
      --arg id "$NEXT_ID" \
      --arg ts "$TS" \
      --arg goal "延續唯讀深入檢查（承接 $TASK_ID）" \
      --arg issue "$TASK_ISSUE" \
      --arg sev "info" \
      --arg parent "$TASK_ID" \
      '{
        task_id: $id,
        created_at: $ts,
        source: "orchestrator",
        type: "openclaw-readonly",
        goal: $goal,
        detected_issue: $issue,
        severity: $sev,
        status: "pending",
        parent_task_id: $parent,
        max_codex_calls: 1,
        max_verifier_runs: 1,
        next_task: null,
        requires_approval: false
      }' > "$QUEUE_PENDING/${NEXT_ID}.json"
    log "已建立下一個 pending 任務: $NEXT_ID"
    echo "completed:next-pending:$NEXT_ID"

  else
    log "無下一步，本輪閉環完成"
    echo "completed:done"
  fi

else
  log "verifier FAILED: $VERIFY_RESULT"
  STOP_REASON="verifier_failed"

  jq \
    --arg s "failed" \
    --arg sr "$STOP_REASON" \
    --arg vr_result "$VERIFY_RESULT" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --argjson vr "$VERIFIER_RUNS" \
    '.status=$s | .stop_reason=$sr | .verifier_result=$vr_result |
     .completed_at=$ts | .verifier_runs=$vr' \
    "$QUEUE_RUNNING/${TASK_ID}.json" > "/tmp/task_tmp_$$.json"
  mv "/tmp/task_tmp_$$.json" "$QUEUE_FAILED/${TASK_ID}.json"
  rm -f "$QUEUE_RUNNING/${TASK_ID}.json"
  log "任務已移至 failed，不重試"
  echo "failed:verifier"
  exit 1
fi
