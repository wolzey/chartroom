# shellcheck shell=bash
# second-mate.sh - the per-home Second Mate service (Stage 2): handles routine wakes so the
# First Mate (XO) stays focused on the commander.
#
# Architecture:
#   - Runs on the brain (one service per opted-in home, CHARTROOM_SECOND_MATE=on|shadow).
#   - Subscribes to the wake stream via `chartroom watch --role second-mate` on its own cursor
#     (.watch-cursor.second-mate) plus a committed watermark (.watch-cursor.second-mate.committed)
#     updated only after a task's wake batch has been handled or escalated.
#   - Fast-escalates forbidden permit classes and plan-gate decisions in <50 ms with 0 LLM calls.
#   - Runs short, fresh `claude -p` judgment calls (overridable via CHARTROOM_SECOND_MATE_CMD)
#     inside a strict mechanical fence (CHARTROOM_SECOND_MATE_RUN=1 + PreToolUse tool sandbox).
#   - Writes escalations (`es-xxxx`) to the home's mailbox so the First Mate wakes immediately
#     (including client homes over brain_watch1 and SQLite store homes).
#   - Heartbeats every CHARTROOM_SECOND_MATE_HEARTBEAT (15 s) to second-mate/heartbeat.json; if
#     it stops or goes stale (>45 s), the XO's watch detects [second-mate down], rewinds its
#     cursor to .watch-cursor.second-mate.committed, rescans open permits, and falls back to the
#     full stream with zero silent drops.

second_mate_dir() { printf '%s/second-mate' "$CR_HOME"; }
second_mate_heartbeat_file() { printf '%s/heartbeat.json' "$(second_mate_dir)"; }
second_mate_audit_file() { printf '%s/audit.ndjson' "$(second_mate_dir)"; }
second_mate_pidfile() { printf '%s/service.pid' "$(second_mate_dir)"; }
second_mate_watch_pidfile() { printf '%s/watch.pid' "$(second_mate_dir)"; }
second_mate_logfile() { printf '%s/service.log' "$(second_mate_dir)"; }
second_mate_cursor_file() { printf '%s/.watch-cursor.second-mate' "$CR_HOME"; }
second_mate_committed_file() { printf '%s/.watch-cursor.second-mate.committed' "$CR_HOME"; }
second_mate_sm_state_file() { printf '%s/.watch-sm-state' "$CR_HOME"; }
second_mate_state_file() { printf '%s/second-mate-state.json' "$(tdir "$1")"; }
second_mate_memory_file() { printf '%s/second-mate.md' "$(tdir "$1")"; }

# ---------------------------------------------------------------- liveness & heartbeat

second_mate_write_heartbeat() { # <started-iso> <in-flight> <last-wake-iso-or-empty>
  local d f now_iso now_s tmp
  d="$(second_mate_dir)"; f="$(second_mate_heartbeat_file)"
  mkdir -p "$d"
  now_iso="$(now)"; printf -v now_s '%(%s)T' -1
  tmp="$f.tmp.$$"
  jq -cn --argjson pid "$$" --arg started "$1" --arg at "$now_iso" --argjson epoch "$now_s" \
    --arg ver "$CR_VERSION" --arg mode "$CR_SECOND_MATE" --argjson inflight "${2:-0}" --arg lw "${3:-}" \
    '{schema: 1, pid: $pid, started: $started, at: $at, epoch: $epoch, version: $ver, mode: $mode,
      in_flight: $inflight, last_wake_at: (if $lw == "" then null else $lw end)}' >"$tmp" &&
    mv "$tmp" "$f"
}

# 0 when a second-mate daemon process is alive with a fresh heartbeat (in either on or shadow mode).
second_mate_daemon_alive() {
  local f pid epoch now_s args
  f="$(second_mate_heartbeat_file)"
  [[ -s "$f" ]] || return 1
  IFS=$'\t' read -r pid epoch < <(jq -r '[(.pid // ""), (.epoch // "")] | @tsv' "$f" 2>/dev/null || true)
  [[ "$pid" =~ ^[0-9]+$ && "$epoch" =~ ^[0-9]+$ ]] || return 1
  pid_alive "$pid" || return 1
  args="$(ps -p "$pid" -o args= 2>/dev/null || true)"
  [[ "$args" == *"second-mate"*"run"* ]] || return 1
  printf -v now_s '%(%s)T' -1
  (( now_s - epoch <= CR_SECOND_MATE_STALE && now_s - epoch >= -30 ))
}

# 0 when second mate is enabled (CHARTROOM_SECOND_MATE=on) AND its daemon is alive and fresh.
# This is the single liveness predicate cmd_watch uses to decide filtered vs. full stream.
second_mate_alive() {
  [[ "$CR_SECOND_MATE" == on ]] || return 1
  second_mate_daemon_alive
}

second_mate_heartbeat_pid() {
  local f; f="$(second_mate_heartbeat_file)"
  [[ -s "$f" ]] || return 0
  jq -r '.pid // empty' "$f" 2>/dev/null || true
}

second_mate_heartbeat_age() {
  local f epoch now_s age
  f="$(second_mate_heartbeat_file)"
  [[ -s "$f" ]] || { echo "none"; return 0; }
  epoch="$(jq -r '.epoch // empty' "$f" 2>/dev/null || true)"
  [[ "$epoch" =~ ^[0-9]+$ ]] || { echo "unknown"; return 0; }
  printf -v now_s '%(%s)T' -1
  age=$((now_s - epoch))
  (( age < 0 )) && age=0
  if (( age < 60 )); then printf '%ds' "$age"
  elif (( age < 3600 )); then printf '%dm%ds' $((age / 60)) $((age % 60))
  else printf '%dh%dm' $((age / 3600)) $((age % 3600 / 60)); fi
}

# ---------------------------------------------------------------- escalations (es-xxxx)

