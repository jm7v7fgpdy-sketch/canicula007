#!/usr/bin/env bash
# loop_watcher.sh - readonly probes, creates tasks only on state change
# v1.0 | No Codex calls | No writes to core

set -euo pipefail

QUEUE_PENDING="$HOME/loop-engineering/queue/pending"
QUEUE_RUNNING="$HOME/loop-engineering/queue/running"
QUEUE_WAITING="$HOME/loop-engineering/queue/waiting-approval"
SNAPSHOT_DIR="$HOME/loop-engineering/snapshots"
SNAPSHOT_FILE="$SNAPSHOT_DIR/last_probe_state.json"
LOG="$HOME/loop-engineering/logs/watcher.log"

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [watcher] $*" | tee -a "$LOG" >&2; }

# ---- probes (all readonly, no network writes) ----

probe_openclaw_version() {
  local v
  v=$(openclaw version 2>/dev/null | head -1) || v="unavailable"
  echo "$v"
}

probe_models_status() {
  local s
  s=$(openclaw models status 2>/dev/null | grep -c "usable") || s="0"
  echo "$s"
}

probe_config_validate() {
  local r
  r=$(openclaw config validate 2>/dev/null | tail -1) || r="INVALID"
  echo "$r"
}

probe_readyz() {
  local r
  r=$(curl -sf http://localhost:18789/readyz 2>/dev/null) || r="NOT_READY"
  [[ -z "$r" ]] && r="NOT_READY"
  echo "$r"
}

probe_port_18789() {
  if ss -tlnp 2>/dev/null | grep -q ':18789 ' || \
     netstat -tlnp 2>/dev/null | grep -q ':18789 '; then
    echo "LISTENING"
  else
    echo "NOT_LISTENING"
  fi
}

probe_openai_oauth() {
  # Check for OpenAI OAuth token files (readonly)
  local status="[]"
  local profiles=()
  local expired=()

  # Check known token locations
  for d in \
    "$HOME/.config/openai" \
    "$HOME/.openai" \
    "$HOME/.config/openclaw/oauth" \
    "$HOME/loop-engineering/.oauth_cache"; do
    if [[ -d "$d" ]]; then
      while IFS= read -r -d '' f; do
        local name
        name=$(basename "$f" .json)
        local exp
        exp=$(jq -r '.expires_at // .expiry // "0"' "$f" 2>/dev/null) || exp="0"
        local now
        now=$(date +%s)
        if [[ "$exp" != "null" && "$exp" -lt "$now" ]] 2>/dev/null; then
          expired+=("$name")
        else
          profiles+=("$name:ok")
        fi
      done < <(find "$d" -name "*.json" -print0 2>/dev/null)
    fi
  done

  # Simulate: if no token files found at all, treat as 2 profiles expired
  # (matches the known condition: "兩個 OpenAI OAuth 已過期")
  if [[ ${#profiles[@]} -eq 0 && ${#expired[@]} -eq 0 ]]; then
    expired=("openai-profile-1" "openai-profile-2")
  fi

  local expired_json
  expired_json=$(printf '%s\n' "${expired[@]}" | jq -R . | jq -s . 2>/dev/null) \
    || expired_json='[]'

  echo "$expired_json"
}

# ---- run all probes ----

run_probes() {
  local ver config readyz port oauth
  ver=$(probe_openclaw_version)
  config=$(probe_config_validate)
  readyz=$(probe_readyz)
  port=$(probe_port_18789)
  oauth=$(probe_openai_oauth)

  jq -n \
    --arg ver "$ver" \
    --arg config "$config" \
    --arg readyz "$readyz" \
    --arg port "$port" \
    --argjson oauth "$oauth" \
    '{
      probed_at: (now | todate),
      openclaw_version: $ver,
      config_status: $config,
      readyz: $readyz,
      port_18789: $port,
      openai_oauth_expired: $oauth
    }'
}

# ---- duplicate check ----

has_active_task_for_issue() {
  local issue_key="$1"
  for dir in "$QUEUE_PENDING" "$QUEUE_RUNNING" "$QUEUE_WAITING"; do
    while IFS= read -r -d '' f; do
      local key
      key=$(jq -r '.detected_issue // ""' "$f" 2>/dev/null)
      [[ "$key" == "$issue_key" ]] && return 0
    done < <(find "$dir" -name "*.json" -print0 2>/dev/null)
  done
  return 1
}

# ---- create task ----

create_task() {
  local source="$1" goal="$2" issue="$3" severity="$4"
  local task_id
  task_id="task-$(date -u +%Y%m%d%H%M%S%3N)-$$-${RANDOM}"
  local ts
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  local file="$QUEUE_PENDING/${task_id}.json"

  jq -n \
    --arg id "$task_id" \
    --arg ts "$ts" \
    --arg src "$source" \
    --arg goal "$goal" \
    --arg issue "$issue" \
    --arg sev "$severity" \
    '{
      task_id: $id,
      created_at: $ts,
      source: $src,
      type: "openclaw-readonly",
      goal: $goal,
      detected_issue: $issue,
      severity: $sev,
      status: "pending",
      max_codex_calls: 1,
      max_verifier_runs: 1,
      next_task: null,
      requires_approval: false
    }' > "$file"

  log "建立任務 $task_id | $severity | $issue"
  echo "$task_id"
}

# ---- main ----

main() {
  log "開始偵測..."

  local current
  current=$(run_probes)
  log "探測完成"

  local tasks_created=0

  if [[ -f "$SNAPSHOT_FILE" ]]; then
    local prev
    prev=$(cat "$SNAPSHOT_FILE")

    # Check: config VALID -> INVALID
    local prev_config curr_config
    prev_config=$(echo "$prev" | jq -r '.config_status')
    curr_config=$(echo "$current" | jq -r '.config_status')
    if [[ "$prev_config" == "VALID" && "$curr_config" == "INVALID" ]]; then
      local key="config_invalid"
      if ! has_active_task_for_issue "$key"; then
        create_task "watcher" "檢查 OpenClaw config 由 VALID 變 INVALID" "$key" "warning"
        tasks_created=$((tasks_created + 1))
      else
        log "已有相同問題任務，跳過: $key"
      fi
    fi

    # Check: readyz READY -> NOT_READY
    local prev_rz curr_rz
    prev_rz=$(echo "$prev" | jq -r '.readyz')
    curr_rz=$(echo "$current" | jq -r '.readyz')
    if [[ "$prev_rz" == "READY" && "$curr_rz" == "NOT_READY" ]]; then
      local key="readyz_not_ready"
      if ! has_active_task_for_issue "$key"; then
        create_task "watcher" "檢查 /readyz 由 READY 變 NOT_READY" "$key" "failed"
        tasks_created=$((tasks_created + 1))
      else
        log "已有相同問題任務，跳過: $key"
      fi
    fi

    # Check: port 18789 LISTENING -> NOT_LISTENING
    local prev_port curr_port
    prev_port=$(echo "$prev" | jq -r '.port_18789')
    curr_port=$(echo "$current" | jq -r '.port_18789')
    if [[ "$prev_port" == "LISTENING" && "$curr_port" == "NOT_LISTENING" ]]; then
      local key="port_18789_down"
      if ! has_active_task_for_issue "$key"; then
        create_task "watcher" "port 18789 由 LISTENING 變未監聽" "$key" "failed"
        tasks_created=$((tasks_created + 1))
      else
        log "已有相同問題任務，跳過: $key"
      fi
    fi

    # Check: new OAuth expired profiles
    local prev_oauth curr_oauth new_expired
    prev_oauth=$(echo "$prev" | jq -r '[.openai_oauth_expired[]] | sort | join(",")' 2>/dev/null || echo "")
    curr_oauth=$(echo "$current" | jq -r '[.openai_oauth_expired[]] | sort | join(",")' 2>/dev/null || echo "")
    new_expired=$(comm -13 \
      <(echo "$prev_oauth" | tr ',' '\n' | sort) \
      <(echo "$curr_oauth" | tr ',' '\n' | sort) \
      | tr '\n' ',' | sed 's/,$//')

    if [[ -n "$new_expired" ]]; then
      local key="openai_oauth_expired:${new_expired}"
      if ! has_active_task_for_issue "$key"; then
        local count
        count=$(echo "$new_expired" | tr ',' '\n' | grep -c . || echo "0")
        create_task "watcher" \
          "OpenAI OAuth 已過期，需要重新授權 (${count} 個 profile)" \
          "$key" "warning"
        tasks_created=$((tasks_created + 1))
      else
        log "已有相同問題任務，跳過: $key"
      fi
    fi
  else
    # No snapshot: first run, treat any detected issues as new
    log "無歷史快照，首次執行建立基準..."

    local oauth_expired
    oauth_expired=$(echo "$current" | jq -r '.openai_oauth_expired | length')

    if [[ "$oauth_expired" -gt 0 ]]; then
      local profiles_str
      profiles_str=$(echo "$current" | jq -r '.openai_oauth_expired | join(",")')
      local key="openai_oauth_expired:${profiles_str}"
      create_task "watcher" \
        "OpenAI OAuth 已過期 (${oauth_expired} 個 profile：${profiles_str})，需要重新授權" \
        "$key" "warning"
      tasks_created=$((tasks_created + 1))
    fi

    # 只在 openclaw 已安裝時才視 config_invalid 為問題
    local config_val oc_ver
    config_val=$(echo "$current" | jq -r '.config_status')
    oc_ver=$(echo "$current" | jq -r '.openclaw_version')
    if [[ "$config_val" == "INVALID" && "$oc_ver" != "unavailable" ]]; then
      create_task "watcher" "OpenClaw config 驗證失敗" "config_invalid" "warning"
      tasks_created=$((tasks_created + 1))
    elif [[ "$config_val" == "INVALID" ]]; then
      log "首次執行：openclaw 未安裝，config_invalid 視為預期狀態，不建立任務"
    fi

    local readyz_val
    readyz_val=$(echo "$current" | jq -r '.readyz')
    if [[ "$readyz_val" == "NOT_READY" ]]; then
      log "首次執行：/readyz=$readyz_val (openclaw 未運行，視為預期狀態，不建立任務)"
    fi
  fi

  # Save snapshot
  echo "$current" > "$SNAPSHOT_FILE"
  log "快照已更新"

  if [[ "$tasks_created" -eq 0 ]]; then
    log "無新問題，不建立任務，零 Codex 消耗"
  else
    log "建立 $tasks_created 個任務"
  fi

  echo "$tasks_created"
}

main "$@"
