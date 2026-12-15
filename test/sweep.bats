#!/usr/bin/env bats
# chartroom sweep: what the crew left running, and --apply freeing only the safe part of it.
# The processes here are real (bash and sleep), started in the directories and with the argv
# the rules look at, so detection and the kills themselves are exercised, not a fake ps.

load test_helper
setup() {
  common_setup
  cr init >/dev/null
  export CHARTROOM_SWEEP_SETTLE_MINUTES=0
  # Only this test's processes: sweep reads every process of this user, and a loop another
  # suite left on a CI runner (an orphaned watch, a fake hc stream) is not this test's to count.
  export CHARTROOM_SWEEP_ONLY_UNDER="$BATS_TEST_TMPDIR"
  SPAWNED="$BATS_TEST_TMPDIR/spawned"; : >"$SPAWNED"
  TOOLS="$BATS_TEST_TMPDIR/tools"; mkdir -p "$TOOLS/bin" "$TOOLS/dashboard"
  # A long-running program whose argv is "bash <path> <args...>"; its one child is a sleep.
  for f in vite bin/chartroom dashboard/server.py; do printf 'sleep 300 &\nwait\n' >"$TOOLS/$f"; done
}
teardown() {
  local p
  while read -r p; do
    [[ -n "$p" ]] || continue
    pkill -KILL -P "$p" 2>/dev/null || true; kill -KILL "$p" 2>/dev/null || true
  done <"$SPAWNED"
}

# Start <argv...> in <dir>, detached from bats; prints its pid. (Called inside $(...), its
# parent is that command substitution, which exits: the process is reparented, like a
# daemon a worker left behind.)
spawn() { # <dir> <argv...>
  local dir="$1" pid; shift
  ( cd "$dir" && exec "$@" ) </dev/null >/dev/null 2>&1 3>&- &
  pid=$!; echo "$pid" >>"$SPAWNED"; settle "$pid"; printf '%s' "$pid"
}
# The same, but its parent exits at once, so it is reparented (to init, or a subreaper).
spawn_orphan() { # <dir> <argv...>
  local dir="$1" f="$BATS_TEST_TMPDIR/orphan.pid" pid; shift
  ( ( cd "$dir" && exec "$@" ) </dev/null >/dev/null 2>&1 3>&- & echo $! >"$f" ) 3>&-
  pid="$(cat "$f")"; echo "$pid" >>"$SPAWNED"; settle "$pid"; printf '%s' "$pid"
}
# Wait until the exec has happened (the argv is no longer the subshell's).
settle() { local i; for i in $(seq 1 40); do [[ "$(ps -o args= -p "$1" 2>/dev/null)" == *bash* || "$(ps -o args= -p "$1" 2>/dev/null)" == *sleep* ]] && break; sleep 0.05; done; sleep 0.2; }
alive() { kill -0 "$1" 2>/dev/null; }
gone() { local i; for i in $(seq 1 40); do alive "$1" || return 0; sleep 0.1; done; return 1; }
sweep_json() { cr sweep --json "$@"; }
item_for() { jq -c --argjson p "$2" '[.items[] | select(any(.pids[]; . == $p))] | first // empty' <<<"$1"; } # <json> <pid>

# A task run to its end on the command backend with the stub agent; prints its id.
# TASK_ENV holds stub settings (STUB_MODE=fail, STUB_COMMIT=1, ...).
finished_task() { # [cr new args...]
  local id; id="$(new_task --backend command --command "${TASK_ENV:-} $STUB {id}" "$@")"
  cr dispatch "$id" >/dev/null
  wait_event "$id" ' exited: ' 15
  printf '%s' "$id"
}

# A closed task record written by hand (no dispatch); <extra> is merged into its meta.json.
closed_record() { # <id> [extra-json]
  local t; t="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  mkdir -p "$CHARTROOM_HOME/tasks/$1" "$CHARTROOM_HOME/worktrees/proj/$1"
  jq -n --arg id "$1" --arg p "$PROJECT" --arg wt "$(cd "$CHARTROOM_HOME/worktrees/proj/$1" && pwd -P)" --arg t "$t" --argjson x "${2:-{\}}" \
    '{schema: 1, id: $id, title: $id, kind: "scout", backend: "command", project: $p, base: "main", worktree: $wt,
      created: $t, updated: $t, dispatched: $t, closed: $t} + $x' >"$CHARTROOM_HOME/tasks/$1/meta.json"
  printf '%s note: closed\n' "$t" >"$CHARTROOM_HOME/tasks/$1/events.log"
}

@test "sweep: an empty home has nothing to free, and a dry run writes nothing" {
  run cr sweep
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "sweep (dry run): safe to free nothing; needs a human: 0; left alone: "*"; load "* ]]
  [ "${#lines[@]}" -eq 1 ]
  [ ! -e "$CHARTROOM_HOME/sweep.log" ]
  run cr sweep --json
  [ "$(jq -r '.applied, (.items | length), .summary.apply.processes, (.load | has("avg"))' <<<"$output" | tr '\n' ' ')" = "false 0 0 true " ]
  run cr sweep --bogus
  [ "$status" -ne 0 ]; [[ "$output" == *"usage: chartroom sweep"* ]]
  [[ "$(cr help)" == *"chartroom sweep [--apply] [--verbose|--json]"* ]]
}

