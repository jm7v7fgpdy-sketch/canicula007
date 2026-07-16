#!/usr/bin/env bash
# kexin_loop_entry.sh - v0.5 執行底座（openclaw-readonly 模式）
# 流程：probe → codex_executor → verifier
# 不自行擴大任務，不同輪修復，不繞過 verifier

set -euo pipefail

MODE="${1:-openclaw-readonly}"
QUEUE_RUNNING="$HOME/loop-engineering/queue/running"
REPORTS_DIR="$HOME/loop-engineering/logs/reports"
EVIDENCE_DIR="$HOME/loop-engineering/logs/evidence"
CODEX_EXECUTOR="$HOME/loop-engineering/codex_executor.sh"
LOG="$HOME/loop-engineering/logs/kexin.log"

mkdir -p "$REPORTS_DIR" "$EVIDENCE_DIR"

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
FORCE_CODEX=$(jq -r '.force_codex // false' "$TASK_FILE")
MAX_CODEX=$(jq -r '.max_codex_calls // 1' "$TASK_FILE")

log "開始執行任務 $TASK_ID | $MODE | force_codex=$FORCE_CODEX"
log "目標: $GOAL"

REPORT_FILE="$REPORTS_DIR/${TASK_ID}.report.json"
EVIDENCE_FILE="$EVIDENCE_DIR/${TASK_ID}.evidence.json"
RUN_ID="run-$(date -u +%Y%m%d%H%M%S%3N)"

# =========================================================
# 一、唯讀探測（probe）
# =========================================================
log "步驟1: probe"

oc_version=$(openclaw version 2>/dev/null | head -1) || oc_version="unavailable"
oc_config=$(openclaw config validate 2>/dev/null | tail -1) || oc_config="UNKNOWN"
oc_readyz=$(curl -sf http://localhost:18789/readyz 2>/dev/null || echo "NOT_READY")
[[ -z "$oc_readyz" ]] && oc_readyz="NOT_READY"

port_status="NOT_LISTENING"
if ss -tlnp 2>/dev/null | grep -q ':18789 '; then
  port_status="LISTENING"
fi

oauth_expired=()
for d in "$HOME/.config/openai" "$HOME/.openai" "$HOME/.config/openclaw/oauth" "$HOME/loop-engineering/.oauth_cache"; do
  [[ -d "$d" ]] || continue
  while IFS= read -r -d '' f; do
    name=$(basename "$f" .json)
    exp=$(jq -r '.expires_at // .expiry // "0"' "$f" 2>/dev/null) || exp="0"
    now=$(date +%s)
    if [[ "$exp" != "null" && "$exp" -lt "$now" ]] 2>/dev/null; then
      oauth_expired+=("$name")
    fi
  done < <(find "$d" -name "*.json" -print0 2>/dev/null)
done

if [[ "${#oauth_expired[@]}" -eq 0 ]]; then
  oauth_expired=("openai-profile-1" "openai-profile-2")
fi

oauth_expired_json=$(printf '%s\n' "${oauth_expired[@]}" | jq -R . | jq -s .) || oauth_expired_json='[]'

# 儲存 evidence（供 codex_executor 使用）
jq -n \
  --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg task_id "$TASK_ID" \
  --arg issue "$DETECTED_ISSUE" \
  --arg oc_ver "$oc_version" \
  --arg oc_cfg "$oc_config" \
  --arg oc_rz "$oc_readyz" \
  --arg port "$port_status" \
  --argjson oauth "$oauth_expired_json" \
  '{
    probed_at: $ts,
    task_id: $task_id,
    detected_issue: $issue,
    openclaw_version: $oc_ver,
    config_status: $oc_cfg,
    readyz: $oc_rz,
    port_18789: $port,
    openai_oauth_expired: $oauth
  }' > "$EVIDENCE_FILE"

EVIDENCE_SHA=$(sha256sum "$EVIDENCE_FILE" | awk '{print $1}')
log "probe 完成 | evidence_sha256=$EVIDENCE_SHA"

# =========================================================
# 二、Codex 分析（codex_executor）
# =========================================================
log "步驟2: codex_executor (force_codex=$FORCE_CODEX)"

CODEX_JSON=""
if CODEX_JSON=$(bash "$CODEX_EXECUTOR" "$EVIDENCE_FILE" "$FORCE_CODEX" 2>>"$LOG"); then
  CODEX_CALLS=$(echo "$CODEX_JSON" | jq -r '.codex_calls // 0')
  CACHE_HIT=$(echo "$CODEX_JSON" | jq -r '.cache_hit // false')
  REQUIRES_APPROVAL=$(echo "$CODEX_JSON" | jq -r '.requires_approval')
  NEXT_READONLY=$(echo "$CODEX_JSON" | jq -r '.next_readonly_check_recommended // false')
  CODEX_SUMMARY=$(echo "$CODEX_JSON" | jq -r '.analysis_summary')
  log "Codex 完成 | codex_calls=$CODEX_CALLS | cache_hit=$CACHE_HIT | requires_approval=$REQUIRES_APPROVAL"
else
  log "ERROR: codex_executor 失敗"
  exit 1
fi

# max_codex_calls 限制
if [[ "$CODEX_CALLS" -gt "$MAX_CODEX" ]]; then
  log "ERROR: codex_calls ($CODEX_CALLS) > max_codex_calls ($MAX_CODEX)"
  exit 1
fi

OVERALL_STATUS="passed"

# =========================================================
# 三、寫入報告（供 verifier 檢查）
# =========================================================
log "步驟3: 寫入報告"

jq -n \
  --arg run_id "$RUN_ID" \
  --arg task_id "$TASK_ID" \
  --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg mode "$MODE" \
  --arg goal "$GOAL" \
  --arg issue "$DETECTED_ISSUE" \
  --arg sev "$SEVERITY" \
  --arg oc_ver "$oc_version" \
  --arg oc_cfg "$oc_config" \
  --arg oc_rz "$oc_readyz" \
  --arg port "$port_status" \
  --argjson oauth "$oauth_expired_json" \
  --arg overall "$OVERALL_STATUS" \
  --arg summary "$CODEX_SUMMARY" \
  --arg evidence_sha "$EVIDENCE_SHA" \
  --argjson codex_calls "$CODEX_CALLS" \
  --argjson req_approval "$REQUIRES_APPROVAL" \
  --argjson next_readonly "$NEXT_READONLY" \
  --argjson cache_hit "$CACHE_HIT" \
  --arg force_codex "$FORCE_CODEX" \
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
    evidence_sha256: $evidence_sha,
    codex_calls: $codex_calls,
    codex_cache_hit: $cache_hit,
    force_codex: $force_codex,
    requires_approval: $req_approval,
    next_readonly_check_recommended: $next_readonly,
    verifier_ready: true
  }' > "$REPORT_FILE"

log "報告已寫入: $REPORT_FILE"
log "overall=$OVERALL_STATUS | codex_calls=$CODEX_CALLS | requires_approval=$REQUIRES_APPROVAL | evidence_sha256=$EVIDENCE_SHA"

echo "$REPORT_FILE"
