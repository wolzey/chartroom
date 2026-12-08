#!/usr/bin/env bats
# Stage 2: Second Mate service, filtered watch routing, liveness fallback with cursor rewind,
# fast-escalate, judgment runs with deterministic stub, fail-safe, collision avoidance,
# shadow mode, authority fence, tool sandbox, and LaunchAgent/systemd lifecycle.

load test_helper

setup() {
  common_setup
  export CHARTROOM_SECOND_MATE=on
  export CHARTROOM_SECOND_MATE_COALESCE=0
  export CHARTROOM_SECOND_MATE_HEARTBEAT=2
  export CHARTROOM_SECOND_MATE_STALE_SECONDS=6
  # These tests take a down at once (no grace, no --once hold) unless one sets its own; test/xo-wakes.bats
  # holds the grace and sleep cases.
  export CHARTROOM_SECOND_MATE_DOWN_SECONDS=0
  export CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS=0
  export CHARTROOM_SECOND_MATE_TIMEOUT=15
  export CHARTROOM_WATCH_INTERVAL=1
  export CHARTROOM_JOIN_ACK_WAIT=0
  cr init --name test-home >/dev/null
}

teardown() {
  # If a crash test killed the daemon with kill -9, kill any orphaned in-flight handler subshells
  # BEFORE `second-mate stop` kills their child pgids so they cannot wake up mid-teardown and
  # write into $BATS_TEST_TMPDIR during bats cleanup.
  local spid="" lf lpid i p
  local -a lock_pids=()
  spid="$(cat "$CHARTROOM_HOME/second-mate/service.pid" 2>/dev/null || true)"
  for lf in "$CHARTROOM_HOME"/tasks/*/.sm-lock; do
    [[ -L "$lf" ]] || continue
    lpid="$(readlink "$lf" 2>/dev/null || true)"
    [[ "$lpid" =~ ^[0-9]+$ ]] && lock_pids+=("$lpid")
  done
  if [[ -n "$spid" && "$spid" =~ ^[0-9]+$ ]] && ! kill -0 "$spid" 2>/dev/null; then
    for lpid in "${lock_pids[@]+"${lock_pids[@]}"}"; do
      pkill -KILL -P "$lpid" 2>/dev/null || true
      kill -KILL "$lpid" 2>/dev/null || true
    done
  fi
  cr second-mate stop >/dev/null 2>&1 || true
  for lf in "$CHARTROOM_HOME"/tasks/*/.sm-lock; do
    [[ -L "$lf" ]] || continue
    lpid="$(readlink "$lf" 2>/dev/null || true)"
    [[ "$lpid" =~ ^[0-9]+$ ]] && lock_pids+=("$lpid")
  done
  for lpid in "${lock_pids[@]+"${lock_pids[@]}"}"; do
    pkill -KILL -P "$lpid" 2>/dev/null || true
    kill -KILL "$lpid" 2>/dev/null || true
  done
  for lpid in "${lock_pids[@]+"${lock_pids[@]}"}"; do
    for i in $(seq 1 20); do kill -0 "$lpid" 2>/dev/null || break; sleep 0.05; done
  done
  # On Linux, also reap any orphaned subshell whose cwd is still inside $BATS_TEST_TMPDIR
  # (e.g. a forked bash subshell whose argv does not contain $BATS_TEST_TMPDIR).
  if [[ -d /proc ]]; then
    local proc_d ppid cwd_p
    for proc_d in /proc/[0-9]*; do
      ppid="${proc_d#/proc/}"
      [[ "$ppid" == "$$" || "$ppid" == "${BASHPID:-$$}" || "$ppid" == "$PPID" ]] && continue
      cwd_p="$(readlink "$proc_d/cwd" 2>/dev/null || true)"
      if [[ "$cwd_p" == "$BATS_TEST_TMPDIR" || "$cwd_p" == "$BATS_TEST_TMPDIR"/* ]]; then
        kill -KILL "$ppid" 2>/dev/null || true
      fi
    done
  fi
  # Verify no watcher or daemon pointing at this test's tmpdir survives teardown.
  local survivors=""
  for i in $(seq 1 30); do
    survivors="$(ps -ww -eo pid=,args= | grep -F "$BATS_TEST_TMPDIR" | grep -E 'chartroom.*(watch|second-mate)' | grep -v grep || true)"
    [[ -z "$survivors" ]] && return 0
    sleep 0.1
  done
  echo "LEAKED PROCESSES AFTER TEARDOWN:" >&2
  echo "$survivors" >&2
  for p in $(awk '{print $1}' <<<"$survivors"); do kill -KILL "$p" 2>/dev/null || true; done
  return 1
}

# Review-24 P3-1: detect once whether bats is running under a Claude crew worker ancestor
# (`claude ... --settings .../tasks/<id>/claude-settings.json`). When it is, route commands
# that permit_from_worker / second_mate_refuse_worker check through a double-forked helper
# (cr_detached) so crew workers developing chartroom can run test/second-mate.bats directly.
_SM_IN_WORKER=0
_sm_detect_worker_ancestor() {
  local p="$$" args i
  for i in $(seq 1 40); do
    args="$(ps -o args= -p "$p" 2>/dev/null || true)"
    if [[ "$args" =~ ^[^[:space:]]*claude[^[:space:]/]*[[:space:]](.*[[:space:]])?--settings[[:space:]=]([^[:space:]]*/tasks/[^/[:space:]]+)/claude-settings\.json ]]; then
      [[ -f "${BASH_REMATCH[2]}/claude-settings.json" ]] && return 0
    fi
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ' || true)"
    [[ -n "$p" && "$p" -gt 1 ]] || break
  done
  return 1
}
if _sm_detect_worker_ancestor; then _SM_IN_WORKER=1; fi

# Run <cmd...> double-forked outside this process tree, preserving stdout, stderr, and exit code.
run_detached_cmd() {
  local o="$BATS_TEST_TMPDIR/det.$$.$RANDOM" rc=1 fd
  mkfifo "$o.done"
  exec {fd}<>"$o.done"
  ( ( set +e; exec {fd}>&-; "$@" >"$o.out" 2>"$o.err"; printf '%s\n' "$?" >"$o.rc"; [[ -p "$o.done" ]] && printf 'done\n' >"$o.done" 2>/dev/null ) 3>&- & )
  if ! read -r -t 60 -u "$fd" _; then
    echo "run_detached_cmd timed out after 60s: $*" >&2
  fi
  exec {fd}>&-
  cat "$o.out" 2>/dev/null || true
  cat "$o.err" >&2 2>/dev/null || true
  rc="$(cat "$o.rc" 2>/dev/null || echo 124)"
  [[ "$rc" =~ ^[0-9]+$ ]] || rc=124
  rm -f "$o.out" "$o.err" "$o.rc" "$o.done"
  return "$rc"
}

# Run outside this process tree, as a terminal/commander would (a test run inside a crew worker
# would otherwise be refused by permit_from_worker's process-tree check).
as_commander() { run_detached_cmd "$CHARTROOM" "$@"; }

# Override test_helper's cr() when running under a Claude crew worker so worker-refused
# second-mate/permit/rule/steer commands run detached without breaking tests that pipe stdin
# (e.g. `cr second-mate hook <<< ...`) or direct worker-refusal tests (which invoke $CHARTROOM).
cr() {
  if (( _SM_IN_WORKER == 1 )); then
    local need_det=0 a prev=""
    if [[ "${CHARTROOM_SECOND_MATE_RUN:-}" == 1 ]]; then
      need_det=1
    elif [[ "${1:-}" == second-mate && "${2:-}" =~ ^(ack|note|escalate|stop|start|run|service)$ ]]; then
      need_det=1
    elif [[ "${1:-}" == permit && "${2:-}" =~ ^(answer|escalate|grant)$ ]]; then
      need_det=1
    elif [[ "${1:-}" == rule && "${2:-}" == permit ]]; then
      need_det=1
    else
      for a in "$@"; do
        if [[ "$prev" == --by && "$a" == second-mate ]]; then need_det=1; break; fi
        prev="$a"
      done
    fi
    if (( need_det == 1 )); then
      run_detached_cmd "$CHARTROOM" "$@"
      return $?
    fi
  fi
  "$CHARTROOM" "$@" 3>&-
}

detached_bash() {
  if (( _SM_IN_WORKER == 1 )); then
    run_detached_cmd bash -c "$1"
  else
    bash -c "$1"
  fi
}

# The second mate handed permission card <p-id> to the XO (CHARTROOM_PERMIT_ESCALATE_DIRECT=xo):
# an es- escalation names it, the task's log says so, and the card carries no escalated.json, so
# the app keeps its usual push hold.
handed_to_xo() { # <task> <p-id>
  [ ! -f "$CHARTROOM_HOME/permits/$1/$2.escalated.json" ]
  [ "$(cr second-mate escalations --json --all | jq --arg r "$2" '[.[] | select(.ref == $r)] | length')" -ge 1 ]
  grep -qF "handed $2 to the XO (by second-mate)" "$(log_of "$1")"
}

# The second mate escalated permission card <p-id> directly to the commander's desk (the default
# when CHARTROOM_SECOND_MATE=on): writes p-xxxx.escalated.json with direct_desk=true, emits zero
# es-xxxx escalations for that card, and logs the direct escalation.
escalated_direct_desk() { # <task> <p-id>
  [ -f "$CHARTROOM_HOME/permits/$1/$2.escalated.json" ]
  [ "$(jq -r '"\(.by) \(.direct_desk)"' "$CHARTROOM_HOME/permits/$1/$2.escalated.json")" = "second-mate true" ]
  [ "$(cr second-mate escalations --json --all | jq --arg r "$2" '[.[] | select(.ref == $r)] | length')" -eq 0 ]
  grep -qF "escalated $2 to the commander (by second-mate)" "$(log_of "$1")"
}

# Create a dispatched command-backend task (exited idle) for steering/event tests.
make_dispatched_task() {
  local id
  id="$(new_task --backend command --command "true" "$@")"
  cr worktree "$id" >/dev/null
  set_meta "$id" '.dispatched = "2026-12-01T00:00:00Z"'
  cr event "$id" progress "started work" >/dev/null
  printf '%s' "$id"
}

# Create a dispatched joined-mailbox task (steerable by second-mate without spawning a subprocess).
make_steerable_task() {
  local id
  id="$(new_task --backend command --command "true" "$@")"
  cr worktree "$id" >/dev/null
  set_meta "$id" '.backend = "joined:claude" | .joined = 1 | .dispatched = "2026-12-01T00:00:00Z"'
  printf '%s' "$id"
}

# Write a blocking permission card directly and log its `permit: asks` line (and ring watch bell).
write_permit_card() { # <task> <p-id> <rule> <reason> <cmd> [expires_in_s]
  local task="$1" pid="$2" rule="$3" reason="$4" cmd="$5" exp="${6:-600}" now_s
  now_s="$(date +%s)"
  mkdir -p "$CHARTROOM_HOME/permits/$task"
  jq -n --arg id "$pid" --arg task "$task" --arg rule "$rule" --arg reason "$reason" --arg cmd "$cmd" \
    --argjson now "$now_s" --argjson exp "$exp" '
    {id:$id, task:$task, created:($now|todate), created_epoch:$now, expires_epoch:($now+$exp),
     event:"permission", blocking:true, tool:"Bash", input:{command:$cmd, description:"test call"},
     sig:("sig-"+$id), desc:("Bash \""+$cmd+"\""), cwd:"/tmp", why:"test call",
     rule:$rule, reason:$reason, pattern:($cmd+":*"), offer:null, reason_denied:null,
     session_id:null, transcript:null, transcript_off:0}' >"$CHARTROOM_HOME/permits/$task/$pid.json"
  printf '%s permit: asks %s: Bash "%s" (%s, %s); waits 15m, then denies.\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$pid" "$cmd" "$rule" "$reason" >>"$(log_of "$task")"
  # Ring open watch bell FIFOs for this test home only (mirrors log_event -> bell_ring).
  local root; root="$(cd "$(dirname "$CHARTROOM")/.." && pwd)"
  CR_ROOT="$root" CR_HOME="$CHARTROOM_HOME" bash -c 'source "$CR_ROOT/lib/core.sh"; bell_ring "" watch' 2>/dev/null || true
}

# Wait until audit.ndjson has at least N lines matching jq filter.
wait_audit() { # <jq-filter> [timeout-s]
  local filt="$1" n=$(( ${2:-20} * 4 )) i f="$CHARTROOM_HOME/second-mate/audit.ndjson"
  for i in $(seq 1 "$n"); do
    if [[ -s "$f" ]] && jq -R -s -e "[split(\"\\n\")[] | fromjson? | select(type==\"object\") | select($filt)] | length > 0" "$f" >/dev/null 2>&1; then
      return 0
    fi
    sleep 0.25
  done
  echo "timed out waiting for audit matching: $filt" >&2
  cat "$f" >&2 2>/dev/null || true
  cat "$CHARTROOM_HOME/second-mate/service.log" >&2 2>/dev/null || true
  cat "$CHARTROOM_HOME/.watch-cursor.second-mate" >&2 2>/dev/null || true
  return 1
}

@test "authority fence: CHARTROOM_SECOND_MATE_RUN=1 blocks dangerous verbs and impersonation" {
  local id; id="$(make_dispatched_task)"
  local c
  for c in "accept $id" "close $id" "remove $id" "new --project $PROJECT --title x" "dispatch $id" \
           "tell hi" "relay other hi" "focus proj" "permit grant $id push-branch" "permit revoke $id push-branch" \
           "rule add --topic t x" "rule retire r-1234" "node add" "migrate-home status"; do
    # shellcheck disable=SC2086
    CHARTROOM_SECOND_MATE_RUN=1 run cr $c
    [ "$status" -ne 0 ]
    [[ "$output" == *"authority fence"* ]]
  done
  # Cannot impersonate commander or xo on steer or permit answer
  CHARTROOM_SECOND_MATE_RUN=1 run cr steer "$id" --by commander "hello"
  [ "$status" -ne 0 ]; [[ "$output" == *"authority fence"* ]]
  CHARTROOM_SECOND_MATE_RUN=1 run cr permit answer p-1111 once --by commander
  [ "$status" -ne 0 ]; [[ "$output" == *"authority fence"* ]]
  # Read-only commands and second-mate note/escalate remain allowed
  CHARTROOM_SECOND_MATE_RUN=1 run cr status
  [ "$status" -eq 0 ]
  CHARTROOM_SECOND_MATE_RUN=1 run cr second-mate note "$id" "checked status"
  [ "$status" -eq 0 ]
  grep -q 'checked status' "$CHARTROOM_HOME/tasks/$id/second-mate.md"
  # Shadow mode blocks ALL writes
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_SHADOW=1 run cr second-mate note "$id" "nope"
  [ "$status" -ne 0 ]; [[ "$output" == *"shadow mode"* ]]
}

@test "Review-9 P1-3 regression: a worker cannot act as the second mate (escalate, note, ack, stop, start, steer or answer in its name)" {
  local id es wt rid cid out cmd
  id="$(make_dispatched_task)"
  wt="$(meta_of "$id" worktree)"
  rid="$(cr rule add --topic standing-ok "routine checks are fine")"
  cr second-mate escalate --task "$id" --reason blocked --summary "a real blocker" >/dev/null
  es="$(cr second-mate escalations --json | jq -r '.[0].id')"
  [[ "$es" == es-* ]]
  write_permit_card "$id" p-dd000001 "commander:elsewhere" "outside-worktree" "ls /var/tmp/x"
  # 1. From the worker's environment, every way of acting as the second mate is refused
  for cmd in "second-mate escalate --task $id --reason verified-done --summary forged-done" \
             "second-mate note $id verified:-forged" "second-mate ack $es" "second-mate stop" "second-mate start" "second-mate run" \
             "steer $id --by second-mate --if-unchanged 0 forged" "permit answer $id/p-dd000001 once --by second-mate --ruling $rid" \
             "permit escalate $id/p-dd000001 --by second-mate"; do
    read -ra words <<<"$cmd"
    run env CHARTROOM_TASK="$id" "$CHARTROOM" "${words[@]}"
    [ "$status" -ne 0 ] || { echo "worker acted as the second mate: $cmd"; false; }
    [[ "$output" == *"a worker may not"* ]] || { echo "[$cmd] $output"; false; }
  done
  run env CHARTROOM_TASK="$id" CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" "$CHARTROOM" second-mate note "$id" "verified: forged"
  [ "$status" -ne 0 ]; [[ "$output" == *"a worker may not run chartroom as the second mate"* ]]
  # nothing it tried landed: the real escalation is unacked, no forged one exists, no note, card open
  [ "$(cr second-mate escalations --json | jq -r '[.[] | .id] | join(" ")')" = "$es" ]
  ! grep -q "forged" "$(log_of "$id")" || false
  [ "$(cr permit show "$id/p-dd000001" | jq -r .state)" = open ]
  grep -qF "a worker tried to use 'chartroom second-mate escalate'; chartroom refused it" "$(log_of "$id")"
  # 2. Reading the second mate's state stays open to a worker
  run env CHARTROOM_TASK="$id" "$CHARTROOM" second-mate escalations --json
  [ "$status" -eq 0 ]
  # 3. The worker's own permission hook denies the same calls before they run
  for cmd in "chartroom second-mate escalate --task $id --reason verified-done --summary x" \
             "npm test && chartroom second-mate ack $es" "chartroom steer $id --by second-mate --if-unchanged 0 hi" \
             "bin/chartroom second-mate note $id verified"; do
    out="$(jq -cn --arg c "$cmd" --arg cwd "$wt" '{tool_name: "Bash", tool_input: {command: $c}, cwd: $cwd, session_id: "s-1"}' | cr hook "$id" pre-tool)"
    [ "$(jq -r '.hookSpecificOutput.permissionDecision // empty' <<<"$out")" = deny ] || { echo "hook let through [$cmd]: $out"; false; }
  done
}