@test "sweep: a dev daemon in a closed task's worktree is found by its directory; only --apply kills it" {
  id="$(finished_task)"
  wt="$(meta_of "$id" worktree)"
  pid="$(spawn "$wt" bash "$TOOLS/vite" --watch)"
  cr close "$id" >/dev/null # removes the worktree under the running daemon
  [ ! -d "$wt" ]
  json="$(sweep_json)"
  item="$(item_for "$json" "$pid")"
  [ "$(jq -r '.class, .action, .task, .reason' <<<"$item" | tr '\n' '|')" = "daemon|apply|$id|in the worktree of a closed task|" ]
  [ "$(jq -r .what <<<"$item")" = "vite --watch" ]
  [ "$(jq '.pids | length' <<<"$item")" -eq 2 ] # with its child
  run cr sweep
  [[ "${lines[0]}" == "sweep (dry run): safe to free 1 dev process tree(s) = 2 proc(s), "* ]]
  alive "$pid"
  [ ! -e "$CHARTROOM_HOME/sweep.log" ]
  run cr sweep --apply
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "sweep (applied): freed 1 dev process tree(s) = 2 proc(s), "* ]]
  gone "$pid"
  grep -q "killed: $id vite --watch (pid $pid," "$CHARTROOM_HOME/sweep.log"
  grep -q "^[^ ]* sweep: freed 2 process(es)" "$CHARTROOM_HOME/sweep.log"
  events "$id" | grep -q "note: sweep: killed vite --watch (pid $pid,"
}

@test "sweep never touches a process of an in-flight task, even with --apply and no idle threshold" {
  TASK_ENV="STUB_MODE=decision" id="$(finished_task)"
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = decision ]
  wt="$(meta_of "$id" worktree)"
  dev="$(spawn "$wt" bash "$TOOLS/vite")"
  ses="$(spawn "$BATS_TEST_TMPDIR" bash "$TOOLS/vite" --add-dir "$CHARTROOM_HOME/tasks/$id")"
  # a working one: its worker is still running
  id2="$(new_task --backend command --command "STUB_SLEEP=60 $STUB {id}")"
  cr dispatch "$id2" >/dev/null
  w="$(meta_of "$id2" pid)"; echo "$w" >>"$SPAWNED"
  [ "$(cr status --json | jq -r --arg id "$id2" '.[] | select(.id == $id) | .state')" = working ]
  dev2="$(spawn "$(meta_of "$id2" worktree)" bash "$TOOLS/vite")"
  json="$(sweep_json --idle-hours 0)"
  [ "$(jq '[.items[] | select(.task == "'"$id"'" or .task == "'"$id2"'")] | length' <<<"$json")" -eq 0 ]
  [ "$(jq .summary.kept <<<"$json")" -ge 6 ]
  run cr sweep --apply --idle-hours 0
  [ "$status" -eq 0 ]
  alive "$dev"; alive "$ses"; alive "$w"; alive "$dev2"
  [ -z "$(meta_of "$id" closed)" ]; [ -z "$(meta_of "$id2" closed)" ]
}

@test "sweep closes a done task that is clean with nothing unlanded, and its session with it; a dry run changes nothing" {
  id="$(finished_task --kind scout)"
  wt="$(meta_of "$id" worktree)"
  ses="$(spawn "$wt" bash "$TOOLS/vite" --add-dir "$CHARTROOM_HOME/tasks/$id")"
  # the worker's done is review: sweep never closes it, however clean, landed and idle
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = review ]
  CHARTROOM_SWEEP_SETTLE_MINUTES=0 run cr sweep --apply --json --idle-hours 0
  [ "$status" -eq 0 ]
  [ "$(jq '[.items[] | select(.class == "close")] | length' <<<"$output")" -eq 0 ]
  [[ "$(jq -r '.items[] | select(.class == "session") | .action + " " + .reason' <<<"$output")" == "human reported done "*" ago, awaiting your review (chartroom accept or close)" ]]
  [ -z "$(meta_of "$id" closed)" ]; [ -d "$wt" ]; alive "$ses"
  # the commander accepts it: now it is done, and sweep may close it
  cr accept "$id" >/dev/null
  # just finished: it waits until the XO has had time to see the report
  CHARTROOM_SWEEP_SETTLE_MINUTES=60 run cr sweep --json
  [ "$(jq '.items | length' <<<"$output")" -eq 0 ]
  json="$(sweep_json)"
  [ "$(jq -r '.items[] | select(.class == "close") | .action + " " + .task' <<<"$json")" = "apply $id" ]
  [ "$(jq -r '.items[] | select(.class == "session") | .action + " " + .reason' <<<"$json")" = "apply its task closes in this sweep" ]
  [ -z "$(meta_of "$id" closed)" ]; [ -d "$wt" ]; alive "$ses"
  run cr sweep --apply
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "sweep (applied): freed 1 done task(s) closed, 1 session(s) = 2 proc(s), "* ]]
  [ -n "$(meta_of "$id" closed)" ]
  [ ! -d "$wt" ]
  gone "$ses"
  events "$id" | grep -q "note: sweep: closed (done, worktree clean, nothing outside main)"
  grep -q "closed: $id" "$CHARTROOM_HOME/sweep.log"
}

