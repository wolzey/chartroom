#!/usr/bin/env bats
# Releasing finished hc workers that cannot park, and the shells hc's keep leaves in place of an
# agent that ended (lib/park.sh, release), on the fake hc and herdr-app (test/fakes). The
# agent's process tree is a stand-in table (CHARTROOM_PS_FILE), as in park.bats.

load test_helper
setup() {
  common_setup
  use_fake hc herdr-app claude agy grok codex
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc" FAKE_HERDR_APP_DIR="$BATS_TEST_TMPDIR/app"
  export CHARTROOM_PS_FILE="$BATS_TEST_TMPDIR/ps" FAKE_HC_EXITED=1
  mkdir -p "$FAKE_HC_DIR" "$FAKE_HERDR_APP_DIR"; : >"$CHARTROOM_PS_FILE"
}
teardown() {
  [[ -f "$BATS_TEST_TMPDIR/core.pid" ]] && kill "$(cat "$BATS_TEST_TMPDIR/core.pid")" 2>/dev/null
  [[ -n "${CORE_DIR:-}" ]] && rm -rf "$CORE_DIR"
  return 0
}

core_up() { # a listening socket where the core's lock file says (as in hc.bats)
  local d="$XDG_STATE_HOME/herdr-core/default" i
  CORE_DIR="$(mktemp -d /tmp/crrl.XXXXXX)"; SOCK="$CORE_DIR/s"
  mkdir -p "$d"; printf '%s\n' "$SOCK" >"$d/core.lock"
  perl -MIO::Socket::UNIX -e 'my $s = IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 5) or die "$!"; while (my $c = $s->accept) { close $c }' "$SOCK" 3>&- &
  echo $! >"$BATS_TEST_TMPDIR/core.pid"
  for i in $(seq 1 50); do [[ -S "$SOCK" ]] && return 0; sleep 0.1; done
  return 1
}
refute() { if "$@"; then echo "expected to fail: $*" >&2; return 1; fi; }
hc_calls() { cat "$FAKE_HC_DIR/calls.log"; }
term() { jq -r "$2" "$FAKE_HC_DIR/terms/$1.json"; }
set_term() { local t="$1" f; shift; f="$FAKE_HC_DIR/terms/$t.json"; jq "$@" "$f" >"$f.tmp" && mv "$f.tmp" "$f"; }
live_of() { cr status --json | jq -r --arg i "$1" '.[] | select(.id == $i) | .live'; }
state_of() { cr status --json | jq -r --arg i "$1" '.[] | select(.id == $i) | .state'; }
ago() { date -u -v-"$1"M "+$2" 2>/dev/null || date -u -d "$1 minutes ago" "+$2"; } # <minutes> <format>
at_rest_long() { # <id>: its history 90 minutes old, its agent at rest for 80
  age_events "$1" "$(ago 90 %Y-%m-%dT%H:%M:%SZ)"
  set_term "$(meta_of "$1" hc_terminal)" --argjson ms "$(( ($(date +%s) - 4800) * 1000 ))" '.status_ms = $ms'
}
# A dispatched hc:<agent> worker, its process tree (the launcher and the agent) in the stand-in
# table, that reported <kind> if one is given. Prints the id.
worker() { # <agent> [kind text]
  local id t pid
  id="$(new_task --backend "hc:$1")"
  FAKE_HC_NO_HOOK=1 cr dispatch "$id" >/dev/null
  [[ -z "${2:-}" ]] || cr event "$id" "$2" "$3"
  t="$(meta_of "$id" hc_terminal)"; pid="$(term "$t" .pid)"
  printf '%s 1 bash %s\n%s %s %s --add-dir %s\n' "$pid" "$CHARTROOM_HOME/tasks/$id/launch.sh" \
    "$((pid + 500))" "$pid" "$BIN/$1" "$CHARTROOM_HOME/tasks/$id" >>"$CHARTROOM_PS_FILE"
  # A first look, so a later --once watch starts after this history.
  cr watch --once --timeout 1 >/dev/null 2>&1 || true
  printf '%s' "$id"
}
# hc's keep: the user's shell in place of the terminal's program, same address and name, no status.
keep_shell() { set_term "$1" '.argv = ["/bin/zsh"] | .status = null | .agent = "zsh"'; } # <address>