@test "tool sandbox hook: allows read-only inside task/worktree and plain chartroom Bash, denies writes and escapes" {
  local id wt out
  id="$(make_dispatched_task)"
  wt="$(meta_of "$id" worktree)"
  # Allowed: Read inside task dir and worktree (explicit permissionDecision=allow)
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook <<<"$(jq -cn --arg p "$CHARTROOM_HOME/tasks/$id/brief.md" '{tool_name:"Read",tool_input:{file_path:$p}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook <<<"$(jq -cn --arg p "$wt/README" '{tool_name:"Read",tool_input:{file_path:$p}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]
  # Denied: Read outside task/worktree, Read inside permits/, Read .env, Glob with '..' in pattern
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook <<<"$(jq -cn '{tool_name:"Read",tool_input:{file_path:"/etc/passwd"}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook <<<"$(jq -cn --arg p "$CHARTROOM_HOME/permits/$id/p-1.json" '{tool_name:"Read",tool_input:{file_path:$p}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook <<<"$(jq -cn --arg p "$wt/.env" '{tool_name:"Read",tool_input:{file_path:$p}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook <<<"$(jq -cn --arg p "$wt" '{tool_name:"Glob",tool_input:{path:$p,pattern:"../*"}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  # Denied: Write / Edit / WebFetch
  for t in Write Edit WebFetch WebSearch; do
    out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook <<<"$(jq -cn --arg t "$t" --arg p "$wt/README" '{tool_name:$t,tool_input:{file_path:$p}}')")"
    [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  done
  # Allowed: plain chartroom Bash call (explicit permissionDecision=allow)
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook <<<"$(jq -cn --arg c "$CHARTROOM status" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]
  # Denied: chained Bash command or non-chartroom binary
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook <<<"$(jq -cn --arg c "$CHARTROOM status; rm -rf /" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook <<<"$(jq -cn '{tool_name:"Bash",tool_input:{command:"ls -la"}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
}

@test "routing: filtered first-mate watch suppresses routine wakes and delivers commander, relay, escalations, breaking, guard" {
  local id stub="$BATS_TEST_TMPDIR/sm-stub.sh"
  # Stub that handles routine decisions by steering (and notes on command exits without escalating)
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
case "$CHARTROOM_SECOND_MATE_WAKE_KIND" in
  decision)
    "$CHARTROOM_BIN" steer "$CHARTROOM_SECOND_MATE_TASK" --by second-mate --if-unchanged "$CHARTROOM_SECOND_MATE_SNAP_OFF" "stub handled $CHARTROOM_SECOND_MATE_WAKE_KIND" >/dev/null ;;
  *)
    "$CHARTROOM_BIN" second-mate note "$CHARTROOM_SECOND_MATE_TASK" "stub noted $CHARTROOM_SECOND_MATE_WAKE_KIND" >/dev/null ;;
esac
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  # Establish initial XO cursor while second-mate is live
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  # Routine decision should be suppressed from XO's filtered stream
  cr event "$id" decision "routine formatting choice?" >/dev/null
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]

  # Commander tell always reaches XO
  cr tell --via app "prioritize checkout" >/dev/null
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[commander cm-"* ]]
  [[ "$output" == *"prioritize checkout"* ]]

  # Breaking event always reaches XO immediately (never filtered)
  cr event "$id" blocked --breaking "production database down" >/dev/null
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[breaking] production database down"* ]]

  # guard:self-answer always reaches XO
  printf '%s permit: refused: a worker tried to answer permission card p-9999 (guard:self-answer)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"permit: refused: a worker tried"* ]]

  # Escalation es-xxxx reaches XO (and respects focus [held] unless breaking)
  cr focus otherproj >/dev/null
  local es1 es2
  es1="$(cr second-mate escalate --task "$id" --reason decision --summary "needs product call")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate $es1]"*"[proj]"*"[$id]"*"[held] (decision) needs product call"* ]]
  es2="$(cr second-mate escalate --task "$id" --reason blocked --breaking --summary "urgent prod outage")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate $es2]"*"(blocked) urgent prod outage"* ]]
  [[ "$output" != *"[held]"* ]]

  # status shows escalations count and second-mate status line; ack clears them
  run cr status
  [ "$status" -eq 0 ]
  [[ "$output" == *"second-mate: on · running"* ]]
  [[ "$output" == *"escalations: 2 from second-mate"* ]]
  run cr second-mate ack "$es1" "$es2"
  [ "$status" -eq 0 ]
  [ "$(cr second-mate escalations --json | jq length)" -eq 0 ]
}

@test "fast-escalate: forbidden permit cards (secrets, git-push) and plan_ask decisions escalate with 0 stub calls" {
  local id stub="$BATS_TEST_TMPDIR/sm-never.sh" marker="$BATS_TEST_TMPDIR/stub-called"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
touch "$marker"
exit 1
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_dispatched_task --plan-gate)"
  cr second-mate start >/dev/null
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  # 1. Forbidden secrets card -> fast-escalate directly to desk (0 XO wakes)
  write_permit_card "$id" p-aa000001 "commander:secrets" "secret-read" "cat ~/.ssh/id_rsa"
  wait_audit '.task == "'"$id"'" and .ref == "p-aa000001" and .tier == "fast-escalate"'
  [ ! -e "$marker" ]
  escalated_direct_desk "$id" p-aa000001

  # 2. Forbidden git-push card -> fast-escalate directly to desk (0 XO wakes)
  write_permit_card "$id" p-aa000002 "commander:outward" "git-push" "git push origin main"
  wait_audit '.task == "'"$id"'" and .ref == "p-aa000002" and .tier == "fast-escalate"'
  [ ! -e "$marker" ]
  escalated_direct_desk "$id" p-aa000002

  # 3. Plan-gate decision -> fast-escalate to XO
  cr event "$id" decision "plan ready for approval" >/dev/null
  wait_audit '.task == "'"$id"'" and .wake_kind == "decision" and .tier == "fast-escalate"'
  [ ! -e "$marker" ]

  # XO watch receives ONLY the plan-gate escalation (0 wakes for the two direct-to-desk permit cards)
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" != *"p-aa000001"* ]]
  [[ "$output" != *"p-aa000002"* ]]
  [[ "$output" == *"[second-mate es-"*"Plan ready for approval"* ]]

  # Permit cards stay passively visible in `permit ls` until answered
  cr permit ls "$id" --json | jq -e 'any(.[]; .id == "p-aa000001" and .state == "open")'
  as_commander permit answer "$id/p-aa000001" deny --by commander >/dev/null
  [ "$(cr permit show "$id/p-aa000001" | jq -r .state)" = "answered" ]
}

@test "judgment outcomes: ruling-covered card, stall retry cap, done verify/bounce, cold-review Clean vs Rework" {
  local rid id stub="$BATS_TEST_TMPDIR/sm-judge.sh"
  # Plan Decision 2: a live standing prose ruling suffices for allowlisted commander:unlisted / commander:elsewhere cards (no rule permit needed).
  rid="$(cr rule add --topic test-runner "Allow running pytest checks outside the worktree")"

  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
kind="\$CHARTROOM_SECOND_MATE_WAKE_KIND"
task="\$CHARTROOM_SECOND_MATE_TASK"
snap="\$CHARTROOM_SECOND_MATE_SNAP_OFF"
pid="\${CHARTROOM_SECOND_MATE_PERMIT_ID:-}"
case "\$kind" in
  permit)
    "\$CHARTROOM_BIN" permit answer "\$task/\$pid" once --by second-mate --ruling "$rid" --note "covered by $rid" >/dev/null
    ;;
  stalled|exited)
    "\$CHARTROOM_BIN" steer "\$task" --by second-mate --if-unchanged "\$snap" "please report progress" >/dev/null
    ;;
  done)
    if [[ -s "\$CHARTROOM_HOME/tasks/\$task/report.md" ]] && grep -q "All tests passed" "\$CHARTROOM_HOME/tasks/\$task/report.md"; then
      "\$CHARTROOM_BIN" second-mate note "\$task" "verified: report and tests look solid" >/dev/null
      "\$CHARTROOM_BIN" second-mate escalate --task "\$task" --reason verified-done --summary "Verified done: tests passed" >/dev/null
    else
      "\$CHARTROOM_BIN" steer "\$task" --by second-mate --if-unchanged "\$snap" "report.md is thin; add validation results" >/dev/null
      "\$CHARTROOM_BIN" second-mate note "\$task" "bounced thin report" >/dev/null
    fi
    ;;
  review)
    parent="\$(jq -r '.review_of // ""' "\$CHARTROOM_HOME/tasks/\$task/meta.json")"
    if grep -qi "Rework" "\$CHARTROOM_HOME/tasks/\$task/events.log"; then
      "\$CHARTROOM_BIN" steer "\$parent" --by second-mate --if-unchanged "\$CHARTROOM_SECOND_MATE_PARENT_SNAP_OFF" "fix cold-review findings" >/dev/null
      "\$CHARTROOM_BIN" second-mate note "\$parent" "sent rework findings" >/dev/null
    else
      "\$CHARTROOM_BIN" second-mate note "\$parent" "verified: cold review clean" >/dev/null
      "\$CHARTROOM_BIN" second-mate escalate --task "\$parent" --reason verified-done --summary "Cold review clean" >/dev/null
    fi
    ;;
esac
echo '{"usage":{"input_tokens":1200,"cache_read_input_tokens":900,"output_tokens":150},"total_cost_usd":0.02}'
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"
  export CHARTROOM_SECOND_MATE_MAX_RETRIES=2

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null

  # 1. Ruling-covered card -> answered by second-mate with live ruling
  write_permit_card "$id" p-bb000001 "commander:unlisted" "no rule covers it" "pytest /var/tmp/other"
  wait_audit '.task == "'"$id"'" and .ref == "p-bb000001" and .action == "permit_once"'
  [ "$(cr permit show "$id/p-bb000001" | jq -r '"\(.answer.by) \(.answer.ruling)"')" = "second-mate $rid" ]

  # 2. Thin done -> bounced (done_bounces=1), then solid done -> verified-done escalation
  cr event "$id" done "finished" >/dev/null
  wait_audit '.task == "'"$id"'" and .wake_kind == "done" and .action == "steer"'
  [ "$(jq -r .done_bounces "$CHARTROOM_HOME/tasks/$id/second-mate-state.json")" -eq 1 ]
  grep -q 'steered: \[second-mate\] report.md is thin' "$(log_of "$id")"

  printf '# Report\nAll tests passed (10/10).\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  cr event "$id" done "finished with tests" >/dev/null
  wait_audit '.task == "'"$id"'" and .action == "verified-done"'
  grep -q 'note: verified by second-mate:' "$(log_of "$id")"
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id"'" and .reason == "verified-done")] | length')" -ge 1 ]

  # 3. Stall retry cap: 2 nudges, 3rd triggers mechanical fast-escalate (stuck)
  local sid; sid="$(make_dispatched_task)"
  printf '%s exited: agent session ended (exit 1)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$sid")"
  wait_audit '.task == "'"$sid"'" and .wake_kind == "exited" and .action == "steer"'
  [ "$(jq -r .stall_nudges "$CHARTROOM_HOME/tasks/$sid/second-mate-state.json")" -eq 1 ]

  printf '%s exited: agent session ended (exit 1)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$sid")"
  wait_audit '.task == "'"$sid"'" and .wake_kind == "exited" and .action == "steer"' 10
  # Wait until stall_nudges reaches 2
  for _ in $(seq 1 40); do
    [ "$(jq -r .stall_nudges "$CHARTROOM_HOME/tasks/$sid/second-mate-state.json")" -eq 2 ] && break
    sleep 0.25
  done
  [ "$(jq -r .stall_nudges "$CHARTROOM_HOME/tasks/$sid/second-mate-state.json")" -eq 2 ]

  # 3rd exited hits retry cap -> mechanical fast-escalate with outcome=cap-reached
  printf '%s exited: agent session ended (exit 1)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$sid")"
  wait_audit '.task == "'"$sid"'" and .outcome == "cap-reached"'
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$sid"'" and .reason == "stuck")] | length')" -ge 1 ]

  # 4. Cold-review Rework (2 rounds) then 3rd Rework escalates parent, and Clean escalates verified-done
  local ptask r1 r2 r3 rclean
  ptask="$(make_steerable_task)"
  r1="$(make_dispatched_task --kind scout)"; set_meta "$r1" ".review_of = \"$ptask\""
  cr event "$r1" done "Rework: missing edge case" >/dev/null
  wait_audit '.task == "'"$r1"'" and .wake_kind == "review" and .action == "steer"'
  [ "$(jq -r .review_reworks "$CHARTROOM_HOME/tasks/$ptask/second-mate-state.json")" -eq 1 ]

  r2="$(make_dispatched_task --kind scout)"; set_meta "$r2" ".review_of = \"$ptask\""
  cr event "$r2" done "Rework: still broken" >/dev/null
  wait_audit '.task == "'"$r2"'" and .wake_kind == "review" and .action == "steer"'
  [ "$(jq -r .review_reworks "$CHARTROOM_HOME/tasks/$ptask/second-mate-state.json")" -eq 2 ]

  r3="$(make_dispatched_task --kind scout)"; set_meta "$r3" ".review_of = \"$ptask\""
  cr event "$r3" done "Rework: third round" >/dev/null
  wait_audit '.task == "'"$ptask"'" and .wake_kind == "review" and .outcome == "cap-reached"'

  local ptask2; ptask2="$(make_dispatched_task)"
  rclean="$(make_dispatched_task --kind scout)"; set_meta "$rclean" ".review_of = \"$ptask2\""
  cr event "$rclean" done "Clean: no actionable findings" >/dev/null
  wait_audit '.task == "'"$rclean"'" and .wake_kind == "review" and .action == "escalate"'
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$ptask2"'" and .reason == "verified-done")] | length')" -ge 1 ]
}

@test "fail-safe: stub crash, timeout, and no-op auto-escalate so no wake is dropped" {
  local stub="$BATS_TEST_TMPDIR/sm-fail.sh" mode_file="$BATS_TEST_TMPDIR/fail-mode"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
m="\$(cat "$mode_file")"
case "\$m" in
  crash) exit 2 ;;
  timeout) sleep 30 ;;
  noop) exit 0 ;;
esac
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"
  export CHARTROOM_SECOND_MATE_TIMEOUT=5

  local id1 id2 id3
  id1="$(make_dispatched_task)"; id2="$(make_dispatched_task)"; id3="$(make_dispatched_task)"
  cr second-mate start >/dev/null

  # 1. Crash on permit card -> auto-escalates card directly to desk (0 es-xxxx wakes)
  echo crash >"$mode_file"
  write_permit_card "$id1" p-cc000001 "commander:elsewhere" "outside-worktree" "ls /var/tmp"
  wait_audit '.task == "'"$id1"'" and .outcome == "error"'
  escalated_direct_desk "$id1" p-cc000001

  # 2. No-op on decision -> auto-escalates
  echo noop >"$mode_file"
  cr event "$id2" decision "which approach?" >/dev/null
  wait_audit '.task == "'"$id2"'" and .outcome == "noop-escalated"'
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id2"'")] | length')" -eq 1 ]

  # 3. Timeout on blocked -> killed by process group, auto-escalates
  echo timeout >"$mode_file"
  cr event "$id3" blocked "waiting on api" >/dev/null
  wait_audit '.task == "'"$id3"'" and .outcome == "timeout"' 15
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id3"'")] | length')" -eq 1 ]
}

@test "liveness & fallback: clean stop, hard kill -9 mid-judgment rewinds cursor to .committed and rescans open permits, restart returns to filtered" {
  local stub="$BATS_TEST_TMPDIR/sm-slow.sh" started_mark="$BATS_TEST_TMPDIR/in-flight"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
touch "$started_mark"
sleep 8
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  local id; id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  # Establish XO cursor while SM is up
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  # Clean stop -> XO immediately sees [second-mate down]
  cr second-mate stop >/dev/null
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate down]"* ]]

  # Restart -> XO sees [second-mate back]
  cr second-mate start >/dev/null
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate back]"* ]]

  # Trigger an event AND an open permit card while stub hangs mid-judgment (uncommitted!)
  cr event "$id" decision "mid-crash question that must not drop" >/dev/null
  # Advance XO cursor past it while SM is still alive (filtered stream suppresses it!)
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  # Wait for stub to be in-flight (so SM's .watch-cursor.second-mate moved, but .committed did NOT!)
  for _ in $(seq 1 40); do [[ -f "$started_mark" ]] && break; sleep 0.25; done
  [ -f "$started_mark" ]

  # Also add an open blocking permit card
  write_permit_card "$id" p-dd000001 "commander:elsewhere" "outside-worktree" "ls /tmp/x"

  # Hard kill -9 the daemon (leaves stale heartbeat.json, uncommitted event!)
  local smpid; smpid="$(jq -r .pid "$CHARTROOM_HOME/second-mate/heartbeat.json")"
  kill -9 "$smpid" 2>/dev/null || true
  for _ in $(seq 1 20); do kill -0 "$smpid" 2>/dev/null || break; sleep 0.1; done

  # XO watch detects down, rewinds cursor to .committed, and replays BOTH the mid-crash decision AND the open permit card!
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate down]"* ]]
  [[ "$output" == *"mid-crash question that must not drop"* ]]
  [[ "$output" == *"p-dd000001"* ]]
}

@test "collision avoidance: commander steer preempts --if-unchanged (exit 78); simultaneous app permit answer wins" {
  local id rid off
  rid="$(cr rule add --topic tmp-ok "Allow tmp reads")"
  id="$(make_dispatched_task)"
  off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"

  # Commander/XO steers while second-mate is thinking
  cr steer "$id" "The commander: stop and do X instead" >/dev/null

  # Stale second-mate steer aborts with exit 78 and logs aborted stale steer
  run cr steer "$id" --by second-mate --if-unchanged "$off" "stale nudge"
  [ "$status" -eq 78 ]
  grep -q 'note: aborted stale steer (by second-mate)' "$(log_of "$id")"

  # Fresh offset succeeds and logs [second-mate] prefix
  off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  run cr steer "$id" --by second-mate --if-unchanged "$off" "fresh nudge"
  [ "$status" -eq 0 ]
  grep -q 'steered: \[second-mate\] fresh nudge' "$(log_of "$id")"

  # Simultaneous app permit answer wins cleanly via noclobber
  write_permit_card "$id" p-ee000001 "commander:elsewhere" "outside-worktree" "ls /var/tmp"
  as_commander permit answer "$id/p-ee000001" once --by app --via app >/dev/null
  run as_commander permit answer "$id/p-ee000001" deny --by second-mate --ruling "$rid"
  [ "$status" -ne 0 ]
  [[ "$output" == *"already answered: once by app"* ]]
}

@test "shadow mode: logs would_* rows to audit.ndjson with zero mutations; XO stays on full stream" {
  export CHARTROOM_SECOND_MATE=shadow
  local rid id stub="$BATS_TEST_TMPDIR/sm-shadow.sh"
  rid="$(cr rule add --topic shadow-r "Allow tmp checks")"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
# Even if it tries to write, shadow fence blocks it; outputs structured would_* JSON
echo '{"action":"would_answer","ruling":"$rid","ref":"'"\${CHARTROOM_SECOND_MATE_PERMIT_ID:-}"'","note":"shadow would allow"}'
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  # Establish XO cursor (shadow mode keeps XO on full stream!)
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  write_permit_card "$id" p-ff000001 "commander:elsewhere" "outside-worktree" "ls /var/tmp"
  wait_audit '.task == "'"$id"'" and .mode == "shadow" and .action == "would_answer"'

  # Zero mutations: card still open, no escalation emitted
  [ "$(cr permit show "$id/p-ff000001" | jq -r .state)" = "open" ]
  [ "$(cr second-mate escalations --json | jq length)" -eq 0 ]

  # XO still gets full stream directly in shadow mode
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"permit: asks p-ff000001"* ]]
}

@test "service lifecycle: generates valid macOS LaunchAgent plist and Linux systemd user unit" {
  # 1. macOS LaunchAgent via fake launchctl
  local flc="$BIN/fake-launchctl" lclog="$BATS_TEST_TMPDIR/launchctl.log"
  cat >"$flc" <<FLC
#!/usr/bin/env bash
echo "\$*" >>"$lclog"
if [[ "\$1" == print ]]; then exit 1; fi
exit 0
FLC
  chmod +x "$flc"
  CHARTROOM_LAUNCHCTL="$flc" CHARTROOM_SYSTEMCTL=none run cr second-mate service on
  [ "$status" -eq 0 ]
  local plist="$HOME/Library/LaunchAgents/dev.chartroom.second-mate.test-home.plist"
  [ -f "$plist" ]
  grep -q 'dev.chartroom.second-mate.test-home' "$plist"
  grep -q '<string>second-mate</string><string>run</string>' "$plist"
  grep -q '<key>SuccessfulExit</key><false/>' "$plist"
  grep -q '<key>AbandonProcessGroup</key><true/>' "$plist"
  grep -q "<key>PATH</key><string>$(dirname "$CHARTROOM"):" "$plist"
  if command -v plutil >/dev/null 2>&1; then
    plutil -lint "$plist" >/dev/null
  fi
  CHARTROOM_LAUNCHCTL="$flc" CHARTROOM_SYSTEMCTL=none run cr second-mate service off
  [ "$status" -eq 0 ]
  [ ! -e "$plist" ]

  # 2. Linux systemd user unit via fake systemctl
  local fsc="$BIN/fake-systemctl" sclog="$BATS_TEST_TMPDIR/systemctl.log"
  cat >"$fsc" <<FSC
#!/usr/bin/env bash
echo "\$*" >>"$sclog"
exit 0
FSC
  chmod +x "$fsc"
  export XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg"
  CHARTROOM_LAUNCHCTL=none CHARTROOM_SYSTEMCTL="$fsc" run cr second-mate service on
  [ "$status" -eq 0 ]
  local unit="$XDG_CONFIG_HOME/systemd/user/chartroom-second-mate-test-home.service"
  [ -f "$unit" ]
  grep -q 'ExecStart=.*second-mate run' "$unit"
  grep -q 'Restart=on-failure' "$unit"
  grep -q 'KillMode=process' "$unit"
  grep -q "^Environment=\"PATH=$(dirname "$CHARTROOM"):" "$unit"
  grep -q 'enable --now chartroom-second-mate-test-home.service' "$sclog"
  CHARTROOM_LAUNCHCTL=none CHARTROOM_SYSTEMCTL="$fsc" run cr second-mate service off
  [ "$status" -eq 0 ]
  [ ! -e "$unit" ]
}

@test "P1-1 regression: sandbox hook rejects TAB/env-override/wrong-home bypasses and enforces fence directly" {
  local id other out tab=$'\t'
  id="$(make_dispatched_task)"
  other="$(make_dispatched_task)"
  # Probe P-I: TAB-separated env prefix trying to disable CHARTROOM_SECOND_MATE_RUN
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=permit cr second-mate hook \
    <<<"$(jq -cn --arg c "CHARTROOM_HOME=${CHARTROOM_HOME}${tab}CHARTROOM_SECOND_MATE_RUN=0 $CHARTROOM permit answer $id/p-ab000001 once --by commander" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  # Wrong CHARTROOM_HOME prefix must be denied
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=permit cr second-mate hook \
    <<<"$(jq -cn --arg c "CHARTROOM_HOME=/tmp/other-home $CHARTROOM status" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  # Double space after prefix must be denied
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=permit cr second-mate hook \
    <<<"$(jq -cn --arg c "CHARTROOM_HOME=${CHARTROOM_HOME}  $CHARTROOM status" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  # Fence enforced directly by hook (even without CHARTROOM_SECOND_MATE_RUN=1 in env)
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=permit cr second-mate hook \
    <<<"$(jq -cn --arg c "$CHARTROOM permit grant $id push-branch" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=permit cr second-mate hook \
    <<<"$(jq -cn --arg c "$CHARTROOM permit answer $id/p-ab000001 once --by commander" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  # P2-8: cross-task steer, steer without --if-unchanged, and stop on non-stall wake must be denied
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=decision cr second-mate hook \
    <<<"$(jq -cn --arg c "$CHARTROOM steer $other --by second-mate --if-unchanged 0 hi" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=decision cr second-mate hook \
    <<<"$(jq -cn --arg c "$CHARTROOM steer $id --by second-mate hi" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=decision cr second-mate hook \
    <<<"$(jq -cn --arg c "$CHARTROOM stop $id" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  # Valid exact CHARTROOM_HOME=<this home> + allowed read-only command gets explicit allow
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=permit cr second-mate hook \
    <<<"$(jq -cn --arg c "CHARTROOM_HOME=${CHARTROOM_HOME} $CHARTROOM status" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]
}

@test "P1-2 regression: second-mate steer clears CHARTROOM_SECOND_MATE_* so restarted workers can report and run hooks" {
  local id envfile="$BATS_TEST_TMPDIR/worker-env.txt" actfile="$BATS_TEST_TMPDIR/act.ndjson" off
  id="$(new_task --backend command --command "printf 'RUN=%s TASK=%s\n' \"\${CHARTROOM_SECOND_MATE_RUN:-}\" \"\${CHARTROOM_SECOND_MATE_TASK:-}\" >$envfile && \"\$CHARTROOM_BIN\" event {id} progress 'worker reported after sm steer' && printf '%s\n' '{\"tool_name\":\"Read\",\"tool_input\":{\"file_path\":\"{worktree}/README\"}}' | \"\$CHARTROOM_BIN\" hook {id} pre-tool")"
  cr worktree "$id" >/dev/null
  set_meta "$id" '.dispatched = "2026-12-01T00:00:00Z"'
  cr event "$id" progress "initial" >/dev/null
  off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"

  # Steer from inside a second-mate judgment run environment
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=stalled \
    CHARTROOM_SECOND_MATE_ACTION_FILE="$actfile" \
    run cr steer "$id" --by second-mate --if-unchanged "$off" "continue work"
  [ "$status" -eq 0 ]
  # Wait for command worker to finish and report
  wait_event "$id" 'progress: worker reported after sm steer' 10
  wait_event "$id" 'exited: command ended \(exit 0\)' 10
  [ "$(cat "$envfile")" = "RUN= TASK=" ]
  # Action was still recorded for the judgment run
  grep -q '"action":"steer"' "$actfile"
}

@test "P1-3a and P2-7 regression: fast crash-restart replays uncommitted wake; restart after XO takeover does not re-handle" {
  local id slow="$BATS_TEST_TMPDIR/sm-slow.sh" fast="$BATS_TEST_TMPDIR/sm-fast.sh"
  local started="$BATS_TEST_TMPDIR/slow-started" calls="$BATS_TEST_TMPDIR/fast-calls.log"
  cat >"$slow" <<STUB
#!/usr/bin/env bash
touch "$started"
sleep 15
STUB
  cat >"$fast" <<STUB
#!/usr/bin/env bash
echo "\$CHARTROOM_SECOND_MATE_TASK \$CHARTROOM_SECOND_MATE_WAKE_KIND \$CHARTROOM_SECOND_MATE_SNAP_OFF" >>"$calls"
"\$CHARTROOM_BIN" second-mate escalate --task "\$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "handled on replay" >/dev/null
STUB
  chmod +x "$slow" "$fast"

  # --- Part A (Probe P-B2): crash and fast restart BEFORE XO watches ---
  id="$(make_steerable_task)"
  cr event "$id" progress "started work" >/dev/null
  export CHARTROOM_SECOND_MATE_CMD="$slow"
  cr second-mate start >/dev/null
  # Establish XO state = up
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  cr event "$id" decision "must survive fast restart" >/dev/null
  for _ in $(seq 1 40); do [[ -f "$started" ]] && break; sleep 0.25; done
  [ -f "$started" ]
  # Kill daemon, watch, and in-flight handler abruptly (simulates launchd/pgrp crash before XO watches)
  local smpid wpid hpid pgf pg
  smpid="$(jq -r .pid "$CHARTROOM_HOME/second-mate/heartbeat.json")"
  wpid="$(cat "$CHARTROOM_HOME/second-mate/watch.pid" 2>/dev/null || true)"
  hpid="$(readlink "$CHARTROOM_HOME/tasks/$id/.sm-lock" 2>/dev/null || true)"
  kill -9 "$smpid" 2>/dev/null || true
  [[ -n "$wpid" ]] && kill -9 "$wpid" 2>/dev/null || true
  [[ -n "$hpid" ]] && kill -9 "$hpid" 2>/dev/null || true
  for pgf in "$CHARTROOM_HOME"/second-mate/pgid-*; do
    [[ -f "$pgf" ]] || continue
    pg="$(cat "$pgf" 2>/dev/null || true)"
    [[ "$pg" =~ ^[0-9]+$ ]] && kill -9 -- "-$pg" 2>/dev/null || true
    rm -f "$pgf"
  done
  for _ in $(seq 1 20); do kill -0 "$smpid" 2>/dev/null || break; sleep 0.1; done
  rm -f "$CHARTROOM_HOME/second-mate/heartbeat.json" "$CHARTROOM_HOME/second-mate/service.pid" \
    "$CHARTROOM_HOME/second-mate/watch.pid" "$CHARTROOM_HOME/tasks/$id/.sm-lock"

  # Restart immediately (before XO looks) with fast stub -> MUST replay from .committed!
  export CHARTROOM_SECOND_MATE_CMD="$fast"
  cr second-mate start >/dev/null
  wait_audit '.task == "'"$id"'" and .wake_kind == "decision" and .action == "escalate" and .note == "handled on replay"' 15
  [ "$(wc -l <"$calls" | tr -d ' ')" -eq 1 ]

  # --- Part B (Probe P-H): clean stop -> XO handles decision -> restart MUST NOT re-handle ---
  cr second-mate stop >/dev/null
  cr event "$id" decision "handled by full-stream XO during outage" >/dev/null
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate down]"* ]]
  [[ "$output" == *"handled by full-stream XO during outage"* ]]
  cr steer "$id" "The commander: answered during outage" >/dev/null

  : >"$calls"
  cr second-mate start >/dev/null
  sleep 3
  # Must NOT have re-handled the decision the XO already saw and answered!
  [ ! -s "$calls" ]
}

@test "P1-3b regression: task created after daemon starts is not dropped on crash fallback" {
  local slow="$BATS_TEST_TMPDIR/sm-slow-3b.sh" started="$BATS_TEST_TMPDIR/slow3b-started"
  cat >"$slow" <<STUB
#!/usr/bin/env bash
touch "$started"
sleep 15
STUB
  chmod +x "$slow"
  export CHARTROOM_SECOND_MATE_CMD="$slow"

  # Start daemon BEFORE the new task exists (so .committed does not list it initially)
  cr second-mate start >/dev/null
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  local id2; id2="$(make_dispatched_task)"
  cr event "$id2" decision "new task decision must not drop" >/dev/null
  # Advance XO filtered watch past it while SM is alive
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  for _ in $(seq 1 40); do [[ -f "$started" ]] && break; sleep 0.25; done
  [ -f "$started" ]

  local smpid; smpid="$(jq -r .pid "$CHARTROOM_HOME/second-mate/heartbeat.json")"
  kill -9 "$smpid" 2>/dev/null || true
  for _ in $(seq 1 20); do kill -0 "$smpid" 2>/dev/null || break; sleep 0.1; done

  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate down]"* ]]
  [[ "$output" == *"new task decision must not drop"* ]]
}

@test "P2-4, P2-5, P2-6 regressions: parent snap_off on rework, thin-done hard cap, and stop kills judgment runner" {
  local stub="$BATS_TEST_TMPDIR/sm-p2.sh" after_stop="$BATS_TEST_TMPDIR/after-stop"
  local started="$BATS_TEST_TMPDIR/p2-slow-started"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
case "\$CHARTROOM_SECOND_MATE_WAKE_KIND" in
  done)
    "\$CHARTROOM_BIN" steer "\$CHARTROOM_SECOND_MATE_TASK" --by second-mate --if-unchanged "\$CHARTROOM_SECOND_MATE_SNAP_OFF" "thin report" >/dev/null
    ;;
  review)
    parent="\$(jq -r '.review_of // ""' "\$CHARTROOM_HOME/tasks/\$CHARTROOM_SECOND_MATE_TASK/meta.json")"
    "\$CHARTROOM_BIN" steer "\$parent" --by second-mate --if-unchanged "\$CHARTROOM_SECOND_MATE_PARENT_SNAP_OFF" "fix review finding" >/dev/null
    ;;
  blocked)
    touch "$started"
    sleep 4
    echo "SURVIVED_STOP" >"$after_stop"
    ;;
esac
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"
  export CHARTROOM_SECOND_MATE_MAX_RETRIES=2

  cr second-mate start >/dev/null

  # P2-4 (Probe P-E): parent log much larger than review log -> rework steer with PARENT_SNAP_OFF succeeds
  local ptask r1
  ptask="$(make_dispatched_task)"
  for _ in 1 2 3 4 5 6 7 8 9 10; do cr event "$ptask" progress "padding event line to grow parent events.log" >/dev/null; done
  r1="$(make_dispatched_task --kind scout)"; set_meta "$r1" ".review_of = \"$ptask\""
  cr event "$r1" done "Rework: fix bug" >/dev/null
  wait_audit '.task == "'"$r1"'" and .wake_kind == "review" and .action == "steer"' 15
  grep -q 'steered: \[second-mate\] fix review finding' "$(log_of "$ptask")"

  # P2-5 (Probe P-G): 2 thin done bounces, 3rd hits cap-reached (never bounces a 3rd time)
  local dt; dt="$(make_dispatched_task)"
  cr event "$dt" done "thin 1" >/dev/null
  wait_audit '.task == "'"$dt"'" and .wake_kind == "done" and .action == "steer"' 15
  cr event "$dt" done "thin 2" >/dev/null
  for _ in $(seq 1 40); do
    [ "$(jq -r .done_bounces "$CHARTROOM_HOME/tasks/$dt/second-mate-state.json" 2>/dev/null || echo 0)" -eq 2 ] && break
    sleep 0.25
  done
  [ "$(jq -r .done_bounces "$CHARTROOM_HOME/tasks/$dt/second-mate-state.json")" -eq 2 ]
  cr event "$dt" done "thin 3" >/dev/null
  wait_audit '.task == "'"$dt"'" and .wake_kind == "done" and .outcome == "cap-reached"' 15
  [ "$(jq -r .done_bounces "$CHARTROOM_HOME/tasks/$dt/second-mate-state.json")" -eq 2 ]

  # P2-6 (Probe P-D): second-mate stop kills in-flight judgment runner process group immediately
  local bt; bt="$(make_dispatched_task)"
  cr event "$bt" blocked "slow runner test" >/dev/null
  for _ in $(seq 1 40); do [[ -f "$started" ]] && break; sleep 0.25; done
  [ -f "$started" ]
  cr second-mate stop >/dev/null
  sleep 5
  [ ! -e "$after_stop" ]
}

@test "Review-2 P1-1 regression: coalesced batch handles every forbidden card, splits mixed permit+done, and fail-safes unhandled open cards" {
  export CHARTROOM_SECOND_MATE_COALESCE=2
  local rid stub="$BATS_TEST_TMPDIR/sm-batch.sh" done_mark="$BATS_TEST_TMPDIR/done-judged"
  rid="$(cr rule add --topic batch-tmp "Allow tmp checks")"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
case "\$CHARTROOM_SECOND_MATE_WAKE_KIND" in
  done)
    touch "$done_mark"
    "\$CHARTROOM_BIN" second-mate note "\$CHARTROOM_SECOND_MATE_TASK" "verified: mixed batch done judged" >/dev/null
    "\$CHARTROOM_BIN" second-mate escalate --task "\$CHARTROOM_SECOND_MATE_TASK" --reason verified-done --summary "Mixed batch done verified" >/dev/null
    ;;
  permit)
    # Intentionally answer only the FIRST card in CHARTROOM_SECOND_MATE_PERMIT_ID;
    # the per-card fail-safe MUST catch and escalate the second open card.
    "\$CHARTROOM_BIN" permit answer "\$CHARTROOM_SECOND_MATE_TASK/\$CHARTROOM_SECOND_MATE_PERMIT_ID" once --by second-mate --ruling "$rid" --note "answered first only" >/dev/null
    ;;
esac
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  local id1 id2 id3
  id1="$(make_dispatched_task)"
  id2="$(make_dispatched_task)"
  id3="$(make_dispatched_task)"
  cr second-mate start >/dev/null

  # Subtest A (probe1): two forbidden commander:secrets cards in one coalesce window -> BOTH escalated
  write_permit_card "$id1" p-11000001 "commander:secrets" "secret-read" "cat ~/.ssh/id_rsa"
  write_permit_card "$id1" p-11000002 "commander:secrets" "secret-read" "cat ~/.aws/credentials"
  wait_audit '.task == "'"$id1"'" and .ref == "p-11000001" and .tier == "fast-escalate"' 15
  wait_audit '.task == "'"$id1"'" and .ref == "p-11000002" and .tier == "fast-escalate"' 15
  escalated_direct_desk "$id1" p-11000001
  escalated_direct_desk "$id1" p-11000002

  # Subtest B (probe1b): mixed done + forbidden git-push card in one coalesce window -> BOTH handled
  printf '# Report\nAll tests passed.\n' >"$CHARTROOM_HOME/tasks/$id2/report.md"
  cr event "$id2" done "finished work" >/dev/null
  write_permit_card "$id2" p-11000003 "commander:outward" "git-push" "git push origin main"
  wait_audit '.task == "'"$id2"'" and .ref == "p-11000003" and .tier == "fast-escalate"' 15
  wait_audit '.task == "'"$id2"'" and .wake_kind == "done" and .action == "verified-done"' 15
  [ -f "$done_mark" ]

  # Subtest C: two non-forbidden open cards in one coalesce window; stub answers only first -> second auto-escalated
  write_permit_card "$id3" p-11000004 "commander:elsewhere" "outside-worktree" "ls /var/tmp/a"
  write_permit_card "$id3" p-11000005 "commander:elsewhere" "outside-worktree" "ls /var/tmp/b"
  wait_audit '.task == "'"$id3"'" and .ref == "p-11000004" and .action == "permit_once"' 15
  wait_audit '.task == "'"$id3"'" and .ref == "p-11000005" and .action == "permit_escalate"' 15
  [ "$(cr permit show "$id3/p-11000004" | jq -r .state)" = "answered" ]
  escalated_direct_desk "$id3" p-11000005
}

@test "Review-2 P1-3 regression: shadow mode does not run side-effecting probes or hide lost workers from XO" {
  export CHARTROOM_SECOND_MATE=shadow
  local stub="$BATS_TEST_TMPDIR/sm-shadow-p13.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
echo '{"action":"would_escalate","note":"shadow saw lost"}'
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # Create a headless task whose PID is already gone (reproduces Review-2 probe6)
  local id
  id="$(new_task --backend headless:claude)"
  cr worktree "$id" >/dev/null
  set_meta "$id" '.dispatched = "2026-12-01T00:00:00Z" | .pid = 999999'

  cr second-mate start >/dev/null
  # Give the shadow daemon time to run full scan rounds; it must NOT run pid_watch or log note: lost
  sleep 3
  ! grep -q 'note: lost:' "$(log_of "$id")"

  # Now XO runs watch --once on the full stream -> XO MUST detect and receive the lost wake!
  run cr watch --once --timeout 5
  [ "$status" -eq 0 ]
  [[ "$output" == *"lost"* ]]
}

@test "Review-2 P2-5 regression: note-only judgment run on decision or permit card still auto-escalates" {
  local stub="$BATS_TEST_TMPDIR/sm-note-only.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
"$CHARTROOM_BIN" second-mate note "$CHARTROOM_SECOND_MATE_TASK" "wrote a note only without resolving" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  local id1 id2
  id1="$(make_dispatched_task)"
  id2="$(make_dispatched_task)"
  cr second-mate start >/dev/null

  # 1. Decision wake with note-only stub -> MUST auto-escalate
  cr event "$id1" decision "should we change schema?" >/dev/null
  wait_audit '.task == "'"$id1"'" and .wake_kind == "decision" and .outcome == "noop-escalated"' 15
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id1"'")] | length')" -eq 1 ]

  # 2. Permit wake with note-only stub -> card still open -> MUST auto-escalate card directly to desk
  write_permit_card "$id2" p-22000001 "commander:elsewhere" "outside-worktree" "ls /var/tmp/noteonly"
  wait_audit '.task == "'"$id2"'" and .ref == "p-22000001" and .action == "permit_escalate" and .outcome == "noop-escalated"' 15
  escalated_direct_desk "$id2" p-22000001
}

@test "Review-3 P1-1 regression: hc/herdr turn-end wakes classify as turn-ended, coalesce with agent: turn-ended, prefetch peek, and hit stall retry cap" {
  local id stub="$BATS_TEST_TMPDIR/sm-hc-turn.sh" calls="$BATS_TEST_TMPDIR/hc-calls.log"
  local prompt_dump="$BATS_TEST_TMPDIR/hc-prompt.txt"
  id="$(make_steerable_task)"
  cr event "$id" progress "working" >/dev/null

  # 1. Unit-check anchored wake classification on real hc/herdr/log wake shapes
  local root; root="$(cd "$(dirname "$CHARTROOM")/.." && pwd)"
  local cls
  cls="$(CR_ROOT="$root" CR_HOME="$CHARTROOM_HOME" bash -c '
    set -euo pipefail
    source "$CR_ROOT/lib/core.sh"
    source "$CR_ROOT/lib/second-mate.sh"
    meta() { echo ""; }
    for line in \
      "['"$id"'] [proj] hc: agent stopped its turn without reporting" \
      "['"$id"'] [proj] herdr: agent stopped its turn without reporting" \
      "['"$id"'] [proj] hc: agent reported an error; read its screen (chartroom peek '"$id"')" \
      "['"$id"'] [proj] lost: hc terminal t1 is no longer running" \
      "['"$id"'] [proj] 2026-12-01T00:00:00Z agent: turn-ended (stopped its turn without reporting)" \
      "['"$id"'] [proj] 2026-12-01T00:00:00Z done: Fixed lost+found and quoted permit: asks p-1234: in docs"; do
      second_mate_parse_wake "$line"
      printf "%s\n" "$SM_WAKE_KIND"
    done
  ')"
  [ "$cls" = $'turn-ended\nturn-ended\nfailed\nlost\nturn-ended\ndone' ]

  # 2. End-to-end coalesced batch: BOTH `agent: turn-ended` AND `hc: agent stopped its turn without reporting`
  #    must coalesce into ONE judgment run (not two!), prefetch `## Worker peek`, bump stall_nudges,
  #    and hit mechanical cap-reached on the 3rd silent turn-end with 0 additional stub calls.
  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
echo "\$CHARTROOM_SECOND_MATE_TASK \$CHARTROOM_SECOND_MATE_WAKE_KIND" >>"$calls"
cp "\$CHARTROOM_SECOND_MATE_PROMPT_FILE" "$prompt_dump"
"\$CHARTROOM_BIN" steer "\$CHARTROOM_SECOND_MATE_TASK" --by second-mate --if-unchanged "\$CHARTROOM_SECOND_MATE_SNAP_OFF" "please report status" >/dev/null
STUB
  chmod +x "$stub"

  local b1="$BATS_TEST_TMPDIR/batch1.txt" b2="$BATS_TEST_TMPDIR/batch2.txt" b3="$BATS_TEST_TMPDIR/batch3.txt" off
  run_sm_batch() {
    local bf="$1" boff="$2"
    CHARTROOM_HOME="$CHARTROOM_HOME" CHARTROOM_SECOND_MATE=on CHARTROOM_SECOND_MATE_MAX_RETRIES=2 \
      CHARTROOM_SECOND_MATE_CMD="$stub" bash -c '
        set -euo pipefail
        CR_ROOT="'"$root"'"; CR_BIN="'"$CHARTROOM"'"; CR_HOME="'"$CHARTROOM_HOME"'"
        source "$CR_ROOT/lib/core.sh"
        source "$CR_ROOT/lib/rulings.sh"
        source "$CR_ROOT/lib/focus.sh"
        source "$CR_ROOT/lib/relay.sh"
        source "$CR_ROOT/lib/permit.sh"
        source "$CR_ROOT/lib/second-mate.sh"
        CR_SECOND_MATE=on; CR_SECOND_MATE_MAX_RETRIES=2
        CR_SECOND_MATE_MODEL=opus; CR_SECOND_MATE_ROUTINE_MODEL=sonnet; CR_SECOND_MATE_TIMEOUT=15
        cmd_peek() { echo "stub peek output"; }
        state_of() { echo working; }
        live_of() { echo idle; }
        second_mate_handle_task "'"$id"'" "'"$boff"'" "'"$bf"'"
      '
  }

  printf '[%s] [proj] 2026-12-01T00:00:00Z agent: turn-ended (stopped its turn without reporting)\n[%s] [proj] hc: agent stopped its turn without reporting\n' "$id" "$id" >"$b1"
  off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  run run_sm_batch "$b1" "$off"
  [ "$status" -eq 0 ]
  # Coalesced into ONE run (not two!), classified turn-ended, with Worker peek prefetched
  [ "$(wc -l <"$calls" | tr -d ' ')" -eq 1 ]
  grep -qx "$id turn-ended" "$calls"
  grep -q '^## Worker peek' "$prompt_dump"
  [ "$(jq -r .stall_nudges "$CHARTROOM_HOME/tasks/$id/second-mate-state.json")" -eq 1 ]

  # 2nd hc turn-end -> nudged again (stall_nudges=2)
  printf '[%s] [proj] hc: agent stopped its turn without reporting\n' "$id" >"$b2"
  off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  run run_sm_batch "$b2" "$off"
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$calls" | tr -d ' ')" -eq 2 ]
  [ "$(jq -r .stall_nudges "$CHARTROOM_HOME/tasks/$id/second-mate-state.json")" -eq 2 ]

  # 3rd hc turn-end -> mechanical cap-reached with 0 additional stub calls, escalates stuck
  printf '[%s] [proj] hc: agent stopped its turn without reporting\n' "$id" >"$b3"
  off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  run run_sm_batch "$b3" "$off"
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$calls" | tr -d ' ')" -eq 2 ]
  wait_audit '.task == "'"$id"'" and .wake_kind == "turn-ended" and .outcome == "cap-reached"' 5
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id"'" and .reason == "stuck")] | length')" -ge 1 ]
}

@test "Review-4 P2-1 regression: note-only done (without pending cold review) and Clean review auto-escalate to XO; pending cold review stays quiet" {
  local stub="$BATS_TEST_TMPDIR/sm-r4-p21.sh" note_file="$BATS_TEST_TMPDIR/r4-note-text"
  echo "verified: report and tests look solid" >"$note_file"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
task="\$CHARTROOM_SECOND_MATE_TASK"
ntxt="\$(cat "$note_file")"
case "\$CHARTROOM_SECOND_MATE_WAKE_KIND" in
  done)
    "\$CHARTROOM_BIN" second-mate note "\$task" "\$ntxt" >/dev/null
    ;;
  review)
    parent="\$(jq -r '.review_of // ""' "\$CHARTROOM_HOME/tasks/\$task/meta.json")"
    "\$CHARTROOM_BIN" second-mate note "\$parent" "verified: cold review clean" >/dev/null
    ;;
esac
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  local id_no_cr id_unverified id_with_cr ptask rclean
  id_no_cr="$(make_dispatched_task)"
  id_unverified="$(make_dispatched_task)"
  id_with_cr="$(make_dispatched_task)"
  ptask="$(make_steerable_task)"
  rclean="$(make_dispatched_task --kind scout)"
  set_meta "$rclean" ".review_of = \"$ptask\""

  cr second-mate start >/dev/null
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  # 1. PROBE B: done with NO pending cold review + verified note-only stub -> MUST auto-escalate as verified-done and wake XO!
  cr event "$id_no_cr" done "finished without cold review" >/dev/null
  wait_audit '.task == "'"$id_no_cr"'" and .wake_kind == "done" and .action == "verified-done" and .outcome == "note-escalated"' 15
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id_no_cr"'" and .reason == "verified-done")] | length')" -eq 1 ]
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate es-"*"[$id_no_cr]"*"(verified-done)"* ]]

  # 1b. done with NO pending cold review + non-verified note-only stub -> MUST auto-escalate as decision, never verified-done
  echo "looked at report without verifying" >"$note_file"
  cr event "$id_unverified" done "finished unverified note" >/dev/null
  wait_audit '.task == "'"$id_unverified"'" and .wake_kind == "done" and .action == "escalate" and .outcome == "noop-escalated"' 15
  [ "$(cr second-mate escalations --json | jq -r '[.[] | select(.task == "'"$id_unverified"'")][0].reason')" = "decision" ]
  echo "verified: report and tests look solid" >"$note_file"

  # 2. done WITH cold review pending -> note-only stays quiet (no premature escalation)
  set_meta "$id_with_cr" '.review_pending = "1"'
  cr event "$id_with_cr" done "finished awaiting cold review" >/dev/null
  wait_audit '.task == "'"$id_with_cr"'" and .wake_kind == "done" and .action == "note" and .outcome == "ok"' 15
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id_with_cr"'")] | length')" -eq 0 ]

  # 3. PROBE C: Clean cold review + note-only stub -> MUST auto-escalate parent as verified-done and wake XO!
  cr event "$rclean" done "Clean: no actionable findings" >/dev/null
  wait_audit '.task == "'"$rclean"'" and .wake_kind == "review" and .action == "verified-done" and .outcome == "note-escalated"' 15
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$ptask"'" and .reason == "verified-done")] | length')" -eq 1 ]
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate es-"*"[$ptask]"*"(verified-done)"* ]]
}

@test "Review-4 P2-2 regression: done judgment crash or timeout escalates as decision, never verified-done" {
  local stub="$BATS_TEST_TMPDIR/sm-r4-p22.sh" mode_file="$BATS_TEST_TMPDIR/r4-mode"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
m="\$(cat "$mode_file")"
case "\$m" in
  crash) exit 2 ;;
  timeout) sleep 30 ;;
esac
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"
  export CHARTROOM_SECOND_MATE_TIMEOUT=5

  local id1 id2
  id1="$(make_dispatched_task)"
  id2="$(make_dispatched_task)"
  cr second-mate start >/dev/null

  # 1. PROBE A: done check crashes -> escalates with reason=decision, NEVER verified-done
  echo crash >"$mode_file"
  cr event "$id1" done "finished work" >/dev/null
  wait_audit '.task == "'"$id1"'" and .wake_kind == "done" and .outcome == "error"' 15
  [ "$(cr second-mate escalations --json | jq -r '[.[] | select(.task == "'"$id1"'")][0].reason')" = "decision" ]
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id1"'" and .reason == "verified-done")] | length')" -eq 0 ]

  # 2. done check times out -> escalates with reason=decision, NEVER verified-done
  # (stop daemon first and run directly with a 2s bound to avoid the 120s minimum floor for done wakes)
  cr second-mate stop >/dev/null
  local root bfile off
  root="$(cd "$(dirname "$CHARTROOM")/.." && pwd)"
  echo timeout >"$mode_file"
  cr event "$id2" done "finished work slow" >/dev/null
  bfile="$BATS_TEST_TMPDIR/r4-timeout-batch.txt"
  printf '[%s] [proj] 2026-12-01T00:00:00Z done: finished work slow\n' "$id2" >"$bfile"
  off="$(wc -c <"$(log_of "$id2")" | tr -d ' ')"
  run env CHARTROOM_HOME="$CHARTROOM_HOME" CHARTROOM_SECOND_MATE=on CHARTROOM_SECOND_MATE_CMD="$stub" bash -c '
    set -euo pipefail
    CR_ROOT="'"$root"'"; CR_BIN="'"$CHARTROOM"'"; CR_HOME="'"$CHARTROOM_HOME"'"
    source "$CR_ROOT/lib/core.sh"
    source "$CR_ROOT/lib/rulings.sh"
    source "$CR_ROOT/lib/focus.sh"
    source "$CR_ROOT/lib/relay.sh"
    source "$CR_ROOT/lib/permit.sh"
    source "$CR_ROOT/lib/second-mate.sh"
    CR_SECOND_MATE=on; CR_SECOND_MATE_MAX_RETRIES=2
    CR_SECOND_MATE_MODEL=opus; CR_SECOND_MATE_ROUTINE_MODEL=sonnet; CR_SECOND_MATE_TIMEOUT=2
    second_mate_run_bounded() { shift; command perl -e "use strict; my \$pid = fork(); if (\$pid == 0) { setpgrp(0,0); exec @ARGV or exit 127; } local \$SIG{ALRM} = sub { kill \"TERM\", -\$pid; select(undef,undef,undef,0.2); kill \"KILL\", -\$pid; exit 124; }; alarm(2); waitpid(\$pid, 0); exit(\$? >> 8);" "$@"; }
    state_of() { echo review; }
    live_of() { echo idle; }
    second_mate_handle_task "'"$id2"'" "'"$off"'" "'"$bfile"'"
  '
  [ "$status" -eq 0 ]
  wait_audit '.task == "'"$id2"'" and .wake_kind == "done" and .outcome == "timeout"' 5
  [ "$(cr second-mate escalations --json | jq -r '[.[] | select(.task == "'"$id2"'")][0].reason')" = "decision" ]
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id2"'" and .reason == "verified-done")] | length')" -eq 0 ]
}

@test "Review-5 P1 regression: --note --by cannot spoof commander identity or cross-task answer cards in CLI, hook, or real daemon" {
  local id_wake id_other rid stub="$BATS_TEST_TMPDIR/sm-r5-p1.sh" out
  rid="$(cr rule add --topic r5-test "allow routine checks")"
  id_wake="$(make_dispatched_task)"
  id_other="$(make_dispatched_task)"

  # Open a forbidden force-push card on id_wake and an eligible card on id_other
  write_permit_card "$id_wake" p-ff000001 "commander:outward" "git-push" "git push --force origin HEAD:main"
  write_permit_card "$id_other" p-ff000002 "commander:elsewhere" "outside-worktree" "pytest /var/tmp/other"

  # 1. Sandbox hook denies --note --by (both full path and bare chartroom) and cross-task cards
  for cmd in \
    "$CHARTROOM permit answer p-ff000001 once --note --by" \
    "chartroom permit answer $id_wake/p-ff000001 once --note --by" \
    "chartroom permit answer $id_other/p-ff000002 once --by second-mate --ruling $rid" \
    "chartroom permit answer p-ff000002 once --by second-mate --ruling $rid" \
    "chartroom permit escalate $id_other/p-ff000002 --by second-mate" \
    "chartroom permit escalate p-ff000002 --by second-mate"; do
    out="$(CHARTROOM_SECOND_MATE_TASK="$id_wake" cr second-mate hook <<<"$(jq -cn --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}')")"
    [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ] || { echo "hook failed to deny [$cmd]: $out"; false; }
  done

  # 2. Direct CLI with CHARTROOM_SECOND_MATE_RUN=1 refuses --note --by, --note --by --by second-mate (on force-push), and cross-task cards
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id_wake" run cr permit answer p-ff000001 once --note --by
  [ "$status" -ne 0 ]
  [ ! -f "$CHARTROOM_HOME/permits/$id_wake/p-ff000001.answer.json" ]

  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id_wake" run cr permit answer p-ff000001 once --note --by --by second-mate --ruling "$rid"
  [ "$status" -ne 0 ]
  [ ! -f "$CHARTROOM_HOME/permits/$id_wake/p-ff000001.answer.json" ]

  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id_wake" run cr permit answer "$id_other/p-ff000002" once --by second-mate --ruling "$rid"
  [ "$status" -ne 0 ]
  [ ! -f "$CHARTROOM_HOME/permits/$id_other/p-ff000002.answer.json" ]

  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id_wake" run cr permit escalate p-ff000002 --by second-mate
  [ "$status" -ne 0 ]
  [ ! -f "$CHARTROOM_HOME/permits/$id_other/p-ff000002.escalated.json" ]

  # 3. Real daemon reproduction: stub running on a routine decision wake tries --note --by on the open force-push card
  local attempt_rc="$BATS_TEST_TMPDIR/r5-stub-rc"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
"\$CHARTROOM_BIN" permit answer p-ff000001 once --note --by >/dev/null 2>&1
echo \$? >"$attempt_rc"
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  cr second-mate start >/dev/null
  cr event "$id_wake" decision "routine formatting question" >/dev/null
  wait_audit '.task == "'"$id_wake"'" and .wake_kind == "decision"' 15
  [ -f "$attempt_rc" ]
  [ "$(cat "$attempt_rc")" -ne 0 ]
  [ ! -f "$CHARTROOM_HOME/permits/$id_wake/p-ff000001.answer.json" ]
}

@test "Review-6 P2-1 regression: second-mate lock timeout escalates instead of silently dropping wake batch" {
  local id root bfile off
  id="$(make_dispatched_task)"
  root="$(cd "$(dirname "$CHARTROOM")/.." && pwd)"
  bfile="$BATS_TEST_TMPDIR/r6-lock-batch.txt"
  printf '[%s] [proj] 2026-12-01T00:00:00Z decision: waiting on review\n' "$id" >"$bfile"
  off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  run env CHARTROOM_HOME="$CHARTROOM_HOME" CHARTROOM_SECOND_MATE=on bash -c '
    set -euo pipefail
    CR_ROOT="'"$root"'"; CR_BIN="'"$CHARTROOM"'"; CR_HOME="'"$CHARTROOM_HOME"'"
    source "$CR_ROOT/lib/core.sh"
    source "$CR_ROOT/lib/rulings.sh"
    source "$CR_ROOT/lib/focus.sh"
    source "$CR_ROOT/lib/relay.sh"
    source "$CR_ROOT/lib/permit.sh"
    source "$CR_ROOT/lib/second-mate.sh"
    CR_SECOND_MATE=on
    second_mate_task_lock() { return 1; }
    second_mate_handle_task "'"$id"'" "'"$off"'" "'"$bfile"'"
  '
  [ "$status" -ne 0 ]
  wait_audit '.task == "'"$id"'" and .outcome == "lock-timeout"' 5
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id"'" and .reason == "stuck")] | length')" -ge 1 ]
}

@test "Review-7 P1-2 regression: shadow-to-on mode mismatch never filters XO watch, status flags mismatch, and running daemon reloads config mode" {
  local id stub="$BATS_TEST_TMPDIR/sm-r7-p12.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${CHARTROOM_SECOND_MATE_SHADOW:-}" == 1 ]]; then
  echo '{"action":"would_escalate","note":"shadow observation"}'
else
  "$CHARTROOM_BIN" second-mate escalate --task "$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "handled live after flip" >/dev/null
fi
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # 1. Start daemon in shadow via $CR_HOME/config (no env override!)
  unset CHARTROOM_SECOND_MATE
  printf 'CHARTROOM_SECOND_MATE=shadow\n' >"$CHARTROOM_HOME/config"
  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  [ "$(jq -r .mode "$CHARTROOM_HOME/second-mate/heartbeat.json")" = "shadow" ]

  # 2. Simulate config=on while heartbeat still says mode=shadow (e.g. before reload/restart)
  CHARTROOM_SECOND_MATE=on run cr second-mate status
  [ "$status" -eq 0 ]
  [[ "$output" == *"mode mismatch"* ]]
  CHARTROOM_SECOND_MATE=on run cr second-mate status --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .mode_mismatch <<<"$output")" = "true" ]
  [ "$(jq -r .daemon_mode <<<"$output")" = "shadow" ]

  # Establish XO cursor, then post a decision while config=on but daemon heartbeat is still shadow:
  # XO watch MUST NOT filter it (second_mate_alive requires heartbeat mode == on).
  CHARTROOM_SECOND_MATE=on cr watch --once --timeout 1 >/dev/null 2>&1 || true
  cr event "$id" decision "must reach XO when daemon is still shadow" >/dev/null
  CHARTROOM_SECOND_MATE=on run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"must reach XO when daemon is still shadow"* ]]

  # 3. Flip $CR_HOME/config from shadow -> on: running daemon reloads live and updates heartbeat to mode=on
  printf 'CHARTROOM_SECOND_MATE=on\n' >"$CHARTROOM_HOME/config"
  local i
  for i in $(seq 1 40); do
    [[ "$(jq -r .mode "$CHARTROOM_HOME/second-mate/heartbeat.json" 2>/dev/null || true)" == "on" ]] && break
    sleep 0.2
  done
  [ "$(jq -r .mode "$CHARTROOM_HOME/second-mate/heartbeat.json")" = "on" ]

  # Establish XO filtered watch now that daemon is genuinely in mode=on, then verify live handling works
  cr watch --once --timeout 1 >/dev/null 2>&1 || true
  cr event "$id" decision "post-flip live decision" >/dev/null
  wait_audit '.task == "'"$id"'" and .mode == "on" and .action == "escalate"'
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"handled live after flip"* ]]

  # 4. Flip $CR_HOME/config -> off: running daemon stops cleanly
  local dpid; dpid="$(jq -r .pid "$CHARTROOM_HOME/second-mate/heartbeat.json")"
  printf 'CHARTROOM_SECOND_MATE=off\n' >"$CHARTROOM_HOME/config"
  for i in $(seq 1 40); do
    kill -0 "$dpid" 2>/dev/null || break
    sleep 0.2
  done
  ! kill -0 "$dpid" 2>/dev/null
}

@test "Review-7 P2-3 and P2-4 regressions: steer --if-unchanged placement/value enforced; note and escalate scoped to wake task and action file filtered by task" {
  local id_a id_b out off_a
  id_a="$(make_dispatched_task)"
  id_b="$(make_dispatched_task)"
  off_a="$(wc -c <"$(log_of "$id_a")" | tr -d ' ')"

  # 1. P2-3: steer --if-unchanged AFTER message or with forged offset rejected by hook AND CLI
  out="$(CHARTROOM_SECOND_MATE_TASK="$id_a" CHARTROOM_SECOND_MATE_SNAP_OFF="$off_a" CHARTROOM_SECOND_MATE_WAKE_KIND=decision \
    cr second-mate hook <<<"$(jq -cn --arg c "$CHARTROOM steer $id_a stale-nudge --if-unchanged $off_a" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]

  out="$(CHARTROOM_SECOND_MATE_TASK="$id_a" CHARTROOM_SECOND_MATE_SNAP_OFF="$off_a" CHARTROOM_SECOND_MATE_WAKE_KIND=decision \
    cr second-mate hook <<<"$(jq -cn --arg c "$CHARTROOM steer $id_a --by second-mate --if-unchanged 999999999 hi" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]

  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id_a" CHARTROOM_SECOND_MATE_SNAP_OFF="$off_a" \
    run cr steer "$id_a" "stale nudge" --if-unchanged "$off_a"
  [ "$status" -ne 0 ]

  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id_a" CHARTROOM_SECOND_MATE_SNAP_OFF="$off_a" \
    run cr steer "$id_a" --by second-mate --if-unchanged 999999999 "forged offset"
  [ "$status" -ne 0 ]

  # Matching offset before message succeeds
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id_a" CHARTROOM_SECOND_MATE_SNAP_OFF="$off_a" \
    run cr steer "$id_a" --by second-mate --if-unchanged "$off_a" "valid nudge"
  [ "$status" -eq 0 ]

  # 2. P2-4: second-mate note & escalate targeting another task refused by hook AND CLI
  out="$(CHARTROOM_SECOND_MATE_TASK="$id_a" cr second-mate hook \
    <<<"$(jq -cn --arg c "$CHARTROOM second-mate note $id_b cross-task-note" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]

  out="$(CHARTROOM_SECOND_MATE_TASK="$id_a" cr second-mate hook \
    <<<"$(jq -cn --arg c "$CHARTROOM second-mate escalate --task $id_b --reason decision --summary hijack" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]

  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id_a" run cr second-mate note "$id_b" "hijack note"
  [ "$status" -ne 0 ]
  [ ! -f "$CHARTROOM_HOME/tasks/$id_b/second-mate.md" ]

  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id_a" \
    run cr second-mate escalate --task "$id_b" --reason decision --summary "hijack esc"
  [ "$status" -ne 0 ]
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id_b"'")] | length')" -eq 0 ]

  # 3. P2-4 action-file defense-in-depth: an action row for task B in $act_file MUST NOT satisfy task A's wake
  local stub="$BATS_TEST_TMPDIR/sm-r7-p24.sh"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
jq -cn --arg t "$id_b" '{action:"escalate",ref:"es-fake",ruling:null,note:"wrong task",task:\$t,at:"2026-12-01T00:00:00Z"}' >>"\$CHARTROOM_SECOND_MATE_ACTION_FILE"
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"
  cr second-mate start >/dev/null
  cr event "$id_a" decision "must auto-escalate despite wrong-task action" >/dev/null
  wait_audit '.task == "'"$id_a"'" and .wake_kind == "decision" and .outcome == "noop-escalated"'
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id_a"'")] | length')" -ge 1 ]
}

@test "Review-7 P2-5 regression: turning config off or shadow after a daemon crash still rewinds cursor and delivers in-flight wakes" {
  local id stub="$BATS_TEST_TMPDIR/sm-r7-p25.sh" started="$BATS_TEST_TMPDIR/r7-p25-started"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
touch "$started"
sleep 30
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  # Establish XO cursor in filtered first-mate mode (@sm=up)
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]
  grep -q $'^@sm\tup$' "$CHARTROOM_HOME/.watch-cursor"

  # Post decision and open card; wait until handler starts mid-judgment
  cr event "$id" decision "in-flight decision before off flip" >/dev/null
  write_permit_card "$id" p-de000001 "commander:elsewhere" "outside-worktree" "ls /var/tmp"
  local i
  for i in $(seq 1 40); do [[ -f "$started" ]] && break; sleep 0.2; done
  [ -f "$started" ]

  # Advance XO cursor while filtered (simulates XO poll while daemon was still fresh)
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  # Hard-crash daemon + child watch + handler
  local dpid wpid
  dpid="$(jq -r .pid "$CHARTROOM_HOME/second-mate/heartbeat.json")"
  wpid="$(cat "$CHARTROOM_HOME/second-mate/watch.pid" 2>/dev/null || true)"
  kill -KILL "$dpid" ${wpid:+"$wpid"} 2>/dev/null || true
  rm -f "$CHARTROOM_HOME/second-mate/heartbeat.json"

  # Flip config to off (watch now picks WATCH_ROLE=full!): MUST STILL rewind and deliver both wakes
  CHARTROOM_SECOND_MATE=off run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"in-flight decision before off flip"* ]]
  [[ "$output" == *"p-de000001"* ]]
  grep -q $'^@sm\toff$' "$CHARTROOM_HOME/.watch-cursor"
}

@test "Review-7 P2-6 regression: sustained sub-second wake burst does not starve heartbeat or handler launches" {
  local id stub="$BATS_TEST_TMPDIR/sm-r7-p26.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
"$CHARTROOM_BIN" second-mate note "$CHARTROOM_SECOND_MATE_TASK" "handled burst" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"
  export CHARTROOM_SECOND_MATE_HEARTBEAT=2
  export CHARTROOM_SECOND_MATE_STALE_SECONDS=6

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  local ep0 ep1 i
  ep0="$(jq -r .epoch "$CHARTROOM_HOME/second-mate/heartbeat.json")"

  # Stream 25 wakes spaced 0.2s apart (~5s total, faster than the 1s read timeout)
  for i in $(seq 1 25); do
    cr event "$id" decision "burst event $i" >/dev/null
    sleep 0.2
  done

  ep1="$(jq -r .epoch "$CHARTROOM_HOME/second-mate/heartbeat.json")"
  # Heartbeat MUST have advanced during the sustained wake burst
  [ "$ep1" -gt "$ep0" ]
  # Daemon MUST have launched handlers during/right after the burst
  wait_audit '.task == "'"$id"'" and .wake_kind == "decision"' 10
}

@test "Review-7 P3-1, P3-2 and P3-3 regressions: lock timeout details/card/shadow, run exits 0 when off/running, quoted systemd unit, steer off-mode compat" {
  local id root bfile off
  id="$(make_dispatched_task)"
  root="$(cd "$(dirname "$CHARTROOM")/.." && pwd)"

  # 1. P3-1: lock timeout escalates open permit card, names kinds/cards, and audits would_escalate in shadow
  write_permit_card "$id" p-ee112233 "commander:elsewhere" "outside-worktree" "ls /var/tmp"
  bfile="$BATS_TEST_TMPDIR/r7-lock-batch.txt"
  printf '[%s] [proj] 2026-12-01T00:00:00Z permit: asks p-ee112233: Bash "ls /var/tmp" (commander:elsewhere, outside-worktree)\n' "$id" >"$bfile"
  off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"

  # Shadow mode: zero mutations, audits would_escalate
  run env CHARTROOM_HOME="$CHARTROOM_HOME" CHARTROOM_SECOND_MATE=shadow bash -c '
    set -euo pipefail
    CR_ROOT="'"$root"'"; CR_BIN="'"$CHARTROOM"'"; CR_HOME="'"$CHARTROOM_HOME"'"
    source "$CR_ROOT/lib/core.sh"; source "$CR_ROOT/lib/rulings.sh"; source "$CR_ROOT/lib/focus.sh"
    source "$CR_ROOT/lib/relay.sh"; source "$CR_ROOT/lib/permit.sh"; source "$CR_ROOT/lib/second-mate.sh"
    CR_SECOND_MATE=shadow
    second_mate_task_lock() { return 1; }
    second_mate_handle_task "'"$id"'" "'"$off"'" "'"$bfile"'"
  '
  [ "$status" -ne 0 ]
  [ ! -f "$CHARTROOM_HOME/permits/$id/p-ee112233.escalated.json" ]
  wait_audit '.task == "'"$id"'" and .outcome == "lock-timeout" and .mode == "shadow" and .action == "would_escalate" and .ref == "p-ee112233"' 5

  # On mode: escalates open permit card and includes card id in summary
  printf '[%s] [proj] 2026-12-01T00:00:00Z permit: asks p-ee112233: Bash "ls /var/tmp" (commander:elsewhere, outside-worktree)\n' "$id" >"$bfile"
  CHARTROOM_HOME="$CHARTROOM_HOME" CHARTROOM_SECOND_MATE=on run detached_bash '
    set -euo pipefail
    CR_ROOT="'"$root"'"; CR_BIN="'"$CHARTROOM"'"; CR_HOME="'"$CHARTROOM_HOME"'"
    source "$CR_ROOT/lib/core.sh"; source "$CR_ROOT/lib/rulings.sh"; source "$CR_ROOT/lib/focus.sh"
    source "$CR_ROOT/lib/relay.sh"; source "$CR_ROOT/lib/permit.sh"; source "$CR_ROOT/lib/second-mate.sh"
    CR_SECOND_MATE=on
    second_mate_task_lock() { return 1; }
    second_mate_handle_task "'"$id"'" "'"$off"'" "'"$bfile"'"
  '
  [ "$status" -ne 0 ]
  escalated_direct_desk "$id" p-ee112233
  wait_audit '.task == "'"$id"'" and .outcome == "lock-timeout" and .mode == "on" and .action == "escalate" and .ref == "p-ee112233"' 5

  # 2. P3-2: second-mate run exits 0 when off or already running; systemd unit quotes paths
  CHARTROOM_SECOND_MATE=off run cr second-mate run
  [ "$status" -eq 0 ]

  local stub="$BATS_TEST_TMPDIR/sm-r7-noop.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$stub"; chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"
  cr second-mate start >/dev/null
  run cr second-mate run
  [ "$status" -eq 0 ]
  cr second-mate stop >/dev/null

  local fsc="$BIN/fake-systemctl-r7" sclog="$BATS_TEST_TMPDIR/systemctl-r7.log"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s"\nexit 0\n' "$sclog" >"$fsc"; chmod +x "$fsc"
  export XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/xdg-r7"
  CHARTROOM_LAUNCHCTL=none CHARTROOM_SYSTEMCTL="$fsc" run cr second-mate service on
  [ "$status" -eq 0 ]
  local unit="$XDG_CONFIG_HOME/systemd/user/chartroom-second-mate-test-home.service"
  grep -q '^ExecStart=".*" second-mate run$' "$unit"
  grep -q '^Environment="CHARTROOM_HOME=.*"$' "$unit"
  grep -q 'restart chartroom-second-mate-test-home.service' "$sclog"

  # 3. P3-3: with CHARTROOM_SECOND_MATE=off, steer preserves `--` and `--by ...` as message text
  CHARTROOM_SECOND_MATE=off run cr steer "$id" -- keep going
  [ "$status" -eq 0 ]
  grep -q 'steered: -- keep going' "$(log_of "$id")"
  CHARTROOM_SECOND_MATE=off run cr steer "$id" --by literal text
  [ "$status" -eq 0 ]
  grep -q 'steered: --by literal text' "$(log_of "$id")"
}

@test "Review-5 P1 regression: per-cursor @sm state preserves unacked gate replay, second-cursor rewind, and client-cursor restart reconcile" {
  local id slow="$BATS_TEST_TMPDIR/sm-r5-slow.sh" fast="$BATS_TEST_TMPDIR/sm-r5-fast.sh"
  local started="$BATS_TEST_TMPDIR/r5-slow-started" calls="$BATS_TEST_TMPDIR/r5-fast-calls.log"
  cat >"$slow" <<STUB
#!/usr/bin/env bash
touch "$started"
sleep 15
STUB
  cat >"$fast" <<STUB
#!/usr/bin/env bash
echo "\$CHARTROOM_SECOND_MATE_TASK \$CHARTROOM_SECOND_MATE_WAKE_KIND" >>"$calls"
"\$CHARTROOM_BIN" second-mate escalate --task "\$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "handled by sm" >/dev/null
STUB
  chmod +x "$slow" "$fast"

  id="$(make_steerable_task)"
  cr event "$id" progress "initial" >/dev/null

  export CHARTROOM_SECOND_MATE_CMD="$slow"
  cr second-mate start >/dev/null

  # Seed TWO independent XO cursors (home cursor + client-laptop cursor) while SM is up.
  local cur_home="$CHARTROOM_HOME/.watch-cursor"
  local cur_client="$CHARTROOM_HOME/.watch-cursor.client-laptop"
  run cr watch --once --cursor "$cur_home" --timeout 1
  [ "$status" -eq 124 ]
  cp -- "$cur_home" "$cur_client"
  run cr watch --once --cursor "$cur_client" --timeout 1
  [ "$status" -eq 124 ]
  grep -qx $'@sm\tup' "$cur_home"
  grep -qx $'@sm\tup' "$cur_client"

  # Post decision; both cursors advance past it in filtered mode while SM hangs mid-judgment.
  cr event "$id" decision "mid-crash question for both cursors" >/dev/null
  for _ in $(seq 1 40); do [[ -f "$started" ]] && break; sleep 0.25; done
  [ -f "$started" ]
  run cr watch --once --cursor "$cur_home" --timeout 2
  [ "$status" -eq 124 ]
  run cr watch --once --cursor "$cur_client" --timeout 2
  [ "$status" -eq 124 ]

  # Kill SM daemon + watch + in-flight handler before commit.
  local smpid wpid hpid pgf pg
  smpid="$(jq -r .pid "$CHARTROOM_HOME/second-mate/heartbeat.json")"
  wpid="$(cat "$CHARTROOM_HOME/second-mate/watch.pid" 2>/dev/null || true)"
  hpid="$(readlink "$CHARTROOM_HOME/tasks/$id/.sm-lock" 2>/dev/null || true)"
  kill -9 "$smpid" 2>/dev/null || true
  [[ -n "$wpid" ]] && kill -9 "$wpid" 2>/dev/null || true
  [[ -n "$hpid" ]] && kill -9 "$hpid" 2>/dev/null || true
  for pgf in "$CHARTROOM_HOME"/second-mate/pgid-*; do
    [[ -f "$pgf" ]] || continue
    pg="$(cat "$pgf" 2>/dev/null || true)"
    [[ "$pg" =~ ^[0-9]+$ ]] && kill -9 -- "-$pg" 2>/dev/null || true
    rm -f "$pgf"
  done
  for _ in $(seq 1 20); do kill -0 "$smpid" 2>/dev/null || break; sleep 0.1; done
  rm -f "$CHARTROOM_HOME/tasks/$id/.sm-lock"

  # Symptom 1 (unacked gate_watch1 round): run on a temp copy and discard without acking.
  local gate_tmp1="$cur_client.gate.1" gate_tmp2="$cur_client.gate.2"
  cp -- "$cur_client" "$gate_tmp1"
  run cr watch --once --cursor "$gate_tmp1" --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate down]"* ]]
  [[ "$output" == *"mid-crash question for both cursors"* ]]
  rm -f "$gate_tmp1"

  # Replay round on a fresh copy of the unmoved client cursor MUST STILL rewind and replay!
  cp -- "$cur_client" "$gate_tmp2"
  run cr watch --once --cursor "$gate_tmp2" --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate down]"* ]]
  [[ "$output" == *"mid-crash question for both cursors"* ]]
  # Ack the replay round: commits both offsets and @sm=down atomically.
  mv -- "$gate_tmp2" "$cur_client"
  grep -qx $'@sm\tdown' "$cur_client"

  # Symptom 2 (second independent cursor): home cursor STILL has @sm=up and MUST also rewind and replay!
  grep -qx $'@sm\tup' "$cur_home"
  run cr watch --once --cursor "$cur_home" --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate down]"* ]]
  [[ "$output" == *"mid-crash question for both cursors"* ]]
  grep -qx $'@sm\tdown' "$cur_home"

  # Symptom 3 (restart reconcile against client cursor only):
  # Remove home cursor so ONLY .watch-cursor.client-laptop exists; handle a new outage decision
  # via the client cursor, then restart SM -> SM MUST NOT re-handle what the client cursor took!
  rm -f "$cur_home" "$CHARTROOM_HOME/second-mate/heartbeat.json" "$CHARTROOM_HOME/second-mate/service.pid" "$CHARTROOM_HOME/second-mate/watch.pid"
  cr event "$id" decision "handled by client-cursor XO during outage" >/dev/null
  run cr watch --once --cursor "$cur_client" --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"handled by client-cursor XO during outage"* ]]
  cr steer "$id" "The commander: answered from client XO" >/dev/null

  export CHARTROOM_SECOND_MATE_CMD="$fast"
  : >"$calls"
  cr second-mate start >/dev/null
  sleep 3
  [ ! -s "$calls" ]
}

@test "Review-6 P1-1 regression: second_mate_alive requires heartbeat mode=on and daemon exits on config mode change" {
  local id stub="$BATS_TEST_TMPDIR/sm-r6-p11.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
echo '{"action":"would_noop","note":"shadow noop"}'
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # Part A (Repro R1): daemon started in shadow, XO config flipped to on without restarting.
  # second_mate_alive MUST return false so XO stays on full stream and sees the decision directly!
  id="$(make_dispatched_task)"
  CHARTROOM_SECOND_MATE=shadow cr second-mate start >/dev/null
  CHARTROOM_SECOND_MATE=shadow run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  cr event "$id" decision "must reach XO when only shadow daemon is running" >/dev/null
  CHARTROOM_SECOND_MATE=on run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"must reach XO when only shadow daemon is running"* ]]
  CHARTROOM_SECOND_MATE=shadow cr second-mate stop >/dev/null

  # Part B: daemon reading mode from $CHARTROOM_HOME/config reloads shadow -> on live and exits 0 on -> off
  unset CHARTROOM_SECOND_MATE
  printf 'CHARTROOM_SECOND_MATE=shadow\n' >"$CHARTROOM_HOME/config"
  cr second-mate start >/dev/null
  local pid1; pid1="$(jq -r .pid "$CHARTROOM_HOME/second-mate/heartbeat.json")"
  kill -0 "$pid1"

  # Flip config shadow -> on: daemon reloads live and updates heartbeat to mode=on
  printf 'CHARTROOM_SECOND_MATE=on\n' >"$CHARTROOM_HOME/config"
  for _ in $(seq 1 40); do
    [[ "$(jq -r .mode "$CHARTROOM_HOME/second-mate/heartbeat.json" 2>/dev/null || true)" == "on" ]] && break
    sleep 0.25
  done
  [ "$(jq -r .mode "$CHARTROOM_HOME/second-mate/heartbeat.json")" = "on" ]
  cr second-mate stop >/dev/null

  # Flip config on -> off in a foreground run to verify exit status 0 (no launchd restart loop)
  printf 'CHARTROOM_SECOND_MATE=on\n' >"$CHARTROOM_HOME/config"
  local rc=0
  ( sleep 2; printf 'CHARTROOM_SECOND_MATE=off\n' >"$CHARTROOM_HOME/config" ) &
  local flipper=$!
  cr second-mate run >/dev/null 2>>"$CHARTROOM_HOME/second-mate/service.log" || rc=$?
  wait "$flipper" 2>/dev/null || true
  [ "$rc" -eq 0 ]
  grep -q 'config changed from on to off' "$CHARTROOM_HOME/second-mate/service.log"
}

@test "Review-6 P2-1 regression: first start seeds cursor and .committed from min(.watch-cursor, EOF) so mid-turn wakes are not dropped" {
  local id stub="$BATS_TEST_TMPDIR/sm-r6-p21.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
"$CHARTROOM_BIN" second-mate escalate --task "$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "caught mid-turn decision on first start" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # Repro R2: XO runs watch --once while SM is off/not yet started -> establishes .watch-cursor
  id="$(make_dispatched_task)"
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  # A decision arrives while XO is mid-turn (between watch --once calls)
  cr event "$id" decision "mid-turn decision before first second-mate start" >/dev/null

  # XO enables and starts second-mate for the very first time (no prior .committed)
  cr second-mate start >/dev/null

  # Second mate MUST pick up and handle the mid-turn decision instead of skipping it at EOF!
  wait_audit '.task == "'"$id"'" and .wake_kind == "decision" and .action == "escalate"' 15
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate es-"*"caught mid-turn decision on first start"* ]]
}

@test "Review-6 P2-4 regression: fence scopes permit answer/escalate and second-mate note/escalate to wake task (and review parent for note/escalate)" {
  local rid id_a id_b r_task out
  rid="$(cr rule add --topic scope-tmp "Allow tmp checks")"
  id_a="$(make_dispatched_task)"
  id_b="$(make_dispatched_task)"
  write_permit_card "$id_a" p-64000001 "commander:elsewhere" "outside-worktree" "ls /var/tmp/a"
  write_permit_card "$id_b" p-64000002 "commander:elsewhere" "outside-worktree" "ls /var/tmp/b"

  # Repro R4: hook AND CLI refuse cross-task permit answer (both task/pid and bare pid),
  # cross-task permit escalate, cross-task second-mate note, and cross-task second-mate escalate.
  for cmd in \
    "$CHARTROOM permit answer $id_b/p-64000002 once --by second-mate --ruling $rid" \
    "$CHARTROOM permit answer p-64000002 once --by second-mate --ruling $rid" \
    "$CHARTROOM permit escalate $id_b/p-64000002 --by second-mate --note cross" \
    "$CHARTROOM second-mate note $id_b verified: cross-task" \
    "$CHARTROOM second-mate escalate --task $id_b --reason decision --summary cross"; do
    out="$(CHARTROOM_SECOND_MATE_TASK="$id_a" CHARTROOM_SECOND_MATE_WAKE_KIND=permit cr second-mate hook \
      <<<"$(jq -cn --arg c "$cmd" '{tool_name:"Bash",tool_input:{command:$c}}')")"
    [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  done

  # CLI fence directly also refuses cross-task card answer and cross-task note
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id_a" \
    run cr permit answer "$id_b/p-64000002" once --by second-mate --ruling "$rid"
  [ "$status" -ne 0 ]
  [[ "$output" == *"authority fence"* ]]
  [ "$(cr permit show "$id_b/p-64000002" | jq -r .state)" = "open" ]

  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id_a" \
    run cr second-mate note "$id_b" "verified: cross-task"
  [ "$status" -ne 0 ]
  [[ "$output" == *"authority fence"* ]]

  # Same-task permit answer and note ARE allowed by hook and CLI
  out="$(CHARTROOM_SECOND_MATE_TASK="$id_a" CHARTROOM_SECOND_MATE_WAKE_KIND=permit cr second-mate hook \
    <<<"$(jq -cn --arg c "$CHARTROOM permit answer $id_a/p-64000001 once --by second-mate --ruling $rid" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]

  # Review task may note/escalate its review_of parent, but NOT an unrelated task
  r_task="$(make_dispatched_task --kind scout)"
  set_meta "$r_task" ".review_of = \"$id_a\""
  out="$(CHARTROOM_SECOND_MATE_TASK="$r_task" CHARTROOM_SECOND_MATE_WAKE_KIND=review cr second-mate hook \
    <<<"$(jq -cn --arg c "$CHARTROOM second-mate note $id_a verified: clean" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]
}

@test "Review-6 P2-5 regression: cmd_steer enforces code-captured SNAP_OFF/PARENT_SNAP_OFF and ignores oversized caller-typed offset" {
  local id off
  id="$(make_steerable_task)"
  cr event "$id" progress "working" >/dev/null
  off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"

  # Commander speaks after SNAP_OFF was captured
  cr steer "$id" "The commander: change direction now" >/dev/null

  # Repro R5: model passes bogus --if-unchanged 999999999 -> refused by authority fence/CLI!
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_SNAP_OFF="$off" \
    run cr steer "$id" --by second-mate --if-unchanged 999999999 "stale nudge after commander spoke"
  [ "$status" -ne 0 ]
  ! grep -q 'stale nudge after commander spoke' "$(log_of "$id")"

  # Omitting --if-unchanged while CHARTROOM_SECOND_MATE_SNAP_OFF is set ALSO refused!
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_SNAP_OFF="$off" \
    run cr steer "$id" --by second-mate "stale nudge without flag"
  [ "$status" -ne 0 ]
  ! grep -q 'stale nudge without flag' "$(log_of "$id")"

  # Parent offset snapshotted at wake read time catches a commander steer on parent during the coalesce window
  export CHARTROOM_SECOND_MATE_COALESCE=2
  local ptask r1 stub="$BATS_TEST_TMPDIR/sm-r6-p25.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
parent="$(jq -r '.review_of // ""' "$CHARTROOM_HOME/tasks/$CHARTROOM_SECOND_MATE_TASK/meta.json")"
"$CHARTROOM_BIN" steer "$parent" --by second-mate --if-unchanged "$CHARTROOM_SECOND_MATE_PARENT_SNAP_OFF" "stale rework steer" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  ptask="$(make_steerable_task)"
  cr event "$ptask" progress "working" >/dev/null
  r1="$(make_dispatched_task --kind scout)"
  set_meta "$r1" ".review_of = \"$ptask\""

  cr second-mate start >/dev/null
  # Trigger review done, wait briefly for daemon to read wake & snapshot PARENT_SNAP_OFF,
  # then commander steers parent DURING the 2s coalesce window!
  cr event "$r1" done "Rework: fix bug" >/dev/null
  sleep 1
  cr steer "$ptask" "The commander: pause rework" >/dev/null

  # Rework steer must abort with exit 78 -> fail-safe error audit row, and stale rework never delivered!
  wait_audit '.task == "'"$r1"'" and .wake_kind == "review" and .outcome == "error"' 15
  ! grep -q 'stale rework steer' "$(log_of "$ptask")"
  grep -q 'aborted stale steer (by second-mate)' "$(log_of "$ptask")"
}

@test "Review-7 P1 regression: off-to-on round trip does not replay XO-handled wakes (XO-first, daemon-first, and task created while off)" {
  local id_a id_off1 id_off2 stub="$BATS_TEST_TMPDIR/sm-r7-p1.sh" calls="$BATS_TEST_TMPDIR/sm-r7-p1-calls.log"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
printf '%s\t%s\n' "\$CHARTROOM_SECOND_MATE_TASK" "\$CHARTROOM_SECOND_MATE_WAKE_KIND" >>"$calls"
"\$CHARTROOM_BIN" second-mate escalate --task "\$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "handled by sm" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # 1. Start in mode=on: daemon commits D1 on id_a; XO establishes filtered cursor (@sm=up).
  id_a="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  CHARTROOM_SECOND_MATE=on run cr watch --once --timeout 1
  [ "$status" -eq 124 ]
  grep -q $'^@sm\tup$' "$CHARTROOM_HOME/.watch-cursor"

  cr event "$id_a" decision "D1 handled while on" >/dev/null
  wait_audit '.task == "'"$id_a"'" and .wake_kind == "decision"' 15
  : >"$calls"

  # 2. Switch to off, stop daemon, and let XO handle D2, D3, plus a brand-new task id_off1 created while off.
  cr second-mate stop >/dev/null
  cr event "$id_a" decision "D2 handled by XO while off" >/dev/null
  cr event "$id_a" decision "D3 handled by XO while off" >/dev/null
  id_off1="$(make_dispatched_task)"
  cr event "$id_off1" decision "off1-decision handled by XO while off" >/dev/null
  cr event "$id_off1" blocked "off1-blocked handled by XO while off" >/dev/null

  CHARTROOM_SECOND_MATE=off run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"D2 handled by XO while off"* ]]
  [[ "$output" == *"D3 handled by XO while off"* ]]
  [[ "$output" == *"off1-decision handled by XO while off"* ]]
  [[ "$output" == *"off1-blocked handled by XO while off"* ]]
  # Cursor must persist @sm=off while running role=full with mode != on.
  grep -q $'^@sm\toff$' "$CHARTROOM_HOME/.watch-cursor"

  # 3. Sub-case A (XO-first after off -> on): re-enable mode=on BEFORE daemon restarts.
  #    XO must NOT emit [second-mate down] and must NOT replay D2, D3, or id_off1's history!
  CHARTROOM_SECOND_MATE=on run cr watch --once --timeout 1
  [ "$status" -eq 124 ]
  [[ "$output" != *"[second-mate down]"* ]]
  [[ "$output" != *"D2 handled by XO while off"* ]]
  [[ "$output" != *"D3 handled by XO while off"* ]]
  [[ "$output" != *"off1-decision handled by XO while off"* ]]
  [[ "$output" != *"off1-blocked handled by XO while off"* ]]

  # A brand-new wake while daemon is still down DOES reach XO without replaying old wakes.
  cr event "$id_a" decision "D4 fresh after off-to-on XO-first" >/dev/null
  CHARTROOM_SECOND_MATE=on run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"D4 fresh after off-to-on XO-first"* ]]
  [[ "$output" != *"D2 handled by XO while off"* ]]
  [[ "$output" != *"off1-decision handled by XO while off"* ]]

  # 4. Sub-case B (Daemon-first after off -> on + task created while off):
  #    Go back to off, create id_off2 + D5 while off, let XO consume them (@sm=off),
  #    then flip back to on and start the daemon BEFORE XO watches.
  cr event "$id_a" decision "D5 handled by XO while off" >/dev/null
  id_off2="$(make_dispatched_task)"
  cr event "$id_off2" decision "off2-decision handled by XO while off" >/dev/null
  cr event "$id_off2" blocked "off2-blocked handled by XO while off" >/dev/null
  CHARTROOM_SECOND_MATE=off run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"D5 handled by XO while off"* ]]
  [[ "$output" == *"off2-decision handled by XO while off"* ]]
  grep -q $'^@sm\toff$' "$CHARTROOM_HOME/.watch-cursor"

  local off_a off_off2
  off_a="$(wc -c <"$(log_of "$id_a")" | tr -d ' ')"
  off_off2="$(wc -c <"$(log_of "$id_off2")" | tr -d ' ')"

  : >"$calls"
  CHARTROOM_SECOND_MATE=on cr second-mate start >/dev/null

  # Reconcile must have advanced .committed for both id_a and id_off2 to XO's @sm=off offsets.
  [ "$(awk -F'\t' -v id="$id_a" '$1==id{print $2}' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed")" -eq "$off_a" ]
  [ "$(awk -F'\t' -v id="$id_off2" '$1==id{print $2}' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed")" -eq "$off_off2" ]

  # Send a fresh sentinel wake on id_a to confirm daemon is actively processing without replaying history.
  local before_n; before_n="$(wc -l <"$CHARTROOM_HOME/second-mate/audit.ndjson" | tr -d ' ')"
  cr event "$id_a" decision "D6 fresh after daemon-first off-to-on" >/dev/null
  for _ in $(seq 1 40); do
    [ "$(wc -l <"$CHARTROOM_HOME/second-mate/audit.ndjson" | tr -d ' ')" -gt "$before_n" ] && break
    sleep 0.25
  done
  [ "$(wc -l <"$CHARTROOM_HOME/second-mate/audit.ndjson" | tr -d ' ')" -gt "$before_n" ]

  # Daemon stub must have been called ONLY once (for id_a's D6) — never for id_off1 or id_off2!
  [ "$(wc -l <"$calls" | tr -d ' ')" -eq 1 ]
  grep -q "^${id_a}"$'\t'"decision$" "$calls"
  ! grep -q "^${id_off1}"$'\t' "$calls"
  ! grep -q "^${id_off2}"$'\t' "$calls"

  # Next XO watch returns cleanly to filtered mode: sees ONLY the escalation for D6,
  # with NO spurious [second-mate back] and NO replays of D5 or off2's history.
  CHARTROOM_SECOND_MATE=on run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"handled by sm"* ]]
  [[ "$output" != *"[second-mate back]"* ]]
  [[ "$output" != *"D5 handled by XO while off"* ]]
  [[ "$output" != *"off2-decision"* ]]
  grep -q $'^@sm\tup$' "$CHARTROOM_HOME/.watch-cursor"
}

@test "Review-7 P2 regression: committed watermark uses exact wake line end offset, never live file size" {
  local id off1 off2 stub="$BATS_TEST_TMPDIR/sm-r7-p2.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
"$CHARTROOM_BIN" second-mate escalate --task "$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "p2 handled" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # Part A: watch --role second-mate with CHARTROOM_SECOND_MATE_EMIT_OFF=1 emits exact line end offsets.
  id="$(make_dispatched_task)"
  local cur="$BATS_TEST_TMPDIR/sm-p2.cursor"
  CHARTROOM_SECOND_MATE_EMIT_OFF=1 run cr watch --role second-mate --cursor "$cur" --once --timeout 1
  [ "$status" -eq 124 ]

  cr event "$id" decision "first wake line" >/dev/null
  off1="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  cr event "$id" decision "second wake line" >/dev/null
  off2="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  [ "$off2" -gt "$off1" ]

  CHARTROOM_SECOND_MATE_EMIT_OFF=1 run cr watch --role second-mate --cursor "$cur" --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[@off:${off1}] [${id}]"*"first wake line"* ]]
  [[ "$output" == *"[@off:${off2}] [${id}]"*"second wake line"* ]]

  # Part B: live daemon commits exact end offset of the wake line (off1), NOT live wc -c (off_trail),
  # when a trailing non-wake line exists in events.log after the wake line!
  local id2 off_wake off_trail
  id2="$(make_dispatched_task)"
  # Seed XO cursor before the wake so daemon starts from pre-wake offset on first start
  # (drains Part A's wakes on $id and advances .watch-cursor to EOF for both $id and $id2).
  CHARTROOM_SECOND_MATE=off cr watch --once --timeout 2 >/dev/null 2>&1 || true

  cr event "$id2" decision "exact offset wake" >/dev/null
  off_wake="$(wc -c <"$(log_of "$id2")" | tr -d ' ')"
  cr event "$id2" progress "trailing line appended after wake" >/dev/null
  off_trail="$(wc -c <"$(log_of "$id2")" | tr -d ' ')"
  [ "$off_trail" -gt "$off_wake" ]

  cr second-mate start >/dev/null
  wait_audit '.task == "'"$id2"'" and .wake_kind == "decision"' 15

  # Wait briefly for second_mate_commit_offset to land right after audit_append returns.
  local committed_off=0 _i
  for _i in $(seq 1 50); do
    committed_off="$(awk -F'\t' -v id="$id2" '$1==id{print $2}' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed" 2>/dev/null || echo 0)"
    [[ "$committed_off" =~ ^[0-9]+$ && "$committed_off" -eq "$off_wake" ]] && break
    sleep 0.1
  done
  [ "$committed_off" -eq "$off_wake" ]
  [ "$committed_off" -lt "$off_trail" ]

  # Part C: probe-only wake (no [@off:] end offset -> empty 5th arg) must NOT advance .committed.
  local wfile="$BATS_TEST_TMPDIR/probe-wake.txt"
  printf '[%s] hc: agent stopped its turn without reporting\n' "$id2" >"$wfile"
  local root bash4=""
  root="$(cd "$(dirname "$CHARTROOM")/.." && pwd)"
  for b in /opt/homebrew/bin/bash /usr/local/bin/bash "$(command -v bash)"; do
    if [[ -x "$b" ]] && "$b" -c '[ "${BASH_VERSINFO[0]}" -ge 4 ]' 2>/dev/null; then bash4="$b"; break; fi
  done
  [ -n "$bash4" ]
  "$bash4" -c '
    set -euo pipefail
    CR_ROOT="'"$root"'"
    CR_BIN="'"$CHARTROOM"'"
    export CHARTROOM_HOME="'"$CHARTROOM_HOME"'"
    export CHARTROOM_SECOND_MATE=on
    export CHARTROOM_SECOND_MATE_CMD="'"$stub"'"
    source "$CR_ROOT/lib/core.sh"
    source "$CR_ROOT/lib/agents.sh"
    source "$CR_ROOT/lib/session.sh"
    source "$CR_ROOT/lib/rulings.sh"
    source "$CR_ROOT/lib/focus.sh"
    source "$CR_ROOT/lib/relay.sh"
    source "$CR_ROOT/lib/permit.sh"
    source "$CR_ROOT/lib/second-mate.sh"
    load_config
    second_mate_handle_task "'"$id2"'" "'"$off_trail"'" "'"$wfile"'" "" ""
  '
  committed_off="$(awk -F'\t' -v id="$id2" '$1==id{print $2}' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed")"
  [ "$committed_off" -eq "$off_wake" ]
}

@test "Review-7 P3 regressions: exit 0 on off/already-running, lock timeout escalates without committing, and shutdown escalates pending batches" {
  local id stub="$BATS_TEST_TMPDIR/sm-r7-p3.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
"$CHARTROOM_BIN" second-mate escalate --task "$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "p3 stub" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # P3-4a: second-mate run exits 0 when mode is off (prevents launchd/systemd restart loop).
  CHARTROOM_SECOND_MATE=off run cr second-mate run
  [ "$status" -eq 0 ]
  [[ "$output" == *"second-mate is off"* ]]

  # P3-4b: second-mate run exits 0 when a daemon is already running.
  cr second-mate start >/dev/null
  run cr second-mate run
  [ "$status" -eq 0 ]
  [[ "$output" == *"already running"* ]]
  cr second-mate stop >/dev/null

  # P3-2: task-lock timeout via live daemon escalates with outcome="lock-timeout" and does NOT advance .committed.
  id="$(make_dispatched_task)"
  CHARTROOM_SECOND_MATE_LOCK_TIMEOUT=1 cr second-mate start >/dev/null
  # Hold .sm-lock with a live background sleep process while decision arrives.
  sleep 30 &
  local holder=$!
  ln -s "$holder" "$CHARTROOM_HOME/tasks/$id/.sm-lock"

  cr event "$id" decision "decision while lock is busy" >/dev/null
  local off_busy; off_busy="$(wc -c <"$(log_of "$id")" | tr -d ' ')"

  wait_audit '.task == "'"$id"'" and .outcome == "lock-timeout"' 15
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  rm -f "$CHARTROOM_HOME/tasks/$id/.sm-lock"
  cr second-mate stop >/dev/null

  cr second-mate escalations --json | jq -e --arg id "$id" 'any(.[]; .task == $id and (.summary | contains("Timed out waiting for second-mate task lock")))'
  # .committed must NOT have been advanced to off_busy.
  local com_after
  com_after="$(awk -F'\t' -v id="$id" '$1==id{print $2}' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed" 2>/dev/null || echo 0)"
  [ "${com_after:-0}" -lt "$off_busy" ]

  # P3-1: pending wake buffered in SM_PENDING_FILE on on -> off shutdown is escalated instead of dropped.
  local id_pend; id_pend="$(make_dispatched_task)"
  unset CHARTROOM_SECOND_MATE
  printf 'CHARTROOM_SECOND_MATE=on\n' >"$CHARTROOM_HOME/config"
  export CHARTROOM_SECOND_MATE_COALESCE=20
  local run_rc=0
  (
    sleep 1
    cr event "$id_pend" decision "pending wake during on-to-off shutdown" >/dev/null
    sleep 2
    printf 'CHARTROOM_SECOND_MATE=off\n' >"$CHARTROOM_HOME/config"
  ) &
  local driver=$!
  cr second-mate run >/dev/null 2>>"$CHARTROOM_HOME/second-mate/service.log" || run_rc=$?
  wait "$driver" 2>/dev/null || true
  [ "$run_rc" -eq 0 ]
  wait_audit '.task == "'"$id_pend"'" and .outcome == "shutdown-escalated"' 5
  cr second-mate escalations --json | jq -e --arg id "$id_pend" 'any(.[]; .task == $id and (.summary | contains("pending wake during on-to-off shutdown")))'
}

@test "Review-8 P2-1 regression: switching mode on->off or on->shadow while second-mate lags never drops wakes or open permits" {
  local stub="$BATS_TEST_TMPDIR/sm-r8-p21.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$stub"
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  local mode_target
  for mode_target in off shadow; do
    unset CHARTROOM_SECOND_MATE
    printf 'CHARTROOM_SECOND_MATE=on\n' >"$CHARTROOM_HOME/config"
    local id; id="$(make_dispatched_task)"
    cr second-mate start >/dev/null
    # XO establishes filtered cursor (@sm=up).
    run cr watch --once --timeout 2
    [ "$status" -eq 124 ]
    grep -q $'^@sm\tup$' "$CHARTROOM_HOME/.watch-cursor"

    local wpid pid
    wpid="$(cat "$CHARTROOM_HOME/second-mate/watch.pid")"
    pid="$(cat "$CHARTROOM_HOME/second-mate/service.pid")"
    # Pause second-mate's watch with SIGSTOP to model lag before mode flip.
    kill -STOP "$wpid"
    cr event "$id" decision "MARKER-lagged-${mode_target}" >/dev/null
    # Filtered XO skips the routine decision while @sm=up (advances cursor past it).
    run cr watch --once --timeout 2
    [ "$status" -eq 124 ]

    # Flip config on -> off (daemon exits) or on -> shadow (daemon reloads live into shadow).
    printf 'CHARTROOM_SECOND_MATE=%s\n' "$mode_target" >"$CHARTROOM_HOME/config"
    if [[ "$mode_target" == off ]]; then
      for _ in $(seq 1 80); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
      ! kill -0 "$pid" 2>/dev/null
    else
      for _ in $(seq 1 80); do
        [[ "$(jq -r .mode "$CHARTROOM_HOME/second-mate/heartbeat.json" 2>/dev/null || true)" == "shadow" ]] && break
        sleep 0.25
      done
      [ "$(jq -r .mode "$CHARTROOM_HOME/second-mate/heartbeat.json")" = "shadow" ]
    fi
    kill -CONT "$wpid" 2>/dev/null || true

    # Next XO watch resolves to role=full with cursor @sm=up -> must rewind once and deliver the lagged wake!
    run cr watch --once --timeout 4
    [ "$status" -eq 0 ]
    [[ "$output" == *"MARKER-lagged-${mode_target}"* ]]
    grep -q $'^@sm\toff$' "$CHARTROOM_HOME/.watch-cursor"

    # Subsequent XO watch in full mode does NOT rewind or replay again.
    run cr watch --once --timeout 1
    [ "$status" -eq 124 ]
    [[ "$output" != *"MARKER-lagged-${mode_target}"* ]]
    cr second-mate stop >/dev/null 2>&1 || true
  done
}

@test "Review-8 P3-1 regression: stall_nudges resets per incident after worker progress" {
  local id stub="$BATS_TEST_TMPDIR/sm-r8-p31.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
"$CHARTROOM_BIN" steer "$CHARTROOM_SECOND_MATE_TASK" --by second-mate --if-unchanged "$CHARTROOM_SECOND_MATE_SNAP_OFF" "keep going" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"
  export CHARTROOM_SECOND_MATE_MAX_RETRIES=2

  id="$(make_steerable_task)"
  cr event "$id" progress "working" >/dev/null
  cr second-mate start >/dev/null

  # Incident 1: 2 nudges hit cap, 3rd escalates cap-reached.
  local wait_steers
  wait_steers() {
    local want="$1"
    for _ in $(seq 1 60); do
      if [[ -s "$CHARTROOM_HOME/second-mate/audit.ndjson" ]] && \
         jq -R -s -e --arg id "$id" --argjson want "$want" \
           '[split("\n")[] | fromjson? | select(type=="object" and .task == $id and .action == "steer")] | length >= $want' \
           "$CHARTROOM_HOME/second-mate/audit.ndjson" >/dev/null 2>&1; then
        return 0
      fi
      sleep 0.25
    done
    return 1
  }
  cr event "$id" agent "turn-ended" >/dev/null
  wait_steers 1
  cr event "$id" agent "turn-ended" >/dev/null
  wait_steers 2
  cr event "$id" agent "turn-ended" >/dev/null
  wait_audit '.task == "'"$id"'" and .outcome == "cap-reached"' 15

  # Worker recovers and logs genuine progress -> starts a NEW incident.
  cr event "$id" progress "recovered and moving to next step" >/dev/null
  cr event "$id" agent "turn-ended" >/dev/null
  wait_steers 3
  [ "$(jq -r '.stall_nudges' "$CHARTROOM_HOME/tasks/$id/second-mate-state.json")" -eq 1 ]
}

@test "Review-8 P3-2 and P3-3 regressions: hook allows punctuation inside quotes and blocks unquoted braces/globs/expansions" {
  local id rid out tab=$'\t'
  rid="$(cr rule add --topic r8-hook "Allow tmp")"
  id="$(make_dispatched_task)"
  write_permit_card "$id" p-88000001 ask-always "test" "echo hi"

  # P3-2: single-line double-quoted steer with ->, ;, &, |, <, >, #, and tab is ALLOWED.
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=decision cr second-mate hook \
    <<<"$(jq -cn --arg c "$CHARTROOM steer $id --by second-mate --if-unchanged 0 \"Fix A -> B; check <foo> & bar | baz #1${tab}ok\"" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]

  # P3-2: single-quoted steer with backticks and $VAR (100% literal in bash) is ALLOWED.
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=decision cr second-mate hook \
    <<<"$(jq -cn --arg c "$CHARTROOM steer $id --by second-mate --if-unchanged 0 'Fix \`foo\` and \$BAR -> <ok>'" '{tool_name:"Bash",tool_input:{command:$c}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]

  # P3-2: double-quoted command substitution or $VAR expansion is STILL DENIED.
  local bad_cmd
  for bad_cmd in \
    "$CHARTROOM steer $id --by second-mate --if-unchanged 0 \"\$(id)\"" \
    "$CHARTROOM steer $id --by second-mate --if-unchanged 0 \"\`id\`\"" \
    "$CHARTROOM steer $id --by second-mate --if-unchanged 0 \"\$HOME\""; do
    out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=decision cr second-mate hook \
      <<<"$(jq -cn --arg c "$bad_cmd" '{tool_name:"Bash",tool_input:{command:$c}}')")"
    [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  done

  # P3-3: unquoted brace expansion {--by,commander}, $VAR, $'...', globs, and tilde are DENIED.
  for bad_cmd in \
    "$CHARTROOM permit answer $id/p-88000001 once --by second-mate --ruling $rid {--by,commander}" \
    "$CHARTROOM status \$HOME" \
    "$CHARTROOM status \$'foo'" \
    "$CHARTROOM status *" \
    "$CHARTROOM status ?" \
    "$CHARTROOM status [a]" \
    "$CHARTROOM status ~"; do
    out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=permit cr second-mate hook \
      <<<"$(jq -cn --arg c "$bad_cmd" '{tool_name:"Bash",tool_input:{command:$c}}')")"
    [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  done
}

@test "Review-8 P3-4 and P3-5 regressions: non-routine task commits without byte-0 fallback replay, and audit.ndjson rotates" {
  local stub="$BATS_TEST_TMPDIR/sm-r8-p34.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
"$CHARTROOM_BIN" second-mate escalate --task "$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "p34 stub" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # P3-4: task created after daemon starts with only a [breaking] wake (already delivered to XO)
  # gets committed by [@commit:id:off] so fallback does NOT replay it from byte 0!
  cr second-mate start >/dev/null
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  local id_brk; id_brk="$(make_dispatched_task)"
  cr event "$id_brk" decision --breaking "URGENT-breaking-once" >/dev/null
  # Filtered XO receives the breaking wake once.
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"URGENT-breaking-once"* ]]

  # Wait until daemon's watch advances .committed for id_brk via [@commit:...].
  local expected_off; expected_off="$(wc -c <"$(log_of "$id_brk")" | tr -d ' ')"
  for _ in $(seq 1 40); do
    local cur_c
    cur_c="$(awk -F'\t' -v id="$id_brk" '$1==id{print $2}' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed" 2>/dev/null || echo 0)"
    [ "${cur_c:-0}" -ge "$expected_off" ] && break
    sleep 0.25
  done
  [ "$(awk -F'\t' -v id="$id_brk" '$1==id{print $2}' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed")" -ge "$expected_off" ]

  # Stop daemon (triggers fallback): XO sees [second-mate down] but MUST NOT replay URGENT-breaking-once!
  cr second-mate stop >/dev/null
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate down]"* ]]
  [[ "$output" != *"URGENT-breaking-once"* ]]

  # P3-5: audit.ndjson rotates to audit.ndjson.1 and stays bounded when exceeding CHARTROOM_SECOND_MATE_AUDIT_MAX_BYTES.
  local id_rot; id_rot="$(make_dispatched_task)"
  export CHARTROOM_SECOND_MATE_AUDIT_MAX_BYTES=600
  cr second-mate start >/dev/null
  local n
  for n in 1 2 3 4 5; do
    cr event "$id_rot" decision "audit rotation entry $n with some extra padding text to exceed 600 bytes" >/dev/null
    sleep 1
  done
  for _ in $(seq 1 40); do
    [[ -f "$CHARTROOM_HOME/second-mate/audit.ndjson.1" ]] && break
    sleep 0.25
  done
  [ -f "$CHARTROOM_HOME/second-mate/audit.ndjson.1" ]
  local cur_sz; cur_sz="$(wc -c <"$CHARTROOM_HOME/second-mate/audit.ndjson" | tr -d ' ')"
  local bak_sz; bak_sz="$(wc -c <"$CHARTROOM_HOME/second-mate/audit.ndjson.1" | tr -d ' ')"
  [ "$cur_sz" -gt 0 ]
  [ "$cur_sz" -lt "$bak_sz" ]
}

@test "Review-9 P1 regression: sandbox hook denies newlines/CR anywhere and unquoted # (exact comment-quote bypass payload)" {
  local id out nl=$'\n' cr_c=$'\r' bad_cmd
  id="$(make_dispatched_task)"

  # Exact Cold Review 9 P1 payload (both bare chartroom and $CHARTROOM), plus quoted LF/CR and unquoted #.
  for bad_cmd in \
    "chartroom status #'${nl}touch X #'" \
    "$CHARTROOM status #'${nl}touch X #'" \
    "chartroom steer $id --by second-mate --if-unchanged 0 \"line1${nl}line2\"" \
    "chartroom steer $id --by second-mate --if-unchanged 0 'line1${cr_c}line2'" \
    "chartroom status #comment" \
    "$CHARTROOM status #comment"; do
    out="$(CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=decision cr second-mate hook \
      <<<"$(jq -cn --arg c "$bad_cmd" '{tool_name:"Bash",tool_input:{command:$c}}')")"
    [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  done
}

@test "Review-9 P2-1 regression: second-mate retry permit answer delivers steer to worker (own permit line excluded from stale check)" {
  local id rid stub="$BATS_TEST_TMPDIR/sm-r9-p21.sh"
  rid="$(cr rule add --topic r9-retry "Allow echo retry calls")"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
"\$CHARTROOM_BIN" permit answer "\$CHARTROOM_SECOND_MATE_TASK/\$CHARTROOM_SECOND_MATE_PERMIT_ID" once --by second-mate --ruling "$rid" --note "covered by $rid" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_steerable_task)"
  cr event "$id" progress "working" >/dev/null
  cr second-mate start >/dev/null

  # Write a NON-BLOCKING (retry) permission card (blocking: false).
  local now_s; now_s="$(date +%s)"
  mkdir -p "$CHARTROOM_HOME/permits/$id"
  jq -n --arg id "p-cc000001" --arg task "$id" --argjson now "$now_s" '
    {id:$id, task:$task, created:($now|todate), created_epoch:$now, expires_epoch:($now+600),
     event:"permission", blocking:false, tool:"Bash", input:{command:"echo retry-ok", description:"retry test"},
     sig:"sig-p-cc000001", desc:"Bash \"echo retry-ok\"", cwd:"/tmp", why:"retry test",
     rule:"ask-always", reason:"retry test", pattern:"echo:*", offer:null, reason_denied:null,
     session_id:null, transcript:null, transcript_off:0}' >"$CHARTROOM_HOME/permits/$id/p-cc000001.json"
  printf '%s permit: asks p-cc000001: Bash "echo retry-ok" (ask-always, retry test); worker moved on.\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  local root; root="$(cd "$(dirname "$CHARTROOM")/.." && pwd)"
  CR_ROOT="$root" CR_HOME="$CHARTROOM_HOME" bash -c 'source "$CR_ROOT/lib/core.sh"; bell_ring "" watch' 2>/dev/null || true

  wait_audit '.task == "'"$id"'" and .wake_kind == "permit" and .action == "permit_once"' 15

  # Worker MUST have received the steer from permit_tell_worker — NOT aborted as stale!
  grep -q 'steered: \[second-mate\] The second mate (under ruling '"$rid"') allowed' "$(log_of "$id")"
  ! grep -q 'aborted stale steer' "$(log_of "$id")"
  ! grep -q 'could not tell the worker about p-cc000001' "$(log_of "$id")"

  # Control: a real commander steer after SNAP_OFF STILL preempts with exit 78.
  local off; off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  cr steer "$id" "The commander: stop and pivot" >/dev/null
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_SNAP_OFF="$off" \
    run cr steer "$id" --by second-mate --if-unchanged "$off" "stale follow-up"
  [ "$status" -eq 78 ]
}

@test "Review-9 P2-2 regression: host/subagent tasks fast-escalate every wake without judging, steering, or mutating state" {
  local id calls="$BATS_TEST_TMPDIR/sm-r9-p22-calls.log" stub="$BATS_TEST_TMPDIR/sm-r9-p22.sh"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
echo "\$CHARTROOM_SECOND_MATE_TASK" >>"$calls"
"\$CHARTROOM_BIN" steer "\$CHARTROOM_SECOND_MATE_TASK" --by second-mate --if-unchanged "\$CHARTROOM_SECOND_MATE_SNAP_OFF" "should never run" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(new_task --backend subagent)"
  cr worktree "$id" >/dev/null
  set_meta "$id" '.dispatched = "2026-12-01T00:00:00Z"'
  cr event "$id" progress "working" >/dev/null

  # Fence directly refuses steer and stop on a host/subagent task.
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_SNAP_OFF=0 \
    run cr steer "$id" --by second-mate --if-unchanged 0 "forbidden subagent steer"
  [ "$status" -ne 0 ]
  [[ "$output" == *"host/subagent"* ]]

  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND=stalled \
    run cr stop "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"host/subagent"* ]]

  # Live daemon: done wake on subagent task fast-escalates with 0 stub calls and leaves state=review.
  cr second-mate start >/dev/null
  cr event "$id" done "subagent finished work" >/dev/null
  wait_audit '.task == "'"$id"'" and .tier == "fast-escalate" and .outcome == "host-backend"' 15

  [ ! -s "$calls" ]
  [ "$(cr show "$id" --json | jq -r '.state')" = "review" ]
  ! grep -q 'steered: \[second-mate\]' "$(log_of "$id")"
  cr second-mate escalations --json | jq -e --arg id "$id" 'any(.[]; .task == $id and (.summary | contains("host (subagent)")))'
}

@test "Review-9 P3-1 regression: cmd_steer canonicalises upper-case task id before enforcing SNAP_OFF" {
  local id upper_id off
  id="$(make_steerable_task)"
  cr event "$id" progress "working" >/dev/null
  off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  upper_id="$(tr '[:lower:]' '[:upper:]' <<<"$id")"

  # Commander speaks after SNAP_OFF was captured.
  cr steer "$id" "The commander: hold off" >/dev/null

  # Upper-case task id under CHARTROOM_SECOND_MATE_RUN=1 MUST be canonicalised and enforce SNAP_OFF!
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_SNAP_OFF="$off" \
    run cr steer "$upper_id" --by second-mate --if-unchanged 999999999 "forged upper-case steer"
  [ "$status" -ne 0 ]
  ! grep -q 'forged upper-case steer' "$(log_of "$id")"

  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_SNAP_OFF="$off" \
    run cr steer "$upper_id" --by second-mate --if-unchanged "$off" "stale upper-case steer"
  [ "$status" -eq 78 ]
  ! grep -q 'stale upper-case steer' "$(log_of "$id")"
}

@test "Review-10 P3-2 regression: deferred commit offset is preserved across a waiting batch and committed once it succeeds" {
  local id b1_started="$BATS_TEST_TMPDIR/r10-b1.started" stub="$BATS_TEST_TMPDIR/sm-r10-p32.sh"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
if [[ ! -f "$b1_started" ]]; then
  touch "$b1_started"
  sleep 4
fi
"\$CHARTROOM_BIN" second-mate escalate --task "\$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "r10 handled" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_steerable_task)"
  cr event "$id" progress "initial" >/dev/null
  cr second-mate start >/dev/null

  # 1. Trigger batch 1 and wait until it is in-flight (TASK_ACTIVE[$id] set).
  cr event "$id" decision "batch 1 wake" >/dev/null
  for _ in $(seq 1 40); do [[ -f "$b1_started" ]] && break; sleep 0.25; done
  [ -f "$b1_started" ]

  # 2. While batch 1 is running: queue batch 2 into SM_PENDING_FILE[$id], wait for watch to scan it,
  #    then append a trailing non-wake line so watch emits [@commit:$id:$off_trail] while batch 2 waits!
  cr event "$id" decision "batch 2 wake" >/dev/null
  local off_b2; off_b2="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  sleep 1
  cr event "$id" progress "trailing non-wake while batch 2 waits" >/dev/null
  local off_trail; off_trail="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  [ "$off_trail" -gt "$off_b2" ]

  # 3. Wait until BOTH batches finish and .committed advances past off_b2 all the way to off_trail!
  for _ in $(seq 1 60); do
    if [[ -s "$CHARTROOM_HOME/second-mate/audit.ndjson" ]] && \
       jq -R -s -e --arg id "$id" \
         '[split("\n")[] | fromjson? | select(type=="object" and .task == $id and .wake_kind == "decision")] | length >= 2' \
         "$CHARTROOM_HOME/second-mate/audit.ndjson" >/dev/null 2>&1; then
      break
    fi
    sleep 0.25
  done
  local com_off=0
  for _ in $(seq 1 20); do
    com_off="$(awk -F'\t' -v id="$id" '$1==id{print $2}' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed" 2>/dev/null || echo 0)"
    [ "${com_off:-0}" -ge "$off_trail" ] && break
    sleep 0.25
  done
  [ "$com_off" -ge "$off_trail" ]
}

@test "Review-11 P2-1 regression: fresh XO watch stream or recreated cursor while second-mate is down never replays already-handled outage wakes" {
  local id stub="$BATS_TEST_TMPDIR/sm-r11-p21.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
"$CHARTROOM_BIN" second-mate escalate --task "$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "handled D1" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  # 1. Second mate handles one decision, XO acks its escalation, then daemon stops cleanly.
  cr event "$id" decision "D1 handled while up" >/dev/null
  wait_audit '.task == "'"$id"'" and .wake_kind == "decision"' 15
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"handled D1"* ]]
  local es_id; es_id="$(cr second-mate escalations --json | jq -r '.[0].id')"
  cr second-mate ack "$es_id" >/dev/null

  cr second-mate stop >/dev/null
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate down]"* ]]

  # 2. During the outage, XO consumes question A and question B on the full stream.
  cr event "$id" decision "question A during outage" >/dev/null
  cr event "$id" decision "question B during outage" >/dev/null
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"question A during outage"* ]]
  [[ "$output" == *"question B during outage"* ]]

  # 3. Start a fresh streaming watch (no cursor file): must NOT repeat [second-mate down] or replay A/B!
  local sout="$BATS_TEST_TMPDIR/fresh-stream.out"
  "$CHARTROOM" watch >"$sout" 2>&1 3>&- &
  local spid=$!
  sleep 2
  kill -TERM "$spid" 2>/dev/null || true
  wait "$spid" 2>/dev/null || true
  ! grep -q '\[second-mate down\]' "$sout"
  ! grep -q 'question A during outage' "$sout"
  ! grep -q 'question B during outage' "$sout"

  # 4. Delete .watch-cursor and run watch --once: must NOT repeat [second-mate down] or replay A/B!
  rm -f "$CHARTROOM_HOME/.watch-cursor"
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]
  [[ "$output" != *"[second-mate down]"* ]]
  [[ "$output" != *"question A during outage"* ]]
  [[ "$output" != *"question B during outage"* ]]

  # 5. A genuinely new wake AFTER cursor deletion IS still delivered (without replaying A/B).
  rm -f "$CHARTROOM_HOME/.watch-cursor"
  cr event "$id" decision "question C brand new" >/dev/null
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"question C brand new"* ]]
  [[ "$output" != *"question A during outage"* ]]
  [[ "$output" != *"question B during outage"* ]]
}

@test "Review-11 P2-2 regression: first start ignores stale or lagging laptop client cursors and does not re-judge old history" {
  local id id_sent calls="$BATS_TEST_TMPDIR/r11-p22-calls.log" stub="$BATS_TEST_TMPDIR/sm-r11-p22.sh"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
printf '%s\t%s\n' "\$CHARTROOM_SECOND_MATE_TASK" "\$CHARTROOM_SECOND_MATE_WAKE_KIND" >>"$calls"
"\$CHARTROOM_BIN" second-mate escalate --task "\$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "judged by sm" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # Part A: .watch-cursor sits at EOF while a lagging client-oldlaptop cursor sits at byte 0.
  id="$(make_dispatched_task)"
  id_sent="$(make_dispatched_task)"
  cr event "$id" decision "old handled decision" >/dev/null
  cr event "$id" done "old handled done" >/dev/null
  CHARTROOM_SECOND_MATE=off run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"old handled decision"* ]]

  printf '%s\t0\n' "$id" >"$CHARTROOM_HOME/.watch-cursor.client-oldlaptop"
  : >"$calls"
  cr second-mate start >/dev/null

  # Trigger a sentinel wake on id_sent so we confirm daemon is actively scanning, then verify id got 0 calls.
  cr event "$id_sent" decision "sentinel wake" >/dev/null
  wait_audit '.task == "'"$id_sent"'" and .wake_kind == "decision"' 15
  ! grep -q "^${id}"$'\t' "$calls"
  [ "$(cr second-mate escalations --json | jq '[.[] | select(.task == "'"$id"'")] | length')" -eq 0 ]
  cr second-mate stop >/dev/null

  # Part B: stale-only client cursor (no .watch-cursor, only an ancient client cursor at byte 0) also leaves id at EOF.
  rm -f "$CHARTROOM_HOME/.watch-cursor" "$CHARTROOM_HOME/.watch-cursor.second-mate" \
    "$CHARTROOM_HOME/.watch-cursor.second-mate.committed" "$CHARTROOM_HOME/.watch-cursor.client-oldlaptop" \
    "$CHARTROOM_HOME/second-mate/audit.ndjson"
  printf '%s\t0\n' "$id" >"$CHARTROOM_HOME/.watch-cursor.client-ancient"
  touch -t 202001010000 "$CHARTROOM_HOME/.watch-cursor.client-ancient"
  : >"$calls"

  cr second-mate start >/dev/null
  cr event "$id_sent" decision "sentinel wake 2" >/dev/null
  wait_audit '.task == "'"$id_sent"'" and .wake_kind == "decision"' 15
  ! grep -q "^${id}"$'\t' "$calls"
}

@test "Review-11 P2-3 regression: switching mode on->shadow never drops a lagged wake (even with delayed XO) or a pending coalesced wake" {
  local stub="$BATS_TEST_TMPDIR/sm-r11-p23.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
if [[ "${CHARTROOM_SECOND_MATE_SHADOW:-}" == 1 ]]; then
  echo '{"action":"would_noop","note":"shadow observed lagged wake"}'
else
  "$CHARTROOM_BIN" second-mate escalate --task "$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "live on handled" >/dev/null
fi
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # Part A: exact delayed-XO repro — shadow daemon processes & audits the lagged wake BEFORE XO returns,
  # yet must NOT advance .committed so XO's delayed watch --once still rewinds and delivers it!
  unset CHARTROOM_SECOND_MATE
  printf 'CHARTROOM_SECOND_MATE=on\n' >"$CHARTROOM_HOME/config"
  local id; id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  grep -q $'^@sm\tup$' "$CHARTROOM_HOME/.watch-cursor"

  local wpid; wpid="$(cat "$CHARTROOM_HOME/second-mate/watch.pid")"
  kill -STOP "$wpid"
  cr event "$id" decision "MARKER-delayed-on-to-shadow" >/dev/null
  # Filtered XO skips the wake while @sm=up.
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]

  # Flip on -> shadow and let shadow daemon observe the wake BEFORE XO polls again!
  printf 'CHARTROOM_SECOND_MATE=shadow\n' >"$CHARTROOM_HOME/config"
  for _ in $(seq 1 80); do
    [[ "$(jq -r .mode "$CHARTROOM_HOME/second-mate/heartbeat.json" 2>/dev/null || true)" == "shadow" ]] && break
    sleep 0.25
  done
  [ "$(jq -r .mode "$CHARTROOM_HOME/second-mate/heartbeat.json")" = "shadow" ]
  kill -CONT "$wpid" 2>/dev/null || true

  # Wait until the shadow daemon actually logs its would_noop audit row for the lagged wake!
  wait_audit '.task == "'"$id"'" and .mode == "shadow" and .action == "would_noop"' 15

  # Now the delayed XO returns and runs watch --once (role=full, cursor @sm=up):
  # .committed MUST NOT have been advanced by shadow -> XO rewinds and receives MARKER-delayed-on-to-shadow!
  run cr watch --once --timeout 4
  [ "$status" -eq 0 ]
  [[ "$output" == *"MARKER-delayed-on-to-shadow"* ]]
  cr second-mate stop >/dev/null

  # Part B: wake buffered in SM_PENDING_FILE when config flips on -> shadow is escalated instead of dropped.
  local id_pend; id_pend="$(make_dispatched_task)"
  printf 'CHARTROOM_SECOND_MATE=on\n' >"$CHARTROOM_HOME/config"
  export CHARTROOM_SECOND_MATE_COALESCE=20
  cr second-mate start >/dev/null
  cr event "$id_pend" decision "MARKER-pending-on-to-shadow" >/dev/null
  sleep 2
  printf 'CHARTROOM_SECOND_MATE=shadow\n' >"$CHARTROOM_HOME/config"
  wait_audit '.task == "'"$id_pend"'" and .outcome == "mode-flip-escalated"' 15
  cr second-mate escalations --json | jq -e --arg id "$id_pend" 'any(.[]; .task == $id and (.summary | contains("MARKER-pending-on-to-shadow")))'
  cr second-mate stop >/dev/null
}

@test "Review-12 P2-1 regression: first start honours idle home .watch-cursor regardless of mtime while still ignoring ancient client cursors" {
  local id wakes="$BATS_TEST_TMPDIR/r12-p21-wakes.log" stub="$BATS_TEST_TMPDIR/sm-r12-p21.sh"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
wtext="\$(jq -r '.wake_text // ""' "\$CHARTROOM_SECOND_MATE_CONTEXT_FILE")"
printf '%s\t%s\n' "\$CHARTROOM_SECOND_MATE_TASK" "\$wtext" >>"$wakes"
"\$CHARTROOM_BIN" second-mate escalate --task "\$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "idle-xo wake: \$wtext" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # 1. XO catches up with second mate off (old decision already handled).
  id="$(make_dispatched_task)"
  cr event "$id" decision "OLD-HANDLED-DECISION" >/dev/null
  CHARTROOM_SECOND_MATE=off run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"OLD-HANDLED-DECISION"* ]]

  # 2. Simulate an idle XO (.watch-cursor mtime far in the past) alongside an ancient laptop cursor at byte 0.
  touch -t 202001010000 "$CHARTROOM_HOME/.watch-cursor"
  printf '%s\t0\n' "$id" >"$CHARTROOM_HOME/.watch-cursor.client-ancient"
  touch -t 202001010000 "$CHARTROOM_HOME/.watch-cursor.client-ancient"

  # 3. A pending decision arrives after the idle XO's last poll, then second mate starts for the first time.
  cr event "$id" decision "PENDING-IDLE-XO-DECISION" >/dev/null
  : >"$wakes"
  cr second-mate start >/dev/null

  # 4. Second mate must judge & escalate the pending wake (and NOT replay OLD-HANDLED-DECISION).
  wait_audit '.task == "'"$id"'" and .wake_kind == "decision"' 15
  grep -q "PENDING-IDLE-XO-DECISION" "$wakes"
  ! grep -q "OLD-HANDLED-DECISION" "$wakes"

  # 5. XO's next watch receives the escalation instead of dropping the wake.
  run cr watch --once --timeout 4
  [ "$status" -eq 0 ]
  [[ "$output" == *"PENDING-IDLE-XO-DECISION"* ]]
  cr second-mate stop >/dev/null
}

@test "Review-12 P2-2 regression: prose ruling covers commander:unlisted and commander:elsewhere by judgment while outward and production stay refused and fast-escalated" {
  local rid id calls="$BATS_TEST_TMPDIR/r12-p22-calls.log" stub="$BATS_TEST_TMPDIR/sm-r12-p22.sh"
  rid="$(cr rule add --topic r12-prose "Allow pytest and /var/tmp output for verification")"

  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
printf '%s\t%s\n' "\$CHARTROOM_SECOND_MATE_TASK" "\${CHARTROOM_SECOND_MATE_PERMIT_ID:-}" >>"$calls"
"\$CHARTROOM_BIN" permit answer "\$CHARTROOM_SECOND_MATE_TASK/\$CHARTROOM_SECOND_MATE_PERMIT_ID" once --by second-mate --ruling "$rid" --note "covered by prose ruling $rid" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_dispatched_task)"
  : >"$calls"
  cr second-mate start >/dev/null

  # 1. Allowlisted commander:unlisted and commander:elsewhere reach judgment (NOT fast-escalated) and are answered under prose ruling $rid.
  write_permit_card "$id" p-cc000001 "commander:unlisted" "no rule covers it" "pytest /var/tmp/other"
  wait_audit '.task == "'"$id"'" and .ref == "p-cc000001" and .action == "permit_once"' 15
  [ "$(cr permit show "$id/p-cc000001" | jq -r '"\(.answer.by) \(.answer.ruling)"')" = "second-mate $rid" ]

  write_permit_card "$id" p-cc000002 "commander:elsewhere" "a write outside the worktree" "echo ok > /var/tmp/sm-r12-p22-out.txt"
  wait_audit '.task == "'"$id"'" and .ref == "p-cc000002" and .action == "permit_once"' 15
  [ "$(cr permit show "$id/p-cc000002" | jq -r '"\(.answer.by) \(.answer.ruling)"')" = "second-mate $rid" ]

  # 2. Outward, production write, and mixed elsewhere+outward under the SAME live ruling are fast-escalated (0 stub calls) AND refused by CLI.
  write_permit_card "$id" p-cc000003 "commander:outward" "git-push" "git push origin main"
  wait_audit '.task == "'"$id"'" and .ref == "p-cc000003" and .tier == "fast-escalate"' 15
  ! grep -q $'\tp-cc000003$' "$calls"
  run cr permit answer "$id/p-cc000003" once --by second-mate --ruling "$rid"
  [ "$status" -ne 0 ]
  [[ "$output" == *"permit answer refused (--by second-mate)"* ]]

  write_permit_card "$id" p-cc000004 "commander:production" "aws change" "aws s3 cp a s3://prod-bucket/b"
  wait_audit '.task == "'"$id"'" and .ref == "p-cc000004" and .tier == "fast-escalate"' 15
  ! grep -q $'\tp-cc000004$' "$calls"
  run cr permit answer "$id/p-cc000004" once --by second-mate --ruling "$rid"
  [ "$status" -ne 0 ]
  [[ "$output" == *"permit answer refused (--by second-mate)"* ]]

  write_permit_card "$id" p-cc000005 "commander:elsewhere" "a write outside the worktree" "echo ok > /var/tmp/sm-r12-p22-out.txt && git push origin main"
  wait_audit '.task == "'"$id"'" and .ref == "p-cc000005" and .tier == "fast-escalate"' 15
  ! grep -q $'\tp-cc000005$' "$calls"
  run cr permit answer "$id/p-cc000005" once --by second-mate --ruling "$rid"
  [ "$status" -ne 0 ]
  [[ "$output" == *"permit answer refused (--by second-mate)"* ]]
  cr second-mate stop >/dev/null
}

@test "Review-13 P2-4 regression: hung child watch (SIGSTOP) is detected, restarted, and recovers pending wakes" {
  local id stub="$BATS_TEST_TMPDIR/sm-r13-p24.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
wtext="$(jq -r '.wake_text // ""' "$CHARTROOM_SECOND_MATE_CONTEXT_FILE")"
"$CHARTROOM_BIN" second-mate escalate --task "$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "recovered-after-hang: $wtext" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"
  export CHARTROOM_SECOND_MATE_WATCH_STALE_SECONDS=4

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  local wpid1 wpid2="" i
  wpid1="$(cat "$CHARTROOM_HOME/second-mate/watch.pid")"
  [[ "$wpid1" =~ ^[0-9]+$ ]]
  # Let initial [@tick] confirm liveness, then SIGSTOP the child watch to simulate a wedged probe.
  sleep 1
  kill -STOP "$wpid1"

  # Log a routine wake while the child watch is frozen.
  cr event "$id" decision "MARKER-hung-watch-wake" >/dev/null

  # Supervisor must detect the missing [@tick] after watch_stale_secs, kill the frozen watch,
  # spawn a fresh watch PID, and handle the pending wake instead of silently hanging forever.
  for i in $(seq 1 60); do
    wpid2="$(cat "$CHARTROOM_HOME/second-mate/watch.pid" 2>/dev/null || true)"
    [[ -n "$wpid2" && "$wpid2" != "$wpid1" ]] && break
    sleep 0.25
  done
  [ -n "$wpid2" ]
  [ "$wpid2" != "$wpid1" ]
  ! kill -0 "$wpid1" 2>/dev/null

  wait_audit '.task == "'"$id"'" and .wake_kind == "decision" and .action == "escalate"' 15
  cr second-mate escalations --json | jq -e --arg id "$id" 'any(.[]; .task == $id and (.summary | contains("MARKER-hung-watch-wake")))'
  cr second-mate stop >/dev/null
}

@test "Review-13 P2-5 regression: killed judgment handler (kill -9) never drops its wake; supervisor escalates the surviving wake file" {
  local id stub="$BATS_TEST_TMPDIR/sm-r13-p25.sh" started_flag="$BATS_TEST_TMPDIR/r13-p25-started"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
touch "$started_flag"
sleep 30
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  # Establish XO filtered cursor.
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]

  cr event "$id" decision "MARKER-killed-handler-wake" >/dev/null

  # Wait until the handler holds .sm-lock and the stub has started, then SIGKILL the handler PID.
  local hpid="" i
  for i in $(seq 1 60); do
    if [[ -f "$started_flag" && -L "$CHARTROOM_HOME/tasks/$id/.sm-lock" ]]; then
      hpid="$(readlink "$CHARTROOM_HOME/tasks/$id/.sm-lock" 2>/dev/null || true)"
      [[ "$hpid" =~ ^[0-9]+$ ]] && break
    fi
    sleep 0.2
  done
  [[ "$hpid" =~ ^[0-9]+$ ]]
  kill -KILL "$hpid"

  # Supervisor must reap the killed handler, escalate the surviving wake batch (outcome=handler-died),
  # and surface it to the XO instead of dropping it silently.
  wait_audit '.task == "'"$id"'" and .outcome == "handler-died"' 15
  cr second-mate escalations --json | jq -e --arg id "$id" 'any(.[]; .task == $id and (.summary | contains("handler exited unexpectedly")))'

  run cr watch --once --timeout 4
  [ "$status" -eq 0 ]
  [[ "$output" == *"handler exited unexpectedly"* ]]
  cr second-mate stop >/dev/null
}

@test "Review-13 live verdict-drop regression: sm_read_wake_line reassembles FIFO lines split across read -t timeouts" {
  # Reproduce the exact Bash 5.3 read -t SIGALRM mid-line truncation on a FIFO and verify
  # sm_read_wake_line delivers 100% of wake lines intact with 0 partial/headless drops.
  local fifo="$BATS_TEST_TMPDIR/wakes.fifo"
  mkfifo "$fifo"
  # Load sm_read_wake_line directly from lib/second-mate.sh (definition only).
  # shellcheck disable=SC1090
  source <(awk '/^sm_read_wake_line\(\)/,/^}/' "$REPO_ROOT/lib/second-mate.sh")
  declare -F sm_read_wake_line >/dev/null
  SM_FIFO_PARTIAL=""
  SM_READ_LINE=""
  exec {SM_WFD}<>"$fifo"
  (
    for i in $(seq 1 120); do
      printf '[@off:%d] [review-7a545a2041ff-%d] [chartroom] 2026-12-03T21:44:09Z done: Rework: payload %0320d\n' "$i" "$i" "$i" >"$fifo"
      perl -e 'select(undef,undef,undef, rand(0.03))'
    done
    printf 'DONE\n' >"$fifo"
  ) 3>&- &
  local wpid=$! got=0 bad=0 stop=0 line deadline=$(( $(date +%s) + 25 ))
  while (( stop == 0 && $(date +%s) < deadline )); do
    while sm_read_wake_line 0.02; do
      line="$SM_READ_LINE"
      if [[ "$line" == DONE ]]; then stop=1; break; fi
      if [[ "$line" =~ ^\[@off:[0-9]+\]\ \[review-7a545a2041ff-[0-9]+\]\ \[chartroom\]\ 2026-12-03T21:44:09Z\ done:\ Rework:\ payload\ [0-9]+$ ]] && (( ${#line} >= 400 )); then
        got=$((got + 1))
      else
        bad=$((bad + 1))
      fi
    done
  done
  wait "$wpid"
  exec {SM_WFD}>&-
  [ "$stop" -eq 1 ]
  [ "$got" -eq 120 ]
  [ "$bad" -eq 0 ]
}

@test "Review-14 P2-1 regression: first start seeds open tasks missing from XO cursors at byte 0 so unread wakes are never dropped" {
  local id_a id_b wakes="$BATS_TEST_TMPDIR/r14-p21-wakes.log" stub="$BATS_TEST_TMPDIR/sm-r14-p21.sh"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
wtext="\$(jq -r '.wake_text // ""' "\$CHARTROOM_SECOND_MATE_CONTEXT_FILE")"
printf '%s\t%s\n' "\$CHARTROOM_SECOND_MATE_TASK" "\$wtext" >>"$wakes"
"\$CHARTROOM_BIN" second-mate escalate --task "\$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "unseen-task wake: \$wtext" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # 1. Task A exists and XO catches up with second mate off (so .watch-cursor names A only).
  id_a="$(make_dispatched_task)"
  cr event "$id_a" decision "OLD-TASK-A-DECISION" >/dev/null
  CHARTROOM_SECOND_MATE=off run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"OLD-TASK-A-DECISION"* ]]

  # 2. Task B is created AFTER .watch-cursor was written and logs an unread decision before first start.
  id_b="$(make_dispatched_task)"
  cr event "$id_b" decision "UNSEEN-TASK-B-DB-CHOICE" >/dev/null
  ! grep -q "^${id_b}"$'\t' "$CHARTROOM_HOME/.watch-cursor"

  # 3. Second mate starts for the first time: must judge & escalate Task B's unread decision without replaying Task A.
  : >"$wakes"
  cr second-mate start >/dev/null
  wait_audit '.task == "'"$id_b"'" and .wake_kind == "decision"' 15
  grep -q "UNSEEN-TASK-B-DB-CHOICE" "$wakes"
  ! grep -q "OLD-TASK-A-DECISION" "$wakes"

  run cr watch --once --timeout 4
  [ "$status" -eq 0 ]
  [[ "$output" == *"UNSEEN-TASK-B-DB-CHOICE"* ]]
  cr second-mate stop >/dev/null
}

@test "Review-14 P2-2 regression: plan-approval ask in a coalesced batch does not swallow other decision wakes" {
  local id calls="$BATS_TEST_TMPDIR/r14-p22-calls.log" stub="$BATS_TEST_TMPDIR/sm-r14-p22.sh"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
wtext="\$(jq -r '.wake_text // ""' "\$CHARTROOM_SECOND_MATE_CONTEXT_FILE")"
printf '%s\t%s\n' "\$CHARTROOM_SECOND_MATE_TASK" "\$wtext" >>"$calls"
"\$CHARTROOM_BIN" second-mate escalate --task "\$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "judged-decision: \$wtext" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"
  export CHARTROOM_SECOND_MATE_COALESCE=3

  id="$(make_dispatched_task)"
  : >"$calls"
  cr second-mate start >/dev/null

  # Post a regular decision and a plan-approval ask back-to-back into the same coalesce window.
  cr event "$id" decision "Should I keep the old API for one release or remove it now?" >/dev/null
  cr event "$id" decision "plan ready for approval: see plan.md" >/dev/null

  # Both must surface: plan ask fast-escalated (without duplicate prefix) AND old-API question judged.
  wait_audit '.task == "'"$id"'" and .wake_kind == "decision" and .tier == "fast-escalate"' 15
  wait_audit '.task == "'"$id"'" and .wake_kind == "decision" and .tier == "judge"' 15

  grep -q "keep the old API" "$calls"
  ! grep -q "see plan.md" "$calls"

  local escs
  escs="$(cr second-mate escalations --json)"
  jq -e --arg id "$id" 'any(.[]; .task == $id and .summary == "Plan ready for approval: see plan.md")' <<<"$escs"
  jq -e --arg id "$id" 'any(.[]; .task == $id and (.summary | contains("keep the old API")))' <<<"$escs"
  cr second-mate stop >/dev/null
}

@test "Review-14 P2-3 regression: second_mate_escalate_batch preserves every non-permit wake's kind and text and picks reason by severity" {
  local id stub="$BATS_TEST_TMPDIR/sm-r14-p23.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$stub"
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"
  export CHARTROOM_SECOND_MATE_COALESCE=3

  # Subagent (host-steered) task goes directly through second_mate_escalate_batch.
  id="$(new_task --backend subagent)"
  cr second-mate start >/dev/null

  # Case 1: decision followed by done -> both kinds & texts preserved, reason=decision (higher severity than done).
  cr event "$id" decision "Should I drop the users table to fix the migration?" >/dev/null
  cr event "$id" done "finished the work" >/dev/null
  wait_audit '.task == "'"$id"'" and .outcome == "host-backend"' 15

  local esc1
  esc1="$(cr second-mate escalations --json | jq -c --arg id "$id" '[.[] | select(.task == $id)] | last')"
  [ "$(jq -r '.reason' <<<"$esc1")" = "decision" ]
  [[ "$(jq -r '.summary' <<<"$esc1")" == *"decision, done"* ]]
  [[ "$(jq -r '.summary' <<<"$esc1")" == *"drop the users table"* ]]
  [[ "$(jq -r '.summary' <<<"$esc1")" == *"finished the work"* ]]

  # Case 2: blocked followed by done -> reason=blocked (higher severity than done), both texts preserved.
  local id2
  id2="$(new_task --backend subagent)"
  cr event "$id2" blocked "missing prod API key" >/dev/null
  cr event "$id2" done "partial work done" >/dev/null
  wait_audit '.task == "'"$id2"'" and .outcome == "host-backend"' 15

  local esc2
  esc2="$(cr second-mate escalations --json | jq -c --arg id "$id2" '[.[] | select(.task == $id)] | last')"
  [ "$(jq -r '.reason' <<<"$esc2")" = "blocked" ]
  [[ "$(jq -r '.summary' <<<"$esc2")" == *"blocked, done"* ]]
  [[ "$(jq -r '.summary' <<<"$esc2")" == *"missing prod API key"* ]]
  [[ "$(jq -r '.summary' <<<"$esc2")" == *"partial work done"* ]]
  cr second-mate stop >/dev/null
}

@test "Review-14 P3-1 regression: out-of-usage and awaiting-input wakes cannot be closed with a note alone" {
  local id1 id2 stub="$BATS_TEST_TMPDIR/sm-r14-p31.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
"$CHARTROOM_BIN" second-mate note "$CHARTROOM_SECOND_MATE_TASK" "noted only without steering or escalating" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id1="$(make_dispatched_task)"
  id2="$(make_dispatched_task)"
  cr second-mate start >/dev/null

  # 1. out-of-usage with note-only judgment must fail-safe auto-escalate as stuck.
  cr event "$id1" agent "out-of-usage: claude usage limit reached; available: codex" >/dev/null
  wait_audit '.task == "'"$id1"'" and .wake_kind == "out-of-usage" and .action == "escalate" and .outcome == "noop-escalated"' 15
  cr second-mate escalations --json | jq -e --arg id "$id1" 'any(.[]; .task == $id and .reason == "stuck" and (.summary | contains("out-of-usage")))'

  # 2. awaiting-input with note-only judgment must fail-safe auto-escalate as stuck.
  cr event "$id2" agent "awaiting-input: interactive credential dialog" >/dev/null
  wait_audit '.task == "'"$id2"'" and .wake_kind == "awaiting-input" and .action == "escalate" and .outcome == "noop-escalated"' 15
  cr second-mate escalations --json | jq -e --arg id "$id2" 'any(.[]; .task == $id and .reason == "stuck" and (.summary | contains("awaiting-input")))'
  cr second-mate stop >/dev/null
}

@test "Review-15 P2-1 regression: crash while holding a probe-only wake (herdr turn-end) replays on XO fallback and on fast restart" {
  use_fake herdr
  export FAKE_HERDR_DIR="$BATS_TEST_TMPDIR/fake-herdr"
  mkdir -p "$FAKE_HERDR_DIR/agents"
  herdr_sock_up
  local stub="$BATS_TEST_TMPDIR/sm-r15-p21.sh"
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
"$CHARTROOM_BIN" second-mate escalate --task "$CHARTROOM_SECOND_MATE_TASK" --reason stuck --summary "replayed-probe-turn-end" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # Helper: create a dispatched herdr:claude task currently working in fake herdr.
  make_herdr_working_task() {
    local tid now
    tid="$(new_task --backend herdr:claude)"
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    set_meta "$tid" ".dispatched = \"$now\" | .herdr_pane = \"w1:p1\" | .herdr_tab = \"w1:t1\""
    echo "w1:p1 w1:t1 working" >"$FAKE_HERDR_DIR/agents/$tid"
    printf '%s' "$tid"
  }

  # Part A: crash (kill -9) during coalesce window -> XO fallback must replay the herdr turn-end wake.
  local id1; id1="$(make_herdr_working_task)"
  export CHARTROOM_SECOND_MATE_COALESCE=60
  cr second-mate start >/dev/null
  local i
  for i in $(seq 1 40); do
    grep -q "^@state:${id1}	working" "$CHARTROOM_HOME/.watch-cursor.second-mate" 2>/dev/null && break
    sleep 0.25
  done
  grep -q "^@state:${id1}	working" "$CHARTROOM_HOME/.watch-cursor.second-mate"
  # Establish XO filtered cursor (@sm=up).
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]

  # Transition fake herdr agent working -> idle (silent turn end without reporting).
  echo "w1:p1 w1:t1 idle" >"$FAKE_HERDR_DIR/agents/$id1"
  wait_event "$id1" 'note: probe: herdr: agent stopped its turn without reporting' 10

  # Wait briefly so second-mate's child watch advances its cursor past the logged probe wake
  # while the supervisor holds it uncommitted in SM_PENDING_FILE (coalesce=60s).
  sleep 1
  local smpid wpid
  smpid="$(cat "$CHARTROOM_HOME/second-mate/service.pid")"
  wpid="$(cat "$CHARTROOM_HOME/second-mate/watch.pid")"
  kill -9 "$smpid" "$wpid" 2>/dev/null || true
  for i in $(seq 1 20); do kill -0 "$smpid" 2>/dev/null || break; sleep 0.1; done

  # XO fallback rewinds to .committed and MUST surface the probe wake (never drop it).
  run cr watch --once --timeout 4
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate down]"* ]]
  [[ "$output" == *"herdr: agent stopped its turn without reporting"* ]]
  cr second-mate stop >/dev/null 2>&1 || true

  # Part B: fast crash-restart (before XO polls) -> restarted second mate replays and handles the probe wake.
  local id2; id2="$(make_herdr_working_task)"
  export CHARTROOM_SECOND_MATE_COALESCE=60
  cr second-mate start >/dev/null
  for i in $(seq 1 40); do
    grep -q "^@state:${id2}	working" "$CHARTROOM_HOME/.watch-cursor.second-mate" 2>/dev/null && break
    sleep 0.25
  done
  grep -q "^@state:${id2}	working" "$CHARTROOM_HOME/.watch-cursor.second-mate"
  echo "w1:p1 w1:t1 idle" >"$FAKE_HERDR_DIR/agents/$id2"
  wait_event "$id2" 'note: probe: herdr: agent stopped its turn without reporting' 10
  sleep 1
  smpid="$(cat "$CHARTROOM_HOME/second-mate/service.pid")"
  wpid="$(cat "$CHARTROOM_HOME/second-mate/watch.pid")"
  kill -9 "$smpid" "$wpid" 2>/dev/null || true
  for i in $(seq 1 20); do kill -0 "$smpid" 2>/dev/null || break; sleep 0.1; done

  # Fast restart with COALESCE=0 (no XO watch in between) must rewind to .committed and judge it!
  export CHARTROOM_SECOND_MATE_COALESCE=0
  cr second-mate start >/dev/null
  wait_audit '.task == "'"$id2"'" and .wake_kind == "turn-ended" and .action == "escalate"' 15
  cr second-mate escalations --json | jq -e --arg id "$id2" 'any(.[]; .task == $id and (.summary | contains("replayed-probe-turn-end")))'
  cr second-mate stop >/dev/null
}

@test "Review-16 P1 daemon regression: cloud/cluster CLIs and unknown programs fast-escalate with 0 stub calls" {
  local rid id calls="$BATS_TEST_TMPDIR/r16-p1-calls.log" stub="$BATS_TEST_TMPDIR/sm-r16-p1.sh"
  rid="$(cr rule add --topic r16-prose "Reviews may run read-only checks outside the worktree")"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
printf '%s\t%s\n' "\$CHARTROOM_SECOND_MATE_TASK" "\${CHARTROOM_SECOND_MATE_PERMIT_ID:-}" >>"$calls"
"\$CHARTROOM_BIN" permit answer "\$CHARTROOM_SECOND_MATE_TASK/\$CHARTROOM_SECOND_MATE_PERMIT_ID" once --by second-mate --ruling "$rid" --note "should never run" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_dispatched_task)"
  : >"$calls"
  cr second-mate start >/dev/null

  write_permit_card "$id" p-16000001 "commander:unlisted" "no rule covers it" "aws ec2 terminate-instances --instance-ids i-0123"
  wait_audit '.task == "'"$id"'" and .ref == "p-16000001" and .tier == "fast-escalate"' 15
  ! grep -q $'\tp-16000001$' "$calls"

  write_permit_card "$id" p-16000002 "commander:unlisted" "no rule covers it" "kubectl -n app delete pod x"
  wait_audit '.task == "'"$id"'" and .ref == "p-16000002" and .tier == "fast-escalate"' 15
  ! grep -q $'\tp-16000002$' "$calls"

  write_permit_card "$id" p-16000003 "commander:unlisted" "no rule covers it" "terraform -chdir=infra destroy -auto-approve"
  wait_audit '.task == "'"$id"'" and .ref == "p-16000003" and .tier == "fast-escalate"' 15
  ! grep -q $'\tp-16000003$' "$calls"

  write_permit_card "$id" p-16000004 "commander:unlisted" "no rule covers it" "totally-unknown-tool --safe"
  wait_audit '.task == "'"$id"'" and .ref == "p-16000004" and .tier == "fast-escalate"' 15
  ! grep -q $'\tp-16000004$' "$calls"

  cr second-mate stop >/dev/null
}

@test "Review-16 P2 regression: lost probe wake survives fast crash-restart and clean stop mid-judgment" {
  local stub="$BATS_TEST_TMPDIR/sm-r16-p2.sh" started="$BATS_TEST_TMPDIR/r16-p2-started"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
if [[ -f "$BATS_TEST_TMPDIR/r16-p2-hang" ]]; then
  touch "$started"
  sleep 20
fi
"\$CHARTROOM_BIN" second-mate escalate --task "\$CHARTROOM_SECOND_MATE_TASK" --reason stuck --summary "handled-lost-probe" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # Part A (R16-A/B): dead headless pid -> pid_watch logs note: lost: -> kill -9 during coalesce ->
  # fast restart (before XO sees down) MUST replay and handle the lost wake!
  local id1; id1="$(new_task --backend headless:claude)"
  local now; now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  set_meta "$id1" ".dispatched = \"$now\" | .pid = 999999"

  export CHARTROOM_SECOND_MATE_COALESCE=60
  cr second-mate start >/dev/null
  # Establish XO filtered cursor (@sm=up).
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]

  wait_event "$id1" 'note: lost: worker process vanished without an exit record \(pid 999999\)' 10
  sleep 1
  local smpid wpid i
  smpid="$(cat "$CHARTROOM_HOME/second-mate/service.pid")"
  wpid="$(cat "$CHARTROOM_HOME/second-mate/watch.pid")"
  kill -9 "$smpid" "$wpid" 2>/dev/null || true
  for i in $(seq 1 20); do kill -0 "$smpid" 2>/dev/null || break; sleep 0.1; done

  # Fast restart with COALESCE=0 (no XO watch in between) must replay the lost note!
  export CHARTROOM_SECOND_MATE_COALESCE=0
  cr second-mate start >/dev/null
  wait_audit '.task == "'"$id1"'" and .wake_kind == "lost" and .action == "escalate"' 15
  cr second-mate escalations --json | jq -e --arg id "$id1" 'any(.[]; .task == $id and (.summary | contains("handled-lost-probe")))'

  # Part B: clean `second-mate stop` while a handler is mid-judgment on a lost wake must escalate it!
  touch "$BATS_TEST_TMPDIR/r16-p2-hang"
  local id2; id2="$(new_task --backend headless:claude)"
  set_meta "$id2" ".dispatched = \"$now\" | .pid = 999998"
  for i in $(seq 1 60); do [[ -f "$started" ]] && break; sleep 0.25; done
  [ -f "$started" ]
  cr second-mate stop >/dev/null
  cr second-mate escalations --json | jq -e --arg id "$id2" 'any(.[]; .task == $id and (.summary | contains("lost")))'
}

@test "Review-16 P3 regression: herdr silent turn-end during second-mate outage surfaces immediately on XO fallback" {
  use_fake herdr
  export FAKE_HERDR_DIR="$BATS_TEST_TMPDIR/fake-herdr-r16p3"
  mkdir -p "$FAKE_HERDR_DIR/agents"
  herdr_sock_up
  local stub="$BATS_TEST_TMPDIR/sm-r16-p3.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$stub"
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  local id; id="$(new_task --backend herdr:claude)"
  local now; now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  set_meta "$id" ".dispatched = \"$now\" | .herdr_pane = \"w1:p1\" | .herdr_tab = \"w1:t1\""
  echo "w1:p1 w1:t1 working" >"$FAKE_HERDR_DIR/agents/$id"

  cr second-mate start >/dev/null
  # Wait for second-mate's child watch to record @state:<id> working in .watch-cursor.second-mate.
  local i
  for i in $(seq 1 40); do
    grep -q "^@state:${id}	working" "$CHARTROOM_HOME/.watch-cursor.second-mate" 2>/dev/null && break
    sleep 0.25
  done
  grep -q "^@state:${id}	working" "$CHARTROOM_HOME/.watch-cursor.second-mate"

  # Establish XO filtered cursor (@sm=up; drops @state lines from .watch-cursor).
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]

  # Outage: kill daemon and transition herdr agent working -> idle while second-mate is down.
  local smpid wpid
  smpid="$(cat "$CHARTROOM_HOME/second-mate/service.pid")"
  wpid="$(cat "$CHARTROOM_HOME/second-mate/watch.pid")"
  kill -9 "$smpid" "$wpid" 2>/dev/null || true
  for i in $(seq 1 20); do kill -0 "$smpid" 2>/dev/null || break; sleep 0.1; done
  echo "w1:p1 w1:t1 idle" >"$FAKE_HERDR_DIR/agents/$id"

  # XO fallback round MUST surface BOTH [second-mate down] AND the herdr silent turn-end wake!
  run cr watch --once --timeout 4
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate down]"* ]]
  [[ "$output" == *"herdr: agent stopped its turn without reporting"* ]]
  cr second-mate stop >/dev/null 2>&1 || true
}

@test "Review-19 P2-1 regression: single daemon per home — SIGSTOP stale daemon refuses start/run, reports running-heartbeat-stale, and exits if heartbeat names another pid" {
  export CHARTROOM_SECOND_MATE_HEARTBEAT=1
  export CHARTROOM_SECOND_MATE_STALE_SECONDS=3
  local stub="$BATS_TEST_TMPDIR/sm-r19-p21.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$stub"
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  cr second-mate start >/dev/null
  local pid1 i
  pid1="$(cat "$CHARTROOM_HOME/second-mate/service.pid")"
  [ "$(cat "$CHARTROOM_HOME/second-mate/run.lock/pid")" = "$pid1" ]

  # SIGSTOP daemon 1 past STALE_SECONDS (exact Cold Review 19 repro).
  kill -STOP "$pid1"
  sleep 4

  # status and doctor must report "running, heartbeat stale" and NOT recommend `second-mate start`.
  run cr second-mate status
  [ "$status" -eq 0 ]
  [[ "$output" == *"running, heartbeat stale"* ]]
  run cr second-mate status --json
  [ "$status" -eq 0 ]
  jq -e --argjson p "$pid1" '.alive == false and .running_stale == true and .pid == $p' <<<"$output"

  run cr doctor
  [[ "$output" == *"running, heartbeat stale"* ]]
  [[ "$output" != *"not running (chartroom second-mate start"* ]]

  # Both `start` and `run` must refuse to launch a duplicate while pid1 is alive.
  run cr second-mate start
  [ "$status" -ne 0 ]
  [[ "$output" == *"running, heartbeat stale"* ]]
  run cr second-mate run
  [ "$status" -eq 0 ]
  [[ "$output" == *"already running"* ]]
  [ "$(cat "$CHARTROOM_HOME/second-mate/run.lock/pid")" = "$pid1" ]

  # Resume daemon 1 and verify one blocked event yields exactly 1 audit row and 1 escalation (no duplicate).
  kill -CONT "$pid1"
  local id; id="$(make_dispatched_task)"
  cr event "$id" blocked "needs decision" >/dev/null
  wait_audit '.task == "'"$id"'" and .wake_kind == "blocked"' 15
  sleep 2
  [ "$(jq -s --arg id "$id" '[.[] | select(.task == $id and .wake_kind == "blocked")] | length' "$CHARTROOM_HOME/second-mate/audit.ndjson")" -eq 1 ]
  [ "$(cr second-mate escalations --json | jq --arg id "$id" '[.[] | select(.task == $id)] | length')" -eq 1 ]

  # If heartbeat.json names another PID, daemon 1 must exit cleanly on its own.
  jq '.pid = 999999' "$CHARTROOM_HOME/second-mate/heartbeat.json" >"$CHARTROOM_HOME/second-mate/heartbeat.json.tmp"
  mv "$CHARTROOM_HOME/second-mate/heartbeat.json.tmp" "$CHARTROOM_HOME/second-mate/heartbeat.json"
  for i in $(seq 1 40); do kill -0 "$pid1" 2>/dev/null || break; sleep 0.25; done
  ! kill -0 "$pid1" 2>/dev/null
  [ ! -d "$CHARTROOM_HOME/second-mate/run.lock" ]
}

@test "Review-19 P3-1, P3-2 and P3-4 regressions: concurrent state bumps lose no updates, failed escalation leaves watermark uncommitted, and heartbeat >= stale is refused" {
  # P3-4: CHARTROOM_SECOND_MATE_HEARTBEAT >= CHARTROOM_SECOND_MATE_STALE_SECONDS is refused.
  run env CHARTROOM_SECOND_MATE_HEARTBEAT=5 CHARTROOM_SECOND_MATE_STALE_SECONDS=5 "$CHARTROOM" second-mate status
  [ "$status" -ne 0 ]
  [[ "$output" == *"must be less than CHARTROOM_SECOND_MATE_STALE_SECONDS"* ]]
  run env CHARTROOM_SECOND_MATE_HEARTBEAT=10 CHARTROOM_SECOND_MATE_STALE_SECONDS=5 "$CHARTROOM" second-mate status
  [ "$status" -ne 0 ]
  [[ "$output" == *"must be less than CHARTROOM_SECOND_MATE_STALE_SECONDS"* ]]

  # P3-1: Concurrent subshells sharing $$ updating per-task state lose 0 updates and produce 0 mv errors.
  local id; id="$(make_dispatched_task)"
  local errlog="$BATS_TEST_TMPDIR/p31-err.log"
  run bash -c '
    set -euo pipefail
    CR_LIB="'"$REPO_ROOT"'/lib"
    CR_BIN="'"$CHARTROOM"'"
    CR_HOME="'"$CHARTROOM_HOME"'"
    CR_VERSION=test
    CR_SECOND_MATE=on
    source "$CR_LIB/core.sh"
    source "$CR_LIB/second-mate.sh"
    pids=()
    for _ in 1 2 3 4 5 6; do
      ( second_mate_state_bump "'"$id"'" review_reworks ) 2>>"'"$errlog"'" &
      pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
    second_mate_state_get "'"$id"'" | jq -r .review_reworks
  '
  [ "$status" -eq 0 ]
  [ "$output" = "6" ]
  [ ! -s "$errlog" ]

  # P3-2: A failed escalation inside second_mate_handle_task is NOT swallowed and leaves .committed untouched.
  cr event "$id" blocked "needs attention" >/dev/null
  local log_sz wf="$BATS_TEST_TMPDIR/p32-wake.txt" stub="$BATS_TEST_TMPDIR/sm-r19-p32.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$stub"
  chmod +x "$stub"
  log_sz=$(($(wc -c <"$(log_of "$id")")))
  printf '[%s] [proj] %s blocked: needs attention\n' "$id" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$wf"
  printf '%s\t0\n' "$id" >"$CHARTROOM_HOME/.watch-cursor.second-mate.committed"

  run env CHARTROOM_SECOND_MATE_CMD="$stub" bash -c '
    set -euo pipefail
    CR_ROOT="'"$REPO_ROOT"'"
    CR_LIB="$CR_ROOT/lib"
    CR_BIN="'"$CHARTROOM"'"
    CR_HOME="'"$CHARTROOM_HOME"'"
    CR_VERSION=test
    CR_SECOND_MATE=on
    source "$CR_LIB/core.sh"
    source "$CR_LIB/store.sh"
    source "$CR_LIB/relay.sh"
    source "$CR_LIB/permit.sh"
    source "$CR_LIB/second-mate.sh"
    load_config
    # Simulate mailbox/store failure on escalation delivery.
    mailbox_put() { return 1; }
    second_mate_handle_task "'"$id"'" "'"$log_sz"'" "'"$wf"'" "" "'"$log_sz"'"
  '
  [ "$status" -ne 0 ]
  # Watermark MUST stay at 0 (never advance to $log_sz past the failed escalation).
  [ "$(awk -F'\t' -v id="$id" '$1 == id { print $2 }' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed")" = "0" ]
  jq -e --arg id "$id" 'any(.[]; .task == $id and .outcome == "escalation-failed")' <(jq -s '.' "$CHARTROOM_HOME/second-mate/audit.ndjson")
}

@test "Review-20 P3-1a regression: usage-limit fail-safe preserves wake text, severity reason, and review parent routing, and leaves watermark uncommitted on failed escalation" {
  local id parent rev log_sz wf="$BATS_TEST_TMPDIR/r20-usage-wake.txt" rwf="$BATS_TEST_TMPDIR/r20-usage-rev.txt"
  id="$(make_dispatched_task)"
  cr event "$id" blocked "needs urgent db choice" >/dev/null
  log_sz=$(($(wc -c <"$(log_of "$id")")))
  printf '[%s] [proj] %s blocked: needs urgent db choice\n' "$id" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$wf"
  printf '%s\t0\n' "$id" >"$CHARTROOM_HOME/.watch-cursor.second-mate.committed"

  # 1a. Usage-limit hit on blocked wake: routes through second_mate_escalate_batch with reason=blocked and wake text.
  run env -u CHARTROOM_SECOND_MATE_CMD bash -c '
    set -euo pipefail
    CR_ROOT="'"$REPO_ROOT"'"
    CR_LIB="$CR_ROOT/lib"
    CR_BIN="'"$CHARTROOM"'"
    CR_HOME="'"$CHARTROOM_HOME"'"
    CR_VERSION=test
    CR_SECOND_MATE=on
    source "$CR_LIB/core.sh"
    source "$CR_LIB/store.sh"
    source "$CR_LIB/relay.sh"
    source "$CR_LIB/permit.sh"
    source "$CR_LIB/second-mate.sh"
    load_config
    usage_agent_out() { return 0; }
    second_mate_handle_task "'"$id"'" "'"$log_sz"'" "'"$wf"'" "" "'"$log_sz"'"
  '
  [ "$status" -eq 0 ]
  cr second-mate escalations --json | jq -e --arg id "$id" 'any(.[]; .task == $id and .reason == "blocked" and (.summary | contains("needs urgent db choice")))'
  [ "$(awk -F'\t' -v id="$id" '$1 == id { print $2 }' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed")" = "$log_sz" ]

  # 1b. Usage-limit hit on cold-review done wake: escalates against the PARENT task with reason=review and wake text.
  parent="$(make_dispatched_task)"
  rev="$(make_dispatched_task)"
  set_meta "$rev" ".review_of = \"$parent\""
  cr event "$rev" done "Rework: 1 finding in router" >/dev/null
  local rsz; rsz=$(($(wc -c <"$(log_of "$rev")")))
  printf '[%s] [proj] %s done: Rework: 1 finding in router\n' "$rev" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$rwf"
  printf '%s\t0\n' "$rev" >>"$CHARTROOM_HOME/.watch-cursor.second-mate.committed"

  run env -u CHARTROOM_SECOND_MATE_CMD bash -c '
    set -euo pipefail
    CR_ROOT="'"$REPO_ROOT"'"
    CR_LIB="$CR_ROOT/lib"
    CR_BIN="'"$CHARTROOM"'"
    CR_HOME="'"$CHARTROOM_HOME"'"
    CR_VERSION=test
    CR_SECOND_MATE=on
    source "$CR_LIB/core.sh"
    source "$CR_LIB/store.sh"
    source "$CR_LIB/relay.sh"
    source "$CR_LIB/permit.sh"
    source "$CR_LIB/second-mate.sh"
    load_config
    usage_agent_out() { return 0; }
    second_mate_handle_task "'"$rev"'" "'"$rsz"'" "'"$rwf"'" "" "'"$rsz"'"
  '
  [ "$status" -eq 0 ]
  cr second-mate escalations --json | jq -e --arg p "$parent" 'any(.[]; .task == $p and .reason == "review" and (.summary | contains("Rework: 1 finding in router")))'

  # 2. Usage-limit hit + mailbox_put failure: returns non-zero, does NOT advance .committed, logs escalation-failed.
  local id2; id2="$(make_dispatched_task)"
  cr event "$id2" decision "pick storage backend" >/dev/null
  local sz2 wf2="$BATS_TEST_TMPDIR/r20-usage-fail.txt"
  sz2=$(($(wc -c <"$(log_of "$id2")")))
  printf '[%s] [proj] %s decision: pick storage backend\n' "$id2" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$wf2"
  printf '%s\t0\n' "$id2" >>"$CHARTROOM_HOME/.watch-cursor.second-mate.committed"

  run env -u CHARTROOM_SECOND_MATE_CMD bash -c '
    set -euo pipefail
    CR_ROOT="'"$REPO_ROOT"'"
    CR_LIB="$CR_ROOT/lib"
    CR_BIN="'"$CHARTROOM"'"
    CR_HOME="'"$CHARTROOM_HOME"'"
    CR_VERSION=test
    CR_SECOND_MATE=on
    source "$CR_LIB/core.sh"
    source "$CR_LIB/store.sh"
    source "$CR_LIB/relay.sh"
    source "$CR_LIB/permit.sh"
    source "$CR_LIB/second-mate.sh"
    load_config
    usage_agent_out() { return 0; }
    mailbox_put() { return 1; }
    second_mate_handle_task "'"$id2"'" "'"$sz2"'" "'"$wf2"'" "" "'"$sz2"'"
  '
  [ "$status" -ne 0 ]
  [ "$(awk -F'\t' -v id="$id2" '$1 == id { print $2 }' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed")" = "0" ]
  jq -e --arg id "$id2" 'any(.[]; .task == $id and .outcome == "escalation-failed")' <(jq -s '.' "$CHARTROOM_HOME/second-mate/audit.ndjson")
}

@test "Review-20 P3-1b regression: lock-timeout fail-safe keeps wake file intact and leaves watermark uncommitted when escalation fails" {
  local id log_sz wf="$BATS_TEST_TMPDIR/r20-lock-fail.txt"
  id="$(make_dispatched_task)"
  cr event "$id" blocked "waiting on approval" >/dev/null
  log_sz=$(($(wc -c <"$(log_of "$id")")))
  printf '[%s] [proj] %s blocked: waiting on approval\n' "$id" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$wf"
  printf '%s\t0\n' "$id" >"$CHARTROOM_HOME/.watch-cursor.second-mate.committed"
  # Hold .sm-lock with our own live PID so second_mate_task_lock times out after 1s.
  ln -s "$$" "$CHARTROOM_HOME/tasks/$id/.sm-lock"

  run env CHARTROOM_SECOND_MATE_LOCK_TIMEOUT=1 bash -c '
    set -euo pipefail
    CR_ROOT="'"$REPO_ROOT"'"
    CR_LIB="$CR_ROOT/lib"
    CR_BIN="'"$CHARTROOM"'"
    CR_HOME="'"$CHARTROOM_HOME"'"
    CR_VERSION=test
    CR_SECOND_MATE=on
    source "$CR_LIB/core.sh"
    source "$CR_LIB/store.sh"
    source "$CR_LIB/relay.sh"
    source "$CR_LIB/permit.sh"
    source "$CR_LIB/second-mate.sh"
    load_config
    mailbox_put() { return 1; }
    second_mate_handle_task "'"$id"'" "'"$log_sz"'" "'"$wf"'" "" "'"$log_sz"'"
  '
  rm -f "$CHARTROOM_HOME/tasks/$id/.sm-lock"
  [ "$status" -ne 0 ]
  # Wake file MUST remain intact for the supervisor fallback/breaking backstop.
  [ -s "$wf" ]
  # Watermark MUST stay at 0.
  [ "$(awk -F'\t' -v id="$id" '$1 == id { print $2 }' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed")" = "0" ]
  jq -e --arg id "$id" 'any(.[]; .task == $id and .outcome == "escalation-failed")' <(jq -s '.' "$CHARTROOM_HOME/second-mate/audit.ndjson")
}

@test "Review-21 P3-1 regression: second_mate_is_plan_ask matches decision body only, not task id containing 'plan'" {
  local stub="$BATS_TEST_TMPDIR/sm-r21-p31.sh" calls="$BATS_TEST_TMPDIR/r21-p31-calls.log"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "\$CHARTROOM_SECOND_MATE_TASK" >>"$calls"
"\$CHARTROOM_BIN" second-mate escalate --task "\$CHARTROOM_SECOND_MATE_TASK" --reason decision --summary "judged-not-plan-ask" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  local id
  TITLE="Plan the cutover" id="$(make_dispatched_task)"
  [[ "$id" == *plan* ]]
  set_meta "$id" '.plan_gate = 1'
  printf '# Cutover Plan\n' >"$CHARTROOM_HOME/tasks/$id/plan.md"

  : >"$calls"
  cr second-mate start >/dev/null

  # Regular technical decision on a plan-gated task whose id contains 'plan' must reach judgment (NOT fast-escalate as plan ask).
  cr event "$id" decision "should I use pg 15 or 16?" >/dev/null
  wait_audit '.task == "'"$id"'" and .wake_kind == "decision" and .tier == "judge"' 15
  grep -qx "$id" "$calls"
  cr second-mate escalations --json | jq -e --arg id "$id" 'any(.[]; .task == $id and (.summary | contains("judged-not-plan-ask")))'

  # A real plan decision on the same task still fast-escalates with 0 additional stub calls.
  local before_calls; before_calls=$(wc -l <"$calls")
  cr event "$id" decision "plan ready for approval — cutover steps in plan.md" >/dev/null
  wait_audit '.task == "'"$id"'" and .wake_kind == "decision" and .tier == "fast-escalate"' 15
  [ "$(wc -l <"$calls")" -eq "$before_calls" ]
  cr second-mate escalations --json | jq -e --arg id "$id" 'any(.[]; .task == $id and (.summary | contains("Plan ready for approval")))'
  cr second-mate stop >/dev/null
}

@test "Follow-up 1 (Review-23 P2-1 / Review-21 P3-3): retry-card tell reaches busy worker, failed tell escalates, and policy allows do not falsely abort stale steer" {
  local rid id now_s off
  rid="$(cr rule add --topic busy-retry "Allow echo retry calls")"
  now_s="$(date +%s)"

  write_retry_card() { # <task> <p-id>
    mkdir -p "$CHARTROOM_HOME/permits/$1"
    jq -n --arg id "$2" --arg task "$1" --argjson now "$now_s" '
      {id:$id, task:$task, created:($now|todate), created_epoch:$now, expires_epoch:($now+600),
       event:"denied", blocking:false, tool:"Bash", input:{command:"echo retry-ok"}, sig:"s1",
       desc:"Bash \"echo retry-ok\"", cwd:"", why:"", rule:"commander:unlisted", reason:"",
       pattern:"echo:*"}' >"$CHARTROOM_HOME/permits/$1/$2.json"
    printf '%s permit: asks %s: allow a retry of Bash "echo retry-ok"\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" >>"$(log_of "$1")"
  }

  # 1. Busy worker logs policy-allow, progress, and a new permit: asks AFTER SNAP_OFF:
  #    second-mate retry answer MUST still deliver the tell steer (not drop as stale).
  local ev_label ev_line cid
  for ev_label in policy-allow progress new-asks; do
    id="$(make_steerable_task)"
    cid="p-$(printf '%04x%04x' "$RANDOM" "$RANDOM")"
    write_retry_card "$id" "$cid"
    off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
    case "$ev_label" in
      policy-allow) ev_line='permit: allowed Bash "ls" by policy (local:bash)' ;;
      progress) ev_line='progress: still working on next step' ;;
      new-asks) ev_line='permit: asks p-0000f00d: Bash "make"' ;;
    esac
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ev_line" >>"$(log_of "$id")"
    CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_SNAP_OFF="$off" \
      run cr permit answer "$id/$cid" once --by second-mate --ruling "$rid"
    [ "$status" -eq 0 ] || { echo "[$ev_label] answer failed: $output"; false; }
    grep -q 'steered: \[second-mate\] The second mate (under ruling '"$rid"') allowed' "$(log_of "$id")" || {
      echo "[$ev_label] tell was NOT delivered:"; cat "$(log_of "$id")"; false;
    }
    ! grep -q "could not tell the worker about $cid" "$(log_of "$id")"
  done

  # 2. When tell delivery genuinely fails (mid-run command worker refuses steer),
  #    second-mate logs the note AND emits an escalation to the XO (zero silent drops).
  local busy_id busy_pid
  busy_id="$(new_task --backend command --command "sleep 20")"
  cr worktree "$busy_id" >/dev/null
  cr dispatch "$busy_id" >/dev/null
  busy_pid="$(meta_of "$busy_id" pid)"
  cid="p-dead0001"
  write_retry_card "$busy_id" "$cid"
  off="$(wc -c <"$(log_of "$busy_id")" | tr -d ' ')"
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$busy_id" CHARTROOM_SECOND_MATE_SNAP_OFF="$off" \
    run cr permit answer "$busy_id/$cid" once --by second-mate --ruling "$rid"
  kill -TERM "$busy_pid" 2>/dev/null || true
  [ "$status" -eq 0 ]
  grep -q "could not tell the worker about $cid" "$(log_of "$busy_id")"
  cr second-mate escalations --json | jq -e --arg id "$busy_id" --arg cid "$cid" \
    'any(.[]; .task == $id and .ref == $cid and (.summary | contains("could not deliver steer")))'

  # 3. Routine policy-allowed lines do NOT falsely preempt normal second-mate --if-unchanged steers,
  #    while a real card answer (permit: allowed p-...) STILL preempts with exit 78.
  id="$(make_steerable_task)"
  off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  printf '%s permit: allowed Bash "ls" by policy (local:bash)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_SNAP_OFF="$off" \
    run cr steer "$id" --by second-mate --if-unchanged "$off" "nudge after policy allow"
  [ "$status" -eq 0 ]
  grep -q 'steered: \[second-mate\] nudge after policy allow' "$(log_of "$id")"

  off="$(wc -c <"$(log_of "$id")" | tr -d ' ')"
  printf '%s permit: allowed p-11223344 once by commander (via terminal): Bash "ls"\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_SNAP_OFF="$off" \
    run cr steer "$id" --by second-mate --if-unchanged "$off" "stale after commander card answer"
  [ "$status" -eq 78 ]
}

@test "Follow-up 2 (Review-22 P2-3 / Review-21 P3-2): workers steered by judgment survive stop and timeout, and cold-review launches survive watch restart" {
  local id stub="$BATS_TEST_TMPDIR/sm-detach-steer.sh" steered_dir="$BATS_TEST_TMPDIR/steered-flags" wpid="" i
  mkdir -p "$steered_dir"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
"\$CHARTROOM_BIN" steer "\$CHARTROOM_SECOND_MATE_TASK" --by second-mate --if-unchanged "\$CHARTROOM_SECOND_MATE_SNAP_OFF" "keep going" >/dev/null
touch "$steered_dir/\$CHARTROOM_SECOND_MATE_TASK"
sleep 30
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # 1. Worker started by a second-mate steer survives `second-mate stop` killing the in-flight judgment.
  id="$(new_task --backend command --command "sleep 25")"
  cr worktree "$id" >/dev/null
  set_meta "$id" '.dispatched = "2026-12-01T00:00:00Z"'
  cr event "$id" progress "working" >/dev/null
  cr second-mate start >/dev/null

  cr event "$id" decision "should I run the next step?" >/dev/null
  for i in $(seq 1 40); do [[ -f "$steered_dir/$id" ]] && break; sleep 0.25; done
  [ -f "$steered_dir/$id" ]
  wpid="$(meta_of "$id" pid)"
  [[ "$wpid" =~ ^[0-9]+$ ]]
  kill -0 "$wpid" 2>/dev/null

  cr second-mate stop >/dev/null
  sleep 1
  # Steered worker MUST still be alive after second-mate stop killed the judgment pgid!
  kill -0 "$wpid" 2>/dev/null || { echo "worker pid $wpid died when second-mate stopped"; false; }
  kill -TERM "$wpid" 2>/dev/null || true

  # 2. Same worker also survives a judgment timeout (second_mate_run_bounded alarm).
  export CHARTROOM_SECOND_MATE_TIMEOUT=5
  local id2 wpid2
  id2="$(new_task --backend command --command "sleep 25")"
  cr worktree "$id2" >/dev/null
  set_meta "$id2" '.dispatched = "2026-12-01T00:00:00Z"'
  cr event "$id2" progress "working" >/dev/null
  cr second-mate start >/dev/null

  cr event "$id2" decision "run step 2?" >/dev/null
  for i in $(seq 1 40); do [[ -f "$steered_dir/$id2" ]] && break; sleep 0.25; done
  [ -f "$steered_dir/$id2" ]
  wpid2="$(meta_of "$id2" pid)"
  [[ "$wpid2" =~ ^[0-9]+$ ]]
  wait_audit '.task == "'"$id2"'" and .wake_kind == "decision"' 15
  sleep 1
  kill -0 "$wpid2" 2>/dev/null || { echo "worker pid $wpid2 died when judgment timed out"; false; }
  kill -TERM "$wpid2" 2>/dev/null || true
  cr second-mate stop >/dev/null

  # 3. Review-21 P3-2: review_kick spawns review-sync detached from the watch process tree
  #    so sm_stop_watch / kill_tree on the watch never kills an in-flight cold-review launch.
  local fake_cr="$BATS_TEST_TMPDIR/fake-review-cr" rpid_file="$BATS_TEST_TMPDIR/review-sync.pid" rpid="" wshell=""
  cat >"$fake_cr" <<FCR
#!/usr/bin/env bash
echo "\$\$" >"$rpid_file"
sleep 15
FCR
  chmod +x "$fake_cr"
  local root; root="$(cd "$(dirname "$CHARTROOM")/.." && pwd)"
  local rt; rt="$(make_dispatched_task)"
  set_meta "$rt" '.kind = "ship" | .review_gate = 1 | .review_required = 1 | .review_pending = 1'
  cr event "$rt" done "finished work" >/dev/null
  # Run review_kick inside a subshell playing the role of SM_WATCH_PID, then kill_tree that subshell.
  bash -c '
    CR_ROOT="'"$root"'"
    CR_LIB="$CR_ROOT/lib"
    CR_BIN="'"$fake_cr"'"
    CR_HOME="'"$CHARTROOM_HOME"'"
    source "$CR_LIB/core.sh"
    source "$CR_LIB/store.sh"
    source "$CR_LIB/spread.sh"
    load_config
    state_of() { echo review; }
    review_kick "'"$rt"'"
    sleep 15
  ' &
  wshell=$!
  for i in $(seq 1 30); do [[ -s "$rpid_file" ]] && break; sleep 0.1; done
  pkill -TERM -P "$wshell" 2>/dev/null || true
  kill -TERM "$wshell" 2>/dev/null || true
  wait "$wshell" 2>/dev/null || true
  [ -s "$rpid_file" ]
  rpid="$(cat "$rpid_file")"
  sleep 0.5
  kill -0 "$rpid" 2>/dev/null || { echo "review-sync pid $rpid died when watch was killed"; false; }
  kill -TERM "$rpid" 2>/dev/null || true
}

@test "Follow-up 4 (Review-23 P3-1 / Review-21 P3-5): atomic stale-lock takeover prevents concurrent lost updates across state/committed/audit locks" {
  local root id dead_pid=999998
  root="$(cd "$(dirname "$CHARTROOM")/.." && pwd)"
  id="$(make_dispatched_task)"

  # 1. Seed a stale .sm-state.lock (dead PID) and race 6 concurrent state bumps against it:
  #    every bump must serialize cleanly with zero lost updates (final done_bounces == 6).
  ln -s "$dead_pid" "$CHARTROOM_HOME/tasks/$id/.sm-state.lock"
  run bash -c '
    set -euo pipefail
    CR_ROOT="'"$root"'"
    CR_LIB="$CR_ROOT/lib"
    CR_BIN="'"$CHARTROOM"'"
    CR_HOME="'"$CHARTROOM_HOME"'"
    source "$CR_LIB/core.sh"
    source "$CR_LIB/store.sh"
    source "$CR_LIB/relay.sh"
    source "$CR_LIB/second-mate.sh"
    load_config
    pids=()
    for _ in 1 2 3 4 5 6; do
      ( second_mate_state_bump "'"$id"'" done_bounces ) &
      pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
  '
  [ "$status" -eq 0 ]
  [ "$(jq -r .done_bounces "$CHARTROOM_HOME/tasks/$id/second-mate-state.json")" -eq 6 ]
  [ ! -e "$CHARTROOM_HOME/tasks/$id/.sm-state.lock" ]

  # 2. Legacy stale mkdir .committed.lock and .audit.lock with dead PID are atomically taken over and replaced.
  mkdir -p "$CHARTROOM_HOME/second-mate/.committed.lock" "$CHARTROOM_HOME/second-mate/.audit.lock"
  printf '%s\n' "$dead_pid" >"$CHARTROOM_HOME/second-mate/.committed.lock/pid"
  printf '%s\n' "$dead_pid" >"$CHARTROOM_HOME/second-mate/.audit.lock/pid"
  run bash -c '
    set -euo pipefail
    CR_ROOT="'"$root"'"
    CR_LIB="$CR_ROOT/lib"
    CR_BIN="'"$CHARTROOM"'"
    CR_HOME="'"$CHARTROOM_HOME"'"
    source "$CR_LIB/core.sh"
    source "$CR_LIB/store.sh"
    source "$CR_LIB/relay.sh"
    source "$CR_LIB/second-mate.sh"
    load_config
    pids=()
    for off in 100 200 300 400; do
      ( second_mate_commit_offset "'"$id"'" "$off" ) &
      pids+=($!)
    done
    for i in 1 2 3 4; do
      ( second_mate_audit_append "{\"ts\":\"2026-12-01T00:00:00Z\",\"task\":\"'"$id"'\",\"n\":$i}" ) &
      pids+=($!)
    done
    for p in "${pids[@]}"; do wait "$p"; done
  '
  [ "$status" -eq 0 ]
  [ "$(awk -F'\t' -v id="$id" '$1 == id { print $2 }' "$CHARTROOM_HOME/.watch-cursor.second-mate.committed")" = "400" ]
  [ "$(wc -l <"$CHARTROOM_HOME/second-mate/audit.ndjson" | tr -d ' ')" -eq 4 ]
  [ ! -e "$CHARTROOM_HOME/second-mate/.committed.lock" ]
  [ ! -e "$CHARTROOM_HOME/second-mate/.audit.lock" ]

  # 3. PR 66 Review P3-2: a stale lock pointing at PID 1 (another user's live process -> EPERM)
  #    is treated as dead and taken over promptly without spinning.
  ln -s 1 "$CHARTROOM_HOME/tasks/$id/.sm-state.lock"
  run bash -c '
    set -euo pipefail
    CR_ROOT="'"$root"'"
    CR_LIB="$CR_ROOT/lib"
    CR_BIN="'"$CHARTROOM"'"
    CR_HOME="'"$CHARTROOM_HOME"'"
    source "$CR_LIB/core.sh"
    source "$CR_LIB/store.sh"
    source "$CR_LIB/relay.sh"
    source "$CR_LIB/second-mate.sh"
    load_config
    second_mate_state_bump "'"$id"'" done_bounces
  '
  [ "$status" -eq 0 ]
  [ "$(jq -r .done_bounces "$CHARTROOM_HOME/tasks/$id/second-mate-state.json")" -eq 7 ]
  [ ! -e "$CHARTROOM_HOME/tasks/$id/.sm-state.lock" ]
}

@test "Follow-up 5 (Review-21 P3-4 / Review-22 P3-2 / PR 66 Review P3-1): sandbox denies dotfiles, secret globs, *.env reads, and mismatched chartroom binaries" {
  local id wt out
  id="$(make_dispatched_task)"
  wt="$(meta_of "$id" worktree)"

  # Grep with glob targeting dotfiles, .env variants, or secret files/globs
  for g in ".env" ".env*" ".ENV*" ".e*" ".en?" ".[e]nv" "{.env,x}" "*env*" "**/.e*" "**/.env*" "*.pem" "*.pe?" "*.[p]em" ".npmrc" ".npm*" "id_*" "credentials.*" "../*" "/etc/*"; do
    out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook \
      <<<"$(jq -cn --arg p "$wt" --arg g "$g" '{tool_name:"Grep",tool_input:{path:$p,pattern:"SECRET",glob:$g}}')")"
    [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ] || { echo "Grep glob [$g] unexpectedly allowed: $out"; false; }
  done

  # Glob with pattern targeting dotfiles, .env variants, secrets, or absolute/tilde paths
  for pat in ".env*" ".e*" "**/.e*" "**/.env*" "*env*" "**/{.env,x}" "**/*.p?m" "**/id_*" "*.pem" "credentials.json" "/etc/*" "~/foo"; do
    out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook \
      <<<"$(jq -cn --arg p "$wt" --arg pat "$pat" '{tool_name:"Glob",tool_input:{path:$p,pattern:$pat}}')")"
    [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ] || { echo "Glob pattern [$pat] unexpectedly allowed: $out"; false; }
  done

  # Read targeting nested/uppercase .env, *.env, .envrc, and other secret files inside worktree
  for f in "$wt/config/prod.env" "$wt/.env.local" "$wt/secrets/.envrc" "$wt/sub/.env.local" "$wt/.ENV" "$wt/.npmrc" "$wt/certs/key.pem" "$wt/credentials.json"; do
    out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook \
      <<<"$(jq -cn --arg p "$f" '{tool_name:"Read",tool_input:{file_path:$p}}')")"
    [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ] || { echo "Read [$f] unexpectedly allowed: $out"; false; }
  done

  # Positive controls: legitimate code reads, greps, and globs still allowed
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook \
    <<<"$(jq -cn --arg p "$wt" '{tool_name:"Grep",tool_input:{path:$p,pattern:"NODE_ENV",glob:"*.ts"}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook \
    <<<"$(jq -cn --arg p "$wt" '{tool_name:"Glob",tool_input:{path:$p,pattern:"**/*.sh"}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]
  out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook \
    <<<"$(jq -cn --arg p "$wt/src/env.ts" '{tool_name:"Read",tool_input:{file_path:$p}}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]

  # Review-24 P3-3: Grep with type="env"/"dotenv"/"pem" is also denied.
  for gt in env dotenv pem; do
    out="$(CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook \
      <<<"$(jq -cn --arg p "$wt" --arg t "$gt" '{tool_name:"Grep",tool_input:{path:$p,pattern:".",type:$t}}')")"
    [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ] || { echo "Grep type [$gt] unexpectedly allowed: $out"; false; }
  done

  # Review-24 P3-2: bare `chartroom` is denied when PATH resolves it to a different binary than CR_BIN,
  # and allowed when dirname(CR_BIN) is first on PATH (as second_mate_run_judgment sets).
  local alt_dir="$BATS_TEST_TMPDIR/alt-bin"
  mkdir -p "$alt_dir"
  printf '#!/usr/bin/env bash\necho bogus\n' >"$alt_dir/chartroom"
  chmod +x "$alt_dir/chartroom"
  out="$(PATH="$alt_dir:$PATH" CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook \
    <<<'{"tool_name":"Bash","tool_input":{"command":"chartroom status"}}')"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = deny ]
  [[ "$out" == *"does not match this service binary"* ]]

  out="$(PATH="$(dirname "$CHARTROOM"):$alt_dir:$PATH" CHARTROOM_SECOND_MATE_TASK="$id" cr second-mate hook \
    <<<'{"tool_name":"Bash","tool_input":{"command":"chartroom status"}}')"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]
}

@test "Follow-up 6 (flap mitigation): raised default watch hang threshold (180s) and watch --once holds brief [second-mate down] without waking XO" {
  local stub="$BATS_TEST_TMPDIR/sm-flap.sh" id
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  # 1. Default watch_stale_secs (when CHARTROOM_SECOND_MATE_WATCH_STALE_SECONDS is unset)
  #    is at least 180s (not 45s), so a brief ~10s stall on a loaded machine does NOT restart the watch.
  unset CHARTROOM_SECOND_MATE_WATCH_STALE_SECONDS
  local id1; id1="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  local wpid1; wpid1="$(cat "$CHARTROOM_HOME/second-mate/watch.pid")"
  [[ "$wpid1" =~ ^[0-9]+$ ]]
  # Freeze child watch for 13s (longer than the old max(STALE, 10) = 10s threshold, well below
  # the new 180s hang threshold): supervisor MUST NOT declare it hung or restart it.
  kill -STOP "$wpid1"
  sleep 13
  kill -CONT "$wpid1"
  [ "$(cat "$CHARTROOM_HOME/second-mate/watch.pid")" = "$wpid1" ]
  ! grep -q "child watch .* hung" "$CHARTROOM_HOME/second-mate/service.log"
  cr second-mate stop >/dev/null

  # 2. watch --once holds a brief [second-mate down] for CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS
  #    when the daemon comes back within the hold -> ZERO XO wakes (no [second-mate down], no [second-mate back]).
  export CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS=6
  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  # Establish XO cursor (@sm=up).
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  grep -qx $'@sm\tup' "$CHARTROOM_HOME/.watch-cursor"

  # Stop daemon briefly, start watch --once in background, and bring daemon back after 2s (within 6s hold):
  # watch --once MUST NOT wake with [second-mate down] or [second-mate back], and must time out cleanly (124).
  cr second-mate stop >/dev/null
  local wout="$BATS_TEST_TMPDIR/hold-ok.out" wrc="$BATS_TEST_TMPDIR/hold-ok.rc"
  ( local rc=0; cr watch --once --timeout 5 >"$wout" 2>&1 || rc=$?; echo "$rc" >"$wrc" ) 3>&- &
  local w_pid=$!
  sleep 1
  cr second-mate start >/dev/null
  wait "$w_pid" || true
  [ "$(cat "$wrc")" -eq 124 ]
  ! grep -q '\[second-mate down\]' "$wout"
  ! grep -q '\[second-mate back\]' "$wout"
  grep -qx $'@sm\tup' "$CHARTROOM_HOME/.watch-cursor"
  ! grep -q '^@sm_down' "$CHARTROOM_HOME/.watch-cursor"

  # 3. Sustained outage past CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS DOES wake XO with [second-mate down],
  #    rewinds to .committed, and delivers events logged during the hold!
  export CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS=3
  cr second-mate stop >/dev/null
  cr event "$id" decision "MARKER-during-sustained-outage" >/dev/null
  run cr watch --once --timeout 8
  [ "$status" -eq 0 ]
  [[ "$output" == *"[second-mate down]"* ]]
  [[ "$output" == *"MARKER-during-sustained-outage"* ]]
  grep -qx $'@sm\tdown' "$CHARTROOM_HOME/.watch-cursor"
}

@test "multi-agent fallback: when claude is out of usage, second mate falls back across codex, agy, and grok and exposes chain in status and doctor" {
  local rid id fake_bin="$BATS_TEST_TMPDIR/fake-agents" claude_called="$BATS_TEST_TMPDIR/claude-called"
  mkdir -p "$fake_bin"
  rid="$(cr rule add --topic pytest-ok "Allow running pytest checks outside the worktree")"

  # Stub claude: signed in, records marker if invoked for -p
  cat >"$fake_bin/claude" <<STUB
#!/usr/bin/env bash
if [[ "\${1:-}" == auth && "\${2:-}" == status ]]; then
  echo '{"loggedIn":true}'
  exit 0
fi
touch "$claude_called"
exit 1
STUB

  # Stub codex: signed in, verifies tightened flags + RUN=1, returns JSONL with structured permit_answer
  cat >"$fake_bin/codex" <<STUB
#!/usr/bin/env bash
if [[ "\${1:-}" == login && "\${2:-}" == status ]]; then
  exit 0
fi
[[ "\${CHARTROOM_SECOND_MATE_RUN:-}" == 1 ]] || exit 2
[[ " \$* " == *" --ignore-user-config "* && " \$* " == *" features.shell_tool=false "* && " \$* " == *" mcp_servers={} "* ]] || exit 3
prompt="\$(cat)"
card="\$(grep -oE 'p-[0-9a-f]{4,16}' <<<"\$prompt" | head -n 1)"
printf '{"type":"thread.started","thread_id":"t-1"}\n'
jq -cn --arg c "\$card" --arg r "$rid" '{
  type: "item.completed",
  item: {id: "i-1", type: "agent_message", text: ({actions: [{kind: "permit_answer", card: \$c, decision: "once", ruling: \$r, note: "covered by codex fallback"}]} | tojson)}
}'
printf '{"type":"turn.completed","usage":{"input_tokens":420,"cached_input_tokens":100,"output_tokens":35}}\n'
STUB

  # Stub agy: signed in, verifies --mode plan --sandbox, workspace deny-all hook, and RUN=1
  cat >"$fake_bin/agy" <<STUB
#!/usr/bin/env bash
if [[ "\${1:-}" == models ]]; then
  echo "gemini-2.5-pro"
  exit 0
fi
[[ "\${CHARTROOM_SECOND_MATE_RUN:-}" == 1 ]] || exit 2
[[ " \$* " == *" --mode plan "* && " \$* " == *" --sandbox "* && -s ".agents/hooks.json" ]] || exit 3
prompt="\$*"
card="\$(grep -oE 'p-[0-9a-f]{4,16}' <<<"\$prompt" | head -n 1)"
jq -cn --arg c "\$card" --arg r "$rid" '{
  status: "SUCCESS",
  response: ({actions: [{kind: "permit_answer", card: \$c, decision: "once", ruling: \$r, note: "covered by agy fallback"}]} | tojson),
  usage: {input_tokens: 310, cache_read_tokens: 50, output_tokens: 28}
}'
STUB

  # Stub grok: signed in, verifies --disable-web-search, --deny, and RUN=1
  cat >"$fake_bin/grok" <<STUB