@test "sweep never closes a done task with unlanded commits or a dirty worktree; once merged it does" {
  TASK_ENV="STUB_COMMIT=1" ship="$(finished_task)"
  dirty="$(finished_task --kind scout)"
  echo wip >"$(meta_of "$dirty" worktree)/notes.txt"
  TASK_ENV="STUB_MODE=fail" failed="$(finished_task)"
  cr accept "$ship" >/dev/null; cr accept "$dirty" >/dev/null
  ses="$(spawn "$BATS_TEST_TMPDIR" bash "$TOOLS/vite" --add-dir "$CHARTROOM_HOME/tasks/$failed")"
  dev="$(spawn "$(meta_of "$dirty" worktree)" bash "$TOOLS/vite" --port 5173)"
  # fresh: nothing is raised yet (the idle threshold, 24h by default)
  run cr sweep
  [[ "${lines[0]}" == *"needs a human: 0;"* ]]
  run cr sweep --apply --idle-hours 0
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "sweep (applied): freed nothing; needs a human: 3;"* ]]
  [[ "$output" == *"[$ship] done "*"not closeable: 1 commit(s) not in main (unpushed or unmerged)"* ]]
  [[ "$output" == *"[$dirty] done "*"not closeable: uncommitted changes in its worktree (1 path(s)); running "*" in the worktree of a done task idle "*" (holds 2 proc(s), "* ]]
  [[ "$output" == *"[$failed] failed "*"ago; its session is still open (holds 2 proc(s), "* ]]
  [ -z "$(meta_of "$ship" closed)" ]; [ -z "$(meta_of "$dirty" closed)" ]
  [ -f "$(meta_of "$dirty" worktree)/notes.txt" ]
  [ -d "$(meta_of "$ship" worktree)" ]
  alive "$ses"; alive "$dev"
  # merged into its base: landed, so it closes, and its branch goes with it (nothing unlanded)
  git -C "$PROJECT" merge -q --ff-only "chartroom/$ship"
  run cr sweep --apply
  [[ "${lines[0]}" == "sweep (applied): freed 1 done task(s) closed;"* ]]
  [ -n "$(meta_of "$ship" closed)" ]
  ! git -C "$PROJECT" rev-parse --verify -q "chartroom/$ship" >/dev/null
  grep -q "note: branch chartroom/$ship deleted (landed: merged into main" "$CHARTROOM_HOME/tasks/$ship/events.log"
  [ -z "$(meta_of "$dirty" closed)" ]
}

@test "sweep: an orphaned watch of this home is killed; one from elsewhere needs a human; a live one is left alone" {
  orphan="$(spawn_orphan "$CHARTROOM_HOME" bash "$TOOLS/bin/chartroom" watch)"
  pp="$(ps -o ppid= -p "$orphan" | tr -d ' ')"
  if [[ "$pp" != 1 ]] && ! ps -o args= -p "$pp" | grep -qE '(^|/)(launchd|init|systemd)( |$)'; then
    skip "orphans are reparented to $(ps -o args= -p "$pp") here, not init"
  fi
  stray="$(spawn_orphan "$BATS_TEST_TMPDIR" bash "$TOOLS/bin/chartroom" watch)"
  # (not in $(...): its parent must be this test's shell, which stays alive)
  spawn "$CHARTROOM_HOME" bash "$TOOLS/bin/chartroom" watch >"$BATS_TEST_TMPDIR/live.pid"; live="$(cat "$BATS_TEST_TMPDIR/live.pid")"
  json="$(sweep_json)"
  [ "$(item_for "$json" "$orphan" | jq -r '.class + " " + .action + " " + .what')" = "orphan apply chartroom watch" ]
  [[ "$(item_for "$json" "$orphan" | jq -r .reason)" == "its session is gone (parent pid 1"* || "$(item_for "$json" "$orphan" | jq -r .reason)" == "its session is gone (parent init"* ]]
  [ "$(item_for "$json" "$stray" | jq -r .action)" = human ]
  [ -z "$(item_for "$json" "$live")" ]
  run cr sweep
  [[ "$output" == *"[pid $stray] orphaned (its session is gone), but run from "* ]]
  run cr sweep --apply
  [[ "${lines[0]}" == "sweep (applied): freed 1 orphaned loop(s) = 2 proc(s), "* ]]
  gone "$orphan"
  alive "$stray"; alive "$live"
}

