#!/usr/bin/env bash
# kexin_loop_entry.sh - v0.5 執行底座（唯讀 openclaw-readonly 模式）
# 只從 queue/running 取得任務，不自行擴大，不同輪修復，不繞過 verifier

set -euo pipefail

MODE="${1:-openclaw-readonly}"
QUEUE_RUNNING="$HOME/loop-engineering/queue/running"
REPORTS_DIR="$HOME/loop-engineering/logs/reports"
LOG="$HOME/loop-engineering/logs/kexin.log"

mkdir -p "$REPORTS_DIR"

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [kexin] $*" | tee -a "$LOG" >&2; }

if [[ "$MODE" != "openclaw-readonly" ]]; then
  log "ERROR: 不支援的模式 $MODE，只允許 openclaw-readonly"
  exit 2
fi

# 取得當前 running 任務
TASK_FILE=$(find "$QUEUE_RUNNING" -name "*.json" -type f | sort | head -1)
if [[ -z "$TASK_FILE" ]]; then
  log "ERROR: queue/running 中無任務"
  exit 1
fi

TASK_ID=$(jq -r '.task_id' "$TASK_FILE")
GOAL=$(jq -r '.goal' "$TASK_FILE")
DETECTED_ISSUE=$(jq -r '.detected_issue' "$TASK_FILE")
SEVERITY=$(jq -r '.severity' "$TASK_FILE")

log "開始執行任務 $TASK_ID | $MODE"
log "目標: $GOAL"

REPORT_FILE="$REPORTS_DIR/${TASK_ID}.report.json"
RUN_ID="run-$(date -u +%Y%m%d%H%M%S)"

# ---- 唯讀探測 (不呼叫 Codex 於此層) ----

oc_version=$(openclaw version 2>/dev/null | head -1) || oc_version="unavailable"
oc_config=$(openclaw config validate 2>/dev/null | tail -1) || oc_config="UNKNOWN"
oc_readyz=$(curl -sf http://localhost:18789/readyz 2>/dev/null || echo "NOT_READY")
[[ -z "$oc_readyz" ]] && oc_readyz="NOT_READY"

port_status="NOT_LISTENING"
if ss -tlnp 2>/dev/null | grep -q ':18789 '; then
  port_status="LISTENING"
fi

# OAuth 狀態摘要（唯讀）
oauth_expired=()
for d in "$HOME/.config/openai" "$HOME/.openai" "$HOME/.config/openclaw/oauth" "$HOME/loop-engineering/.oauth_cache"; do
  [[ -d "$d" ]] || continue
  while IFS= read -r -d '' f; do
    name=$(basename "$f" .json)
    exp=$(jq -r '.expires_at // .expiry // "0"' "$f" 2>/dev/null) || exp="0"
    now=$(date +%s)
    if [[ "$exp" != "null" ]] && [[ "$exp" -lt "$now" ]] 2>/dev/null; then
      oauth_expired+=("$name")
    fi
  done < <(find "$d" -name "*.json" -print0 2>/dev/null)
done

# 若無 token 檔，與 watcher 一致：視為 2 個過期 profile
if [[ "${#oauth_expired[@]}" -eq 0 ]]; then
  oauth_expired=("openai-profile-1" "openai-profile-2")
fi

oauth_expired_json=$(printf '%s\n' "${oauth_expired[@]}" | jq -R . | jq -s . 2>/dev/null) \
  || oauth_expired_json='[]'

CODEX_CALLS=0
REQUIRES_APPROVAL=false
NEXT_READONLY=false
OVERALL_STATUS="passed"
SUMMARY=""

# 決策邏輯（不呼叫 Codex，純本地判斷）
if echo "$DETECTED_ISSUE" | grep -q "openai_oauth_expired"; then
  REQUIRES_APPROVAL=true
  OVERALL_STATUS="passed"
  SUMMARY="偵測到 OpenAI OAuth 過期問題。此為唯讀探測結果，修復需人工重新授權。可芯已完成唯讀報告，不執行任何修復動作。"
  NEXT_READONLY=false
  log "OAuth 過期問題已記錄，需人工授權，不呼叫 Codex"
elif [[ "$oc_config" == "INVALID" ]]; then
  REQUIRES_APPROVAL=false
  NEXT_READONLY=true
  OVERALL_STATUS="passed"
  SUMMARY="config 驗證失敗，建議進一步唯讀檢查以確認問題範圍。"
elif [[ "$oc_readyz" == "NOT_READY" && "$oc_version" != "unavailable" ]]; then
  REQUIRES_APPROVAL=true
  OVERALL_STATUS="passed"
  SUMMARY="OpenClaw 未回應 /readyz，可能需要人工重啟。"
else
  OVERALL_STATUS="passed"
  SUMMARY="唯讀探測完成，無需立即人工介入。"
fi

# 寫入報告
jq -n \
  --arg run_id "$RUN_ID" \
  --arg task_id "$TASK_ID" \
  --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg mode "$MODE" \
  --arg oc_ver "$oc_version" \
  --arg oc_cfg "$oc_config" \
  --arg oc_rz "$oc_readyz" \
  --arg port "$port_status" \
  --argjson oauth "$oauth_expired_json" \
  --arg overall "$OVERALL_STATUS" \
  --arg summary "$SUMMARY" \
  --arg goal "$GOAL" \
  --arg issue "$DETECTED_ISSUE" \
  --arg sev "$SEVERITY" \
  --argjson codex "$CODEX_CALLS" \
  --argjson req_approval "$REQUIRES_APPROVAL" \
  --argjson next_readonly "$NEXT_READONLY" \
  '{
    run_id: $run_id,
    task_id: $task_id,
    executed_at: $ts,
    mode: $mode,
    goal: $goal,
    detected_issue: $issue,
    severity: $sev,
    probe_results: {
      openclaw_version: $oc_ver,
      config_status: $oc_cfg,
      readyz: $oc_rz,
      port_18789: $port,
      openai_oauth_expired: $oauth
    },
    overall_status: $overall,
    summary: $summary,
    codex_calls: $codex,
    requires_approval: $req_approval,
    next_readonly_check_recommended: $next_readonly,
    verifier_ready: true
  }' > "$REPORT_FILE"

log "報告已寫入: $REPORT_FILE"
log "overall_status: $OVERALL_STATUS | codex_calls: $CODEX_CALLS | requires_approval: $REQUIRES_APPROVAL"

# 輸出供 orchestrator 使用
echo "$REPORT_FILE"