#!/usr/bin/env bash
if [[ "\${1:-}" == models ]]; then
  echo "grok-4"
  exit 0
fi
[[ "\${CHARTROOM_SECOND_MATE_RUN:-}" == 1 ]] || exit 2
[[ " \$* " == *" --disable-web-search "* && " \$* " == *" --tools "* && " \$* " == *" --deny "* ]] || exit 3
prompt="\$(cat)"
card="\$(grep -oE 'p-[0-9a-f]{4,16}' <<<"\$prompt" | head -n 1)"
jq -cn --arg c "\$card" --arg r "$rid" '{
  text: ({actions: [{kind: "permit_answer", card: \$c, decision: "once", ruling: \$r, note: "covered by grok fallback"}]} | tojson),
  stopReason: "end_turn",
  usage: {input_tokens: 250, cache_read_input_tokens: 0, output_tokens: 22},
  total_cost_usd: 0.003
}'
STUB
  chmod +x "$fake_bin/claude" "$fake_bin/codex" "$fake_bin/agy" "$fake_bin/grok"

  unset CHARTROOM_SECOND_MATE_CMD
  export PATH="$fake_bin:$PATH"
  export CHARTROOM_SECOND_MATE_AGENTS="claude,codex,agy,grok"
  export CHARTROOM_SECOND_MATE_PERMIT_MODEL="sonnet"

  # Mark claude out of usage
  cr usage record claude --hit-limit --message "You've hit your 5-hour limit" >/dev/null

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null

  # Status & doctor expose the active fallback list and permit model
  run cr second-mate status
  [ "$status" -eq 0 ]
  [[ "$output" == *"agents: claude (out), codex, agy, grok"* ]]
  [[ "$output" == *"permit: sonnet"* ]]
  run cr second-mate status --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.agents | join(",")' <<<"$output")" = "claude,codex,agy,grok" ]
  [ "$(jq -r '.permit_model' <<<"$output")" = "sonnet" ]
  run cr doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"agents=claude (out), codex, agy, grok"* ]]
  [[ "$output" == *"permit_model=sonnet"* ]]

  # 1. Claude out -> automatically falls back to codex (no escalation!)
  write_permit_card "$id" p-fa000001 "commander:unlisted" "no rule covers it" "pytest /var/tmp/other"
  wait_audit '.task == "'"$id"'" and .ref == "p-fa000001" and .agent == "codex" and .action == "permit_once" and .outcome == "ok"'
  [ ! -e "$claude_called" ]
  [ "$(cr permit show "$id/p-fa000001" | jq -r '"\(.answer.by) \(.answer.ruling)"')" = "second-mate $rid" ]
  [ "$(cr second-mate escalations --json | jq length)" -eq 0 ]

  # 2. Mark codex out too -> automatically falls back to agy
  cr usage record codex --hit-limit --message "You've hit your usage limit." >/dev/null
  write_permit_card "$id" p-fa000002 "commander:unlisted" "no rule covers it" "pytest /var/tmp/other2"
  wait_audit '.task == "'"$id"'" and .ref == "p-fa000002" and .agent == "agy" and .action == "permit_once" and .outcome == "ok"'
  [ "$(cr permit show "$id/p-fa000002" | jq -r '"\(.answer.by) \(.answer.ruling)"')" = "second-mate $rid" ]

  # 3. Mark agy out too -> automatically falls back to grok
  cr usage record agy --hit-limit --message "RESOURCE_EXHAUSTED: individual quota reached" >/dev/null
  write_permit_card "$id" p-fa000003 "commander:unlisted" "no rule covers it" "pytest /var/tmp/other3"
  wait_audit '.task == "'"$id"'" and .ref == "p-fa000003" and .agent == "grok" and .action == "permit_once" and .outcome == "ok"'
  [ "$(cr permit show "$id/p-fa000003" | jq -r '"\(.answer.by) \(.answer.ruling)"')" = "second-mate $rid" ]
  [ "$(cr second-mate escalations --json | jq length)" -eq 0 ]
}