@test "sweep: the retired web dashboard's server for this home is stopped, tracked or not; another home's is left alone" {
  a="$(spawn "$BATS_TEST_TMPDIR" bash "$TOOLS/dashboard/server.py" --port 1 --pidfile "$CHARTROOM_HOME/.dashboard.pid")"
  b="$(spawn "$BATS_TEST_TMPDIR" bash "$TOOLS/dashboard/server.py" --port 2 --pidfile "$CHARTROOM_HOME/.dashboard.pid")"
  other="$(spawn "$BATS_TEST_TMPDIR" bash "$TOOLS/dashboard/server.py" --port 3 --pidfile "$BATS_TEST_TMPDIR/elsewhere/.dashboard.pid")"
  echo "$a 1 127.0.0.1" >"$CHARTROOM_HOME/.dashboard.pid"
  json="$(sweep_json)"
  [ -z "$(item_for "$json" "$other")" ]
  [ "$(item_for "$json" "$a" | jq -r '.action + ": " + .reason')" = "apply: the retired web dashboard, still running from before: the app replaces it" ]
  [ "$(item_for "$json" "$b" | jq -r '.action')" = apply ]
  cr sweep --apply >/dev/null
  gone "$a"; gone "$b"
  alive "$other"
}

@test "sweep stops a closed task's leftover session; a joined session's directory and a mere mention of a task are never targets" {
  id="$(finished_task)"
  cr close "$id" >/dev/null
  ses="$(spawn "$BATS_TEST_TMPDIR" bash "$TOOLS/vite" --add-dir "$CHARTROOM_HOME/tasks/$id" --settings "$CHARTROOM_HOME/tasks/$id/claude-settings.json")"
  j="$(cd "$PROJECT" && CLAUDECODE=1 CLAUDE_PID=$$ CLAUDE_CODE_SESSION_ID=sess-x cr join --agent claude --title joined | sed -n 's/^id=//p')"
  cr close "$j" >/dev/null
  mine="$(spawn "$PROJECT" bash "$TOOLS/vite")"
  # naming the task's directory is not enough to be its session (a pager on its report)
  pager="$(spawn "$BATS_TEST_TMPDIR" bash "$TOOLS/vite" "$CHARTROOM_HOME/tasks/$id/report.md")"
  json="$(sweep_json --idle-hours 0)"
  [ "$(item_for "$json" "$ses" | jq -r '.class + " " + .action + " " + .task')" = "session apply $id" ]
  [ -z "$(item_for "$json" "$mine")" ]
  [ -z "$(item_for "$json" "$pager")" ]
  run cr sweep --apply --idle-hours 0
  [[ "${lines[0]}" == "sweep (applied): freed 1 session(s) = 2 proc(s), "* ]]
  gone "$ses"
  alive "$mine"; alive "$pager"
  events "$id" | grep -q "note: sweep: stopped "
}

@test "sweep: a process in a chartroom worktree that no longer exists is killed; one no task records needs a human" {
  mkdir -p "$CHARTROOM_HOME/worktrees/proj/ghost" "$CHARTROOM_HOME/worktrees/proj/stray"
  ghost="$(spawn "$CHARTROOM_HOME/worktrees/proj/ghost" bash "$TOOLS/vite")"
  rm -rf "$CHARTROOM_HOME/worktrees/proj/ghost"
  stray="$(spawn "$CHARTROOM_HOME/worktrees/proj/stray" bash "$TOOLS/vite")"
  json="$(sweep_json)"
  [[ "$(item_for "$json" "$ghost" | jq -r '.action + ": " + .reason')" == "apply: its worktree "*"/worktrees/proj/ghost no longer exists" ]]
  [[ "$(item_for "$json" "$stray" | jq -r '.action + ": " + .reason')" == "human: runs in a chartroom worktree no task records ("*"/worktrees/proj/stray)" ]]
  # under a project's .worktrees/ (where another home may keep its worktrees) a missing dir is
  # never enough: that is for a human
  closed_record mine-1
  mkdir -p "$PROJECT/.worktrees/chartroom_theirs"
  theirs="$(spawn "$PROJECT/.worktrees/chartroom_theirs" bash "$TOOLS/vite")"
  rm -rf "$PROJECT/.worktrees/chartroom_theirs"
  [[ "$(item_for "$(sweep_json)" "$theirs" | jq -r '.action + ": " + .reason')" == "human: runs in "*"chartroom_theirs, which no longer exists and no task of this home records (another home's?)" ]]
  cr sweep --apply >/dev/null
  gone "$ghost"
  alive "$stray"; alive "$theirs"
}