@test "release: finished agy, grok and codex workers at rest for the grace are released: screen kept, terminal gone, work intact, stopped, no lost wake" {
  core_up
  for agent in agy grok codex; do
    id="$(worker "$agent" done "finished; report.md")"; t="$(meta_of "$id" hc_terminal)"
    wt="$(meta_of "$id" worktree)"; branch="$(meta_of "$id" branch)"
    echo "the work" >"$wt/work.txt"; git -C "$wt" add work.txt; git -C "$wt" commit -qm "work"
    tip="$(git -C "$wt" rev-parse HEAD)"
    echo "the report" >"$CHARTROOM_HOME/tasks/$id/report.md"
    echo "$agent's last screen" >"$FAKE_HC_DIR/screen.$t"
    at_rest_long "$id"
    run cr watch --once --timeout 4
    [ "$status" -eq 124 ] # no wake at all
    refute grep -q "lost" <<<"$output"
    hc_calls | grep -qx "kill $t"
    hc_calls | grep -qx "rm $t"
    [ ! -f "$FAKE_HC_DIR/terms/$t.json" ]
    grep -q "$agent's last screen" "$CHARTROOM_HOME/tasks/$id/pane.log"
    [ -n "$(meta_of "$id" released)" ]
    [ -z "$(meta_of "$id" hc_terminal)" ]
    # the release is on record before the launcher's exited line, and nothing says lost
    r="$(grep -n "note: released (hc terminal $t; review" <(events "$id") | cut -d: -f1)"
    e="$(grep -n "exited: agent session ended" <(events "$id") | cut -d: -f1)"
    [ -n "$r" ] && [ -n "$e" ] && [ "$r" -lt "$e" ]
    refute grep -q " lost" <(events "$id")
    [ "$(live_of "$id")" = stopped ]
    [ "$(state_of "$id")" = review ]
    # the worktree, branch, commit, report and record are as they were
    [ -d "$wt" ] && [ "$(git -C "$wt" rev-parse HEAD)" = "$tip" ]
    [ "$(git -C "$wt" rev-parse "refs/heads/$branch")" = "$tip" ]
    [ "$(cat "$CHARTROOM_HOME/tasks/$id/report.md")" = "the report" ]
    # a later watch still has nothing to say of it
    run cr watch --once --timeout 2
    [ "$status" -eq 124 ]
  done
}

@test "release: never a worker that is working, blocked, at a decision, waiting, busy with a tool command, on screen, or inside the grace" {
  core_up
  a="$(worker agy)"; at_rest_long "$a"; set_term "$(meta_of "$a" hc_terminal)" '.status.state = "working"'
  b="$(worker grok done "finished")"; at_rest_long "$b"; set_term "$(meta_of "$b" hc_terminal)" '.status = {app: "grok", state: "blocked", kind: "permission", msg: "Run: rm"}'
  c="$(worker agy decision "which colour?")"; at_rest_long "$c"
  d="$(worker agy blocked "need the key")"; at_rest_long "$d"
  e="$(worker codex waiting "CI until 2099-01-01T00:00:00Z")"; at_rest_long "$e"
  # f: finished, but a dev server it started still runs under its agent
  f="$(worker agy done "finished")"; at_rest_long "$f"
  printf '9000 %s /bin/zsh -c npm run dev\n9001 9000 node vite\n' "$(( $(term "$(meta_of "$f" hc_terminal)" .pid) + 500 ))" >>"$CHARTROOM_PS_FILE"
  # g: finished and old by its log, but its agent ended a turn 10 minutes ago
  g="$(worker grok done "finished")"; at_rest_long "$g"
  set_term "$(meta_of "$g" hc_terminal)" --argjson ms "$(( ($(date +%s) - 600) * 1000 ))" '.status_ms = $ms'
  # h: finished just now
  h="$(worker agy done "finished")"
  # i: finished long ago, and its tab is the one Herdr shows
  i="$(worker agy done "finished")"; at_rest_long "$i"
  meta_of "$i" hc_tab >"$FAKE_HERDR_APP_DIR/shown"
  : >"$FAKE_HC_DIR/calls.log"
  run cr park --due
  [ "$status" -eq 0 ]
  refute grep -q "^released" <<<"$output"
  refute grep -qE "^(kill|rm) " "$FAKE_HC_DIR/calls.log"
  for id in "$a" "$b" "$c" "$d" "$e" "$f" "$g" "$h" "$i"; do
    [ -z "$(meta_of "$id" released)" ]
    [ -n "$(meta_of "$id" hc_terminal)" ]
  done
  grep -q "its agent is working" "$CHARTROOM_HOME/tasks/$a/.release-check"
  # (b: its prompt is raised in its log, which keeps it fresh: it is not even looked at)
  grep -q "its task is decision" "$CHARTROOM_HOME/tasks/$c/.release-check"
  grep -q "its task is blocked" "$CHARTROOM_HOME/tasks/$d/.release-check"
  grep -q "its task is waiting" "$CHARTROOM_HOME/tasks/$e/.release-check"
  grep -q "a tool command is still running under its agent: /bin/zsh -c npm run dev (pid 9000)" "$CHARTROOM_HOME/tasks/$f/.release-check"
  grep -q "at rest less than 60m" "$CHARTROOM_HOME/tasks/$g/.release-check"
  grep -q "it is on screen in Herdr" "$CHARTROOM_HOME/tasks/$i/.release-check"
  # a refusal is not written into a task's log, and is not looked at again within the grace
  refute grep -q "release" <(events "$f")
  # off at 0: nothing is released on its own
  rm -f "$FAKE_HERDR_APP_DIR/shown" "$CHARTROOM_HOME/tasks/$i/.release-check"
  CHARTROOM_PARK_AFTER_MINUTES=0 run cr watch --once --timeout 3
  [ -z "$(meta_of "$i" released)" ]
  # and with the grace back, the one that is now free to go goes
  run cr park --due
  [[ "$output" == *"released $i (finished)"* ]]
}

@test "release: a failed worker and one that stopped without reporting are released; a parkable claude parks instead, one with no session is released" {
  core_up
  a="$(worker grok failed "could not build")"
  b="$(worker agy)" # (dispatched, said nothing, its agent at rest: stopped-silent)
  # c: a claude worker chartroom can resume
  c="$(new_task --backend hc:claude)"; cr dispatch "$c" >/dev/null; cr event "$c" done "finished"
  tc="$(meta_of "$c" hc_terminal)"; pc="$(term "$tc" .pid)"; wt="$(meta_of "$c" worktree)"
  tr="$HOME/.claude/projects/${wt//[^A-Za-z0-9]/-}/$(meta_of "$c" session_id).jsonl"
  mkdir -p "$(dirname "$tr")"; echo '{"type":"user"}' >"$tr"
  printf '%s 1 bash %s\n%s %s %s --session-id x\n' "$pc" "$CHARTROOM_HOME/tasks/$c/launch.sh" "$((pc + 500))" "$pc" "$BIN/claude" >>"$CHARTROOM_PS_FILE"
  at_rest_long "$c"
  # d: a claude worker with no transcript to resume from
  d="$(new_task --backend hc:claude)"; cr dispatch "$d" >/dev/null; cr event "$d" done "finished"
  pd="$(term "$(meta_of "$d" hc_terminal)" .pid)"
  printf '%s 1 bash %s\n%s %s %s --session-id y\n' "$pd" "$CHARTROOM_HOME/tasks/$d/launch.sh" "$((pd + 500))" "$pd" "$BIN/claude" >>"$CHARTROOM_PS_FILE"
  at_rest_long "$d"
  at_rest_long "$a"; at_rest_long "$b" # (last: each worker above took a look of the watch, which releases too)
  run cr park --due
  [ "$status" -eq 0 ]
  [[ "$output" == *"parked $c "* ]]
  [[ "$output" == *"released $a (finished)"* ]]
  [[ "$output" == *"released $b (finished)"* ]]
  [ -n "$(meta_of "$c" parked)" ] && [ -z "$(meta_of "$c" released)" ]
  [ "$(live_of "$a")" = stopped ] && [ "$(state_of "$a")" = failed ]
  [ "$(live_of "$b")" = stopped ] && [ "$(state_of "$b")" = stopped-silent ]
  # d was refused a park (noted, which makes its log fresh); once that is as old, it is released
  grep -q "note: not parked: no transcript for its session" <(events "$d")
  [ -z "$(meta_of "$d" released)" ]
  at_rest_long "$d"
  run cr park --due
  [[ "$output" == *"released $d (finished)"* ]]
  [ "$(live_of "$d")" = stopped ]
}

@test "release: steer and attach on a released worker say so and point to a dispatch, never lost; peek shows its screen; dispatch starts afresh" {
  core_up
  id="$(worker agy done "finished")"; t="$(meta_of "$id" hc_terminal)"
  echo "what it last showed" >"$FAKE_HC_DIR/screen.$t"
  at_rest_long "$id"
  run cr park --due
  [[ "$output" == *"released $id (finished)"* ]]
  run cr steer "$id" "one more thing"
  [ "$status" -ne 0 ]
  [[ "$output" == *"was released at "*"its worktree, branch and report are kept"*"chartroom dispatch $id starts a fresh worker"* ]]
  refute grep -qE "lost|gone" <<<"$output"
  run cr attach "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"was released at "*"chartroom dispatch $id"* ]]
  refute grep -qE "lost|gone" <<<"$output"
  run cr peek "$id"
  [[ "$output" == *"== released at "*"chartroom dispatch $id starts a fresh worker"* ]]
  [[ "$output" == *"what it last showed"* ]]
  # a park is refused in the same words, not as a terminal that does not answer
  run cr park "$id"
  [ "$status" -ne 0 ]
  # a dispatch starts a fresh worker in the same worktree and clears the record
  wt="$(meta_of "$id" worktree)"
  FAKE_HC_NO_HOOK=1 run cr dispatch "$id"
  [ "$status" -eq 0 ]
  [ -z "$(meta_of "$id" released)" ]
  [ -n "$(meta_of "$id" hc_terminal)" ] && [ "$(meta_of "$id" hc_terminal)" != "$t" ]
  [ "$(meta_of "$id" worktree)" = "$wt" ]
  [ "$(live_of "$id")" = done ]
  # close ends a released task like any other
  id2="$(worker grok done "finished")"; at_rest_long "$id2"
  cr park --due >/dev/null
  [ -n "$(meta_of "$id2" released)" ]
  run cr close "$id2"
  [ "$status" -eq 0 ]
}

@test "release: the shell hc left in place of an agent is ended once its log is old: a finished task reads stopped, one lost mid-task stays gone; a shell in use is left" {
  core_up
  # a: finished, then its agent died and keep put a shell in its place
  a="$(worker agy done "finished")"; ta="$(meta_of "$a" hc_terminal)"
  # b: lost mid-task
  b="$(worker grok)"; tb="$(meta_of "$b" hc_terminal)"
  # c: a shell someone runs a command in
  c="$(worker agy done "finished")"; tc="$(meta_of "$c" hc_terminal)"
  # d: a fresh loss, its log not yet old
  d="$(worker agy done "finished")"; td="$(meta_of "$d" hc_terminal)"
  : >"$CHARTROOM_PS_FILE"
  for t in "$ta" "$tb" "$tc" "$td"; do keep_shell "$t"; printf '%s 1 /bin/zsh\n' "$(term "$t" .pid)" >>"$CHARTROOM_PS_FILE"; done
  printf '9100 %s vim notes.md\n' "$(term "$tc" .pid)" >>"$CHARTROOM_PS_FILE"
  echo "zsh: the dead agent's last lines" >"$FAKE_HC_DIR/screen.$ta"
  cr watch --once --timeout 1 >/dev/null 2>&1 || true
  for id in "$a" "$b" "$c"; do age_events "$id" "$(ago 90 %Y-%m-%dT%H:%M:%SZ)"; done
  run cr watch --once --timeout 4
  [ "$status" -eq 124 ]
  [ ! -f "$FAKE_HC_DIR/terms/$ta.json" ] && [ ! -f "$FAKE_HC_DIR/terms/$tb.json" ]
  [ -f "$FAKE_HC_DIR/terms/$tc.json" ] && [ -f "$FAKE_HC_DIR/terms/$td.json" ]
  grep -q "the dead agent's last lines" "$CHARTROOM_HOME/tasks/$a/pane.log"
  events "$a" | grep -q "note: released (hc terminal $ta; review, a shell hc left in place of its ended agent)"
  [ "$(live_of "$a")" = stopped ]
  # the one lost mid-task was lost: no released record, and it still reads gone
  [ -z "$(meta_of "$b" released)" ]
  events "$b" | grep -q "note: ended the shell hc left in place of its lost agent (hc terminal $tb"
  [ "$(live_of "$b")" = gone ]
  grep -q "a command runs in the shell hc left in its place: vim notes.md (pid 9100)" "$CHARTROOM_HOME/tasks/$c/.release-check"
  [ -z "$(meta_of "$d" released)" ]
}

@test "sweep: a finished worker that cannot park is listed as one to release, and --apply releases it, not asking a human about its session" {
  core_up
  export CHARTROOM_SWEEP_ONLY_UNDER="$BATS_TEST_TMPDIR" CHARTROOM_SWEEP_SETTLE_MINUTES=0
  id="$(worker agy done "finished")"; t="$(meta_of "$id" hc_terminal)"
  busy="$(worker grok)"; set_term "$(meta_of "$busy" hc_terminal)" '.status.state = "working"'
  at_rest_long "$id"; at_rest_long "$busy"
  : >"$FAKE_HC_DIR/calls.log"
  run cr sweep --json
  [ "$status" -eq 0 ]
  [ "$(jq -c .releasable <<<"$output")" = "[\"$id\"]" ]
  [ -z "$(meta_of "$id" released)" ]
  refute grep -qE "^(kill|rm) " "$FAKE_HC_DIR/calls.log"
  run cr sweep
  [[ "$output" == *"1 finished worker(s) to release"* ]]
  run cr sweep --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 finished worker(s) released"* ]]
  [[ "$output" == *"needs a human: 0"* ]]
  [ -n "$(meta_of "$id" released)" ]
  [ ! -f "$FAKE_HC_DIR/terms/$t.json" ]
  grep -q "released: $id" "$CHARTROOM_HOME/sweep.log"
  # the worker still at work is untouched
  [ -z "$(meta_of "$busy" released)" ]
  [ "$(term "$(meta_of "$busy" hc_terminal)" .state)" = live ]
  refute grep -qx "kill $(meta_of "$busy" hc_terminal)" "$FAKE_HC_DIR/calls.log"
}

@test "sweep: dead hc terminals of this home's tasks are ended with their screens kept; the commander's own terminal, another machine's, a live worker's and a shell in use are never touched" {
  core_up
  export CHARTROOM_SWEEP_ONLY_UNDER="$BATS_TEST_TMPDIR" CHARTROOM_SWEEP_SETTLE_MINUTES=0
  # a live worker, whose terminal names the workspace the crew's terminals carry
  live="$(worker agy)"; tl="$(meta_of "$live" hc_terminal)"; set_term "$tl" '.status.state = "working"'
  ws="$(term "$tl" '.labels["chartroom.workspace"]')"
  # the commander's own terminal: no chartroom labels at all
  hc run --bg --json --name "Main Session" -- /bin/zsh >/dev/null
  main="$(hc get "Main Session" | jq -r .address)"
  # a closed task whose terminal still runs
  closed="$(worker grok done "finished")"; tc="$(meta_of "$closed" hc_terminal)"
  set_meta "$closed" '.closed = "2026-01-01T00:00:00Z"'
  # a shell keep left under a terminal the task no longer records (agent=zsh)
  dead="$(worker agy done "finished")"; td="$(meta_of "$dead" hc_terminal)"
  keep_shell "$td"; set_meta "$dead" '.hc_terminal = ""'
  echo "zsh: what the dead worker left on screen" >"$FAKE_HC_DIR/screen.$td"
  # the same, but someone runs a command in it
  used="$(worker agy done "finished")"; tu="$(meta_of "$used" hc_terminal)"
  keep_shell "$tu"; set_meta "$used" '.hc_terminal = ""'
  # a recorded terminal that turned into a shell just now: the release pass's, after the grace
  fresh="$(worker agy done "finished")"; tf="$(meta_of "$fresh" hc_terminal)"; keep_shell "$tf"
  : >"$CHARTROOM_PS_FILE"
  printf '%s 1 /bin/zsh\n9200 %s npm run dev\n' "$(term "$tu" .pid)" "$(term "$tu" .pid)" >>"$CHARTROOM_PS_FILE"
  # another machine's terminal, as hc lists one (node/address), carrying this home's own labels
  jq -n --arg ws "$ws" --arg t "$dead" '{address: "m9/t3", name: $t, cwd: "/x", argv: ["/bin/bash"], state: "live", status: null, turn: 0, pid: 49999,
    labels: {"chartroom.workspace": $ws, "chartroom.task": $t}}' >"$FAKE_HC_DIR/terms/remote.json"
  cr watch --once --timeout 1 >/dev/null 2>&1 || true
  : >"$FAKE_HC_DIR/calls.log"
  # a dry run lists them and ends nothing
  run cr sweep --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.hc_strays[] | select(.action == "apply") | .terminal] | sort' <<<"$output")" = "$(jq -cn --arg a "$tc" --arg b "$td" '[$a, $b] | sort')" ]
  [ "$(jq -r --arg t "$tu" '.hc_strays[] | select(.terminal == $t) | .action + ": " + .reason' <<<"$output")" = "skip: a command runs in it: npm run dev (pid 9200)" ]
  [ "$(jq -r --arg t "$tc" '.hc_strays[] | select(.terminal == $t) | .kind' <<<"$output")" = closed ]
  [ "$(jq -r --arg t "$td" '.hc_strays[] | select(.terminal == $t) | .kind' <<<"$output")" = shell ]
  refute grep -qE "^(kill|rm) " "$FAKE_HC_DIR/calls.log"
  run cr sweep
  [[ "$output" == *"2 dead hc terminal(s) to end"* ]]
  run cr sweep --apply --verbose
  [ "$status" -eq 0 ]
  [[ "$output" == *"2 dead hc terminal(s) ended"* ]]
  [[ "$output" == *"hc terminals no worker runs in any more"* ]]
  for t in "$tc" "$td"; do
    hc_calls | grep -qx "kill $t"
    hc_calls | grep -qx "rm $t"
    [ ! -f "$FAKE_HC_DIR/terms/$t.json" ]
  done
  grep -q "what the dead worker left on screen" "$CHARTROOM_HOME/tasks/$dead/pane.log"
  events "$dead" | grep -q "note: sweep: ended hc terminal $td (a shell hc left in place of an agent that ended"
  grep -q "ended hc terminal: $dead $td (shell)" "$CHARTROOM_HOME/sweep.log"
  grep -q "ended hc terminal: $closed $tc (closed)" "$CHARTROOM_HOME/sweep.log"
  # never: the commander's own terminal, another machine's, the live worker's, the shell in use,
  # the one the release pass will see to
  for t in "$main" "$tl" "$tu" "$tf"; do
    [ "$(term "$t" .state)" = live ]
    refute grep -qE "^(kill|rm|read) $t( |$)" "$FAKE_HC_DIR/calls.log"
  done
  [ -f "$FAKE_HC_DIR/terms/remote.json" ]
  refute grep -q "m9/t3" "$FAKE_HC_DIR/calls.log"
  refute grep -q "Main Session" "$FAKE_HC_DIR/calls.log"
}