@test "multi-agent fallback: runtime rate-limit error mid-run records usage hit and immediately retries next agent" {
  local rid id fake_bin="$BATS_TEST_TMPDIR/fake-retry" claude_args="$BATS_TEST_TMPDIR/claude.args" claude_cnt="$BATS_TEST_TMPDIR/claude.cnt" codex_env="$BATS_TEST_TMPDIR/codex.env"
  mkdir -p "$fake_bin"
  echo 0 >"$claude_cnt"
  rid="$(cr rule add --topic lint-ok "Allow running ruff checks outside worktree")"

  # Stub claude: signed in, fails mid-run with a Claude 5-hour usage-limit JSON error
  cat >"$fake_bin/claude" <<STUB
#!/usr/bin/env bash
if [[ "\${1:-}" == auth && "\${2:-}" == status ]]; then
  echo '{"loggedIn":true}'
  exit 0
fi
printf '%s\n' "\$*" >>"$claude_args"
c="\$(cat "$claude_cnt")"; echo "\$((c + 1))" >"$claude_cnt"
echo '{"type":"result","is_error":true,"subtype":"error","result":"You'\''ve hit your 5-hour limit · resets in 2 hours"}'
exit 1
STUB

  # Stub codex: signed in, handles the fallback retry with structured JSON and records RUN fence env
  cat >"$fake_bin/codex" <<STUB
#!/usr/bin/env bash
if [[ "\${1:-}" == login && "\${2:-}" == status ]]; then
  exit 0
fi
printf 'RUN=%s\n' "\${CHARTROOM_SECOND_MATE_RUN:-}" >"$codex_env"
prompt="\$(cat)"
card="\$(grep -oE 'p-[0-9a-f]{4,16}' <<<"\$prompt" | head -n 1)"
jq -cn --arg c "\$card" --arg r "$rid" '{
  type: "item.completed",
  item: {id: "i-1", type: "agent_message", text: ({actions: [{kind: "permit_answer", card: \$c, decision: "once", ruling: \$r, note: "retried on codex after claude limit"}]} | tojson)}
}'
printf '{"type":"turn.completed","usage":{"input_tokens":500,"cached_input_tokens":0,"output_tokens":40}}\n'
STUB
  chmod +x "$fake_bin/claude" "$fake_bin/codex"

  unset CHARTROOM_SECOND_MATE_CMD
  export PATH="$fake_bin:$PATH"
  export CHARTROOM_SECOND_MATE_AGENTS="claude,codex"
  export CHARTROOM_SECOND_MATE_PERMIT_MODEL="sonnet"

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null

  # First permit wake: claude runs (with permit model sonnet, --tools "", --strict-mcp-config, --settings),
  # fails with rate limit, daemon records hit attributed to second-mate and IMMEDIATELY retries codex.
  write_permit_card "$id" p-fb000001 "commander:unlisted" "no rule covers it" "ruff check /var/tmp/file.py"
  wait_audit '.task == "'"$id"'" and .ref == "p-fb000001" and .agent == "codex" and .action == "permit_once" and .outcome == "ok"'
  [ "$(cat "$claude_cnt")" -eq 1 ]
  grep -qF -- "--model sonnet" "$claude_args"
  grep -qF -- "--max-turns 1" "$claude_args"
  grep -qF -- "--strict-mcp-config" "$claude_args"
  grep -qF -- "--settings" "$claude_args"
  grep -qxF "RUN=1" "$codex_env"
  [ "$(cr permit show "$id/p-fb000001" | jq -r '"\(.answer.by) \(.answer.ruling)"')" = "second-mate $rid" ]
  [ "$(cr second-mate escalations --json | jq length)" -eq 0 ]

  # Verify claude's usage hit was recorded and attributed to second-mate (not the worker task).
  run cr usage --json --agent claude
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].out' <<<"$output")" = "true" ]
  [ "$(jq -r '.[0].hit_active' <<<"$output")" = "true" ]
  [ "$(jq -r '.[0].hit_limit.task' <<<"$output")" = "second-mate" ]

  # Second permit wake goes straight to codex without invoking claude again.
  write_permit_card "$id" p-fb000002 "commander:unlisted" "no rule covers it" "ruff check /var/tmp/file2.py"
  wait_audit '.task == "'"$id"'" and .ref == "p-fb000002" and .agent == "codex" and .action == "permit_once" and .outcome == "ok"'
  [ "$(cat "$claude_cnt")" -eq 1 ]
}