@test "sweep closes a closed task's herdr tab only where herdr has its agent, and a leftover pane only in its worktree" {
  use_fake herdr
  export FAKE_HERDR_DIR="$BATS_TEST_TMPDIR/herdr"; mkdir -p "$FAKE_HERDR_DIR/agents" "$FAKE_HERDR_DIR/panes"; herdr_sock_up
  closed_record ok-1 '{"backend": "herdr:claude", "herdr_tab": "w1:t1"}'
  closed_record moved-2 '{"backend": "herdr:claude", "herdr_tab": "w1:t2"}'
  closed_record pane-3 '{"backend": "herdr:claude", "herdr_tab": "w1:t3"}'
  echo "w1:p1 w1:t1 idle" >"$FAKE_HERDR_DIR/agents/ok-1"    # its agent, in the recorded tab
  echo "w1:p9 w1:t9 idle" >"$FAKE_HERDR_DIR/agents/moved-2" # its agent, in another tab
  echo "w1:t5 $(meta_of pane-3 worktree)" >"$FAKE_HERDR_DIR/panes/w1_p5" # a pane left in its worktree
  echo "w1:t6 $BATS_TEST_TMPDIR" >"$FAKE_HERDR_DIR/panes/w1_p6"         # someone else's pane
  a="$(spawn "$BATS_TEST_TMPDIR" bash "$TOOLS/vite" --add-dir "$CHARTROOM_HOME/tasks/ok-1")"
  b="$(spawn "$BATS_TEST_TMPDIR" bash "$TOOLS/vite" --add-dir "$CHARTROOM_HOME/tasks/moved-2")"
  json="$(sweep_json)"
  [ "$(jq -c '[.items[] | select(.class == "session") | [.task, .action, .herdr_tab, .herdr_panes]]' <<<"$json")" = \
    '[["moved-2","apply",null,[]],["ok-1","apply","w1:t1",[]],["pane-3","apply",null,["w1:p5"]]]' ]
  [ -f "$FAKE_HERDR_DIR/agents/ok-1" ] # a dry run closes nothing
  run cr sweep --apply
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "sweep (applied): freed 3 session(s) = 4 proc(s), "* ]]
  grep -qx 'tab close w1:t1' "$FAKE_HERDR_DIR/calls.log"
  ! grep -qE 'tab close w1:t(2|9)|pane close w1:p6' "$FAKE_HERDR_DIR/calls.log"
  [ ! -e "$FAKE_HERDR_DIR/panes/w1_p5" ]; [ -e "$FAKE_HERDR_DIR/panes/w1_p6" ]
  gone "$a"; gone "$b"
  events ok-1 | grep -q "note: sweep: closed its herdr tab w1:t1"
  events pane-3 | grep -q "note: sweep: closed a leftover herdr pane w1:p5"
}

@test "sweep's default output stays short however busy the home is; --verbose and --json carry the detail" {
  # 14 done (accepted) tasks with commits that never landed, and live work to leave alone
  git -C "$PROJECT" checkout -q -b feature; echo x >"$PROJECT/f"; git -C "$PROJECT" add f; git -C "$PROJECT" commit -qm feat
  git -C "$PROJECT" checkout -q main
  local i id t; t="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  for i in $(seq 1 14); do
    id="unlanded-$i"; mkdir -p "$CHARTROOM_HOME/tasks/$id"
    jq -n --arg id "$id" --arg p "$PROJECT" --arg sha "$(git -C "$PROJECT" rev-parse main)" --arg t "$t" \
      '{schema: 1, id: $id, title: "feature \($id)", kind: "ship", backend: "command", project: $p, base: "main", base_sha: $sha,
        branch: "feature", worktree: "", created: $t, updated: $t, dispatched: $t}' >"$CHARTROOM_HOME/tasks/$id/meta.json"
    printf '%s note: dispatched via command\n%s done: shipped\n%s note: accepted\n' "$t" "$t" "$t" >"$CHARTROOM_HOME/tasks/$id/events.log"
  done
  id="$(finished_task)"; cr close "$id" >/dev/null
  for i in 1 2 3; do spawn "$BATS_TEST_TMPDIR" bash "$TOOLS/vite" --add-dir "$CHARTROOM_HOME/tasks/$id" >/dev/null; done
  run cr sweep --idle-hours 0
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -le 15 ]
  [[ "${lines[0]}" == "sweep (dry run): safe to free 1 session(s) = 6 proc(s), "*"; needs a human: 14; "* ]]
  [[ "$output" == *"… 4 more: chartroom sweep --verbose"* ]]
  for i in $(seq 1 "$(( ${#lines[@]} - 1 ))"); do [ "${#lines[$i]}" -le 160 ]; done
  run cr sweep --idle-hours 0 --verbose
  [ "$(grep -c '^  \[unlanded-' <<<"$output")" -eq 14 ]
  [[ "$output" == *"Sessions of finished tasks"* ]]
  [ "$(cr sweep --idle-hours 0 --json | jq '[.items[] | select(.action == "human")] | length')" -eq 14 ]
}

