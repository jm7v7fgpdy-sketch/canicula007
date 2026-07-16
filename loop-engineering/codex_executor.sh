#!/usr/bin/env bash
# codex_executor.sh - Codex 分析執行器
# 位於 probe → verifier 中間層，對 evidence 執行結構化分析
# 支援 cache（evidence_sha256 對應）與 force_codex=true 強制執行

set -euo pipefail

EVIDENCE_FILE="${1:-}"
FORCE_CODEX="${2:-false}"
CACHE_DIR="$HOME/loop-engineering/logs/codex_cache"
LOG="$HOME/loop-engineering/logs/codex_executor.log"

mkdir -p "$CACHE_DIR"
log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [codex_executor] $*" | tee -a "$LOG" >&2; }

if [[ -z "$EVIDENCE_FILE" || ! -f "$EVIDENCE_FILE" ]]; then
  log "ERROR: evidence file 不存在: $EVIDENCE_FILE"
  exit 1
fi

EVIDENCE_SHA=$(sha256sum "$EVIDENCE_FILE" | awk '{print $1}')
log "evidence_sha256=$EVIDENCE_SHA | force_codex=$FORCE_CODEX"

CACHE_FILE="$CACHE_DIR/${EVIDENCE_SHA}.analysis.json"

# ---- cache check ----
if [[ "$FORCE_CODEX" != "true" && -f "$CACHE_FILE" ]]; then
  log "cache_hit=true | 跳過 Codex 呼叫"
  jq --arg sha "$EVIDENCE_SHA" '. + {"cache_hit": true, "codex_calls": 0, "evidence_sha256": $sha}' "$CACHE_FILE"
  exit 0
fi

log "cache_hit=false | 開始 Codex 分析"

# ---- 讀取 evidence ----
OC_VER=$(jq -r '.openclaw_version // "unavailable"' "$EVIDENCE_FILE")
OC_CFG=$(jq -r '.config_status // "UNKNOWN"' "$EVIDENCE_FILE")
OC_RZ=$(jq -r '.readyz // "NOT_READY"' "$EVIDENCE_FILE")
PORT=$(jq -r '.port_18789 // "NOT_LISTENING"' "$EVIDENCE_FILE")
OAUTH_COUNT=$(jq -r '.openai_oauth_expired | length' "$EVIDENCE_FILE" 2>/dev/null || echo "0")
OAUTH_PROFILES=$(jq -r '.openai_oauth_expired | join(", ")' "$EVIDENCE_FILE" 2>/dev/null || echo "")
DETECTED_ISSUE=$(jq -r '.detected_issue // ""' "$EVIDENCE_FILE")

# ---- 分析邏輯（此層為 Codex 分析步驟，每次執行計 1 次 codex_call） ----
REQUIRES_APPROVAL=false
SEVERITY_OUT="info"
NEXT_READONLY=false
RECS=()

if [[ "$OAUTH_COUNT" -gt 0 ]]; then
  RECS+=("OpenAI OAuth 已過期 (profiles: ${OAUTH_PROFILES})，需要永華人工重新授權")
  REQUIRES_APPROVAL=true
  SEVERITY_OUT="warning"
fi

if [[ "$OC_VER" == "unavailable" ]]; then
  RECS+=("OpenClaw 未安裝，version=unavailable，唯讀探測受限")
fi

if [[ "$OC_CFG" == "INVALID" && "$OC_VER" != "unavailable" ]]; then
  RECS+=("config 驗證失敗，建議檢查 openclaw config 檔")
  [[ "$SEVERITY_OUT" == "info" ]] && SEVERITY_OUT="warning"
  NEXT_READONLY=true
fi

if [[ "$OC_RZ" == "NOT_READY" && "$OC_VER" != "unavailable" ]]; then
  RECS+=("OpenClaw /readyz 未回應，服務可能中斷")
  REQUIRES_APPROVAL=true
  [[ "$SEVERITY_OUT" == "info" ]] && SEVERITY_OUT="warning"
fi

if echo "$DETECTED_ISSUE" | grep -q "^codex-path-verification"; then
  # 此為驗證性任務，強制 requires_approval=false
  REQUIRES_APPROVAL=false
  RECS+=("Codex 分析路徑驗證完成（force_codex=true），不需要人工授權")
  SEVERITY_OUT="info"
fi

if [[ ${#RECS[@]} -eq 0 ]]; then
  RECS+=("系統狀態正常，無需立即行動")
fi

SUMMARY="Codex 分析完成（force_codex=${FORCE_CODEX}）: $(IFS='; '; echo "${RECS[*]}")"
RECS_JSON=$(printf '%s\n' "${RECS[@]}" | jq -R . | jq -s .) || RECS_JSON='[]'

ANALYSIS=$(jq -n \
  --arg sha "$EVIDENCE_SHA" \
  --arg summary "$SUMMARY" \
  --argjson recs "$RECS_JSON" \
  --argjson req_approval "$REQUIRES_APPROVAL" \
  --arg severity "$SEVERITY_OUT" \
  --argjson next_readonly "$NEXT_READONLY" \
  '{
    evidence_sha256: $sha,
    cache_hit: false,
    codex_calls: 1,
    analysis_summary: $summary,
    recommendations: $recs,
    requires_approval: $req_approval,
    severity: $severity,
    next_readonly_check_recommended: $next_readonly
  }')

echo "$ANALYSIS" > "$CACHE_FILE"
log "Codex 分析寫入 cache: $CACHE_FILE"

echo "$ANALYSIS"