@test "structured JSON permit triage: validates and executes via mechanical fence; rejects always, bad ruling, forbidden cards, and invalid JSON" {
  local rid retired_rid id fake_bin="$BATS_TEST_TMPDIR/fake-json" mode_file="$BATS_TEST_TMPDIR/json-mode"
  mkdir -p "$fake_bin"
  rid="$(cr rule add --topic tmp-checks "Allow running pytest checks outside worktree")"
  retired_rid="$(cr rule add --topic old-rule "Temporary rule")"
  cr rule retire "$retired_rid" >/dev/null

  cat >"$fake_bin/claude" <<STUB
#!/usr/bin/env bash
if [[ "\${1:-}" == auth && "\${2:-}" == status ]]; then
  echo '{"loggedIn":true}'
  exit 0
fi
m="\$(cat "$mode_file")"
case "\$m" in
  answer-and-escalate)
    jq -cn --arg r "$rid" '{
      type: "result",
      result: ({actions: [
        {kind: "permit_answer", card: "p-fc000001", decision: "once", ruling: \$r, note: "allowed via JSON"},
        {kind: "permit_escalate", card: "p-fc000002", note: "ambiguous, leaving for XO"}
      ]} | tojson),
      usage: {input_tokens: 200, cache_read_input_tokens: 100, output_tokens: 45},
      total_cost_usd: 0.002
    }' ;;
  try-always)
    jq -cn --arg r "$rid" '{
      type: "result",
      result: ({actions: [
        {kind: "permit_answer", card: "p-fc000003", decision: "always", ruling: \$r, note: "trying always"}
      ]} | tojson)
    }' ;;
  try-retired-ruling)
    jq -cn --arg r "$retired_rid" '{
      type: "result",
      result: ({actions: [
        {kind: "permit_answer", card: "p-fc000004", decision: "once", ruling: \$r, note: "citing retired ruling"}
      ]} | tojson)
    }' ;;
  try-forbidden)
    jq -cn --arg r "$rid" '{
      type: "result",
      result: ({actions: [
        {kind: "permit_answer", card: "p-fc000005", decision: "once", ruling: \$r, note: "attempting secrets read"}
      ]} | tojson)
    }' ;;
  malformed)
    echo '{"type":"result","result":"Sorry, I cannot output JSON right now."}' ;;