@test "sweep leaves another registered home's work alone: its workers, loops and listeners are neither freed nor listed" {
  # two homes working in one project, both with project-layout worktrees (.worktrees/)
  echo ".worktrees/" >"$PROJECT/.gitignore"
  other="$BATS_TEST_TMPDIR/other"
  CHARTROOM_HOME="$other" cr init --name other >/dev/null
  cr homes add here >/dev/null
  closed_record mine-1
  wt="$PROJECT/.worktrees/chartroom_theirs-1a2b"; mkdir -p "$wt" "$other/tasks/theirs-1a2b"
  jq -n --arg p "$PROJECT" --arg wt "$(cd "$wt" && pwd -P)" '{schema: 1, id: "theirs-1a2b", title: "theirs", kind: "scout",
    backend: "command", project: $p, base: "main", worktree: $wt}' >"$other/tasks/theirs-1a2b/meta.json"
  : >"$other/tasks/theirs-1a2b/events.log"
  worker="$(spawn "$wt" bash "$TOOLS/vite")"
  loop="$(spawn_orphan "$other" bash "$TOOLS/bin/chartroom" watch)"
  ear="$(spawn_orphan "$BATS_TEST_TMPDIR" bash "$TOOLS/bin/chartroom" listen theirs-1a2b)"
  # an unknown one still needs a human, as before
  stray="$(spawn "$PROJECT/.worktrees" bash -c 'mkdir -p chartroom_nobody && cd chartroom_nobody && exec bash "$1"' _ "$TOOLS/vite")"
  json="$(sweep_json --idle-hours 0)"
  [ -z "$(item_for "$json" "$worker")" ]
  [ -z "$(item_for "$json" "$loop")" ]
  [ -z "$(item_for "$json" "$ear")" ]
  [ "$(item_for "$json" "$stray" | jq -r .action)" = human ]
  cr sweep --apply --idle-hours 0 >/dev/null
  alive "$worker"; alive "$loop"; alive "$ear"; alive "$stray"
  # without the list of homes, each is what it was before: one for a human
  rm "$BATS_TEST_TMPDIR/homes"
  json="$(sweep_json)"
  [ "$(item_for "$json" "$worker" | jq -r '.action + ": " + .reason')" = "human: runs in a chartroom worktree no task records ($(cd "$wt" && pwd -P))" ]
  pp="$(ps -o ppid= -p "$loop" | tr -d ' ')"
  if [[ "$pp" == 1 ]] || ps -o args= -p "$pp" | grep -qE '(^|/)(launchd|init|systemd)( |$)'; then
    [ "$(item_for "$json" "$loop" | jq -r .action)" = human ]
    [ "$(item_for "$json" "$ear" | jq -r '.action + ": " + .reason')" = "human: orphaned listener for a task this home does not have" ]
  fi
}

@test "sweep keeps a removed task's processes as its own, never orphans (lib/marks.sh)" {
  command -v python3 >/dev/null && python3 -c 'import sqlite3' 2>/dev/null || skip "no python3 with sqlite3"
  export CHARTROOM_DB="$BATS_TEST_TMPDIR/state/chartroom/chartroom.db"
  TASK_ENV="STUB_MODE=decision" id="$(finished_task)"
  wt="$(meta_of "$id" worktree)"
  dev="$(spawn "$wt" bash "$TOOLS/vite")"
  cr remove "$id" >/dev/null
  json="$(sweep_json --idle-hours 0)"
  [ -z "$(item_for "$json" "$dev")" ]
  run cr sweep --apply --idle-hours 0
  [ "$status" -eq 0 ]
  alive "$dev"
  [ -z "$(meta_of "$id" closed)" ]
}

@test "sweep closes a removed task that is done and clean, by the rules for any task" {
  command -v python3 >/dev/null && python3 -c 'import sqlite3' 2>/dev/null || skip "no python3 with sqlite3"
  export CHARTROOM_DB="$BATS_TEST_TMPDIR/state/chartroom/chartroom.db"
  id="$(finished_task --kind scout)"
  cr accept "$id" >/dev/null
  cr remove "$id" >/dev/null
  run cr sweep --apply --idle-hours 0
  [ "$status" -eq 0 ]
  [ -n "$(meta_of "$id" closed)" ]
}

@test "sweep keeps watch --role second-mate under a live second-mate run, and reaps it when orphaned" {
  local h; h="$(cd "$CHARTROOM_HOME" && pwd -P)"
  # Synthetic process table: pid 200 is `chartroom second-mate run` (parent launchd/1),
  # pid 201 is its child `chartroom watch --role second-mate`,
  # pid 301 is an orphaned `chartroom watch --role second-mate` whose parent is pid 1.
  local out
  out="$(jq -n -f "$REPO_ROOT/lib/sweep.jq" \
    --argjson procs "$(jq -cn --arg h "$h" '[
      {pid:1, ppid:0, age:10000, cpu:0, pcpu:0, rss:100, tty:"", cwd:"/", args:"/sbin/launchd", root:"", root_gone:false},
      {pid:200, ppid:1, age:500, cpu:1, pcpu:0, rss:1000, tty:"", cwd:$h, args:"/usr/local/bin/chartroom second-mate run", root:"", root_gone:false},
      {pid:201, ppid:200, age:500, cpu:1, pcpu:0, rss:1000, tty:"", cwd:$h, args:"/usr/local/bin/chartroom watch --role second-mate", root:"", root_gone:false},
      {pid:301, ppid:1, age:500, cpu:1, pcpu:0, rss:1000, tty:"", cwd:$h, args:"/usr/local/bin/chartroom watch --role second-mate", root:"", root_gone:false}
    ]')" \
    --argjson tasks '[]' --argjson panes '[]' --argjson homes "$(jq -cn --arg h "$h" '[$h]')" \
    --argjson self 99999 --argjson idle 60 --argjson failed '[]' --argjson parkable '[]' --argjson releasable '[]' \
    --argjson others '{"homes":[],"ids":[],"wts":[]}')"
  # pid 201 (child of live second-mate run) must NOT be in items
  [ "$(jq '[.items[] | select(.pids | index(201))] | length' <<<"$out")" -eq 0 ]
  # pid 301 (orphaned watch) MUST be flagged action=apply
  [ "$(jq -r '[.items[] | select(.pids | index(301))][0].action' <<<"$out")" = "apply" ]
}

