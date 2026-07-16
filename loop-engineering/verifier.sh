#!/usr/bin/env bash
# verifier.sh - 驗證 kexin 產生的報告是否合格
# v1.0 | 最多被呼叫 1 次

set -euo pipefail

REPORT_FILE="${1:-}"
LOG="$HOME/loop-engineering/logs/verifier.log"

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [verifier] $*" | tee -a "$LOG" >&2; }

if [[ -z "$REPORT_FILE" || ! -f "$REPORT_FILE" ]]; then
  log "FAILED: 報告檔案不存在: $REPORT_FILE"
  echo "failed"
  exit 1
fi

log "驗證報告: $REPORT_FILE"

# 必要欄位檢查
REQUIRED_FIELDS=("run_id" "task_id" "executed_at" "mode" "overall_status" "summary" "probe_results" "codex_calls" "requires_approval" "evidence_sha256")

all_ok=true
for field in "${REQUIRED_FIELDS[@]}"; do
  has=$(jq -r --arg f "$field" 'has($f)' "$REPORT_FILE" 2>/dev/null)
  if [[ "$has" != "true" ]]; then
    log "FAILED: 缺少必要欄位: $field"
    all_ok=false
  fi
done

if ! $all_ok; then
  log "FAILED: 報告格式不完整"
  echo "failed"
  exit 1
fi

# 檢查 overall_status
overall=$(jq -r '.overall_status' "$REPORT_FILE")
if [[ "$overall" != "passed" && "$overall" != "warning" && "$overall" != "failed" ]]; then
  log "FAILED: overall_status 值無效: $overall"
  echo "failed"
  exit 1
fi

# 檢查 codex_calls 不超過 1
codex=$(jq -r '.codex_calls' "$REPORT_FILE")
if [[ "$codex" -gt 1 ]]; then
  log "FAILED: codex_calls 超過限制 (${codex} > 1)"
  echo "failed"
  exit 1
fi

# 計算 SHA256
report_sha=$(sha256sum "$REPORT_FILE" | awk '{print $1}')

log "PASSED: 報告驗證通過 | sha256=$report_sha | overall=$overall | codex_calls=$codex"
echo "passed:$report_sha"