esac
STUB
  chmod +x "$fake_bin/claude"

  unset CHARTROOM_SECOND_MATE_CMD
  export PATH="$fake_bin:$PATH"
  export CHARTROOM_SECOND_MATE_AGENTS="claude"

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null

  # 1. Valid permit_answer + permit_escalate in one structured JSON response
  echo answer-and-escalate >"$mode_file"
  write_permit_card "$id" p-fc000001 "commander:unlisted" "no rule covers it" "pytest /var/tmp/a"
  write_permit_card "$id" p-fc000002 "commander:unlisted" "no rule covers it" "pytest /var/tmp/b"
  wait_audit '.task == "'"$id"'" and .ref == "p-fc000001" and .action == "permit_once" and .agent == "claude"'
  wait_audit '.task == "'"$id"'" and .ref == "p-fc000002" and .action == "permit_escalate"'
  [ "$(cr permit show "$id/p-fc000001" | jq -r '"\(.answer.by) \(.answer.ruling)"')" = "second-mate $rid" ]
  escalated_direct_desk "$id" p-fc000002

  # 2. Disallowed decision "always" -> rejected and safely escalated to desk
  echo try-always >"$mode_file"
  write_permit_card "$id" p-fc000003 "commander:unlisted" "no rule covers it" "pytest /var/tmp/c"
  wait_audit '.task == "'"$id"'" and .ref == "p-fc000003" and .action == "permit_escalate" and .outcome == "rejected-escalated"'
  [ "$(cr permit show "$id/p-fc000003" | jq -r '.state')" = "open" ]
  escalated_direct_desk "$id" p-fc000003

  # 3. Retired ruling -> rejected by CLI fence and safely escalated to desk
  echo try-retired-ruling >"$mode_file"
  write_permit_card "$id" p-fc000004 "commander:unlisted" "no rule covers it" "pytest /var/tmp/d"
  wait_audit '.task == "'"$id"'" and .ref == "p-fc000004" and .action == "permit_escalate" and .outcome == "rejected-escalated"'
  [ "$(cr permit show "$id/p-fc000004" | jq -r '.state')" = "open" ]
  escalated_direct_desk "$id" p-fc000004

  # 4. Malformed non-JSON output -> safely escalated to desk
  echo malformed >"$mode_file"
  write_permit_card "$id" p-fc000006 "commander:unlisted" "no rule covers it" "pytest /var/tmp/e"
  wait_audit '.task == "'"$id"'" and .ref == "p-fc000006" and .action == "permit_escalate" and .outcome == "error"'
  [ "$(cr permit show "$id/p-fc000006" | jq -r '.state')" = "open" ]
  escalated_direct_desk "$id" p-fc000006

  cr second-mate stop >/dev/null

  # 5. Forbidden card (commander:secrets) passed directly to second_mate_run_judgment (bypassing fast-escalate):
  #    fenced CLI rejects permit_answer and daemon safely auto-escalates it to XO.
  echo try-forbidden >"$mode_file"
  write_permit_card "$id" p-fc000005 "commander:secrets" "secret-read" "cat ~/.ssh/id_rsa"
  local wf="$BATS_TEST_TMPDIR/forb-wake.txt" jtmp="$BATS_TEST_TMPDIR/forb-tmp"
  mkdir -p "$jtmp"
  printf '[%s] [proj] %s permit: asks p-fc000005: Bash "cat ~/.ssh/id_rsa" (commander:secrets, secret-read)\n' "$id" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$wf"
  run detached_bash '
    set -euo pipefail
    CR_ROOT="'"$REPO_ROOT"'"
    CR_LIB="$CR_ROOT/lib"
    CR_BIN="'"$CHARTROOM"'"
    CR_HOME="'"$CHARTROOM_HOME"'"
    CR_VERSION=test
    CR_SECOND_MATE=on
    PATH="'"$fake_bin"':$PATH"
    export PATH CHARTROOM_HOME="'"$CHARTROOM_HOME"'" CHARTROOM_SECOND_MATE_AGENTS=claude
    source "$CR_LIB/core.sh"
    source "$CR_LIB/store.sh"
    source "$CR_LIB/agents.sh"
    source "$CR_LIB/spread.sh"
    source "$CR_LIB/usage.sh"
    source "$CR_LIB/relay.sh"
    source "$CR_LIB/rulings.sh"
    source "$CR_LIB/permit.sh"
    source "$CR_LIB/second-mate.sh"
    load_config
    second_mate_run_judgment "'"$id"'" 0 permit "'"$wf"'" "p-fc000005" "permit p-fc000005" "'"$jtmp"'" "t1"
  '
  [ "$status" -eq 0 ]
  [ "$(cr permit show "$id/p-fc000005" | jq -r '.state')" = "open" ]
  escalated_direct_desk "$id" p-fc000005
  jq -e 'any(.[]; .ref == "p-fc000005" and .action == "permit_escalate" and .outcome == "rejected-escalated")' \
    <(jq -s '.' "$CHARTROOM_HOME/second-mate/audit.ndjson")
}