@test "sweep migration closes orphan cold reviews whose parent is closed, lists them, and skips any with an open ask" {
  local parent r_done r_ask r_dec wt_done wt_ask wt_dec r_ask_sid iid
  parent="$(TITLE="Closed parent" new_task --backend command --command true)"
  set_meta "$parent" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$parent" done "shipped" >/dev/null
  cr close "$parent" >/dev/null

  # Create orphan reviews pointing at the already-closed parent (historical leftover state)
  r_done="$(TITLE="Orphan review done" new_task --kind scout --backend command --command true)"
  wt_done="$(cr worktree "$r_done" 2>/dev/null)"
  set_meta "$r_done" ".dispatched = \"2026-01-01T00:01:00Z\" | .review_of = \"$parent\""
  cr event "$r_done" done "Verdict: Rework" >/dev/null

  r_ask="$(TITLE="Orphan review with inbox ask" new_task --kind scout --backend command --command true)"
  wt_ask="$(cr worktree "$r_ask" 2>/dev/null)"
  set_meta "$r_ask" ".dispatched = \"2026-01-01T00:02:00Z\" | .review_of = \"$parent\""
  cr event "$r_ask" done "Verdict: Rework" >/dev/null
  r_ask_sid="$(cr status --json | jq -r --arg id "$r_ask" '.[] | select(.id == $id) | .short_id')"
  iid="$(cr inbox add --project proj "Fix forward or accept findings from $r_ask_sid?")"

  r_dec="$(TITLE="Orphan review with decision" new_task --kind scout --backend command --command true)"
  wt_dec="$(cr worktree "$r_dec" 2>/dev/null)"
  set_meta "$r_dec" ".dispatched = \"2026-01-01T00:03:00Z\" | .review_of = \"$parent\""
  cr event "$r_dec" decision "Need your call on remaining findings" >/dev/null


  # Dry run: lists what would close (including a non-breaking decision) and what is skipped, changes nothing
  run cr sweep
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 orphan review(s) to close"* ]]
  [[ "$output" == *"Orphan cold reviews (parent already closed):"* ]]
  [[ "$output" == *"close  $r_done"* ]]
  [[ "$output" == *"close  $r_dec"* ]]
  [[ "$output" == *"skipped  $r_ask"*"open inbox ask ($iid)"* ]]
  [ -z "$(meta_of "$r_done" closed)" ]
  [ -d "$wt_done" ]

  run cr sweep --json
  [ "$status" -eq 0 ]
  [ "$(jq -r --arg id "$r_done" '.orphan_reviews[] | select(.task == $id) | .action' <<<"$output")" = "apply" ]
  [ "$(jq -r --arg id "$r_dec" '.orphan_reviews[] | select(.task == $id) | .action' <<<"$output")" = "apply" ]
  [ "$(jq -r --arg id "$r_ask" '.orphan_reviews[] | select(.task == $id) | .action' <<<"$output")" = "skip" ]

  # Apply: closes r_done and r_dec (with their worktrees), skips r_ask, prints what it did
  run cr sweep --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 orphan review(s) closed"* ]]
  [[ "$output" == *"closed  $r_done"* ]]
  [[ "$output" == *"closed  $r_dec"* ]]
  [[ "$output" == *"skipped  $r_ask"* ]]
  [ -n "$(meta_of "$r_done" closed)" ]; [ ! -d "$wt_done" ]
  [ -n "$(meta_of "$r_dec" closed)" ]; [ ! -d "$wt_dec" ]
  [ -z "$(meta_of "$r_ask" closed)" ]; [ -d "$wt_ask" ]
  events "$r_done" | grep -q "sweep: parent $parent is already closed"

  # Second run is idempotent: closed reviews are gone; only the guarded review remains skipped
  run cr sweep --apply
  [ "$status" -eq 0 ]
  [[ "$output" != *"$r_done"* ]]
  [[ "$output" != *"$r_dec"* ]]
  [[ "$output" == *"skipped  $r_ask"* ]]
}