escalations_json() { # [--all]
  local all=false lines
  [[ "${1:-}" == --all ]] && all=true
  lines="$(mailbox_lines)" || exit 1
  jq -R -s -c --argjson all "$all" --arg re "$CR_ESCALATION_ID_RE" <<<"$lines" '
    [split("\n")[] | fromjson? | select(type == "object" and (.id | type) == "string")] as $recs
    | ([$recs[] | select(.kind == "ack")] | map({key: .id, value: (.at // "")}) | from_entries) as $acks
    | [$recs[] | select(.kind == "escalation" and (.id | test($re)) and (.summary | type) == "string")
       | {id, at: (.at // null), task: (.task // null), project: (.project // null),
          reason: (.reason // "decision"), ref: (.ref // null), breaking: (.breaking == true),
          summary: (.summary | gsub("(?![\\n\\t])[[:cntrl:]]"; "")),
          recommended: (.recommended // null),
          acked: ($acks[.id] != null), acked_at: ($acks[.id] // null)}
       | select($all or (.acked | not))]
    | sort_by(.at // "")'
}

# Replay unacked escalations on a fresh XO watch start (like watch_unread_tells).
watch_unread_escalations() {
  mailbox_any || return 0
  local rows out
  rows="$(escalations_json)"
  [[ "$(jq length <<<"$rows")" -gt 0 ]] || return 0
  out="$(jq -r --argjson focus "${WATCH_FOCUS:-null}" "$FOCUS_JQ"'
    def one: gsub("[[:cntrl:]]+"; " ");
    .[]
    | (($focus != null) and (.breaking != true)
        and ({project: (.project // ""), id: (.task // ""), text: (.summary // "")} | focus_item($focus) | not)) as $held
    | "[second-mate \(.id)]"
      + (if (.project | type) == "string" and .project != "" then " [\(.project | one)]" else "" end)
      + (if (.task | type) == "string" and .task != "" then " [\(.task | one)]" else "" end)
      + (if $held then " [held]" else "" end)
      + " (\((.reason // "decision") | tostring | one)) "
      + (.summary | one)
      + (if (.recommended | type) == "string" and .recommended != "" then " (recommended: \(.recommended | one))" else "" end)' <<<"$rows")"
  if [[ -n "$out" ]]; then printf '%s\n' "$out"; WOKE=1; fi
}

second_mate_emit_escalation() { # --reason R --summary S [--task ID] [--project P] [--ref REF] [--breaking] [--recommended REC]
  local task="" project="" reason="" ref="" breaking=false summary="" recommended=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --task) task="${2:-}"; shift 2 ;;
      --project) project="${2:-}"; shift 2 ;;
      --reason) reason="${2:-}"; shift 2 ;;
      --ref) ref="${2:-}"; shift 2 ;;
      --breaking) breaking=true; shift ;;
      --summary) summary="${2:-}"; shift 2 ;;
      --recommended) recommended="${2:-}"; shift 2 ;;
      *) die "second-mate escalate: unknown arg $1" ;;
    esac
  done
  [[ "$reason" =~ ^(permit|decision|verified-done|blocked|review|stuck|schedule)$ ]] ||
    die "second-mate escalate: --reason must be permit, decision, verified-done, blocked, review, stuck or schedule"
  summary="$(printf '%s' "$summary" | LC_ALL=C tr -d '\000-\010\013-\037\177' | tr '\n' ' ')"
  [[ -n "${summary//[[:space:]]/}" ]] || die "second-mate escalate: --summary cannot be empty"
  if [[ -n "$task" && -z "$project" ]] && task_exists "$task"; then
    project="$(project_label "$task" 2>/dev/null || true)"
  fi
  if [[ -n "$recommended" ]]; then
    recommended="$(printf '%s' "$recommended" | LC_ALL=C tr -d '\000-\010\013-\037\177' | tr '\n' ' ')"
  fi
  # Avoid duplicate open escalations for the same ref (e.g. a permit card already escalated).
  if [[ -n "$ref" ]]; then
    local existing
    existing="$(escalations_json | jq -r --arg r "$ref" '[.[] | select(.ref == $r)][0].id // empty' 2>/dev/null || true)"
    if [[ -n "$existing" ]]; then
      second_mate_record_action escalate "$ref" "" "$summary"
      printf '%s\n' "$existing"
      return 0
    fi
  fi
  local id used rec
  used="$(mailbox_lines)" || exit 1
  while true; do
    id="es-$(rand_hex4)"
    grep -q "\"id\":\"$id\"" <<<"$used" || break
  done
  rec="$(jq -cn --arg id "$id" --arg at "$(now)" --arg task "$task" --arg project "$project" \
    --arg reason "$reason" --arg ref "$ref" --argjson breaking "$breaking" \
    --arg summary "${summary:0:1200}" --arg rec_text "${recommended:0:400}" '
    {schema: 1, kind: "escalation", id: $id, at: $at,
     task: (if $task == "" then null else $task end),
     project: (if $project == "" then null else $project end),
     reason: $reason,
     ref: (if $ref == "" then null else $ref end),
     breaking: $breaking,
     summary: $summary,
     recommended: (if $rec_text == "" then null else $rec_text end)}')"
  mailbox_put "$CR_HOME" "$rec"
  stamp_changed
  bell_ring "" watch
  second_mate_record_action escalate "${ref:-$id}" "" "$summary"
  printf '%s\n' "$id"
}

second_mate_ack() { # <es-id>...
  [[ $# -ge 1 ]] || die "usage: chartroom second-mate ack <es-id>..."
  local q rows
  rows="$(escalations_json --all)"
  for q in "$@"; do
    q="$(tr '[:upper:]' '[:lower:]' <<<"$q" | sed -E 's/^\[//; s/\]$//')"
    [[ "$q" =~ $CR_ESCALATION_ID_RE ]] || die "second-mate ack: '$q' is not an escalation id (es-xxxx)"
    case "$(jq -r --arg id "$q" 'map(select(.id == $id)) | if length == 0 then "none" elif .[0].acked then "acked" else "open" end' <<<"$rows")" in
      none) die "second-mate ack: no escalation $q in this home (chartroom second-mate escalations --all)" ;;
      acked) echo "$q was already acked" ;;
      open)
        mailbox_put "$CR_HOME" "$(jq -cn --arg id "$q" --arg at "$(now)" '{schema: 1, kind: "ack", id: $id, at: $at}')" && stamp_changed
        rows="$(jq -c --arg id "$q" 'map(if .id == $id then .acked = true else . end)' <<<"$rows")"
        echo "acked $q" ;;
    esac
  done
}

second_mate_auto_ack_ref() { # <ref> (e.g., p-xxxx)
  local ref="$1" ids id
  [[ -n "$ref" ]] || return 0
  mailbox_any || return 0
  ids="$(escalations_json | jq -r --arg r "$ref" '.[] | select(.ref == $r) | .id' 2>/dev/null || true)"
  for id in $ids; do
    mailbox_put "$CR_HOME" "$(jq -cn --arg id "$id" --arg at "$(now)" '{schema: 1, kind: "ack", id: $id, at: $at}')" >/dev/null 2>&1 || true
  done
}

second_mate_auto_ack_task() { # <task-id>
  local tid="$1" ids id
  [[ -n "$tid" ]] || return 0
  mailbox_any || return 0
  ids="$(escalations_json | jq -r --arg t "$tid" '.[] | select(.task == $t) | .id' 2>/dev/null || true)"
  for id in $ids; do
    mailbox_put "$CR_HOME" "$(jq -cn --arg id "$id" --arg at "$(now)" '{schema: 1, kind: "ack", id: $id, at: $at}')" >/dev/null 2>&1 || true
  done
}

second_mate_escalations_cmd() { # [--all] [--json]
  local json=0 all="" a rows
  for a in "$@"; do
    case "$a" in
      --json) json=1 ;;
      --all) all=--all ;;
      *) die "second-mate escalations: unknown arg $a" ;;
    esac
  done
  rows="$(escalations_json ${all:+"$all"})"
  if [[ $json -eq 1 ]]; then jq . <<<"$rows"; return 0; fi
  jq -r 'if length == 0 then "escalations: nothing open"
    else .[] | "- [\(.id)] " + ((.at // "")[0:16] | sub("T"; " ")) + "Z — "
      + (if .project then "[\(.project)] " else "" end)
      + (if .task then "[\(.task)] " else "" end)
      + "(\(.reason)) " + (.summary | gsub("[[:cntrl:]]+"; " "))
      + (if .recommended then " (recommended: \(.recommended))" else "" end)
      + (if .acked then "  (acked)" else "" end) end' <<<"$rows"
}

second_mate_escalation_line() {
  mailbox_any || return 0
  local n; n="$(escalations_json | jq length 2>/dev/null || echo 0)"
  [[ "$n" -gt 0 ]] || return 0
  printf 'escalations: %s from second-mate (chartroom second-mate escalations)\n' "$n"
}

second_mate_status_line() {
  [[ "$CR_SECOND_MATE" != off ]] || return 0
  local st pid age
  if second_mate_daemon_alive; then
    pid="$(second_mate_heartbeat_pid)"; age="$(second_mate_heartbeat_age)"
    st="running (pid $pid, heartbeat ${age} ago)"
  else
    st="stopped (watch using full stream fallback)"
  fi
  printf 'second-mate: %s · %s (model %s)\n' "$CR_SECOND_MATE" "$st" "$CR_SECOND_MATE_MODEL"
}

second_mate_doctor_line() {
  [[ "$CR_SECOND_MATE" != off ]] || return 0
  local st pid age
  if second_mate_daemon_alive; then
    pid="$(second_mate_heartbeat_pid)"; age="$(second_mate_heartbeat_age)"
    st="running (pid $pid, heartbeat ${age} ago)"
  else
    st="not running (chartroom second-mate start | service on)"
  fi
  printf 'second-mate: %s, %s, model=%s\n' "$CR_SECOND_MATE" "$st" "$CR_SECOND_MATE_MODEL"
}

# ---------------------------------------------------------------- action tracking & per-task memory

second_mate_record_action() { # <action> <ref> <ruling> <note>
  local f="${CHARTROOM_SECOND_MATE_ACTION_FILE:-}"
  [[ -n "$f" ]] || return 0
  jq -cn --arg a "$1" --arg ref "${2:-}" --arg r "${3:-}" --arg n "${4:-}" --arg at "$(now)" \
    '{action: $a, ref: (if $ref == "" then null else $ref end), ruling: (if $r == "" then null else $r end),
      note: (if $n == "" then null else $n end), at: $at}' >>"$f" 2>/dev/null || true
}

second_mate_note_cmd() { # <id> <text...>
  local id="${1:-}"; shift || true
  [[ -n "$id" && $# -ge 1 ]] || die "usage: chartroom second-mate note <id> <text>"
  id="$(cmd_resolve "$id")" || exit 1; need_task "$id"
  local text="$*" f
  text="${text//$'\n'/ }"
  f="$(second_mate_memory_file "$id")"
  printf -- '- %s %s\n' "$(now)" "$text" >>"$f"
  if [[ "$text" == "verified:"* || "$text" == "verified "* ]]; then
    log_event "$id" note "verified by second-mate: ${text#verified}"
  fi
  second_mate_record_action note "$id" "" "$text"
  echo "noted on $id"
}

second_mate_state_get() { # <id>
  local f; f="$(second_mate_state_file "$1")"
  if [[ -s "$f" ]]; then
    jq -c '{stall_nudges: (.stall_nudges // 0), done_bounces: (.done_bounces // 0), review_reworks: (.review_reworks // 0), updated: (.updated // null)}' "$f" 2>/dev/null ||
      echo '{"stall_nudges":0,"done_bounces":0,"review_reworks":0,"updated":null}'
  else
    echo '{"stall_nudges":0,"done_bounces":0,"review_reworks":0,"updated":null}'
  fi
}

second_mate_state_bump() { # <id> <stall_nudges|done_bounces|review_reworks>
  local id="$1" key="$2" f cur tmp
  f="$(second_mate_state_file "$id")"
  cur="$(second_mate_state_get "$id")"
  tmp="$f.tmp.$$"
  jq -c --arg k "$key" --arg at "$(now)" '.[$k] = ((.[$k] // 0) + 1) | .updated = $at' <<<"$cur" >"$tmp" && mv "$tmp" "$f"
}

second_mate_state_reset() { # <id> <stall_nudges|done_bounces|review_reworks>
  local id="$1" key="$2" f cur tmp
  f="$(second_mate_state_file "$id")"
  [[ -s "$f" ]] || return 0
  cur="$(second_mate_state_get "$id")"
  tmp="$f.tmp.$$"
  jq -c --arg k "$key" --arg at "$(now)" '.[$k] = 0 | .updated = $at' <<<"$cur" >"$tmp" && mv "$tmp" "$f"
}

# ---------------------------------------------------------------- authority fence & tool sandbox

# Enforced in bin/chartroom whenever CHARTROOM_SECOND_MATE_RUN=1.
second_mate_fence() { # <cmd> [args...]
  local cmd="$1"; shift || true
  local sub="${1:-}"
  # Read-only commands always allowed (even in shadow mode).
  case "$cmd" in
    status|ls|show|board|resolve|peek|git|version|help|-h|--help|-v|--version) return 0 ;;
    usage)
      case "$sub" in
        ""|--json|--agent|--refresh) return 0 ;;
        *) die "second-mate authority fence: 'usage $sub' is forbidden during a second-mate run" ;;
      esac ;;
    rule)
      [[ "$sub" == list ]] && return 0
      die "second-mate authority fence: 'rule $sub' is forbidden during a second-mate run (only 'rule list' is allowed)" ;;
    permit)
      case "$sub" in
        ls|list|show|grants|audit) return 0 ;;
        answer|escalate)
          [[ "${CHARTROOM_SECOND_MATE_SHADOW:-}" != 1 ]] || die "second-mate shadow mode: 'permit $sub' is forbidden (no writes in shadow mode)"
          # Enforce --by second-mate (refuse attempts to impersonate commander/xo/app).
          local a prev=""
          for a in "$@"; do
            if [[ "$prev" == --by && "$a" != second-mate ]]; then
              die "second-mate authority fence: 'permit $sub' may only use --by second-mate (got --by $a)"
            fi
            prev="$a"
          done
          if [[ "$sub" == answer ]]; then
            local has_by=0
            for a in "$@"; do [[ "$a" == --by ]] && has_by=1; done
            [[ $has_by -eq 1 ]] || die "second-mate authority fence: 'permit answer' during a second-mate run requires --by second-mate --ruling <r-id>"
          fi
          return 0 ;;
        *) die "second-mate authority fence: 'permit $sub' is forbidden during a second-mate run" ;;
      esac ;;
    steer)
      [[ "${CHARTROOM_SECOND_MATE_SHADOW:-}" != 1 ]] || die "second-mate shadow mode: 'steer' is forbidden (no writes in shadow mode)"
      local a prev=""
      for a in "$@"; do
        if [[ "$prev" == --by && "$a" != second-mate ]]; then
          die "second-mate authority fence: 'steer' may only use --by second-mate (got --by $a)"
        fi
        prev="$a"
      done
      return 0 ;;
    stop)
      [[ "${CHARTROOM_SECOND_MATE_SHADOW:-}" != 1 ]] || die "second-mate shadow mode: 'stop' is forbidden (no writes in shadow mode)"
      return 0 ;;
    second-mate)
      case "$sub" in
        status|log|escalations|hook) return 0 ;;
        note|escalate)
          [[ "${CHARTROOM_SECOND_MATE_SHADOW:-}" != 1 ]] || die "second-mate shadow mode: 'second-mate $sub' is forbidden (no writes in shadow mode)"
          return 0 ;;
        *) die "second-mate authority fence: 'second-mate $sub' is forbidden during a second-mate run" ;;
      esac ;;
    *)
      die "second-mate authority fence: '$cmd' is forbidden during a second-mate run" ;;
  esac
}