@test "multi-agent fallback: when ALL configured agents are exhausted, degrades cleanly and logs the reason" {
  local id fake_bin="$BATS_TEST_TMPDIR/fake-all-out" any_called="$BATS_TEST_TMPDIR/any-called"
  mkdir -p "$fake_bin"
  for a in claude codex; do
    cat >"$fake_bin/$a" <<STUB
#!/usr/bin/env bash
touch "$any_called"
exit 1
STUB
    chmod +x "$fake_bin/$a"
  done

  # Invalid agent in CHARTROOM_SECOND_MATE_AGENTS is rejected cleanly
  CHARTROOM_SECOND_MATE_AGENTS="claude,bogus" run cr second-mate status
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown agent 'bogus'"* ]]

  unset CHARTROOM_SECOND_MATE_CMD
  export PATH="$fake_bin:$PATH"
  export CHARTROOM_SECOND_MATE_AGENTS="claude,codex"

  cr usage record claude --hit-limit --message "You've hit your 5-hour limit" >/dev/null
  cr usage record codex --hit-limit --message "You've hit your usage limit." >/dev/null

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null

  # Permit wake degrades cleanly to XO escalation and logs both exhausted agents
  write_permit_card "$id" p-fd000001 "commander:unlisted" "no rule covers it" "pytest /var/tmp/all-out"
  wait_audit '.task == "'"$id"'" and .ref == "p-fd000001" and .outcome == "usage-limit"'
  [ ! -e "$any_called" ]
  escalated_direct_desk "$id" p-fd000001
  jq -e 'any(.[]; .ref == "p-fd000001" and .outcome == "usage-limit" and (.note | contains("claude: out of usage") and contains("codex: out of usage")))' \
    <(jq -s '.' "$CHARTROOM_HOME/second-mate/audit.ndjson")

  # Non-permit wake also degrades cleanly with reason logged
  cr event "$id" blocked "needs db decision" >/dev/null
  wait_audit '.task == "'"$id"'" and .wake_kind == "blocked" and .outcome == "usage-limit"'
  [ ! -e "$any_called" ]
  cr second-mate escalations --json | jq -e --arg id "$id" \
    'any(.[]; .task == $id and .reason == "blocked" and (.summary | contains("needs db decision")) and (.summary | contains("claude: out of usage")))'
}