@test "sweep closes orphan blocked/failed cold reviews, and skips reviews whose closed parent still has an open inbox ask" {
  local p1 r_blk r_fail wt_blk wt_fail p2 p2_sid r_pguard wt_pguard iid_p2
  # 1. Closed parent with no open asks: orphan blocked and failed reviews ARE closed
  p1="$(TITLE="Closed clean parent" new_task --backend command --command true)"
  set_meta "$p1" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$p1" done "shipped" >/dev/null
  cr close "$p1" >/dev/null

  r_blk="$(TITLE="Orphan blocked review" new_task --kind scout --backend command --command true)"
  wt_blk="$(cr worktree "$r_blk" 2>/dev/null)"
  set_meta "$r_blk" ".dispatched = \"2026-01-01T00:01:00Z\" | .review_of = \"$p1\""
  cr event "$r_blk" blocked "diff unavailable" >/dev/null

  r_fail="$(TITLE="Orphan failed review" new_task --kind scout --backend command --command true)"
  wt_fail="$(cr worktree "$r_fail" 2>/dev/null)"
  set_meta "$r_fail" ".dispatched = \"2026-01-01T00:02:00Z\" | .review_of = \"$p1\""
  cr event "$r_fail" failed "runner timed out" >/dev/null

  # 2. Closed parent whose inbox ask is still open (kept open by close guard): sweep MUST NOT close its review
  p2="$(TITLE="Closed parent with inbox ask" new_task --backend command --command true)"
  set_meta "$p2" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$p2" done "shipped" >/dev/null
  p2_sid="$(cr status --json | jq -r --arg id "$p2" '.[] | select(.id == $id) | .short_id')"
  r_pguard="$(TITLE="Review kept by parent guard" new_task --kind scout --backend command --command true)"
  wt_pguard="$(cr worktree "$r_pguard" 2>/dev/null)"
  set_meta "$r_pguard" ".dispatched = \"2026-01-01T00:01:00Z\" | .review_of = \"$p2\""
  cr event "$r_pguard" done "Verdict: Rework" >/dev/null
  iid_p2="$(cr inbox add --project proj "Confirm follow-up on $p2_sid?")"
  cr close "$p2" >/dev/null
  [ -z "$(meta_of "$r_pguard" closed)" ]

  run cr sweep --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 orphan review(s) closed"* ]]
  [[ "$output" == *"closed  $r_blk"* ]]
  [[ "$output" == *"closed  $r_fail"* ]]
  [[ "$output" == *"skipped  $r_pguard"*"parent $p2 has an open inbox ask ($iid_p2)"* ]]
  [ -n "$(meta_of "$r_blk" closed)" ]; [ ! -d "$wt_blk" ]
  [ -n "$(meta_of "$r_fail" closed)" ]; [ ! -d "$wt_fail" ]
  [ -z "$(meta_of "$r_pguard" closed)" ]; [ -d "$wt_pguard" ]

  # Once the parent's inbox ask is answered, sweep closes r_pguard
  cr todo done "$iid_p2" >/dev/null
  run cr sweep --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"closed  $r_pguard"* ]]
  [ -n "$(meta_of "$r_pguard" closed)" ]; [ ! -d "$wt_pguard" ]
}

# A review task idle since 2025 with a clean worktree (released at the TTL, lib/sweep.sh), in the
# home CHARTROOM_HOME names; prints "<id> <worktree>".
stale_review() {
  local id wt old="2025-01-01T00:00:00Z"
  id="$(new_task --backend command --command "$STUB {id}")"
  cr worktree "$id" >/dev/null
  wt="$(meta_of "$id" worktree)"
  set_meta "$id" ".dispatched=\"$old\" | .updated=\"$old\" | .created=\"$old\""
  printf '%s done: waiting in review\n' "$old" >"$CHARTROOM_HOME/tasks/$id/events.log"
  printf '%s %s' "$id" "$wt"
}

@test "sweep --all-homes: every home on this machine in turn, a dry run unless --apply; a client home is left to its brain" {
  files_only "a task's events.log, written by hand"
  other="$BATS_TEST_TMPDIR/other"; client="$BATS_TEST_TMPDIR/client"
  CHARTROOM_HOME="$other" cr init --name other >/dev/null
  CHARTROOM_HOME="$client" cr init --name client >/dev/null
  printf 'CHARTROOM_BRAIN=studio\n' >>"$client/config"
  cr homes add here >/dev/null
  read -r mine mine_wt <<<"$(stale_review)"
  read -r theirs theirs_wt <<<"$(CHARTROOM_HOME="$other" stale_review)"
  # a dry run: both homes say what they would free, nothing is freed or logged
  run cr sweep --all-homes
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^== ' <<<"$output")" -eq 2 ]
  [[ "$output" == *"== other · "*"== here · "*"(this home)"* || "$output" == *"== here · "*"(this home)"*"== other · "* ]]
  [[ "$output" != *"client"* ]]
  [ "$(grep -c 'sweep (dry run): safe to free 1 stale worktree(s) to release' <<<"$output")" -eq 2 ]
  [ -d "$mine_wt" ] && [ -d "$theirs_wt" ]
  [ ! -e "$CHARTROOM_HOME/sweep.log" ] && [ ! -e "$other/sweep.log" ]
  run cr sweep --all-homes --json
  [ "$(jq -c '[.[] | [.home, .result.applied, (.result.disk_hygiene | length)]] | sort' <<<"$output")" = '[["here",false,1],["other",false,1]]' ]
  # --apply: each home frees its own safe set, by its own rules
  run cr sweep --all-homes --apply --json
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[] | [.home, .result.applied, .result.disk_hygiene[0].result]] | sort' <<<"$output")" = '[["here",true,"released"],["other",true,"released"]]' ]
  [ ! -d "$mine_wt" ] && [ ! -d "$theirs_wt" ]
  grep -q "released worktree: $mine " "$CHARTROOM_HOME/sweep.log"
  grep -q "released worktree: $theirs " "$other/sweep.log"
  [ ! -e "$client/sweep.log" ]
  # the branches stay: only the worktrees went
  git -C "$PROJECT" rev-parse -q --verify "refs/heads/$(meta_of "$mine" branch)" >/dev/null
  run cr sweep --all-homes --apply
  [ "$(grep -c 'sweep (applied): freed nothing' <<<"$output")" -eq 2 ]
}