# PreToolUse sandbox hook for Claude judgment runs (invoked via sm-settings.json).
# Allows only:
#   - Read/Glob/Grep strictly inside the task dir, parent task dir (if review), or task worktree
#     (never under permits/ or secret files)
#   - Bash invoking $CR_BIN (or chartroom) with no shell operators / chaining
# Denies Write, Edit, WebFetch, WebSearch, MCP tools, and arbitrary shell commands.
second_mate_hook_cmd() {
  local payload tool path cmd tid="${CHARTROOM_SECOND_MATE_TASK:-}" wt="" td="" parent="" ptd="" permits
  payload="$(cat 2>/dev/null || true)"
  tool="$(jq -r '.tool_name // ""' <<<"$payload" 2>/dev/null || true)"
  permits="$(permit_root)"
  if [[ -n "$tid" ]] && task_exists "$tid"; then
    td="$(tdir "$tid")"
    wt="$(meta "$tid" worktree 2>/dev/null || true)"
    parent="$(meta "$tid" review_of 2>/dev/null || true)"
    [[ -n "$parent" ]] && ptd="$(tdir "$parent")"
  fi
  sm_hook_deny() {
    jq -cn --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
    exit 0
  }
  case "$tool" in
    Read|Glob|Grep)
      path="$(jq -r '.tool_input.file_path // .tool_input.path // ""' <<<"$payload" 2>/dev/null || true)"
      [[ -n "$path" ]] || sm_hook_deny "second-mate sandbox: $tool requires an explicit path inside the task dir or worktree"
      [[ "$path" != *".."* ]] || sm_hook_deny "second-mate sandbox: '..' is not allowed in path"
      local rpath="$path"
      if [[ -e "$path" ]]; then rpath="$(realpath_f "$path" 2>/dev/null || printf '%s' "$path")"; fi
      if [[ "$rpath" == "$permits" || "$rpath" == "$permits"/* ]]; then
        sm_hook_deny "second-mate sandbox: direct reads of permits/ are denied (use chartroom permit show)"
      fi
      local base_name="${rpath##*/}"
      if [[ "$base_name" == .env || "$base_name" == .env.* ]]; then
        sm_hook_deny "second-mate sandbox: reading secret/env files is denied"
      fi
      local ok=0 root rroot
      for root in "$td" "$ptd" "$wt"; do
        [[ -n "$root" ]] || continue
        rroot="$root"
        [[ -e "$root" ]] && rroot="$(realpath_f "$root" 2>/dev/null || printf '%s' "$root")"
        if [[ "$rpath" == "$rroot" || "$rpath" == "$rroot"/* ]]; then ok=1; break; fi
      done
      (( ok == 1 )) || sm_hook_deny "second-mate sandbox: $tool path '$path' is outside the task dir and worktree"
      exit 0 ;;
    Bash)
      cmd="$(jq -r '.tool_input.command // ""' <<<"$payload" 2>/dev/null || true)"
      [[ -n "$cmd" ]] || sm_hook_deny "second-mate sandbox: empty Bash command"
      if [[ "$cmd" == *$'\n'* ]] || [[ "$cmd" =~ [\;\&\|\`\<\>] ]] || [[ "$cmd" == *'$('* ]]; then
        sm_hook_deny "second-mate sandbox: Bash may only run a single plain chartroom CLI command (no chaining, pipes, redirects, or subshells)"
      fi
      local first_word="${cmd%% *}"
      # Allow optional CHARTROOM_HOME=... prefix only if pointing to this CR_HOME.
      if [[ "$first_word" == CHARTROOM_HOME=* ]]; then
        local rest="${cmd#* }"; rest="${rest#"${rest%%[![:space:]]*}"}"
        first_word="${rest%% *}"
      fi
      if [[ "$first_word" != "$CR_BIN" && "$first_word" != chartroom ]]; then
        sm_hook_deny "second-mate sandbox: Bash may only invoke '$CR_BIN' (got '$first_word')"
      fi
      exit 0 ;;
    *)
      sm_hook_deny "second-mate sandbox: tool '$tool' is not allowed during a second-mate judgment run" ;;
  esac
}

second_mate_write_settings() { # prints path to sm-settings.json
  local d f cmd
  d="$(second_mate_dir)"; mkdir -p "$d"
  f="$d/sm-settings.json"
  cmd="CHARTROOM_HOME=$(printf '%q' "$CR_HOME") $(printf '%q' "$CR_BIN") second-mate hook"
  jq -cn --arg c "$cmd" '{hooks: {PreToolUse: [{matcher: ".*", hooks: [{type: "command", command: $c, timeout: 15}]}]}}' >"$f.tmp.$$" &&
    mv "$f.tmp.$$" "$f"
  printf '%s' "$f"
}

# ---------------------------------------------------------------- committed watermark & locks

second_mate_commit_offset() { # <task-id> <byte-offset>
  local id="$1" off="$2" f lock i owner tmp
  [[ "$off" =~ ^[0-9]+$ ]] || return 0
  f="$(second_mate_committed_file)"
  lock="$(second_mate_dir)/.committed.lock"
  mkdir -p "$(second_mate_dir)"
  for i in $(seq 1 100); do
    if mkdir "$lock" 2>/dev/null; then
      echo $$ >"$lock/pid"
      tmp="$f.tmp.$$"
      if [[ -f "$f" ]]; then
        awk -F'\t' -v id="$id" -v off="$off" '
          $1 == id { print id "\t" off; seen = 1; next }
          { print }
          END { if (!seen) print id "\t" off }' "$f" >"$tmp" && mv "$tmp" "$f"
      else
        printf '%s\t%s\n' "$id" "$off" >"$tmp" && mv "$tmp" "$f"
      fi
      rm -rf "$lock"
      return 0
    fi
    owner="$(cat "$lock/pid" 2>/dev/null || true)"
    if [[ -n "$owner" ]] && ! pid_alive "$owner"; then rm -rf "$lock"; continue; fi
    sleep 0.05
  done
  return 1
}

second_mate_task_lock() { # <id> [seconds; default 120]
  local l n p
  l="$(tdir "$1")/.sm-lock"; n=$(( ${2:-120} * 4 ))
  while ! ln -s "$BASHPID" "$l" 2>/dev/null; do
    p="$(readlink "$l" 2>/dev/null || true)"
    if [[ "$p" =~ ^[0-9]+$ ]] && ! pid_alive "$p" && ! ps -p "$p" >/dev/null 2>&1; then rm -f "$l"; continue; fi
    (( n-- > 0 )) || return 1
    sleep 0.25
  done
  return 0
}
second_mate_task_unlock() {
  local l; l="$(tdir "$1")/.sm-lock"
  [[ "$(readlink "$l" 2>/dev/null || true)" == "$BASHPID" ]] && rm -f "$l"
  return 0
}

# Process-group bounded execution: puts child in its own pgrp so timeouts kill the whole tree.
second_mate_run_bounded() { # <seconds> <cmd...>
  local secs="$1"; shift
  perl -e '
    use strict;
    use POSIX qw(:sys_wait_h);
    my $secs = shift @ARGV;
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if ($pid == 0) {
      setpgrp(0, 0);
      exec @ARGV or exit 127;
    }
    my $timed = 0;
    local $SIG{ALRM} = sub {
      $timed = 1;
      kill "TERM", -$pid;
      sleep 1;
      kill "KILL", -$pid;
    };
    alarm($secs);
    my $w = waitpid($pid, 0);
    my $st = $?;
    alarm(0);
    exit 124 if $timed;
    exit(($st & 127) ? (128 + ($st & 127)) : ($st >> 8));
  ' "$secs" "$@"
}

# ---------------------------------------------------------------- audit log

second_mate_audit_append() { # <json-object>
  local d f lock i owner
  d="$(second_mate_dir)"; f="$(second_mate_audit_file)"; lock="$d/.audit.lock"
  mkdir -p "$d"
  for i in $(seq 1 100); do
    if mkdir "$lock" 2>/dev/null; then
      echo $$ >"$lock/pid"
      printf '%s\n' "$1" >>"$f"
      rm -rf "$lock"
      stamp_changed
      return 0
    fi
    owner="$(cat "$lock/pid" 2>/dev/null || true)"
    if [[ -n "$owner" ]] && ! pid_alive "$owner"; then rm -rf "$lock"; continue; fi
    sleep 0.05
  done
  printf '%s\n' "$1" >>"$f" || true
}

second_mate_log_cmd() { # [--since 24h|7d|YYYY-MM-DD] [--task ID] [--kind KIND] [--json]
  local since="" since_iso="" task="" kind="" json=0 f
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --since) [[ $# -ge 2 ]] || die "second-mate log: --since needs a value"; since="$2"; shift 2 ;;
      --task) [[ $# -ge 2 ]] || die "second-mate log: --task needs a task id"; task="$2"; shift 2 ;;
      --kind) [[ $# -ge 2 ]] || die "second-mate log: --kind needs a wake kind"; kind="$2"; shift 2 ;;
      --json) json=1; shift ;;
      *) die "second-mate log: unknown arg $1 (usage: chartroom second-mate log [--since 24h] [--task ID] [--kind K] [--json])" ;;
    esac
  done
  [[ -z "$since" ]] || since_iso="$(permit_since_iso "$since")"
  f="$(second_mate_audit_file)"
  if [[ ! -s "$f" ]]; then
    if [[ $json -eq 1 ]]; then echo '[]'; else echo "second-mate log: no entries"; fi
    return 0
  fi
  local rows
  rows="$(jq -R -s -c --arg since "$since_iso" --arg task "$task" --arg kind "$kind" '
    [split("\n")[] | fromjson? | select(type == "object")
     | select(($since == "" or (.ts // "") >= $since)
              and ($task == "" or .task == $task)
              and ($kind == "" or .wake_kind == $kind))]
    | sort_by(.ts // "") | reverse' "$f")"
  if [[ $json -eq 1 ]]; then jq . <<<"$rows"; return 0; fi
  jq -r 'if length == 0 then "second-mate log: no matching entries"
    else .[] | "\(.ts // "?")  \(.mode // "on")/\(.tier // "?")  \(.wake_kind // "?")  \(.task // "-")  \(.action // "-")\(if .ruling then " [\(.ruling)]" else "" end)\(if .ref then " (\(.ref))" else "" end)\(if .duration_ms != null then "  \(.duration_ms)ms" else "" end)\(if .note then " — \(.note)" else "" end)" end' <<<"$rows"
}

# Compact summary for app_snapshot_json (lib/app.sh) and status --json.
second_mate_snapshot_json() {
  local alive=false hb='null' since24h f counts recent
  second_mate_daemon_alive && alive=true
  f="$(second_mate_heartbeat_file)"
  [[ -s "$f" ]] && hb="$(jq -c '.' "$f" 2>/dev/null || echo 'null')"
  since24h="$(jq -rn 'now - 86400 | floor | todate')"
  f="$(second_mate_audit_file)"
  if [[ -s "$f" ]]; then
    jq -R -s -c --arg mode "$CR_SECOND_MATE" --argjson alive "$alive" --argjson hb "$hb" --arg since "$since24h" \
      --arg model "$CR_SECOND_MATE_MODEL" '
      [split("\n")[] | fromjson? | select(type == "object")] as $all
      | [$all[] | select((.ts // "") >= $since)] as $d
      | {mode: $mode, alive: $alive, model: $model,
         last_heartbeat: ($hb.at // null), pid: ($hb.pid // null), in_flight: ($hb.in_flight // 0),
         counts_24h: {
           answered: ([$d[] | select((.action // "") | test("^(permit_(once|always|deny)|would_answer)$"))] | length),
           nudged: ([$d[] | select((.action // "") | test("^(steer|stop|would_steer)$"))] | length),
           verified: ([$d[] | select(.action == "verified-done" or .action == "would_verify" or (.note // "" | startswith("verified")))] | length),
           escalated: ([$d[] | select(.tier != "fast-escalate" and ((.action // "") | test("^(escalate|permit_escalate|would_escalate)$")))] | length),
           fast_escalated: ([$d[] | select(.tier == "fast-escalate")] | length)
         },
         recent: ($all | sort_by(.ts // "") | reverse | .[:25])}' "$f"
  else
    jq -cn --arg mode "$CR_SECOND_MATE" --argjson alive "$alive" --argjson hb "$hb" --arg model "$CR_SECOND_MATE_MODEL" '
      {mode: $mode, alive: $alive, model: $model,
       last_heartbeat: ($hb.at // null), pid: ($hb.pid // null), in_flight: ($hb.in_flight // 0),
       counts_24h: {answered: 0, nudged: 0, verified: 0, escalated: 0, fast_escalated: 0},
       recent: []}'
  fi
}

second_mate_status_cmd() { # [--json]
  local json=0
  [[ "${1:-}" == --json ]] && json=1
  local snap esc_n
  snap="$(second_mate_snapshot_json)"
  esc_n="$(if mailbox_any; then escalations_json | jq length; else echo 0; fi)"
  if [[ $json -eq 1 ]]; then
    jq --argjson esc "$esc_n" '. + {open_escalations: $esc}' <<<"$snap"
    return 0
  fi
  jq -r --argjson esc "$esc_n" --arg age "$(second_mate_heartbeat_age)" '
    "second-mate: \(.mode) · " + (if .alive then "running (pid \(.pid), heartbeat \($age) ago, in_flight=\(.in_flight))" else "stopped" end),
    "  model: \(.model)",
    "  open escalations: \($esc)",
    "  last 24h: answered=\(.counts_24h.answered) nudged=\(.counts_24h.nudged) verified=\(.counts_24h.verified) escalated=\(.counts_24h.escalated) fast_escalated=\(.counts_24h.fast_escalated)"' <<<"$snap"
}

# ---------------------------------------------------------------- wake parsing & context bundle

# Parse a wake line "[<id>] [<project>] [held] <text>" into SM_WAKE_TASK, SM_WAKE_TEXT, SM_WAKE_KIND, SM_WAKE_PID.
second_mate_parse_wake() { # <line>
  local line="$1" rest
  SM_WAKE_TASK="" SM_WAKE_TEXT="" SM_WAKE_KIND="other" SM_WAKE_PID=""
  [[ "$line" =~ ^\[([A-Za-z0-9][A-Za-z0-9_.-]*)\]\ (.*)$ ]] || return 1
  SM_WAKE_TASK="${BASH_REMATCH[1]}"
  rest="${BASH_REMATCH[2]}"
  # Strip optional [project] and [held] prefixes
  if [[ "$rest" =~ ^\[[^]]+\]\ (.*)$ ]]; then rest="${BASH_REMATCH[1]}"; fi
  if [[ "$rest" == "[held] "* ]]; then rest="${rest#\[held\] }"; fi
  SM_WAKE_TEXT="$rest"
  if [[ "$rest" =~ permit:\ asks\ (p-[0-9a-f]{4,16}): ]]; then
    SM_WAKE_KIND="permit"; SM_WAKE_PID="${BASH_REMATCH[1]}"
  elif [[ "$rest" == *" decision: "* ]]; then SM_WAKE_KIND="decision"
  elif [[ "$rest" == *" done: "* ]]; then
    if [[ -n "$(meta "$SM_WAKE_TASK" review_of 2>/dev/null || true)" ]]; then SM_WAKE_KIND="review"
    else SM_WAKE_KIND="done"; fi
  elif [[ "$rest" == *" blocked: "* ]]; then SM_WAKE_KIND="blocked"
  elif [[ "$rest" == *" failed: "* ]]; then SM_WAKE_KIND="failed"
  elif [[ "$rest" == *" agent: turn-ended"* ]]; then SM_WAKE_KIND="turn-ended"
  elif [[ "$rest" == *" agent: awaiting-input"* ]]; then SM_WAKE_KIND="awaiting-input"
  elif [[ "$rest" == *" agent: out-of-usage"* ]]; then SM_WAKE_KIND="out-of-usage"
  elif [[ "$rest" == *" exited: "* ]]; then SM_WAKE_KIND="exited"
  elif [[ "$rest" == *"stalled:"* || "$rest" == *"stalled "* ]]; then SM_WAKE_KIND="stalled"
  elif [[ "$rest" == *"waiting overdue:"* ]]; then SM_WAKE_KIND="waiting-overdue"
  elif [[ "$rest" == *"revive failed:"* ]]; then SM_WAKE_KIND="revive-failed"
  elif [[ "$rest" == *"lost"* || "$rest" == *"gone"* ]]; then SM_WAKE_KIND="lost"
  fi
  return 0
}

# Build static, prompt-cacheable system prompt file: template + live rulings + hand-written preferences.
second_mate_build_system_prompt() { # <out-file>
  local out="$1" pref_file="" live_rules
  {
    cat "$CR_ROOT/templates/second-mate-prompt.md"
    printf '\n## Live standing rulings\n\n'
    live_rules="$(rules_live_json 2>/dev/null || echo '[]')"
    if [[ "$(jq length <<<"$live_rules")" -eq 0 ]]; then
      echo "(none)"
    else
      jq -r '.[] | "- [\(.id)] (\(.topic)): \(.text)"' <<<"$live_rules"
    fi
    if [[ -f "$CR_HOME/commander.md" ]]; then pref_file="$CR_HOME/commander.md"
    elif [[ -f "$CR_HOME/captain.md" ]]; then pref_file="$CR_HOME/captain.md"; fi
    if [[ -n "$pref_file" ]]; then
      printf '\n## Standing preferences (outside rulings block)\n\n'
      awk '
        /<!-- chartroom:rulings:start -->/ { skip = 1; next }
        /<!-- chartroom:rulings:end -->/ { skip = 0; next }
        !skip { print }' "$pref_file" | head -c 8192
      printf '\n'
    fi
  } >"$out"
}

# Build per-wake user prompt file with pre-fetched context bundle.
second_mate_build_user_prompt() { # <task-id> <wake-kind> <snap-off> <wakes-file> <permit-id-or-empty> <out-file>
  local id="$1" kind="$2" snap_off="$3" wfile="$4" pid="$5" out="$6"
  local d meta_json state live grants sm_state
  d="$(tdir "$id")"
  meta_path "$id"
  meta_json="$(jq -c '{id, title, project, kind, backend, branch, base, base_sha, plan_gate, review_of, review_task, review_result, review_pending, review_generation}' "$META_PATH" 2>/dev/null || echo '{}')"
  state="$(state_of "$id" 2>/dev/null || echo unknown)"
  live="$(live_of "$id" 2>/dev/null || echo unknown)"
  grants="$(permit_grants_json "$id" 2>/dev/null || echo '[]')"
  sm_state="$(second_mate_state_get "$id")"
  {
    printf 'MODE: %s\n' "$CR_SECOND_MATE"
    printf 'TASK_ID: %s\n' "$id"
    printf 'WAKE_KIND: %s\n' "$kind"
    printf 'SNAP_OFF: %s\n' "$snap_off"
    printf 'MAX_RETRIES: %s\n' "$CR_SECOND_MATE_MAX_RETRIES"
    printf 'CHARTROOM_BIN: %s\n\n' "$CR_BIN"
    printf '## Wake line(s)\n\n'
    cat "$wfile"
    printf '\n## Task metadata\n\n%s\n' "$(jq -cn --argjson m "$meta_json" --arg st "$state" --arg lv "$live" --argjson gr "$grants" \
      '$m + {state: $st, live: $lv, grants: $gr}')"
    printf '\n## Second-mate retry state\n\n%s\n' "$sm_state"
    if [[ -f "$d/brief.md" ]]; then
      printf '\n## Task brief (up to 16 KB)\n\n'
      head -c 16384 "$d/brief.md"
      printf '\n'
    fi
    if [[ -s "$(second_mate_memory_file "$id")" ]]; then
      printf '\n## Second-mate memory (last 4 KB)\n\n'
      tail -c 4096 "$(second_mate_memory_file "$id")"
      printf '\n'
    fi
    events_path "$id"
    if [[ -f "$EVENTS_PATH" ]]; then
      printf '\n## Recent events (last 40 lines)\n\n'
      tail -n 40 "$EVENTS_PATH"
      printf '\n'
    fi
    case "$kind" in
      permit)
        if [[ -n "$pid" ]]; then
          local card now_s left
          card="$(permit_rows "$id" 1 | jq -c --arg p "$pid" 'select(.id == $p)' 2>/dev/null || true)"
          printf -v now_s '%(%s)T' -1
          left="$(jq -r --argjson now "$now_s" '((.expires_epoch // $now) - $now)' <<<"${card:-"{}"}" 2>/dev/null || echo 0)"
          printf '\n## Permission card (%s, %ss remaining)\n\n%s\n' "$pid" "$left" "${card:-"{}"}"
        fi ;;
      done)
        if [[ -f "$d/report.md" ]]; then
          printf '\n## Worker report.md (up to 12 KB)\n\n'
          head -c 12288 "$d/report.md"
          printf '\n'
        else
          printf '\n## Worker report.md\n\n(MISSING)\n'
        fi
        local base; base="$(meta "$id" base_sha 2>/dev/null || meta "$id" base 2>/dev/null || true)"
        if [[ -n "$base" ]]; then
          printf '\n## Git commits since base (%s)\n\n' "$base"
          ( cmd_git "$id" log --oneline "${base}..HEAD" 2>/dev/null || echo "(unavailable)" ) | head -n 50
          printf '\n## Git diff --stat\n\n'
          ( cmd_git "$id" diff --stat "${base}..HEAD" 2>/dev/null || echo "(unavailable)" ) | head -n 80
        fi
        printf '\n## Cold review status\n\nreview_pending=%s review_task=%s review_result=%s\n' \
          "$(meta "$id" review_pending 2>/dev/null || true)" \
          "$(meta "$id" review_task 2>/dev/null || true)" \
          "$(meta "$id" review_result 2>/dev/null || true)" ;;
      review)
        local parent verdict
        parent="$(meta "$id" review_of 2>/dev/null || true)"
        verdict="$(review_verdict "$id" 2>/dev/null || true)"
        printf '\n## Cold review verdict\n\nparent=%s verdict=%s\n' "$parent" "${verdict:-unknown}"
        if [[ -n "$parent" ]] && task_exists "$parent"; then
          printf 'parent_review_generation=%s\n' "$(meta "$parent" review_generation 2>/dev/null || echo 0)"
          printf 'parent_second_mate_state=%s\n' "$(second_mate_state_get "$parent")"
        fi
        if [[ -f "$d/report.md" ]]; then
          printf '\n## Cold review report.md (up to 12 KB)\n\n'
          head -c 12288 "$d/report.md"
          printf '\n'
        fi ;;
      stalled|turn-ended|exited|awaiting-input|waiting-overdue|revive-failed|lost|blocked|failed)
        printf '\n## Worker peek (last 40 lines)\n\n'
        ( cmd_peek "$id" 40 2>/dev/null || echo "(peek unavailable)" ) | tail -n 80
        printf '\n' ;;
    esac
  } >"$out"
}

# ---------------------------------------------------------------- per-task wake handler

# Determine the dominant wake kind & permit id from a coalesced batch of wakes for one task.
second_mate_classify_batch() { # <wakes-file> -> sets SM_B_KIND SM_B_PID SM_B_TEXT
  SM_B_KIND="other" SM_B_PID="" SM_B_TEXT=""
  local line prio=0 p
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    second_mate_parse_wake "$line" || continue
    case "$SM_WAKE_KIND" in
      permit) p=100 ;;
      decision) p=90 ;;
      review) p=85 ;;
      done) p=80 ;;
      blocked|failed) p=70 ;;
      out-of-usage) p=65 ;;
      awaiting-input|revive-failed) p=60 ;;
      stalled|waiting-overdue|exited|turn-ended|lost) p=50 ;;
      *) p=10 ;;
    esac
    if (( p >= prio )); then
      prio=$p; SM_B_KIND="$SM_WAKE_KIND"; SM_B_PID="$SM_WAKE_PID"; SM_B_TEXT="$SM_WAKE_TEXT"
    fi
  done <"$1"
}

second_mate_is_plan_ask() { # <task-id> <decision-text>
  local id="$1" txt="$2"
  jq -rn --arg t "$txt" '$t | test("plan (is )?ready for (your )?approval|approve the plan|plan\\.md (is )?ready"; "i")' | grep -qx true && return 0
  if [[ "$(meta "$id" plan_gate 2>/dev/null || true)" == 1 && -f "$(tdir "$id")/plan.md" ]]; then
    jq -rn --arg t "$txt" '$t | test("\\bplan\\b"; "i")' | grep -qx true && return 0
  fi
  return 1
}

second_mate_now_ms() {
  if [[ -n "${EPOCHREALTIME:-}" ]]; then
    local x="${EPOCHREALTIME//[!0-9]/}"
    printf '%s' "$((10#${x:0:${#x}-3}))"
  else
    printf '%s' "$(($(date +%s) * 1000))"
  fi
}

# Handle one coalesced wake batch for a task. Runs in a background child of second_mate_run.
second_mate_handle_task() { # <task-id> <snap-off> <wakes-file>
  local id="$1" snap_off="$2" wfile="$3"
  local t0 t1 dur mode="$CR_SECOND_MATE"
  t0="$(second_mate_now_ms)"
  task_exists "$id" || { rm -f "$wfile"; return 0; }
  if [[ -n "$(meta_file "$id" closed 2>/dev/null || true)" ]]; then
    second_mate_commit_offset "$id" "$snap_off"
    rm -f "$wfile"
    return 0
  fi
  second_mate_task_lock "$id" 120 || { rm -f "$wfile"; return 1; }
  local tmp; tmp="$(mktemp -d "${TMPDIR:-/tmp}/chartroom-sm.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp' '$wfile'; second_mate_task_unlock $(printf '%q' "$id")" EXIT

  second_mate_classify_batch "$wfile"
  local kind="$SM_B_KIND" pid="$SM_B_PID" wtext="$SM_B_TEXT"

  # 1. Fast-escalate: forbidden permit card classes (0 ms / 0 LLM)
  if [[ "$kind" == permit && -n "$pid" ]]; then
    local card card_state why now_s left
    card="$(permit_rows "$id" 1 | jq -c --arg p "$pid" 'select(.id == $p)' 2>/dev/null || true)"
    card_state="$(jq -r '.state // "missing"' <<<"${card:-"{}"}")"
    if [[ "$card_state" != open ]]; then
      second_mate_commit_offset "$id" "$snap_off"
      return 0
    fi
    printf -v now_s '%(%s)T' -1
    left="$(jq -r --argjson now "$now_s" '((.expires_epoch // $now) - $now)' <<<"$card")"
    if why="$(permit_second_mate_forbidden "$id" "$card")" || (( left <= 35 )); then
      [[ -n "$why" ]] || why="card expires in ${left}s; escalating immediately"
      local act="escalate"
      if [[ "$mode" == on ]]; then
        CHARTROOM_SECOND_MATE_RUN=1 permit_cmd_escalate "$id/$pid" --by second-mate --note "$why" >/dev/null 2>&1 || true
      else
        act="would_escalate"
      fi
      t1="$(second_mate_now_ms)"; dur=$((t1 - t0))
      second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$id" --arg wk "$kind" --arg mode "$mode" \
        --arg act "$act" --arg ref "$pid" --argjson dur "$dur" --arg note "$why" \
        '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"fast-escalate", model:null, action:$act, ruling:null,
          ref:$ref, duration_ms:$dur, input_tokens:0, cache_read_tokens:0, output_tokens:0, cost_usd:0, outcome:"ok", note:$note}')"
      second_mate_commit_offset "$id" "$snap_off"
      return 0
    fi
  fi

  # 2. Fast-escalate: plan-gate decision (0 ms / 0 LLM)
  if [[ "$kind" == decision ]] && second_mate_is_plan_ask "$id" "$wtext"; then
    local msg="Plan ready for approval: ${wtext#* decision: }" act="escalate"
    if [[ "$mode" == on ]]; then
      second_mate_emit_escalation --task "$id" --reason decision --summary "$msg" >/dev/null || true
    else
      act="would_escalate"
    fi
    t1="$(second_mate_now_ms)"; dur=$((t1 - t0))
    second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$id" --arg wk "$kind" --arg mode "$mode" \
      --arg act "$act" --argjson dur "$dur" --arg note "$msg" \
      '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"fast-escalate", model:null, action:$act, ruling:null,
        ref:null, duration_ms:$dur, input_tokens:0, cache_read_tokens:0, output_tokens:0, cost_usd:0, outcome:"ok", note:$note}')"
    second_mate_commit_offset "$id" "$snap_off"
    return 0
  fi

  # 3. Mechanical retry-cap backstop (stall nudges, done bounces, cold-review reworks)
  local sm_state cap_field="" cap_reason="" cap_target="$id" cap_val=0
  case "$kind" in
    stalled|turn-ended|exited|lost|waiting-overdue|revive-failed)
      cap_field="stall_nudges"; cap_reason="stuck" ;;
    done)
      cap_field="done_bounces"; cap_reason="verified-done" ;;
    review)
      local parent verdict
      parent="$(meta "$id" review_of 2>/dev/null || true)"
      verdict="$(review_verdict "$id" 2>/dev/null || true)"
      if [[ -n "$parent" && "$verdict" == rework ]]; then
        cap_target="$parent"; cap_field="review_reworks"; cap_reason="review"
      fi ;;
  esac
  if [[ -n "$cap_field" ]] && task_exists "$cap_target"; then
    sm_state="$(second_mate_state_get "$cap_target")"
    cap_val="$(jq -r --arg k "$cap_field" '.[$k] // 0' <<<"$sm_state")"
    if (( cap_val >= CR_SECOND_MATE_MAX_RETRIES )) && [[ "$kind" != "done" ]]; then
      local cnote="Retry cap reached ($cap_field=$cap_val >= $CR_SECOND_MATE_MAX_RETRIES) on $kind; escalating to XO"
      local act="escalate"
      if [[ "$mode" == on ]]; then
        second_mate_emit_escalation --task "$cap_target" --reason "$cap_reason" --summary "$cnote" >/dev/null || true
      else
        act="would_escalate"
      fi
      t1="$(second_mate_now_ms)"; dur=$((t1 - t0))
      second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$cap_target" --arg wk "$kind" --arg mode "$mode" \
        --arg act "$act" --argjson dur "$dur" --arg note "$cnote" \
        '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"fast-escalate", model:null, action:$act, ruling:null,
          ref:null, duration_ms:$dur, input_tokens:0, cache_read_tokens:0, output_tokens:0, cost_usd:0, outcome:"cap-reached", note:$note}')"
      second_mate_commit_offset "$id" "$snap_off"
      return 0
    fi
  fi

  # 4. Usage-limit check (for real Claude runs)
  if [[ -z "${CHARTROOM_SECOND_MATE_CMD:-}" ]] && declare -F usage_agent_out >/dev/null 2>&1 && usage_agent_out claude >/dev/null 2>&1; then
    local unote="Claude usage limit reached; escalating $kind wake to XO"
    local act="escalate"
    if [[ "$mode" == on ]]; then
      if [[ "$kind" == permit && -n "$pid" ]]; then
        CHARTROOM_SECOND_MATE_RUN=1 permit_cmd_escalate "$id/$pid" --by second-mate --note "$unote" >/dev/null 2>&1 || true
      else
        second_mate_emit_escalation --task "$id" --reason "$([[ "$kind" == decision ]] && echo decision || echo stuck)" --summary "$unote" >/dev/null || true
      fi
    else
      act="would_escalate"
    fi
    t1="$(second_mate_now_ms)"; dur=$((t1 - t0))
    second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$id" --arg wk "$kind" --arg mode "$mode" \
      --arg act "$act" --arg ref "$pid" --argjson dur "$dur" --arg note "$unote" \
      '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"fast-escalate", model:null, action:$act, ruling:null,
        ref:(if $ref == "" then null else $ref end), duration_ms:$dur, input_tokens:0, cache_read_tokens:0, output_tokens:0, cost_usd:0, outcome:"usage-limit", note:$note}')"
    second_mate_commit_offset "$id" "$snap_off"
    return 0
  fi

  # 5. Judgment run
  local model="$CR_SECOND_MATE_MODEL" timeout="$CR_SECOND_MATE_TIMEOUT"
  case "$kind" in
    stalled|turn-ended|exited|lost|waiting-overdue|revive-failed) model="$CR_SECOND_MATE_ROUTINE_MODEL" ;;
    done|review) (( timeout < 120 )) && timeout=120 ;;
    permit)
      if [[ -n "$pid" ]]; then
        local card now_s left
        card="$(permit_rows "$id" 1 | jq -c --arg p "$pid" 'select(.id == $p)' 2>/dev/null || true)"
        printf -v now_s '%(%s)T' -1
        left="$(jq -r --argjson now "$now_s" '((.expires_epoch // ($now + 120)) - $now)' <<<"${card:-"{}"}")"
        if (( left - 30 < timeout )); then timeout=$((left - 30)); fi
        (( timeout < 10 )) && timeout=10
      fi ;;
  esac

  local sys_file="$tmp/system.md" prompt_file="$tmp/prompt.md" ctx_file="$tmp/context.json"
  local act_file="$tmp/actions.ndjson" stdout_file="$tmp/stdout.txt" stderr_file="$tmp/stderr.txt"
  : >"$act_file"
  second_mate_build_system_prompt "$sys_file"
  second_mate_build_user_prompt "$id" "$kind" "$snap_off" "$wfile" "$pid" "$prompt_file"
  jq -cn --arg task "$id" --arg kind "$kind" --arg mode "$mode" --arg snap "$snap_off" \
    --arg pid "$pid" --arg model "$model" --arg text "$wtext" --arg actf "$act_file" \
    --arg bin "$CR_BIN" --arg home "$CR_HOME" \
    '{task:$task, wake_kind:$kind, mode:$mode, snap_off:($snap|tonumber), permit_id:(if $pid=="" then null else $pid end),
      model:$model, wake_text:$text, action_file:$actf, chartroom_bin:$bin, chartroom_home:$home}' >"$ctx_file"

  local sm_settings; sm_settings="$(second_mate_write_settings)"
  local run_rc=0 shadow_flag=""
  [[ "$mode" == shadow ]] && shadow_flag=1

  if [[ -n "${CHARTROOM_SECOND_MATE_CMD:-}" ]]; then
    (
      cd "$CR_HOME" || exit 1
      export CHARTROOM_HOME="$CR_HOME" CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_SHADOW="$shadow_flag" \
        CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND="$kind" \
        CHARTROOM_SECOND_MATE_SNAP_OFF="$snap_off" CHARTROOM_SECOND_MATE_MODEL="$model" \
        CHARTROOM_SECOND_MATE_PROMPT_FILE="$prompt_file" CHARTROOM_SECOND_MATE_SYSTEM_FILE="$sys_file" \
        CHARTROOM_SECOND_MATE_CONTEXT_FILE="$ctx_file" CHARTROOM_SECOND_MATE_ACTION_FILE="$act_file" \
        CHARTROOM_SECOND_MATE_PERMIT_ID="$pid"
      if [[ -x "$CHARTROOM_SECOND_MATE_CMD" ]]; then
        second_mate_run_bounded "$timeout" "$CHARTROOM_SECOND_MATE_CMD" <"$prompt_file" >"$stdout_file" 2>"$stderr_file"
      else
        second_mate_run_bounded "$timeout" bash -c "$CHARTROOM_SECOND_MATE_CMD" <"$prompt_file" >"$stdout_file" 2>"$stderr_file"
      fi
    ) || run_rc=$?
  else
    local cbin; cbin="$(agent_bin claude)"
    if [[ -z "$cbin" ]]; then
      run_rc=127
      echo "claude not on PATH" >"$stderr_file"
    else
      (
        cd "$CR_HOME" || exit 1
        export CHARTROOM_HOME="$CR_HOME" CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_SHADOW="$shadow_flag" \
          CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND="$kind" \
          CHARTROOM_SECOND_MATE_SNAP_OFF="$snap_off" CHARTROOM_SECOND_MATE_MODEL="$model" \
          CHARTROOM_SECOND_MATE_ACTION_FILE="$act_file" CHARTROOM_SECOND_MATE_PERMIT_ID="$pid"
        second_mate_run_bounded "$timeout" "$cbin" -p \
          --output-format json --no-session-persistence --max-turns 6 \
          --model "$model" --settings "$sm_settings" \
          --system-prompt "$(cat "$sys_file")" <"$prompt_file" >"$stdout_file" 2>"$stderr_file"
      ) || run_rc=$?
    fi
  fi

  # Extract usage/cost from JSON stdout if available.
  local in_tok=0 cache_tok=0 out_tok=0 cost_usd=0
  if [[ -s "$stdout_file" ]] && jq -e 'type == "object"' "$stdout_file" >/dev/null 2>&1; then
    IFS=$'\t' read -r in_tok cache_tok out_tok cost_usd < <(jq -r '
      [(.usage.input_tokens // 0), (.usage.cache_read_input_tokens // 0),
       (.usage.output_tokens // 0), (.total_cost_usd // 0)] | @tsv' "$stdout_file" 2>/dev/null || printf '0\t0\t0\t0')
  fi

  local action="" ruling="" ref="$pid" note="" outcome="ok"
  if [[ "$mode" == shadow ]]; then
    # Shadow mode: parse proposed decision from stdout JSON (or Claude .result JSON); zero mutations.
    local shadow_obj=""
    if [[ -s "$stdout_file" ]]; then
      shadow_obj="$(jq -c '
        if type == "object" and (.action | type) == "string" then .
        elif type == "object" and (.result | type) == "string" then
          (.result | match("\\{[^{}]*\"action\"[^{}]*\\}")?.string | fromjson? // null)
        else null end' "$stdout_file" 2>/dev/null || true)"
    fi
    if [[ -n "$shadow_obj" && "$shadow_obj" != null ]]; then
      IFS=$'\t' read -r action ruling ref note < <(jq -r '[(.action // "would_noop"), (.ruling // ""), (.ref // ""), (.note // "")] | @tsv' <<<"$shadow_obj")
      [[ "$action" == would_* ]] || action="would_${action}"
    elif [[ $run_rc -ne 0 ]]; then
      action="would_escalate"; outcome="error"; note="shadow runner exited $run_rc"
    else
      action="would_noop"; note="shadow run produced no structured action"
    fi
  else
    # Live mode: check actions recorded in $act_file.
    if [[ -s "$act_file" ]]; then
      # Prefer the primary non-note action if one occurred, else the last action (note).
      local chosen
      chosen="$(jq -s -c '([.[] | select(.action != "note")] | last) // (last // null)' "$act_file" 2>/dev/null || true)"
      if [[ -n "$chosen" && "$chosen" != null ]]; then
        IFS=$'\t' read -r action ruling ref note < <(jq -r '[(.action // ""), (.ruling // ""), (.ref // ""), (.note // "")] | @tsv' <<<"$chosen")
      fi
      # Bump retry counters when a steer occurred on a stall / done bounce / review rework.
      if jq -s -e 'any(.[]; .action == "steer")' "$act_file" >/dev/null 2>&1; then
        case "$kind" in
          stalled|turn-ended|exited|lost|waiting-overdue|revive-failed) second_mate_state_bump "$id" stall_nudges ;;
          done) second_mate_state_bump "$id" done_bounces ;;
          review)
            local parent; parent="$(meta "$id" review_of 2>/dev/null || true)"
            [[ -n "$parent" ]] && task_exists "$parent" && second_mate_state_bump "$parent" review_reworks ;;
        esac
      fi
      # Detect verified-done escalation for clean audit accounting.
      if [[ "$kind" == "done" && "$action" == escalate ]] && jq -s -e 'any(.[]; .action == "note" and ((.note // "") | test("^verified"; "i")))' "$act_file" >/dev/null 2>&1; then
        action="verified-done"
      fi
    fi

    # Fail-safe: error, timeout, or no action taken on an actionable wake -> auto-escalate!
    if [[ $run_rc -ne 0 || -z "$action" ]]; then
      local why_fail="no action recorded"
      if [[ $run_rc -eq 124 ]]; then why_fail="judgment timed out after ${timeout}s"; outcome="timeout"
      elif [[ $run_rc -ne 0 ]]; then why_fail="judgment runner failed (exit $run_rc)"; outcome="error"
      else outcome="noop-escalated"; fi
      # If an open permit card is still unanswered, escalate it so the app pushes immediately.
      if [[ "$kind" == permit && -n "$pid" ]]; then
        local st; st="$(permit_rows "$id" 1 | jq -r --arg p "$pid" 'select(.id == $p) | .state' 2>/dev/null || true)"
        if [[ "$st" == open ]]; then
          CHARTROOM_SECOND_MATE_RUN=1 permit_cmd_escalate "$id/$pid" --by second-mate --note "Auto-escalated: $why_fail" >/dev/null 2>&1 || true
          action="permit_escalate"; ref="$pid"; note="Auto-escalated: $why_fail"
        else
          # Card was answered concurrently (e.g., commander answered in app): nothing left to escalate!
          action="preempted"; ref="$pid"; outcome="preempted"; note="card already $st"
        fi
      else
        local ereason="decision"
        case "$kind" in
          done) ereason="verified-done" ;;
          review) ereason="review" ;;
          blocked|failed) ereason="blocked" ;;
          stalled|turn-ended|exited|lost|waiting-overdue|revive-failed|awaiting-input|out-of-usage) ereason="stuck" ;;
        esac
        second_mate_emit_escalation --task "$id" --reason "$ereason" --summary "Auto-escalated ($kind): $why_fail — ${wtext:0:200}" >/dev/null || true
        action="escalate"; note="Auto-escalated: $why_fail"
      fi
    fi
  fi

  t1="$(second_mate_now_ms)"; dur=$((t1 - t0))
  second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$id" --arg wk "$kind" --arg mode "$mode" \
    --arg model "$model" --arg act "$action" --arg ruling "$ruling" --arg ref "$ref" \
    --argjson dur "$dur" --argjson itok "${in_tok:-0}" --argjson ctok "${cache_tok:-0}" \
    --argjson otok "${out_tok:-0}" --argjson cost "${cost_usd:-0}" --arg out "$outcome" --arg note "$note" \
    '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"judge", model:$model, action:$act,
      ruling:(if $ruling=="" then null else $ruling end),
      ref:(if $ref=="" then null else $ref end),
      duration_ms:$dur, input_tokens:$itok, cache_read_tokens:$ctok, output_tokens:$otok, cost_usd:$cost,
      outcome:$out, note:(if $note=="" then null else $note end)}')"

  second_mate_commit_offset "$id" "$snap_off"
  return 0
}

# ---------------------------------------------------------------- supervisor daemon (run)

second_mate_rotate_log() {
  local f; f="$(second_mate_logfile)"
  [[ -f "$f" ]] || return 0
  local sz; sz=$(($(wc -c <"$f")))
  (( sz > 5242880 )) && mv -f "$f" "$f.1" 2>/dev/null || true
}

SM_STOP=0 SM_WATCH_PID="" SM_WFD="" SM_RUNTMP="" SM_CLEANED=0
declare -A SM_IN_FLIGHT=()

sm_cleanup() {
  (( SM_CLEANED == 1 )) && return 0
  SM_CLEANED=1
  local p i
  if [[ -n "$SM_WATCH_PID" ]]; then
    kill_tree "$SM_WATCH_PID"
    for i in $(seq 1 20); do pid_alive "$SM_WATCH_PID" || break; sleep 0.1; done
    if pid_alive "$SM_WATCH_PID"; then kill -KILL "$SM_WATCH_PID" 2>/dev/null || true; fi
    wait "$SM_WATCH_PID" 2>/dev/null || true
  fi
  for p in "${!SM_IN_FLIGHT[@]}"; do
    kill_tree "$p"
    wait "$p" 2>/dev/null || true
  done
  [[ -n "$SM_WFD" ]] && exec {SM_WFD}>&- 2>/dev/null || true
  if [[ "$(cat "$(second_mate_watch_pidfile)" 2>/dev/null || true)" == "$SM_WATCH_PID" ]]; then rm -f "$(second_mate_watch_pidfile)"; fi
  if [[ "$(second_mate_heartbeat_pid)" == "$$" ]]; then rm -f "$(second_mate_heartbeat_file)"; fi
  if [[ "$(cat "$(second_mate_pidfile)" 2>/dev/null || true)" == "$$" ]]; then rm -f "$(second_mate_pidfile)"; fi
  [[ -n "$SM_RUNTMP" ]] && rm -rf "$SM_RUNTMP"
  bell_ring "" watch
}

second_mate_run_cmd() {
  brain_is_client && die "this home is a client of the brain ($(brain_target)): second-mate run only runs on the brain"
  [[ "$CR_SECOND_MATE" != off ]] || die "second-mate is off for this home (set CHARTROOM_SECOND_MATE=on or shadow in $CR_HOME/config)"
  if second_mate_daemon_alive; then
    die "second-mate is already running for this home (pid $(second_mate_heartbeat_pid))"
  fi
  mkdir -p "$(second_mate_dir)" "$CR_HOME/tasks"
  second_mate_rotate_log

  local started last_hb=0 last_wake="" now_s coalesce
  started="$(now)"
  coalesce="$(cfg SECOND_MATE_COALESCE '' 2)"
  [[ "$coalesce" =~ ^[0-9]+$ ]] || coalesce=2

  local cursor committed
  cursor="$(second_mate_cursor_file)"
  committed="$(second_mate_committed_file)"
  CURSOR_FILE="$cursor" ensure_cursor
  [[ -f "$committed" ]] || cp -- "$cursor" "$committed"

  SM_STOP=0; SM_WATCH_PID=""; SM_WFD=""; SM_CLEANED=0; SM_IN_FLIGHT=()
  SM_RUNTMP="$(mktemp -d "${TMPDIR:-/tmp}/chartroom-sm-run.XXXXXX")"
  mkfifo "$SM_RUNTMP/wakes.fifo"

  declare -A TASK_ACTIVE=() PENDING_FILE=() PENDING_AT=() PENDING_OFF=()

  trap 'SM_STOP=1' TERM INT HUP
  trap 'sm_cleanup' EXIT

  echo $$ >"$(second_mate_pidfile)"
  second_mate_write_heartbeat "$started" 0 ""
  printf -v last_hb '%(%s)T' -1
  bell_ring "" watch

  # Start streaming child watch on the second-mate cursor.
  sm_start_watch() {
    CHARTROOM_SECOND_MATE_PARENT_PID="$$" "$CR_BIN" watch --role second-mate --cursor "$cursor" </dev/null >"$SM_RUNTMP/wakes.fifo" 2>>"$(second_mate_logfile)" &
    SM_WATCH_PID=$!
    echo "$SM_WATCH_PID" >"$(second_mate_watch_pidfile)"
  }
  exec {SM_WFD}<>"$SM_RUNTMP/wakes.fifo"
  sm_start_watch

  local line tid off_now p t
  while (( SM_STOP == 0 )); do
    # Read available wake lines (up to 1s timeout so heartbeats & reaps never stall).
    while (( SM_STOP == 0 )) && IFS= read -r -t 1 -u "$SM_WFD" line; do
      [[ -n "$line" ]] || continue
      second_mate_parse_wake "$line" || continue
      tid="$SM_WAKE_TASK"
      last_wake="$(now)"
      printf -v now_s '%(%s)T' -1
      # Snapshot current log byte size for optimistic preemption & committed watermark.
      off_now=0
      if task_exists "$tid"; then
        events_path_fresh "$tid"
        [[ -f "$EVENTS_PATH" ]] && off_now=$(($(wc -c <"$EVENTS_PATH")))
      fi
      if [[ -z "${PENDING_FILE[$tid]:-}" ]]; then
        PENDING_FILE[$tid]="$SM_RUNTMP/q-${tid}-$$-$RANDOM.txt"
        PENDING_AT[$tid]=$now_s
      fi
      printf '%s\n' "$line" >>"${PENDING_FILE[$tid]}"
      PENDING_OFF[$tid]=$off_now
      # Reset stall_nudges if worker reported done/progress after earlier nudges.
      if [[ "$SM_WAKE_KIND" == "done" ]]; then
        second_mate_state_reset "$tid" stall_nudges 2>/dev/null || true
      fi
    done

    # Reap completed background handlers.
    for p in "${!SM_IN_FLIGHT[@]}"; do
      if ! kill -0 "$p" 2>/dev/null; then
        wait "$p" 2>/dev/null || true
        t="${SM_IN_FLIGHT[$p]}"
        unset "SM_IN_FLIGHT[$p]"
        [[ "${TASK_ACTIVE[$t]:-}" == "$p" ]] && unset "TASK_ACTIVE[$t]"
      fi
    done

    # Launch ready pending tasks up to CR_SECOND_MATE_MAX_CONCURRENT.
    printf -v now_s '%(%s)T' -1
    for tid in "${!PENDING_FILE[@]}"; do
      (( ${#SM_IN_FLIGHT[@]} < CR_SECOND_MATE_MAX_CONCURRENT )) || break
      [[ -z "${TASK_ACTIVE[$tid]:-}" ]] || continue
      (( now_s - ${PENDING_AT[$tid]:-0} >= coalesce )) || continue
      local qf="${PENDING_FILE[$tid]}" qoff="${PENDING_OFF[$tid]:-0}"
      unset "PENDING_FILE[$tid]" "PENDING_AT[$tid]" "PENDING_OFF[$tid]"
      ( second_mate_handle_task "$tid" "$qoff" "$qf" ) </dev/null >>"$(second_mate_logfile)" 2>&1 &
      p=$!
      SM_IN_FLIGHT[$p]="$tid"
      TASK_ACTIVE[$tid]="$p"
    done

    # Restart child watch if it died unexpectedly.
    if [[ -n "$SM_WATCH_PID" ]] && ! kill -0 "$SM_WATCH_PID" 2>/dev/null; then
      wait "$SM_WATCH_PID" 2>/dev/null || true
      (( SM_STOP == 0 )) && sm_start_watch
    fi

    # Heartbeat on schedule.
    printf -v now_s '%(%s)T' -1
    if (( now_s - last_hb >= CR_SECOND_MATE_HEARTBEAT )); then
      second_mate_write_heartbeat "$started" "${#SM_IN_FLIGHT[@]}" "$last_wake"
      last_hb=$now_s
    fi
  done
  sm_cleanup
}

# ---------------------------------------------------------------- start / stop / service (LaunchAgent & systemd)

second_mate_home_name_req() {
  local n; n="$(home_name_of "$CR_HOME")"
  [[ -n "$n" ]] || die "second-mate service: this home ($CR_HOME) is not registered; register it first with 'chartroom homes add <name>'"
  [[ "$n" =~ $CR_HOME_NAME_RE ]] || die "second-mate service: invalid home name '$n'"
  printf '%s' "$n"
}

second_mate_launchd_label() { printf 'dev.chartroom.second-mate.%s' "$(second_mate_home_name_req)"; }
second_mate_plist_path() { printf '%s/Library/LaunchAgents/%s.plist' "$HOME" "$(second_mate_launchd_label)"; }
second_mate_systemd_name() { printf 'chartroom-second-mate-%s.service' "$(second_mate_home_name_req)"; }
second_mate_systemd_path() { printf '%s/systemd/user/%s' "${XDG_CONFIG_HOME:-$HOME/.config}" "$(second_mate_systemd_name)"; }

second_mate_systemctl() {
  local s; s="$(cfg SYSTEMCTL '' '')"
  [[ "$s" == none ]] && return 0
  if [[ -z "$s" ]]; then [[ "$(uname -s)" == Linux ]] && s="$(bin_of systemctl)"; fi
  printf '%s' "$s"
}

second_mate_write_plist() {
  local label f log lp path_val env="" k
  label="$(second_mate_launchd_label)"
  f="$(second_mate_plist_path)"
  log="$(second_mate_logfile)"
  mkdir -p "$(dirname "$f")" "$(second_mate_dir)"
  lp="$(login_path 2>/dev/null || true)"
  path_val="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$HOME/.local/bin"
  [[ -n "$lp" ]] && path_val="$lp:$path_val"
  for k in SHELL XDG_CONFIG_HOME XDG_STATE_HOME CHARTROOM_CONFIG LANG; do
    [[ -n "${!k:-}" ]] && env+="<key>$k</key><string>$(xml_esc "${!k}")</string>"
  done
  cat >"$f.tmp" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- chartroom second-mate service for $(second_mate_home_name_req) (written by chartroom second-mate service on) -->
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$(xml_esc "$CR_BIN")</string><string>second-mate</string><string>run</string></array>
  <key>EnvironmentVariables</key><dict><key>CHARTROOM_HOME</key><string>$(xml_esc "$CR_HOME")</string><key>PATH</key><string>$(xml_esc "$path_val")</string><key>HOME</key><string>$(xml_esc "$HOME")</string>$env</dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$(xml_esc "$log")</string>
  <key>StandardErrorPath</key><string>$(xml_esc "$log")</string>
</dict>
</plist>
PLIST
  mv "$f.tmp" "$f"
}

second_mate_write_systemd_unit() {
  local f name log lp path_val
  name="$(second_mate_systemd_name)"
  f="$(second_mate_systemd_path)"
  log="$(second_mate_logfile)"
  mkdir -p "$(dirname "$f")" "$(second_mate_dir)"
  lp="$(login_path 2>/dev/null || true)"
  path_val="${lp:+$lp:}/usr/local/bin:/usr/bin:/bin:$HOME/.local/bin"
  cat >"$f.tmp" <<UNIT
[Unit]
Description=Chartroom Second Mate ($(second_mate_home_name_req))
After=network-online.target

[Service]
Type=simple
ExecStart=$CR_BIN second-mate run
Environment=CHARTROOM_HOME=$CR_HOME
Environment=PATH=$path_val
Restart=on-failure
RestartSec=10
StandardOutput=append:$log
StandardError=append:$log

[Install]
WantedBy=default.target
UNIT
  mv "$f.tmp" "$f"
}

second_mate_service_loaded_launchd() {
  local lc label; lc="$(device_launchctl)"; [[ -n "$lc" ]] || return 1
  label="$(second_mate_launchd_label)" || return 1
  "$lc" print "gui/$(id -u)/$label" >/dev/null 2>&1
}

second_mate_service_cmd() { # on|off|status
  brain_is_client && die "this home is a client of the brain ($(brain_target)): second-mate service runs on the brain"
  local sub="${1:-status}" lc sc
  lc="$(device_launchctl)"
  sc="$(second_mate_systemctl)"
  case "$sub" in
    on)
      [[ "$CR_SECOND_MATE" != off ]] || die "second-mate service on: set CHARTROOM_SECOND_MATE=on (or shadow) in $CR_HOME/config first"
      if [[ -n "$lc" ]]; then
        local label plist i
        label="$(second_mate_launchd_label)"; plist="$(second_mate_plist_path)"
        if second_mate_service_loaded_launchd; then "$lc" bootout "gui/$(id -u)/$label" 2>/dev/null || true; fi
        second_mate_stop_cmd >/dev/null 2>&1 || true
        second_mate_write_plist
        "$lc" bootstrap "gui/$(id -u)" "$plist" || die "launchd would not load $plist"
        for i in $(seq 1 50); do second_mate_daemon_alive && break; sleep 0.1; done
        echo "second-mate service on: LaunchAgent $label ($plist)"
      elif [[ -n "$sc" ]]; then
        local unit uname_s
        unit="$(second_mate_systemd_path)"; uname_s="$(second_mate_systemd_name)"
        second_mate_stop_cmd >/dev/null 2>&1 || true
        second_mate_write_systemd_unit
        "$sc" --user daemon-reload || true
        "$sc" --user enable --now "$uname_s" || die "systemctl --user could not enable $uname_s"
        echo "second-mate service on: systemd user unit $uname_s ($unit)"
      else
        die "second-mate service: neither launchctl (macOS) nor systemctl --user (Linux) is available; use 'chartroom second-mate start'"
      fi ;;
    off)
      if [[ -n "$lc" ]]; then
        local label plist
        label="$(second_mate_launchd_label)"; plist="$(second_mate_plist_path)"
        if second_mate_service_loaded_launchd; then "$lc" bootout "gui/$(id -u)/$label" 2>/dev/null || true; fi
        rm -f "$plist"
        second_mate_stop_cmd >/dev/null 2>&1 || true
        echo "second-mate service off: removed LaunchAgent $label"
      elif [[ -n "$sc" ]]; then
        local unit uname_s
        unit="$(second_mate_systemd_path)"; uname_s="$(second_mate_systemd_name)"
        "$sc" --user disable --now "$uname_s" 2>/dev/null || true
        rm -f "$unit"
        "$sc" --user daemon-reload 2>/dev/null || true
        second_mate_stop_cmd >/dev/null 2>&1 || true
        echo "second-mate service off: removed systemd user unit $uname_s"
      else
        second_mate_stop_cmd
      fi ;;
    status)
      if [[ -n "$lc" ]]; then
        local label plist
        label="$(second_mate_launchd_label)"; plist="$(second_mate_plist_path)"
        if second_mate_service_loaded_launchd; then echo "second-mate service: on (LaunchAgent $label)"
        elif [[ -f "$plist" ]]; then echo "second-mate service: installed but not loaded ($plist)"
        else echo "second-mate service: off"; fi
      elif [[ -n "$sc" ]]; then
        local uname_s unit
        uname_s="$(second_mate_systemd_name)"; unit="$(second_mate_systemd_path)"
        if "$sc" --user is-active --quiet "$uname_s" 2>/dev/null; then echo "second-mate service: on (systemd $uname_s)"
        elif [[ -f "$unit" ]]; then echo "second-mate service: installed but not active ($unit)"
        else echo "second-mate service: off"; fi
      else
        echo "second-mate service: no launchctl/systemctl (use start|stop)"
      fi
      second_mate_status_cmd ;;
    *) die "usage: chartroom second-mate service on|off|status" ;;
  esac
}

second_mate_start_cmd() {
  brain_is_client && die "this home is a client of the brain ($(brain_target)): second-mate start runs on the brain"
  [[ "$CR_SECOND_MATE" != off ]] || die "second-mate start: set CHARTROOM_SECOND_MATE=on (or shadow) in $CR_HOME/config first"
  if second_mate_daemon_alive; then
    echo "second-mate already running (pid $(second_mate_heartbeat_pid))"
    return 0
  fi
  mkdir -p "$(second_mate_dir)"
  local log i pid
  log="$(second_mate_logfile)"
  nohup "$CR_BIN" second-mate run </dev/null >>"$log" 2>&1 3>&- &
  pid=$!
  for i in $(seq 1 50); do
    if second_mate_daemon_alive; then
      echo "second-mate started (pid $(second_mate_heartbeat_pid); mode $CR_SECOND_MATE; log $log)"
      return 0
    fi
    pid_alive "$pid" || break
    sleep 0.1
  done
  tail -n 20 "$log" >&2 2>/dev/null || true
  die "second-mate did not start (see $log)"
}

second_mate_stop_cmd() {
  brain_is_client && die "this home is a client of the brain ($(brain_target)): second-mate stop runs on the brain"
  local pid wpid i stopped=0
  pid="$(second_mate_heartbeat_pid)"
  [[ -n "$pid" ]] || pid="$(cat "$(second_mate_pidfile)" 2>/dev/null || true)"
  wpid="$(cat "$(second_mate_watch_pidfile)" 2>/dev/null || true)"
  if [[ -n "$pid" ]] && pid_alive "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
    for i in $(seq 1 50); do pid_alive "$pid" || break; sleep 0.1; done
    if pid_alive "$pid"; then kill_tree "$pid"; kill -KILL "$pid" 2>/dev/null || true; fi
    stopped=1
  fi
  # Reap the child watch too (e.g. if the supervisor was killed with -9).
  if [[ -n "$wpid" && "$wpid" =~ ^[0-9]+$ ]] && pid_alive "$wpid"; then
    kill_tree "$wpid"
    for i in $(seq 1 20); do pid_alive "$wpid" || break; sleep 0.1; done
    if pid_alive "$wpid"; then kill -KILL "$wpid" 2>/dev/null || true; fi
    stopped=1
  fi
  rm -f "$(second_mate_heartbeat_file)" "$(second_mate_pidfile)" "$(second_mate_watch_pidfile)"
  bell_ring "" watch
  if (( stopped == 1 )); then echo "second-mate stopped (pid ${pid:-$wpid})"
  else echo "second-mate not running"; fi
}

# ---------------------------------------------------------------- CLI dispatcher

second_mate_usage() {
  cat <<'EOF'
usage: chartroom second-mate run | start | stop | status [--json]
       chartroom second-mate service on|off|status
       chartroom second-mate log [--since 24h|7d|YYYY-MM-DD] [--task ID] [--kind KIND] [--json]
       chartroom second-mate escalations [--all] [--json]
       chartroom second-mate ack <es-id>...
       chartroom second-mate note <task-id> <text>
       chartroom second-mate escalate --reason <permit|decision|verified-done|blocked|review|stuck|schedule> --summary <text> [--task ID] [--ref REF] [--recommended TEXT] [--breaking]
EOF
}

cmd_second_mate() {
  local sub="${1:-status}"; shift || true
  case "$sub" in
    -h|--help) second_mate_usage ;;
    run) second_mate_run_cmd "$@" ;;
    start) second_mate_start_cmd "$@" ;;
    stop) second_mate_stop_cmd "$@" ;;
    service) second_mate_service_cmd "$@" ;;
    status) second_mate_status_cmd "$@" ;;
    log) second_mate_log_cmd "$@" ;;
    escalations) second_mate_escalations_cmd "$@" ;;
    ack) second_mate_ack "$@" ;;
    note) second_mate_note_cmd "$@" ;;
    escalate) second_mate_emit_escalation "$@" ;;
    hook) second_mate_hook_cmd "$@" ;;
    *) die "second-mate: unknown subcommand '$sub'"$'\n'"$(second_mate_usage)" ;;
  esac
}
