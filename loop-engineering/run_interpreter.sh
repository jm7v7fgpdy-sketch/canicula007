#!/usr/bin/env bash
# run_interpreter.sh - 愛芯八項解讀模組
# v1.0 | 只讀報告，不執行任何修復

set -euo pipefail

REPORT_FILE="${1:-}"
OUTPUT_FILE="${2:-}"
LOG="$HOME/loop-engineering/logs/interpreter.log"

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [interpreter] $*" | tee -a "$LOG" >&2; }

if [[ -z "$REPORT_FILE" || ! -f "$REPORT_FILE" ]]; then
  log "ERROR: 報告檔案不存在: $REPORT_FILE"
  exit 1
fi

log "開始解讀: $REPORT_FILE"

# 讀取報告欄位
run_id=$(jq -r '.run_id' "$REPORT_FILE")
task_id=$(jq -r '.task_id' "$REPORT_FILE")
overall=$(jq -r '.overall_status' "$REPORT_FILE")
summary=$(jq -r '.summary' "$REPORT_FILE")
goal=$(jq -r '.goal' "$REPORT_FILE")
issue=$(jq -r '.detected_issue' "$REPORT_FILE")
severity=$(jq -r '.severity' "$REPORT_FILE")
codex=$(jq -r '.codex_calls' "$REPORT_FILE")
req_approval=$(jq -r '.requires_approval' "$REPORT_FILE")
next_readonly=$(jq -r '.next_readonly_check_recommended // false' "$REPORT_FILE")
oc_ver=$(jq -r '.probe_results.openclaw_version' "$REPORT_FILE")
oc_cfg=$(jq -r '.probe_results.config_status' "$REPORT_FILE")
oc_rz=$(jq -r '.probe_results.readyz' "$REPORT_FILE")
port=$(jq -r '.probe_results.port_18789' "$REPORT_FILE")
oauth_expired=$(jq -r '.probe_results.openai_oauth_expired | join(", ")' "$REPORT_FILE" 2>/dev/null || echo "")

# 八項解讀
i1_status="$overall"
i2_issue="$issue | severity=$severity"
i3_scope="本次為唯讀探測，OpenClaw version=$oc_ver, config=$oc_cfg, readyz=$oc_rz, port 18789=$port"

if [[ -n "$oauth_expired" ]]; then
  i4_root_cause="OpenAI OAuth token 過期 (profiles: $oauth_expired)，導致 OpenAI API 存取失敗"
else
  i4_root_cause="$summary"
fi

i5_impact="OAuth 過期影響所有依賴 OpenAI API 的功能，Codex 呼叫將全部失敗直至重新授權"

if [[ "$req_approval" == "true" ]]; then
  i6_action="需要人工介入：重新執行 OpenAI OAuth 授權流程（需永華手動操作）"
  i7_next_task="建立 waiting-approval 任務，等待永華重新授權後再繼續"
  i8_handoff="交由永華人工處理，可芯本輪不執行任何後續修復"
elif [[ "$next_readonly" == "true" ]]; then
  i6_action="可安全延續：建議執行下一個唯讀深入檢查"
  i7_next_task="建立 pending 唯讀任務"
  i8_handoff="可交由可芯自動執行下一個唯讀任務"
else
  i6_action="無需立即行動"
  i7_next_task="無"
  i8_handoff="本輪閉環完成，等待下次 watcher 偵測"
fi

NEXT_TASK_TYPE=""
if [[ "$req_approval" == "true" ]]; then
  NEXT_TASK_TYPE="waiting-approval"
elif [[ "$next_readonly" == "true" ]]; then
  NEXT_TASK_TYPE="pending"
fi

TS=$(date -u +%Y-%m-%dT%H:%M:%SZ)

# 產生解讀文字
cat > "${OUTPUT_FILE:-/dev/stdout}" << EOF
==== 愛芯八項解讀 ====
任務 ID : $task_id
Run ID  : $run_id
解讀時間: $TS

[1] 整體狀態     : $i1_status
[2] 問題描述     : $i2_issue
[3] 探測範圍     : $i3_scope
[4] 根本原因     : $i4_root_cause
[5] 影響範圍     : $i5_impact
[6] 建議行動     : $i6_action
[7] 下一步任務   : $i7_next_task
[8] 交接說明     : $i8_handoff

Codex 呼叫次數: $codex
需要人工介入 : $req_approval
下一任務類型 : ${NEXT_TASK_TYPE:-無}
EOF

log "解讀完成 | next_task_type=${NEXT_TASK_TYPE:-無}"

# 輸出供 bridge 使用的 JSON
echo "{\"next_task_type\":\"${NEXT_TASK_TYPE}\",\"requires_approval\":${req_approval},\"next_readonly\":${next_readonly}}"