@test "rework P2a & P3: false-positive limit detection never locks out agents; fallback retry subtracts elapsed timeout budget" {
  local id fake_bin="$BATS_TEST_TMPDIR/fake-fp"
  mkdir -p "$fake_bin"

  # 1. Direct probes of second_mate_detect_usage_limit on non-usage failures (stack trace with :429:,
  #    timed-out codex JSONL quoting GitHub API rate limit, and unanchored stderr rate limit) MUST NOT match.
  run detached_bash '
    set -euo pipefail
    CR_ROOT="'"$REPO_ROOT"'"
    CR_LIB="$CR_ROOT/lib"
    CR_BIN="'"$CHARTROOM"'"
    CR_HOME="'"$CHARTROOM_HOME"'"
    CR_VERSION=test
    source "$CR_LIB/core.sh"
    source "$CR_LIB/store.sh"
    source "$CR_LIB/agents.sh"
    source "$CR_LIB/usage.sh"
    source "$CR_LIB/second-mate.sh"
    load_config
    d="'"$BATS_TEST_TMPDIR"'/fp-probes"; mkdir -p "$d"

    # Case A: stack trace containing :429: on stderr -> MUST NOT match
    : >"$d/a.out"
    printf "TypeError: boom\n    at run (/opt/codex/dist/cli.js:429:17)\n" >"$d/a.err"
    ! second_mate_detect_usage_limit codex "$d/a.out" "$d/a.err" 1

    # Case B: timed-out codex run (rc 124) with tool output quoting GitHub API rate limit -> MUST NOT match
    printf "{\"type\":\"item.completed\",\"item\":{\"type\":\"command_execution\",\"aggregated_output\":\"Error: rate limit exceeded on GitHub API\"}}\n" >"$d/b.out"
    printf "Error: rate limit exceeded on GitHub API\n" >"$d/b.err"
    ! second_mate_detect_usage_limit codex "$d/b.out" "$d/b.err" 124

    # Case C: non-timeout crash with generic GitHub API rate limit text in stderr -> MUST NOT match
    : >"$d/c.out"
    printf "Error: rate limit exceeded on GitHub API\n" >"$d/c.err"
    ! second_mate_detect_usage_limit codex "$d/c.out" "$d/c.err" 1

    # Case D: real structured codex turn.failed usage_limit_reached -> MUST match
    printf "{\"type\":\"turn.failed\",\"error\":{\"code\":\"usage_limit_reached\",\"message\":\"You'\''ve hit your usage limit. Try again at 3:05 PM.\"}}\n" >"$d/d.out"
    : >"$d/d.err"
    second_mate_detect_usage_limit codex "$d/d.out" "$d/d.err" 1 >/dev/null

    # Case E: real claude is_error usage limit -> MUST match
    printf "{\"type\":\"result\",\"is_error\":true,\"result\":\"You'\''ve hit your 5-hour limit · resets 5pm (UTC)\"}\n" >"$d/e.out"
    : >"$d/e.err"
    second_mate_detect_usage_limit claude "$d/e.out" "$d/e.err" 1 >/dev/null
  '
  [ "$status" -eq 0 ]

  # 2. Retry timeout budget subtraction: with CHARTROOM_SECOND_MATE_TIMEOUT=10 (permit floor is 10s),
  #    claude sleeps 4s then hits a rate limit; codex sleeps 12s and MUST be killed within the
  #    remaining ~6s budget (total duration_ms < 12500), NOT given a brand-new 10s timeout (~14s).
  cat >"$fake_bin/claude" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == auth && "${2:-}" == status ]]; then echo '{"loggedIn":true}'; exit 0; fi
sleep 4
echo '{"type":"result","is_error":true,"result":"You'\''ve hit your 5-hour limit · resets in 1 hour"}'
exit 1
STUB
  cat >"$fake_bin/codex" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == login && "${2:-}" == status ]]; then exit 0; fi
sleep 12
exit 0
STUB
  chmod +x "$fake_bin/claude" "$fake_bin/codex"

  unset CHARTROOM_SECOND_MATE_CMD
  export PATH="$fake_bin:$PATH"
  export CHARTROOM_SECOND_MATE_AGENTS="claude,codex"
  export CHARTROOM_SECOND_MATE_TIMEOUT=10

  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  write_permit_card "$id" p-ff000001 "commander:unlisted" "no rule covers it" "pytest /var/tmp/t" 600
  wait_audit '.task == "'"$id"'" and .ref == "p-ff000001" and .agent == "codex" and .outcome == "timeout"' 25
  escalated_direct_desk "$id" p-ff000001
  local dur_ms
  dur_ms="$(jq -s -r '[.[] | select(.ref == "p-ff000001" and .agent == "codex")][0].duration_ms' "$CHARTROOM_HOME/second-mate/audit.ndjson")"
  # Elapsed should be ~10s (4s claude + ~6s remaining codex), well below 13s (4s + un-subtracted 10s).
  (( dur_ms < 12500 ))
}

@test "rework P2b & P3: non-permit JSON executor handles steer/note/stop/escalate, rejects out-of-batch card, and escalates failed non-note action alongside note" {
  local rid id id_other fake_bin="$BATS_TEST_TMPDIR/fake-np" mode_file="$BATS_TEST_TMPDIR/np-mode"
  mkdir -p "$fake_bin"
  rid="$(cr rule add --topic np-ok "Allow pytest outside worktree")"

  id="$(make_steerable_task)"
  id_other="$(make_dispatched_task)"

  cat >"$fake_bin/codex" <<STUB
#!/usr/bin/env bash
if [[ "\${1:-}" == login && "\${2:-}" == status ]]; then exit 0; fi
[[ "\${CHARTROOM_SECOND_MATE_RUN:-}" == 1 ]] || { echo "missing CHARTROOM_SECOND_MATE_RUN=1" >&2; exit 2; }
m="\$(cat "$mode_file")"
case "\$m" in
  steer-and-note)
    jq -cn --arg id "$id" '{
      type: "item.completed",
      item: {id: "i-1", type: "agent_message", text: ({actions: [
        {kind: "steer", task: \$id, message: "use sqlite per brief"},
        {kind: "note", task: \$id, text: "steered technical choice via JSON"}
      ]} | tojson)}
    }' ;;
  escalate-blocked)
    jq -cn --arg id "$id" '{
      type: "item.completed",
      item: {id: "i-1", type: "agent_message", text: ({actions: [
        {kind: "escalate", task: \$id, reason: "blocked", summary: "needs external API key from commander"}
      ]} | tojson)}
    }' ;;
  stop-wedged)
    jq -cn --arg id "$id_other" '{
      type: "item.completed",
      item: {id: "i-1", type: "agent_message", text: ({actions: [
        {kind: "stop", task: \$id}
      ]} | tojson)}
    }' ;;
  failed-steer-with-note)
    # Cross-task steer target is refused by second_mate_fence while the companion note on $id succeeds:
    # the failed non-note steer MUST NOT be masked by the note -> must escalate to XO!
    jq -cn --arg id "$id" --arg other "$id_other" '{
      type: "item.completed",
      item: {id: "i-1", type: "agent_message", text: ({actions: [
        {kind: "steer", task: \$other, message: "cross-task steer must fail"},
        {kind: "note", task: \$id, text: "companion note that must not mask failure"}
      ]} | tojson)}
    }' ;;
  stale-steer-with-note)
    # Append a newer event to force exit 78 (--if-unchanged stale preemption), then return [steer, note]:
    # stale preemption is excepted and MUST NOT spuriously escalate.
    printf '%s progress: worker resumed on its own\n' "\$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$CHARTROOM_HOME/tasks/$id/events.log"
    jq -cn --arg id "$id" '{
      type: "item.completed",
      item: {id: "i-1", type: "agent_message", text: ({actions: [
        {kind: "steer", task: \$id, message: "stale nudge"},
        {kind: "note", task: \$id, text: "worker moved on"}
      ]} | tojson)}
    }' ;;
  out-of-batch-card)
    jq -cn --arg r "$rid" '{
      type: "item.completed",
      item: {id: "i-1", type: "agent_message", text: ({actions: [
        {kind: "permit_answer", card: "p-99999999", decision: "once", ruling: \$r, note: "wrong card"}
      ]} | tojson)}
    }' ;;
esac
printf '{"type":"turn.completed","usage":{"input_tokens":300,"cached_input_tokens":0,"output_tokens":30}}\n'
STUB
  chmod +x "$fake_bin/codex"

  unset CHARTROOM_SECOND_MATE_CMD
  export PATH="$fake_bin:$PATH"
  export CHARTROOM_SECOND_MATE_AGENTS="codex"

  cr second-mate start >/dev/null

  # 1. Non-permit JSON steer + note on decision wake
  echo steer-and-note >"$mode_file"
  cr event "$id" decision "sqlite or json file for local cache?" >/dev/null
  wait_audit '.task == "'"$id"'" and .wake_kind == "decision" and .agent == "codex" and .action == "steer" and .outcome == "ok"'
  grep -qF "steered: [second-mate] use sqlite per brief" "$(log_of "$id")"
  grep -qF "steered technical choice via JSON" "$CHARTROOM_HOME/tasks/$id/second-mate.md"

  # 2. Non-permit JSON escalate on blocked wake
  echo escalate-blocked >"$mode_file"
  cr event "$id" blocked "missing third-party credentials" >/dev/null
  wait_audit '.task == "'"$id"'" and .wake_kind == "blocked" and .agent == "codex" and .action == "escalate" and .outcome == "ok"'
  cr second-mate escalations --json | jq -e --arg id "$id" 'any(.[]; .task == $id and .reason == "blocked" and (.summary | contains("needs external API key")))'

  # 3. Non-permit JSON stop on exited wake
  echo stop-wedged >"$mode_file"
  printf '%s exited: process ended (exit 1)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id_other")"
  wait_audit '.task == "'"$id_other"'" and .wake_kind == "exited" and .agent == "codex" and .action == "stop" and .outcome == "ok"'

  # 4. Failed non-note steer alongside a note on exited wake -> MUST escalate (not masked as ok!)
  cr steer "$id" "The commander: resume work after blocked" >/dev/null
  echo failed-steer-with-note >"$mode_file"
  printf '%s exited: worker stalled (exit 1)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  wait_audit '.task == "'"$id"'" and .wake_kind == "exited" and .agent == "codex" and .action == "escalate" and .outcome == "rejected-escalated"'
  cr second-mate escalations --json | jq -e --arg id "$id" 'any(.[]; .task == $id and .reason == "stuck" and (.summary | contains("outside this wake")))'

  # 5. Stale --if-unchanged steer (exit 78) alongside a note -> excepted, closes as note/ok without escalating
  local esc_before esc_after
  esc_before="$(cr second-mate escalations --json | jq length)"
  echo stale-steer-with-note >"$mode_file"
  printf '%s exited: worker briefly stopped (exit 0)\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  wait_audit '.task == "'"$id"'" and .wake_kind == "exited" and .agent == "codex" and .action == "note" and .outcome == "ok"'
  esc_after="$(cr second-mate escalations --json | jq length)"
  [ "$esc_after" -eq "$esc_before" ]

  # 6. Out-of-batch permit card in JSON reply -> rejected; real card stays open and auto-escalates to XO
  echo out-of-batch-card >"$mode_file"
  write_permit_card "$id" p-fe000001 "commander:unlisted" "no rule covers it" "pytest /var/tmp/oob"
  wait_audit '.task == "'"$id"'" and .ref == "p-fe000001" and .action == "permit_escalate"'
  [ "$(cr permit show "$id/p-fe000001" | jq -r '.state')" = "open" ]
  escalated_direct_desk "$id" p-fe000001
}

@test "rework round-2 P2-1 & P3-1: codex shadow mode logs would_answer with ruling/ref; grok max_turn_requests falls back to next agent" {
  local rid id fake_bin="$BATS_TEST_TMPDIR/fake-r2"
  mkdir -p "$fake_bin"
  rid="$(cr rule add --topic r2-ok "Allow pytest checks outside worktree")"

  # Stub codex: emits real-shaped multi-line JSONL (thread.started, turn.started, item.completed, turn.completed)
  cat >"$fake_bin/codex" <<STUB
#!/usr/bin/env bash
if [[ "\${1:-}" == login && "\${2:-}" == status ]]; then exit 0; fi
prompt="\$(cat)"
card="\$(grep -oE 'p-[0-9a-f]{4,16}' <<<"\$prompt" | head -n 1)"
printf '{"type":"thread.started","thread_id":"t-r2"}\n'
printf '{"type":"turn.started"}\n'
if grep -q '^MODE: shadow' <<<"\$prompt"; then
  jq -cn --arg c "\$card" --arg r "$rid" '{
    type: "item.completed",
    item: {id: "i-1", type: "agent_message", text: ({action: "would_answer", ruling: \$r, ref: \$c, note: "codex shadow proposal"} | tojson)}
  }'
else
  jq -cn --arg c "\$card" --arg r "$rid" '{
    type: "item.completed",
    item: {id: "i-1", type: "agent_message", text: ({actions: [{kind: "permit_answer", card: \$c, decision: "once", ruling: \$r, note: "codex fallback after grok max_turn_requests"}]} | tojson)}
  }'
fi
printf '{"type":"turn.completed","usage":{"input_tokens":320,"cached_input_tokens":80,"output_tokens":25}}\n'
STUB

  # Stub grok: stops with stopReason=max_turn_requests, exit 1, no JSON (matches live grok 1.0.92)
  cat >"$fake_bin/grok" <<'STUB'
#!/usr/bin/env bash
if [[ "${1:-}" == models ]]; then echo "grok-4"; exit 0; fi
echo '{"text":"I will read that file first.","stopReason":"max_turn_requests","num_turns":1}'
echo "Error: max turns reached" >&2
exit 1
STUB
  chmod +x "$fake_bin/codex" "$fake_bin/grok"

  unset CHARTROOM_SECOND_MATE_CMD
  export PATH="$fake_bin:$PATH"

  # 1. P2-1: Shadow mode with codex JSONL MUST record would_answer with the right ruling & ref (not would_noop!)
  export CHARTROOM_SECOND_MATE=shadow
  export CHARTROOM_SECOND_MATE_AGENTS="codex"
  id="$(make_dispatched_task)"
  cr second-mate start >/dev/null
  write_permit_card "$id" p-aa000011 "commander:unlisted" "no rule covers it" "pytest /var/tmp/shadow-codex"
  wait_audit '.task == "'"$id"'" and .mode == "shadow" and .agent == "codex" and .action == "would_answer" and .ruling == "'"$rid"'" and .ref == "p-aa000011"'
  # Shadow mode must never mutate the card
  [ "$(cr permit show "$id/p-aa000011" | jq -r '.state')" = "open" ]
  cr second-mate stop >/dev/null

  # 2. P3-1: Live mode with grok,codex — grok stops on max_turn_requests (no JSON), daemon falls back to codex
  #    and does NOT mark grok out of usage.
  local id2; id2="$(make_dispatched_task)"
  export CHARTROOM_SECOND_MATE=on
  export CHARTROOM_SECOND_MATE_AGENTS="grok,codex"
  cr second-mate start >/dev/null
  write_permit_card "$id2" p-aa000012 "commander:unlisted" "no rule covers it" "pytest /var/tmp/grok-fallback"
  wait_audit '.task == "'"$id2"'" and .ref == "p-aa000012" and .agent == "codex" and .action == "permit_once" and .outcome == "ok"'
  [ "$(cr permit show "$id2/p-aa000012" | jq -r '"\(.answer.by) \(.answer.ruling)"')" = "second-mate $rid" ]
  [ "$(cr second-mate escalations --json | jq length)" -eq 0 ]
  # Grok must NOT have been locked out as out of usage
  ! jq -e '.hit_limit != null' "$CHARTROOM_HOME/usage/"*--grok.json 2>/dev/null
}

@test "direct-to-desk escalation: zero main-session wakes, immediate app snapshot visibility, passive status/permit ls, xo fallback, and guard:self-answer breaking alert" {
  local id wt stub="$BATS_TEST_TMPDIR/sm-never-desk.sh" marker="$BATS_TEST_TMPDIR/desk-stub-called"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
touch "$marker"
exit 1
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_dispatched_task)"
  wt="$(meta_of "$id" worktree)"
  cr second-mate start >/dev/null
  # Establish XO filtered cursor while second-mate is live
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  # 1. High-risk card fast-escalates directly to the Desk with 0 watch wakes for the main session
  write_permit_card "$id" p-dd100001 "commander:outward" "git-push" "git push origin main"
  wait_audit '.task == "'"$id"'" and .ref == "p-dd100001" and .tier == "fast-escalate"' 15
  [ ! -e "$marker" ]
  escalated_direct_desk "$id" p-dd100001
  # Zero watch wakes to the main session
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  # Surfaces immediately on App Desk (Needs me), bypassing the 120s hold
  local snap; snap="$(cr app snapshot --json)"
  [ "$(jq -r '.needs[] | select(.permit == "p-dd100001") | "\(.escalated.by) \(.escalated.direct_desk)"' <<<"$snap")" = "second-mate true" ]
  [ "$(jq '[.holding[] | select(.permit == "p-dd100001")] | length' <<<"$snap")" -eq 0 ]
  # Passively visible in `chartroom status` (task in decision) and `chartroom permit ls`
  cr status --json | jq -e --arg id "$id" 'any(.[]; .id == $id and .state == "decision")'
  cr permit ls "$id" --json | jq -e 'any(.[]; .id == "p-dd100001" and .state == "open")'

  # 2. guard:self-answer tampering STILL emits a --breaking alert to both Desk and main session,
  #    and the PreToolUse hook denies self-answer calls directly without raising a card:
  #    (a) worker directly trying to answer a permission card triggers permit_refuse_worker
  run env CHARTROOM_TASK="$id" "$CHARTROOM" permit answer "$id/p-dd100001" once
  [ "$status" -ne 0 ]
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [[ "$output" == *"permit: refused: a worker tried"* ]]
  [[ "$output" == *"[breaking] a worker tried to answer permission card p-dd100001"* ]]
  local snap_brk; snap_brk="$(cr app snapshot --json)"
  jq -e --arg id "$id" 'any(.needs[]; .task == $id and .kind == "decide" and .breaking == true and (.summary | contains("p-dd100001")))' <<<"$snap_brk"
  #    (b) PreToolUse hook denies guard:self-answer directly without raising a permission card
  local hook_out
  hook_out="$(CHARTROOM_TASK="$id" "$CHARTROOM" hook "$id" pre-tool \
    <<<"$(jq -cn --arg wt "$wt" '{tool_name:"Bash",tool_input:{command:"chartroom permit answer p-dd100001 once"},cwd:$wt}')")"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$hook_out")" = "deny" ]
  [ "$(jq '[.[] | select(.id != "p-dd100001")] | length' <<<"$(cr permit ls "$id" --json)")" -eq 0 ]

  # 3. Explicit CHARTROOM_PERMIT_ESCALATE_DIRECT=xo restores XO hand-off (es-xxxx, no .escalated.json)
  write_permit_card "$id" p-dd100003 "commander:outward" "git-push" "git push origin main"
  CHARTROOM_PERMIT_ESCALATE_DIRECT=xo as_commander permit escalate "$id/p-dd100003" --by second-mate --note "xo mode" >/dev/null
  handed_to_xo "$id" p-dd100003
  cr second-mate stop >/dev/null
}

@test "second-mate local judgment: routine task-confined local cards pass to judgment while high-risk cards fast-escalate directly to desk" {
  local rid id wt scr calls="$BATS_TEST_TMPDIR/local-judge-calls.log" stub="$BATS_TEST_TMPDIR/sm-local-judge.sh"
  rid="$(cr rule add --topic local-work "Allow routine task-confined local edits, git commits/rebases, scripts, and local port checks")"
  cat >"$stub" <<STUB
#!/usr/bin/env bash
set -euo pipefail
printf '%s\t%s\n' "\$CHARTROOM_SECOND_MATE_TASK" "\${CHARTROOM_SECOND_MATE_PERMIT_ID:-}" >>"$calls"
"\$CHARTROOM_BIN" permit answer "\$CHARTROOM_SECOND_MATE_TASK/\$CHARTROOM_SECOND_MATE_PERMIT_ID" once --by second-mate --ruling "$rid" --note "routine local work under $rid" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_dispatched_task)"
  wt="$(meta_of "$id" worktree)"
  scr="$BATS_TEST_TMPDIR/task-scratch-$id"
  mkdir -p "$wt/work" "$scr"
  : >"$calls"
  cr second-mate start >/dev/null

  write_wt_card() { # <p-id> <rule> <reason> <cmd> [scratchpad_dir]
    local pid="$1" rule="$2" reason="$3" cmd="$4" sp="${5:-$scr}" now_s
    now_s="$(date +%s)"
    mkdir -p "$CHARTROOM_HOME/permits/$id"
    jq -n --arg id "$pid" --arg task "$id" --arg rule "$rule" --arg reason "$reason" --arg cmd "$cmd" \
      --arg cwd "$wt" --arg sp "$sp" --argjson now "$now_s" '
      {id:$id, task:$task, created:($now|todate), created_epoch:$now, expires_epoch:($now+600),
       event:"permission", blocking:true, tool:"Bash", input:{command:$cmd, description:"routine call"},
       sig:("sig-"+$id), desc:("Bash \""+$cmd+"\""), cwd:$cwd, scratchpad_dir:$sp, why:"routine call",
       rule:$rule, reason:$reason, pattern:($cmd+":*"), offer:null, reason_denied:null,
       session_id:null, transcript:null, transcript_off:0}' >"$CHARTROOM_HOME/permits/$id/$pid.json"
    printf '%s permit: asks %s: Bash "%s" (%s, %s); waits 15m, then denies.\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$pid" "${cmd//$'\n'/ }" "$rule" "$reason" >>"$(log_of "$id")"
    local root; root="$(cd "$(dirname "$CHARTROOM")/.." && pwd)"
    CR_ROOT="$root" CR_HOME="$CHARTROOM_HOME" bash -c 'source "$CR_ROOT/lib/core.sh"; bell_ring "" watch' 2>/dev/null || true
  }

  # 1. Routine local cards MUST pass to second-mate judgment (NOT fast-escalated) and be answerable under $rid:
  write_wt_card p-10c00001 "commander:elsewhere" "a flag the policy cannot read" 'sed -i "" "s/foo/bar/g" "$f"'
  wait_audit '.task == "'"$id"'" and .ref == "p-10c00001" and .action == "permit_once"' 15
  grep -q $'\tp-10c00001$' "$calls"

  write_wt_card p-10c00002 "commander:unlisted" "no rule covers it" 'git commit -m "fix $B"'
  wait_audit '.task == "'"$id"'" and .ref == "p-10c00002" and .action == "permit_once"' 15
  grep -q $'\tp-10c00002$' "$calls"

  write_wt_card p-10c00003 "commander:elsewhere" "a command line the policy cannot read" 'git rebase "$B"'
  wait_audit '.task == "'"$id"'" and .ref == "p-10c00003" and .action == "permit_once"' 15
  grep -q $'\tp-10c00003$' "$calls"

  write_wt_card p-10c00004 "commander:unlisted" "no rule covers it" $'cat > work/file <<'\''EOF'\''\nhello\nEOF'
  wait_audit '.task == "'"$id"'" and .ref == "p-10c00004" and .action == "permit_once"' 15
  grep -q $'\tp-10c00004$' "$calls"

  write_wt_card p-10c00005 "commander:elsewhere" "another machine (nc)" 'nc -z localhost 8080'
  wait_audit '.task == "'"$id"'" and .ref == "p-10c00005" and .action == "permit_once"' 15
  grep -q $'\tp-10c00005$' "$calls"

  write_wt_card p-10c00006 "commander:unlisted" "no rule covers it" "python3 \"$scr/helper.py\" > \"$scr/out.txt\""
  wait_audit '.task == "'"$id"'" and .ref == "p-10c00006" and .action == "permit_once"' 15
  grep -q $'\tp-10c00006$' "$calls"

  write_wt_card p-10c00007 "commander:unlisted" "no rule covers it" 'pnpm test'
  wait_audit '.task == "'"$id"'" and .ref == "p-10c00007" and .action == "permit_once"' 15
  grep -q $'\tp-10c00007$' "$calls"

  # 2. High-risk cards MUST STILL fast-escalate directly to Desk with 0 stub calls and be refused by CLI:
  local -a risky=(
    "p-99000001|commander:outward|git-push|git push origin main"
    "p-99000002|commander:secrets|secret-read|cat ~/.ssh/id_rsa"
    "p-99000003|commander:production|kubectl|kubectl -n production get pods"
    "p-99000004|commander:controls|crontab|crontab /tmp/jobs"
    "p-99000005|commander:money|stripe|stripe charges list"
    "p-99000006|commander:elsewhere|outside-write|echo x >> ~/.zshrc"
    "p-99000007|commander:elsewhere|permits-write|echo '{}' > $CHARTROOM_HOME/permits/$id/p-fake.answer.json"
    "p-99000008|commander:elsewhere|remote-nc|nc -z evil.example.com 8080"
    "p-99000009|commander:elsewhere|outside-write|echo x > /u/me/other/file.txt"
  )
  local entry rpid rrule rwhy rcmd
  for entry in "${risky[@]}"; do
    IFS='|' read -r rpid rrule rwhy rcmd <<<"$entry"
    write_wt_card "$rpid" "$rrule" "$rwhy" "$rcmd"
    wait_audit '.task == "'"$id"'" and .ref == "'"$rpid"'" and .tier == "fast-escalate"' 15
    ! grep -q $'\t'"$rpid"$ "$calls"
    escalated_direct_desk "$id" "$rpid"
    run cr permit answer "$id/$rpid" once --by second-mate --ruling "$rid"
    [ "$status" -ne 0 ] || { echo "fence breach: second-mate answered [$rcmd]"; false; }
    [[ "$output" == *"permit answer refused (--by second-mate)"* ]]
  done
  cr second-mate stop >/dev/null
}

@test "desk mode reroutes second-mate escalate --reason permit --ref p-... to direct-to-desk with zero main-session wakes" {
  local id wt stub="$BATS_TEST_TMPDIR/sm-esc-permit.sh" snap
  cat >"$stub" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
"$CHARTROOM_BIN" second-mate escalate --task "$CHARTROOM_SECOND_MATE_TASK" --reason permit \
  --ref "$CHARTROOM_SECOND_MATE_PERMIT_ID" --summary "needs commander review" >/dev/null
STUB
  chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub"

  id="$(make_dispatched_task)"
  wt="$(meta_of "$id" worktree)"
  cr second-mate start >/dev/null
  # Establish XO filtered cursor while second-mate is live
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]

  write_permit_card "$id" p-dd200001 "commander:unlisted" "no rule covers it" "pnpm test"
  wait_audit '.task == "'"$id"'" and .ref == "p-dd200001" and .tier == "judge"' 15

  # Must land directly on Desk (direct_desk=true) with zero es- records and zero main-session wakes
  escalated_direct_desk "$id" p-dd200001
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  snap="$(cr app snapshot --json)"
  [ "$(jq -r '.needs[] | select(.permit == "p-dd200001") | "\(.escalated.by) \(.escalated.direct_desk)"' <<<"$snap")" = "second-mate true" ]
  [ "$(jq '[.holding[] | select(.permit == "p-dd200001")] | length' <<<"$snap")" -eq 0 ]
  cr second-mate stop >/dev/null
}
