#!/usr/bin/env bats
# Wakes the XO no longer gets: a second mate that sleeps with the machine, or is gone for less than
# CHARTROOM_SECOND_MATE_DOWN_SECONDS, wakes no one; a state the XO was already told of, with
# nothing new since, is told once (the record of what was told commits with the watch's cursor);
# a stale escalation of an agent's error is acked, not told; and a worker's one-script habit asks
# the commander once.
#
# The second mate here is a fake: a process that reads as `second-mate run`, with a heartbeat
# this test writes at the age it wants. The machine's last sleep is the fake sysctl's
# kern.sleeptime and kern.waketime (macOS reports them; CI's Linux has none, so a run without the
# files has none).

load test_helper

setup() {
  common_setup
  export CHARTROOM_SECOND_MATE=on
  export CHARTROOM_SECOND_MATE_HEARTBEAT=2
  export CHARTROOM_SECOND_MATE_STALE_SECONDS=6
  # (watch --once's hold from first sight is off here, so these tests see the grace alone; the test
  # of the two together sets its own)
  export CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS=0
  export CHARTROOM_WATCH_INTERVAL=1
  use_fake sysctl
  export FAKE_NODE_DIR="$BATS_TEST_TMPDIR/node"; mkdir -p "$FAKE_NODE_DIR/sysctl"
  cr init --name test-home >/dev/null
  SMPID=""
}

teardown() {
  [[ -z "$SMPID" ]] || kill "$SMPID" 2>/dev/null || true
  [[ ! -f "$CHARTROOM_HOME/second-mate/service.pid" ]] || as_commander second-mate stop >/dev/null 2>&1 || true
}

# A process that reads as the second mate's daemon (second_mate_daemon_alive checks its argv).
fake_second_mate() {
  ( exec -a "chartroom second-mate run" sleep 600 ) >/dev/null 2>&1 3>&- &
  SMPID=$!
}
# Its heartbeat, written <age> seconds ago (and in <mode>, on by default).
heartbeat() { # <age seconds> [mode]
  # (a temp file moved into place, as the service writes it: a watch never reads half of one)
  # (named for the shell that writes it, taken here: a redirect's words are expanded in the child)
  local now f="$CHARTROOM_HOME/second-mate/heartbeat.json" t; now="$(date +%s)"; t="$f.tmp.$BASHPID"
  mkdir -p "$CHARTROOM_HOME/second-mate"
  jq -cn --argjson pid "$SMPID" --argjson e "$((now - $1))" --arg m "${2:-on}" \
    '{schema: 1, pid: $pid, started: "2026-12-01T00:00:00Z", at: "2026-12-01T00:00:00Z", epoch: $e,
      version: "test", mode: $m, in_flight: 0, last_wake_at: null}' >"$t" && mv -f "$t" "$f"
}
# The machine last woke <ago> seconds ago, after sleeping <slept> (none by default), as macOS's
# kern.waketime and kern.sleeptime say.
woke() { # <ago> [slept]
  local w=$(( $(date +%s) - $1 ))
  echo "{ sec = $w, usec = 0 } Mon Dec  7 00:00:00 2026" >"$FAKE_NODE_DIR/sysctl/kern.waketime"
  echo "{ sec = $(( w - ${2:-0} )), usec = 0 } Mon Dec  7 00:00:00 2026" >"$FAKE_NODE_DIR/sysctl/kern.sleeptime"
}
# A dispatched task that probes nothing (its wakes come from its log alone).
quiet_task() {
  local id; id="$(new_task --backend subagent)"
  set_meta "$id" '.dispatched = "2026-12-01T00:00:00Z"'
  printf '%s' "$id"
}
count() { grep -cF -- "$1" <<<"$output" || true; } # <text>: lines of the last run's output holding it
# Run outside this process tree, as the second mate's daemon or the commander's terminal would (a
# test run inside a crew worker would otherwise be refused as that worker).
# Each call's files have a name no other call has (a reused name would hand back that call's
# output and status while this one still runs); its status is moved into place whole.
as_commander() {
  local o i rc
  o="$(mktemp "$BATS_TEST_TMPDIR/commander.XXXXXX")"
  ( ( "$CHARTROOM" "$@" >"$o.out" 2>&1; echo $? >"$o.rc.tmp"; mv -f "$o.rc.tmp" "$o.rc" ) 3>&- & )
  for i in $(seq 1 300); do [[ -f "$o.rc" ]] && break; sleep 0.1; done
  cat "$o.out" 2>/dev/null; rc="$(cat "$o.rc" 2>/dev/null || true)"; return "${rc:-1}"
}
escalate() { as_commander second-mate escalate "$@"; } # -> the es- id
# The cursor's inode: each watch writes the cursor anew (a temp file moved over it) in its first round.
cursor_ino() { ls -i "$CHARTROOM_HOME/.watch-cursor" 2>/dev/null | awk '{print $1}'; }
first_round() { # <the inode before the watch started>: waits until it has done a round
  local i
  for i in $(seq 1 200); do [[ "$(cursor_ino)" != "$1" ]] && return 0; sleep 0.1; done
  echo "the watch did no round in 20 s" >&2; return 1
}
# Starts `watch --once --timeout <seconds>` in the background (its pid in W), the service beating
# until the watch has done its first round: a loaded machine can take seconds to start one, and a
# first round that finds the heartbeat stale past the threshold gives a down before the test begins.
watch_bg() { # <out file> <seconds>
  local ino stop="$BATS_TEST_TMPDIR/beat.stop" b rc=0
  ino="$(cursor_ino)"; rm -f "$stop"
  ( while [[ ! -f "$stop" ]]; do heartbeat 0; sleep 0.5; done ) 3>&- &
  b=$!
  "$CHARTROOM" watch --once --timeout "$2" >"$1" 2>&1 3>&- &
  W=$!
  first_round "$ino" || rc=$?
  touch "$stop"; wait "$b" 2>/dev/null || true
  return "$rc"
}
beat_until_gone() { # <watch pid>: the service beats every second until that watch has exited
  local i
  for i in $(seq 1 25); do heartbeat 0; kill -0 "$1" 2>/dev/null || return 0; sleep 1; done
}
open_es() { cr second-mate escalations --json | jq -c --arg t "$1" --arg r "$2" '[.[] | select(.task == $t and .reason == $r) | .id]'; } # <task> <reason>
# The second mate's state as a cursor holds it: its whole @sm line (watch_sm_line).
sm_is() { # <state> [note...]
  local want="@sm" a; for a in "$@"; do want+=$'\t'"$a"; done
  grep -qxF -- "$want" "${CURSOR:-$CHARTROOM_HOME/.watch-cursor}"
}

@test "a 3-minute sleep wakes no one: no down, no back, and the stream stays filtered meanwhile" {
  # (a grace shorter than the sleep, so only the sleep's own logic keeps the down away)
  export CHARTROOM_SECOND_MATE_DOWN_SECONDS=120
  fake_second_mate; heartbeat 0
  local id; id="$(quiet_task)"
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]
  sm_is up
  # The machine slept 3 minutes and just woke: the heartbeat is 3 minutes old.
  heartbeat 180; woke 2 177
  cr event "$id" decision "routine formatting choice?" >/dev/null
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate")" -eq 0 ]
  [ "$(count "routine formatting choice?")" -eq 0 ]
  sm_is up
  # The second mate beats again: nothing to say.
  heartbeat 0
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate")" -eq 0 ]
}

@test "a heartbeat hours old is the sleep's when the machine woke just now: no down, then no back" {
  fake_second_mate; heartbeat 0
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]
  heartbeat $((3 * 3600)); woke 3 $((3 * 3600 - 5))
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate down]")" -eq 0 ]
  heartbeat 0
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate back]")" -eq 0 ]
  sm_is up
}

@test "without a kernel wake time, a watch whose own wait jumped past the heartbeat's staleness reads it as a sleep" {
  fake_second_mate; heartbeat 0
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]
  # (a grace shorter than the gap, so only the sleep the watch measured keeps the down away; set
  # only now, so a slow start of the watch above is no down)
  export CHARTROOM_SECOND_MATE_DOWN_SECONDS=8
  local out="$BATS_TEST_TMPDIR/watch.out" w rc=0
  watch_bg "$out" 20; w=$W # (a round done, so the next has one before it to measure from)
  # The machine sleeps 10 s (the watch stops); the service last beat just before.
  kill -STOP "$w"
  heartbeat 1
  sleep 10
  kill -CONT "$w"
  sleep 2
  beat_until_gone "$w"
  wait "$w" || rc=$?
  echo "rc=$rc"; cat "$out" # (shown if the test fails)
  [ "$rc" -eq 124 ]
  [ "$(grep -cF -- "[second-mate" "$out")" -eq 0 ]
  [ -s "$CHARTROOM_HOME/.watch-woke-at" ]
}

@test "frequent short sleeps count only their seconds: a service gone past the threshold still gives exactly one down" {
  fake_second_mate; heartbeat 0
  run cr watch --once --timeout 1
  sm_is up
  # A Mac that dark-wakes every 48 s after a sleep of 1 to 3 s (on a USB-C event, say): its wake
  # time is never 48 s old. The service has been gone 6 minutes, past the 5-minute threshold.
  echo "48 3" >"$FAKE_NODE_DIR/sysctl/wake-every"
  heartbeat 360
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate down]")" -eq 1 ]
  sm_is down
  # Wakes every 4 s after a second asleep, the service going quiet while the watch runs: one down
  # once it has been gone the threshold less the seconds asleep, across several wakes, and no other.
  export CHARTROOM_SECOND_MATE_DOWN_SECONDS=12
  heartbeat 0
  run cr watch --once --timeout 2
  [ "$(count "[second-mate back]")" -eq 1 ]
  echo "4 1" >"$FAKE_NODE_DIR/sysctl/wake-every"
  run cr watch --once --timeout 30
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate down]")" -eq 1 ]
  run cr watch --once --timeout 6
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate down]")" -eq 0 ]
}

@test "a long sleep followed by a two-second one: both count, so no down" {
  fake_second_mate; heartbeat 0
  run cr watch --once --timeout 1
  sm_is up
  # The machine slept 3 hours and woke 10 s ago; the service beat just before it slept, not since.
  heartbeat $((3 * 3600)); woke 10 $((3 * 3600 - 20))
  run cr watch --once --timeout 2
  [ "$(count "[second-mate")" -eq 0 ]
  # A dark wake: it slept 2 s more, and the kernel now knows only that sleep.
  woke 1 2
  run cr watch --once --timeout 2
  [ "$(count "[second-mate")" -eq 0 ]
  sm_is up
}

@test "a sleep the watch measured, then a two-second one the kernel recorded: both count" {
  fake_second_mate; heartbeat 0
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]
  export CHARTROOM_SECOND_MATE_DOWN_SECONDS=8
  local out="$BATS_TEST_TMPDIR/watch.out" w rc=0
  watch_bg "$out" 20; w=$W
  # The machine sleeps 10 s (the watch stops; no kernel time); the service last beat just before.
  kill -STOP "$w"
  heartbeat 1
  sleep 10
  kill -CONT "$w"
  sleep 1
  # Then a dark wake after 2 s asleep, which the kernel records; rounds go on a while before the
  # service beats again.
  woke 0 2
  sleep 3
  beat_until_gone "$w"
  wait "$w" || rc=$?
  echo "rc=$rc"; cat "$out" # (shown if the test fails)
  [ "$rc" -eq 124 ]
  [ "$(grep -cF -- "[second-mate" "$out")" -eq 0 ]
}

@test "a clock jump whose estimated start comes before the last heartbeat counts its part after it" {
  fake_second_mate; heartbeat 0
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]
  export CHARTROOM_SECOND_MATE_DOWN_SECONDS=8
  local out="$BATS_TEST_TMPDIR/watch.out" w rc=0
  watch_bg "$out" 20; w=$W
  # The machine sleeps 12 s (the watch stops; no kernel times), and the service beats once 2 s in
  # (a dark wake): the jump the watch measures, from when its wait would have ended, begins before it.
  kill -STOP "$w"
  sleep 2
  heartbeat 0
  sleep 10
  kill -CONT "$w"
  sleep 3
  beat_until_gone "$w"
  wait "$w" || rc=$?
  echo "rc=$rc"; cat "$out" # (shown if the test fails)
  [ "$rc" -eq 124 ]
  [ "$(grep -cF -- "[second-mate" "$out")" -eq 0 ]
}

@test "a stale heartbeat removed while the watch waits keeps the grace dated from it" {
  export CHARTROOM_SECOND_MATE_DOWN_SECONDS=12
  fake_second_mate; heartbeat 0
  run cr watch --once --timeout 1
  sm_is up
  # The service wedged 9 s ago; a clean stop then takes its heartbeat away while the watch runs.
  heartbeat 9
  local out="$BATS_TEST_TMPDIR/watch.out" w rc=0 ino; ino="$(cursor_ino)"
  "$CHARTROOM" watch --once --timeout 10 >"$out" 2>&1 3>&- &
  w=$!
  first_round "$ino"
  rm -f "$CHARTROOM_HOME/second-mate/heartbeat.json"
  wait "$w" || rc=$?
  [ "$rc" -eq 0 ]
  [ "$(grep -cF -- "[second-mate down]" "$out")" -eq 1 ]
}

@test "a 6-minute outage gives one down and one back; the threshold is configurable; a daemon in another mode drops the filter at once" {
  fake_second_mate; heartbeat 0
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]
  # Down for 6 minutes, the machine awake throughout (its last wake 2 hours ago).
  heartbeat 360; woke 7200
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate down]")" -eq 1 ]
  sm_is down
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate down]")" -eq 0 ]
  heartbeat 0
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate back]")" -eq 1 ]
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate")" -eq 0 ]
  # A 3-minute outage is a down under a 2-minute threshold.
  heartbeat 180
  CHARTROOM_SECOND_MATE_DOWN_SECONDS=120 run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate down]")" -eq 1 ]
  heartbeat 0
  run cr watch --once --timeout 3
  [ "$(count "[second-mate back]")" -eq 1 ]
  # A daemon beating in shadow mode handles nothing: the XO takes the full stream at once.
  heartbeat 0 shadow
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate down]")" -eq 1 ]
}

@test "watch --once's hold from first sight and the grace from the last heartbeat: a down needs both past" {
  fake_second_mate; heartbeat 0
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]
  export CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS=60
  # Gone 6 minutes, the machine awake: past the grace, but this cursor first sees it now.
  heartbeat 360; woke 7200
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate")" -eq 0 ]
  sm_is up
  grep -qE $'^@sm_down\t[0-9]+$' "$CHARTROOM_HOME/.watch-cursor"
  # First seen 2 minutes ago: the hold has run out as well.
  local c="$CHARTROOM_HOME/.watch-cursor" e=$(( $(date +%s) - 120 ))
  awk -v e="$e" 'BEGIN { FS = OFS = "\t" } $1 == "@sm_down" { $2 = e } { print }' "$c" >"$c.new" && mv "$c.new" "$c"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate down]")" -eq 1 ]
  sm_is down
  ! grep -q '^@sm_down' "$c"
  heartbeat 0
  run cr watch --once --timeout 3
  [ "$(count "[second-mate back]")" -eq 1 ]
  # Stale 10 s under a 1 s hold: the hold runs out a round in, but the grace has not.
  export CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS=1
  heartbeat 10
  run cr watch --once --timeout 3
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate")" -eq 0 ]
  sm_is up
}

@test "the fall-back stream replays what no one was given, not what the XO already had or what was settled" {
  local id es card="$CHARTROOM_HOME/permits"
  id="$(quiet_task)"
  # No second mate yet: a down no one is told of (quiet), so its coming up brings no back.
  run cr watch --once --timeout 1
  sm_is down quiet
  fake_second_mate; heartbeat 0
  run cr watch --once --timeout 1
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate back]")" -eq 0 ]
  sm_is up
  # While filtered: a breaking report (the XO gets it), a card answered since, a card the second
  # mate handed the XO, and a question no one has handled yet.
  cr event "$id" blocked --breaking "the shared database is down" >/dev/null
  run cr watch --once --timeout 2
  [ "$status" -eq 0 ]
  [ "$(count "the shared database is down")" -eq 1 ]
  mkdir -p "$card/$id"
  local p now; now="$(date +%s)"
  for p in p-aa000001 p-aa000002; do
    jq -n --arg id "$p" --arg task "$id" --argjson now "$now" '{id: $id, task: $task, created: ($now | todate),
      created_epoch: $now, expires_epoch: ($now + 900), event: "permission", blocking: true, tool: "Bash",
      input: {command: "ls /srv/x"}, sig: ("sig-" + $id), desc: "Bash \"ls /srv/x\"", cwd: "/tmp", why: "test call",
      rule: "commander:elsewhere", reason: "outside-worktree", pattern: "ls /srv/x", offer: null}' >"$card/$id/$p.json"
    printf '%s permit: asks %s: Bash "ls /srv/x" (commander:elsewhere, outside-worktree); waits 15m, then denies.\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$p" >>"$(log_of "$id")"
  done
  jq -n '{answer: "once", by: "commander", at: "2026-12-07T00:00:00Z"}' >"$card/$id/p-aa000001.answer.json"
  es="$(CHARTROOM_PERMIT_ESCALATE_DIRECT=xo escalate --task "$id" --reason permit --ref p-aa000002 --summary "a read outside the worktree")"
  cr event "$id" decision "routine question no one handled" >/dev/null
  run cr watch --once --timeout 2
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $es]")" -eq 1 ]
  [ "$(count "routine question no one handled")" -eq 0 ]
  # The second mate stays down past the threshold: the fall-back replays only the unhandled question.
  heartbeat 400; woke 7200
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate down]")" -eq 1 ]
  [ "$(count "routine question no one handled")" -eq 1 ]
  [ "$(count "the shared database is down")" -eq 0 ]
  [ "$(count "p-aa000001")" -eq 0 ]
  [ "$(count "p-aa000002")" -eq 0 ]
}

@test "a task the XO read before the second mate started is not replayed when it goes down (a real start reconciles)" {
  local stub="$BATS_TEST_TMPDIR/sm-judge.sh" id i
  printf '#!/usr/bin/env bash\nexit 0\n' >"$stub"; chmod +x "$stub"
  export CHARTROOM_SECOND_MATE_CMD="$stub" CHARTROOM_SECOND_MATE_COALESCE=0
  id="$(quiet_task)"
  # No second mate yet: the XO's full stream gives it the question.
  run cr watch --once --timeout 1
  cr event "$id" decision "old question the XO answered" >/dev/null
  run cr watch --once --timeout 2
  [ "$(count "old question the XO answered")" -eq 1 ]
  # A real start: it folds what the XO's cursor read into the second mate's committed cursor.
  as_commander second-mate start >/dev/null
  for i in $(seq 1 50); do [[ -s "$CHARTROOM_HOME/second-mate/heartbeat.json" ]] && break; sleep 0.2; done
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  sm_is up
  as_commander second-mate stop >/dev/null
  # Gone past the grace, the machine awake: the fall-back replays nothing the XO already had.
  jq -cn --argjson e "$(( $(date +%s) - 400 ))" '{schema: 1, pid: 1, started: "2026-12-01T00:00:00Z",
    at: "2026-12-01T00:00:00Z", epoch: $e, version: "test", mode: "on", in_flight: 0, last_wake_at: null}' \
    >"$CHARTROOM_HOME/second-mate/heartbeat.json"
  woke 7200
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate down]")" -eq 1 ]
  [ "$(count "old question the XO answered")" -eq 0 ]
}

@test "a second outage with no restart between replays nothing the XO had in the first" {
  fake_second_mate; heartbeat 0
  local id; id="$(quiet_task)"
  run cr watch --once --timeout 1
  sm_is up
  heartbeat 400; woke 7200
  run cr watch --once --timeout 3
  [ "$(count "[second-mate down]")" -eq 1 ]
  cr event "$id" decision "a question the XO had in the first outage" >/dev/null
  run cr watch --once --timeout 3
  [ "$(count "a question the XO had in the first outage")" -eq 1 ]
  # Its heartbeat resumes (a wedged watch let go, say): no start, so nothing is reconciled.
  heartbeat 0
  run cr watch --once --timeout 3
  [ "$(count "[second-mate back]")" -eq 1 ]
  heartbeat 400
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate down]")" -eq 1 ]
  [ "$(count "a question the XO had in the first outage")" -eq 0 ]
}

@test "a service gone with no heartbeat left is dated from when the cursor first found it gone" {
  # A clean stop removes the heartbeat; the second mate's committed cursor shows it ran here.
  touch "$CHARTROOM_HOME/.watch-cursor.second-mate.committed"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate")" -eq 0 ]
  grep -qE $'^@sm\tup\tsince=[0-9]+$' "$CHARTROOM_HOME/.watch-cursor"
  # The same cursor, the grace run out since it first found the service gone: one down.
  local c="$CHARTROOM_HOME/.watch-cursor"
  sed -E "s/^(@sm"$'\t'"up"$'\t'"since=)[0-9]+$/\1$(( $(date +%s) - 400 ))/" "$c" >"$BATS_TEST_TMPDIR/cursor" && cp "$BATS_TEST_TMPDIR/cursor" "$c"
  grep -qE $'^@sm\tup\tsince=[0-9]+$' "$c"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate down]")" -eq 1 ]
  sm_is down
  run cr watch --once --timeout 2
  [ "$(count "[second-mate")" -eq 0 ]
}

@test "a down the XO was never told of brings no back, however the watch came to it" {
  # The second mate off: the XO takes the full stream.
  CHARTROOM_SECOND_MATE=off run cr watch --once --timeout 1
  sm_is off
  # Turned on, its daemon not beating yet: a down no one is told of.
  fake_second_mate
  run cr watch --once --timeout 2
  [ "$(count "[second-mate")" -eq 0 ]
  sm_is down quiet
  heartbeat 0
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate back]")" -eq 0 ]
  sm_is up
}

@test "a down told on one cursor brings that cursor a back; a cursor never told of it gets none" {
  fake_second_mate; heartbeat 0
  local client="$BATS_TEST_TMPDIR/client-cursor"
  run cr watch --once --timeout 1
  sm_is up
  # The service is gone past the grace: the home's XO is told.
  heartbeat 400; woke 7200
  run cr watch --once --timeout 3
  [ "$(count "[second-mate down]")" -eq 1 ]
  sm_is down
  # A client cursor made now finds the outage taken over already: a quiet down, no replay.
  run cr watch --once --cursor "$client" --timeout 2
  [ "$(count "[second-mate down]")" -eq 0 ]
  CURSOR="$client" sm_is down quiet
  # The service comes back: only the told cursor hears of it.
  heartbeat 0
  run cr watch --once --cursor "$client" --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate back]")" -eq 0 ]
  CURSOR="$client" sm_is up
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate back]")" -eq 1 ]
  sm_is up
}

@test "a state the second mate logged from a probe, replayed by a fall-back the XO already had, is held back; probe lines are no news" {
  fake_second_mate; heartbeat 0
  local id; id="$(quiet_task)"
  run cr watch --once --timeout 1
  # While filtered, the second mate takes a probe's word that the worker's terminal is gone.
  printf '%s note: probe: lost: hc terminal t1 is no longer running\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  # It dies before handling it: the fall-back gives it to the XO.
  heartbeat 400; woke 7200
  run cr watch --once --timeout 3
  [ "$(count "[second-mate down]")" -eq 1 ]
  [ "$(count "note: probe: lost: hc terminal t1")" -eq 1 ]
  heartbeat 0
  run cr watch --once --timeout 3
  [ "$(count "[second-mate back]")" -eq 1 ]
  # Back, it logs the same state from its next probe, then dies again: the replay holds both back.
  printf '%s note: probe: lost: hc terminal t1 is no longer running\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  run cr watch --once --timeout 2
  heartbeat 400
  run cr watch --once --timeout 3
  [ "$(count "[second-mate down]")" -eq 1 ]
  [ "$(count "lost: hc terminal t1")" -eq 0 ]
}

@test "a new prompt, or a usage stop that resets at another hour, is news however alike its words" {
  local id; id="$(quiet_task)"
  run cr watch --once --timeout 1
  local t; t="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '%s agent: awaiting-input: claude asks to run bash scripts/part1.sh\n' "$t" >>"$(log_of "$id")"
  run cr watch --once --timeout 3
  [ "$(count "scripts/part1.sh")" -eq 1 ]
  printf '%s agent: awaiting-input: claude asks to run bash scripts/part2.sh\n' "$t" >>"$(log_of "$id")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "scripts/part2.sh")" -eq 1 ]
  # A duration inside a prompt is the prompt's own words, compared as they are.
  printf '%s agent: awaiting-input: claude asks to run timeout 5m npm test\n' "$t" >>"$(log_of "$id")"
  run cr watch --once --timeout 3
  [ "$(count "timeout 5m npm test")" -eq 1 ]
  printf '%s agent: awaiting-input: claude asks to run timeout 9m npm test\n' "$t" >>"$(log_of "$id")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "timeout 9m npm test")" -eq 1 ]
  printf '%s agent: out-of-usage: claude resets 4pm; available: none\n' "$t" >>"$(log_of "$id")"
  run cr watch --once --timeout 3
  [ "$(count "resets 4pm")" -eq 1 ]
  printf '%s agent: out-of-usage: claude resets 9pm; available: none\n' "$t" >>"$(log_of "$id")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "resets 9pm")" -eq 1 ]
  # The same stop again, its hour unchanged: held back.
  printf '%s agent: out-of-usage: claude resets 9pm; available: none\n' "$t" >>"$(log_of "$id")"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
}

@test "a repeated identical machine-down wakes once, until something new happens" {
  fake_second_mate; heartbeat 0
  local id es1 es2 es3 es4
  id="$(quiet_task)"
  cr event "$id" progress "started on the remote machine" >/dev/null
  run cr watch --once --timeout 1
  es1="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 12 min; the worker carries on when it is back")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $es1]")" -eq 1 ]
  # The same state again, the minutes moved on: not given again. Skipped, never acked: it stays
  # open, and takes the place of the one it repeats, so one stays open for the state.
  es2="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 19 min; the worker carries on when it is back")"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "$es2")" -eq 0 ]
  [ "$(open_es "$id" stuck)" = "[\"$es2\"]" ]
  # The second mate's own nudge, delivered (a Claude worker's hook echoes it as a prompt received,
  # and the turn it starts ends), and its card answer in between change nothing: the same state
  # again is still held back.
  local t; t="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '%s steered: [second-mate] are you still waiting on the build machine?\n%s agent: prompt-received sig=5a1d0e77 len=45\n%s agent: turn-ended\n%s permit: allowed p-ab12cd34 once by second-mate (via second-mate, ruling r-1): Bash \"ls /srv/x\"\n' \
    "$t" "$t" "$t" "$t" >>"$(log_of "$id")"
  es2="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 25 min; the worker carries on when it is back")"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(open_es "$id" stuck)" = "[\"$es2\"]" ]
  # A prompt the worker takes after that turn is its own: news.
  printf '%s agent: prompt-received sig=0b5e11aa len=12\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  es2="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 27 min; the worker carries on when it is back")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $es2]")" -eq 1 ]
  # Something new (the worker reported): the same words are news again.
  cr event "$id" progress "back on the remote machine" >/dev/null
  es3="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 31 min; the worker carries on when it is back")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $es3]")" -eq 1 ]
  # Other words for the same task are their own news.
  es4="$(escalate --task "$id" --reason stuck --summary "the build machine needs a login")"
  run cr watch --once --timeout 3
  [ "$(count "[second-mate $es4]")" -eq 1 ]
  # Cards and decisions are never held back, even in words that differ only in their digits.
  es1="$(escalate --task "$id" --reason permit --summary "card p-aa000001 reads outside the worktree")"
  run cr watch --once --timeout 3
  [ "$(count "[second-mate $es1]")" -eq 1 ]
  es2="$(escalate --task "$id" --reason permit --summary "card p-aa000002 reads outside the worktree")"
  run cr watch --once --timeout 3
  [ "$(count "[second-mate $es2]")" -eq 1 ]
}

@test "a repeated identical state wake on the full stream wakes once; a steer makes it news again" {
  local id
  id="$(quiet_task)"
  run cr watch --once --timeout 1
  printf '%s agent: out-of-usage: claude resets 4pm; available: none\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "agent: out-of-usage")" -eq 1 ]
  printf '%s agent: out-of-usage: claude resets 4pm; available: none\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  printf '%s steered: (by xo) carry on\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  printf '%s agent: out-of-usage: claude resets 4pm; available: none\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "agent: out-of-usage")" -eq 1 ]
  # A prompt that came, cleared and came back is news each time; the same prompt still up is not.
  local t; t="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '%s agent: awaiting-input: hc: agent is waiting on an approval or question prompt\n' "$t" >>"$(log_of "$id")"
  run cr watch --once --timeout 3
  [ "$(count "agent: awaiting-input")" -eq 1 ]
  printf '%s agent: prompt-cleared\n%s agent: awaiting-input: hc: agent is waiting on an approval or question prompt\n' "$t" "$t" >>"$(log_of "$id")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "agent: awaiting-input")" -eq 1 ]
  printf '%s agent: awaiting-input: hc: agent is waiting on an approval or question prompt\n' "$t" >>"$(log_of "$id")"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  # Worker reports are never held back, however alike.
  cr event "$id" decision "ship it now?" >/dev/null
  run cr watch --once --timeout 3
  cr event "$id" decision "ship it now?" >/dev/null
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "ship it now?")" -eq 1 ]
}

@test "a down threshold with a leading zero is read in base 10" {
  fake_second_mate; heartbeat 0
  run cr watch --once --timeout 1
  # 0300 is 300 s (not octal 192): a 250-second gap is still within the grace.
  heartbeat 250; woke 7200
  CHARTROOM_SECOND_MATE_DOWN_SECONDS=0300 run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate down]")" -eq 0 ]
  # 090 is 90 s (not an arithmetic error that skips the grace): a 60-second gap is within it.
  heartbeat 60
  CHARTROOM_SECOND_MATE_DOWN_SECONDS=090 run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "[second-mate")" -eq 0 ]
  [ "$(count "value too great")" -eq 0 ]
  sm_is up
}

@test "the second mate's escalation of a prompt is compared by its prompt, exactly" {
  fake_second_mate; heartbeat 0
  local id e1 e2 e3; id="$(quiet_task)"
  run cr watch --once --timeout 1
  e1="$(escalate --task "$id" --reason stuck --summary "Auto-escalated (awaiting-input): judgment timed out after 90s — 2026-12-07T07:13:13Z agent: awaiting-input: claude asks to run timeout 5m npm test")"
  run cr watch --once --timeout 3
  [ "$(count "[second-mate $e1]")" -eq 1 ]
  # Another prompt that differs only by a duration: news.
  e2="$(escalate --task "$id" --reason stuck --summary "Auto-escalated (awaiting-input): judgment timed out after 90s — 2026-12-07T07:20:13Z agent: awaiting-input: claude asks to run timeout 9m npm test")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $e2]")" -eq 1 ]
  # The same prompt again, the reason it came another: held back.
  e3="$(escalate --task "$id" --reason stuck --summary "Auto-escalated (awaiting-input): handler died — 2026-12-07T07:31:13Z agent: awaiting-input: claude asks to run timeout 9m npm test")"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
}

# A client home's XO gets its wakes through the brain's gate (lib/brain.sh gate_watch1): a round is
# `watch --once` on a copy of the home's cursor, .watch-cursor.gate.<pid>, committed only when the
# client acks what it printed, or when it printed nothing. A round whose link drops before the ack
# must leave nothing behind, so the next round gives the same wakes again. These rounds go through
# that gate, as a client's do.
gate_round() { # ack|drop: one round; what it printed in $output, its exit in $status
  local h fifo="$BATS_TEST_TMPDIR/gate.in" out="$BATS_TEST_TMPDIR/gate.out" gpid w i
  printf 'acme = %s\n' "$CHARTROOM_HOME" >"$BATS_TEST_TMPDIR/homes" # (this home, by name, on this machine)
  h="$(jq -cn '{v: 1, verb: "watch1", home: "acme", client: {machine: "test"}, timeout: 3}')"
  rm -f "$fifo" "$out"; mkfifo "$fifo"
  "$CHARTROOM" brain gate <"$fifo" >"$out" 2>/dev/null 3>&- &
  gpid=$!
  exec {w}>"$fifo"
  printf '%s\n' "$h" >&"$w"
  # The client acks once it has the round's end; a link that drops closes without one.
  for i in $(seq 1 200); do grep -q 'CRB end' "$out" 2>/dev/null && break; sleep 0.1; done
  [[ "$1" != ack ]] || ( printf 'ack\n' >&"$w" ) 2>/dev/null || true # (a round that printed nothing has gone)
  exec {w}>&-
  status=0; wait "$gpid" || status=$?
  output="$(cat "$out")"
}

@test "a held-back repeat with another state of the task's open before it never fails the watch" {
  fake_second_mate; heartbeat 0
  local id a1 a2 b1 b2 d; id="$(quiet_task)"
  run cr watch --once --timeout 1
  a1="$(escalate --task "$id" --reason stuck --summary "the build machine needs a login")"
  run cr watch --once --timeout 3
  [ "$(count "[second-mate $a1]")" -eq 1 ]
  a2="$(escalate --task "$id" --reason stuck --summary "the build machine needs a login")"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  b1="$(escalate --task "$id" --reason stuck --summary "the test machine has not been heard from for 12 min")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $b1]")" -eq 1 ]
  run as_commander second-mate ack "$b1"
  [ "$status" -eq 0 ]
  # The same state again: held back, with the other state (a2) the last open one before it, and
  # acked, as the XO acked the one it repeats.
  b2="$(escalate --task "$id" --reason stuck --summary "the test machine has not been heard from for 19 min")"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(count "$b2")" -eq 0 ]
  [ "$(open_es "$id" stuck)" = "[\"$a2\"]" ]
  # And the watch goes on giving what comes next.
  d="$(escalate --task "$id" --reason decision --summary "ship the importer tonight or wait for the DBA?")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $d]")" -eq 1 ]
}

@test "a fresh session with a state, another, and the first again open gives each state once and never fails" {
  fake_second_mate; heartbeat 0
  local id a1 b1 a2; id="$(quiet_task)"
  run cr watch --once --timeout 1
  a1="$(escalate --task "$id" --reason stuck --summary "the build machine needs a login")"
  b1="$(escalate --task "$id" --reason stuck --summary "the test machine has not been heard from for 12 min")"
  a2="$(escalate --task "$id" --reason stuck --summary "the build machine needs a login")"
  rm -f "$CHARTROOM_HOME/.watch-cursor"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $a1]")" -eq 1 ]
  [ "$(count "[second-mate $b1]")" -eq 1 ]
  [ "$(count "$a2")" -eq 0 ]
  [ "$(open_es "$id" stuck)" = "[\"$b1\",\"$a2\"]" ]
}

@test "a repeat whose words hold a backslash takes the place of the one it repeats" {
  fake_second_mate; heartbeat 0
  local id e1 e2; id="$(quiet_task)"
  run cr watch --once --timeout 1
  e1="$(escalate --task "$id" --reason stuck --summary 'the share \\build01\drop has been unreachable for 12 min')"
  run cr watch --once --timeout 3
  [ "$(count "[second-mate $e1]")" -eq 1 ]
  e2="$(escalate --task "$id" --reason stuck --summary 'the share \\build01\drop has been unreachable for 19 min')"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(open_es "$id" stuck)" = "[\"$e2\"]" ]
}

@test "a repeat that comes after the XO acked the state it was shown is acked too" {
  fake_second_mate; heartbeat 0
  local id e1 e2 e3; id="$(quiet_task)"
  run cr watch --once --timeout 1
  e1="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 12 min")"
  run cr watch --once --timeout 3
  [ "$(count "[second-mate $e1]")" -eq 1 ]
  run as_commander second-mate ack "$e1"
  [ "$status" -eq 0 ]
  e2="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 19 min")"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(open_es "$id" stuck)" = "[]" ]
  e3="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 26 min")"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(open_es "$id" stuck)" = "[]" ]
  # A new XO session is given neither.
  rm -f "$CHARTROOM_HOME/.watch-cursor"
  run cr watch --once --timeout 2
  [ "$(count "$e2")" -eq 0 ]
  [ "$(count "$e3")" -eq 0 ]
}

@test "a duration is folded only as a word of its own: builds named alike are two states" {
  fake_second_mate; heartbeat 0
  local id e1 e2; id="$(quiet_task)"
  run cr watch --once --timeout 1
  e1="$(escalate --task "$id" --reason stuck --summary "build 3d4e5f has been stuck on the linker for 12 min")"
  run cr watch --once --timeout 3
  [ "$(count "[second-mate $e1]")" -eq 1 ]
  e2="$(escalate --task "$id" --reason stuck --summary "build 7d4e5f has been stuck on the linker for 12 min")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $e2]")" -eq 1 ]
}

@test "another escalation for the task makes a held-back state news again" {
  fake_second_mate; heartbeat 0
  local id e1 e2 e3; id="$(quiet_task)"
  run cr watch --once --timeout 1
  e1="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 12 min")"
  run cr watch --once --timeout 3
  [ "$(count "[second-mate $e1]")" -eq 1 ]
  # Another wake for the task, with nothing in its log: a decision the second mate escalated.
  e2="$(escalate --task "$id" --reason decision --summary "ship the importer tonight or wait for the DBA?")"
  run cr watch --once --timeout 3
  [ "$(count "[second-mate $e2]")" -eq 1 ]
  # So the same state as before is news again.
  e3="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 19 min")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $e3]")" -eq 1 ]
}

@test "acking the escalation the XO was shown acks its held-back repeat too, so a new session is not given it" {
  fake_second_mate; heartbeat 0
  local id e1 e2 e3; id="$(quiet_task)"
  run cr watch --once --timeout 1
  e1="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 12 min")"
  run cr watch --once --timeout 3
  [ "$(count "[second-mate $e1]")" -eq 1 ]
  e2="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 19 min")"
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(open_es "$id" stuck)" = "[\"$e2\"]" ]
  # (another state of the task's, not the same words: left open)
  e3="$(escalate --task "$id" --reason stuck --summary "the test machine has not been heard from for 3 min")"
  run as_commander second-mate ack "$e1"
  [ "$status" -eq 0 ]
  [[ "$output" == *"acked $e2"* ]]
  [ "$(open_es "$id" stuck)" = "[\"$e3\"]" ]
  # A new XO session (a fresh cursor) is not given the state it acked.
  rm -f "$CHARTROOM_HOME/.watch-cursor"
  run cr watch --once --timeout 2
  [ "$(count "$e2")" -eq 0 ]
  [ "$(count "[second-mate $e3]")" -eq 1 ]
}

@test "a state wake from a gate round never acked is given again; once acked, the repeat is held back" {
  local id; id="$(quiet_task)"
  run cr watch --once --timeout 1
  printf '%s agent: out-of-usage: claude resets 4pm; available: none\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  gate_round drop
  [ "$status" -eq 0 ]
  [ "$(count "agent: out-of-usage")" -eq 1 ]
  # The link dropped before the ack: nothing committed, and the round's copy is gone. The next
  # round gives it again.
  [ "$(grep -c '^@said:' "$CHARTROOM_HOME/.watch-cursor")" -eq 0 ]
  [ -z "$(find "$CHARTROOM_HOME" -maxdepth 1 -name '.watch-cursor.gate.*')" ]
  gate_round ack
  [ "$status" -eq 0 ]
  [ "$(count "agent: out-of-usage")" -eq 1 ]
  grep -q "^@said:$id"$'\t' "$CHARTROOM_HOME/.watch-cursor"
  # Acked: the record committed with the cursor, so the same state again is held back.
  printf '%s agent: out-of-usage: claude resets 4pm; available: none\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  gate_round ack
  [ "$status" -eq 124 ]
  # Each cursor keeps its own record: a client's own cursor, from before, still gets the state.
  run cr watch --once --cursor "$BATS_TEST_TMPDIR/client" --timeout 1 # (made now, at the logs' end)
  printf '%s agent: out-of-usage: claude resets 5pm; available: none\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  run cr watch --once --cursor "$BATS_TEST_TMPDIR/client" --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "agent: out-of-usage")" -eq 1 ]
  [ ! -e "$CHARTROOM_HOME/.watch-said" ]
}

@test "a stuck escalation from a gate round never acked is given again and stays open; once acked, the repeat is skipped and takes its place" {
  fake_second_mate; heartbeat 0
  local id es es2; id="$(quiet_task)"
  run cr watch --once --timeout 1
  es="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 12 min")"
  gate_round drop
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $es]")" -eq 1 ]
  gate_round ack
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $es]")" -eq 1 ]
  [ "$(cr second-mate escalations --json | jq --arg e "$es" '[.[] | select(.id == $e)] | length')" -eq 1 ]
  es2="$(escalate --task "$id" --reason stuck --summary "the build machine has not been heard from for 19 min")"
  gate_round drop
  [ "$status" -eq 124 ]
  [ "$(open_es "$id" stuck)" = "[\"$es2\"]" ]
  # A round that gives one and holds back its repeat (acking the first), its link dropped before
  # the ack: the repeat, still open, is given by the next round.
  local id2 e1 e2; id2="$(quiet_task)"
  e1="$(escalate --task "$id2" --reason stuck --summary "the test machine has not been heard from for 3 min")"
  e2="$(escalate --task "$id2" --reason stuck --summary "the test machine has not been heard from for 5 min")"
  gate_round drop
  [ "$(count "[second-mate $e1]")" -eq 1 ]
  [ "$(count "$e2")" -eq 0 ]
  [ "$(open_es "$id2" stuck)" = "[\"$e2\"]" ]
  gate_round drop
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $e2]")" -eq 1 ]
}

@test "a down given in a gate round never acked is given again; once acked, it is not" {
  fake_second_mate; heartbeat 0
  run cr watch --once --timeout 1
  heartbeat 400; woke 7200
  gate_round drop
  [ "$(count "[second-mate down]")" -eq 1 ]
  # The link dropped before the ack: the home's cursor still holds up, so the next round tells it;
  # and nothing the round read counts as consumed.
  sm_is up
  [ ! -e "$CHARTROOM_HOME/second-mate/xo-consumed.tsv" ]
  gate_round ack
  [ "$(count "[second-mate down]")" -eq 1 ]
  sm_is down
  gate_round ack
  [ "$(count "[second-mate down]")" -eq 0 ]
}

@test "a client XO's second outage with no restart between replays nothing it had in the first" {
  fake_second_mate; heartbeat 0
  local id; id="$(quiet_task)"
  gate_round ack
  [ "$status" -eq 124 ]
  sm_is up
  # A round committed while the second mate is up records nothing: that is the second mate's.
  [ ! -e "$CHARTROOM_HOME/second-mate/xo-consumed.tsv" ]
  heartbeat 400; woke 7200
  gate_round ack
  [ "$(count "[second-mate down]")" -eq 1 ]
  cr event "$id" decision "a question the client's XO had in the first outage" >/dev/null
  gate_round ack
  [ "$(count "a question the client's XO had in the first outage")" -eq 1 ]
  # Its heartbeat resumes: no start, so nothing is reconciled.
  heartbeat 0
  gate_round ack
  [ "$(count "[second-mate back]")" -eq 1 ]
  heartbeat 400
  gate_round ack
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate down]")" -eq 1 ]
  [ "$(count "a question the client's XO had in the first outage")" -eq 0 ]
}

@test "a stale escalation of an agent's error, for a task resumed or finished since, is acked and not given" {
  fake_second_mate; heartbeat 0
  local a b c esa esb esc
  a="$(quiet_task)"; b="$(quiet_task)"; c="$(quiet_task)"
  run cr watch --once --timeout 1
  # a and c: finished (a done puts a task in review) before the escalation reached the XO.
  cr event "$a" done "the parser is fixed" >/dev/null
  cr event "$c" done "the importer is fixed" >/dev/null
  run cr watch --once --timeout 1
  # The shape the second mate writes now: the wake as the probe that saw it logged it (its time,
  # `note: probe:`), as in the error escalations a home's inbox holds since probe wakes are logged.
  esa="$(escalate --task "$a" --reason blocked --summary "Auto-escalated (failed): judgment timed out after 90s — 2026-12-07T07:13:13Z note: probe: hc: agent reported an error; read its screen (chartroom peek $a)")"
  # The plain shape, from before probe wakes were logged.
  esc="$(escalate --task "$c" --reason blocked --summary "Auto-escalated (failed): judgment timed out after 90s — hc: agent reported an error; read its screen (chartroom peek $c)")"
  # b: still in trouble, nothing since: given.
  esb="$(escalate --task "$b" --reason blocked --summary "Auto-escalated (failed): judgment timed out after 90s — 2026-12-07T07:13:13Z note: probe: hc: agent reported an error; read its screen (chartroom peek $b)")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "$esa")" -eq 0 ]
  [ "$(count "$esc")" -eq 0 ]
  [ "$(count "[second-mate $esb]")" -eq 1 ]
  [ "$(cr second-mate escalations --json | jq --arg a "$esa" --arg c "$esc" '[.[] | select(.id == $a or .id == $c)] | length')" -eq 0 ]
  # A fresh watch start replays the open ones: still only b's, once.
  rm -f "$CHARTROOM_HOME/.watch-cursor"
  run cr watch --once --timeout 2
  [ "$(count "$esa")" -eq 0 ]
  [ "$(count "$esc")" -eq 0 ]
  [ "$(count "[second-mate $esb]")" -eq 1 ]
  # A steer logged but not taken (refused at a dialog, or never confirmed) resumed nothing: b's
  # escalation is still given.
  sleep 1
  printf '%s steered: [second-mate] are you still there?\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$b")"
  rm -f "$CHARTROOM_HOME/.watch-cursor"
  run cr watch --once --timeout 2
  [ "$(count "[second-mate $esb]")" -eq 1 ]
  # b resumed: the XO's steer, taken (its prompt received): a replay of it is stale too.
  printf '%s steered: (by xo) the API is back; carry on\n%s agent: prompt-received sig=77aa0c12 len=31\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$b")"
  rm -f "$CHARTROOM_HOME/.watch-cursor"
  run cr watch --once --timeout 2
  [ "$(count "$esb")" -eq 0 ]
}

@test "an escalation that carries a worker's question, or an error only, is never acked as stale noise" {
  fake_second_mate; heartbeat 0
  local d e esd ese
  d="$(quiet_task)"; e="$(quiet_task)"
  run cr watch --once --timeout 1
  # A batch the second mate could not handle: a worker's decision and hc's error, in one escalation
  # (its real shape: each item tagged with its kind). The worker then waits on the answer.
  esd="$(escalate --task "$d" --reason decision --summary "Auto-escalated (decision, failed): handler died — [decision] ship the migration tonight or wait for the DBA?; [failed] 2026-12-07T07:13:13Z note: probe: hc: agent reported an error; read its screen (chartroom peek $d)")"
  # The same batch as a blocked one (a worker's blocked report and the error).
  ese="$(escalate --task "$e" --reason blocked --summary "Auto-escalated (blocked, failed): handler died — [blocked] the staging database refuses my login; [failed] hc: agent reported an error; read its screen (chartroom peek $e)")"
  sleep 1
  cr event "$d" waiting "the XO's answer until 2099-01-01T00:00:00Z" >/dev/null
  cr event "$e" progress "trying the read replica meanwhile" >/dev/null
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "[second-mate $esd]")" -eq 1 ]
  [ "$(count "[second-mate $ese]")" -eq 1 ]
  [ "$(open_es "$d" decision)" = "[\"$esd\"]" ]
  [ "$(open_es "$e" blocked)" = "[\"$ese\"]" ]
}

@test "a stale error is dated from the error itself when its summary carries the probe's time" {
  fake_second_mate; heartbeat 0
  local a b c esa esb esc t_err t_mid
  a="$(quiet_task)"; b="$(quiet_task)"; c="$(quiet_task)"
  run cr watch --once --timeout 1
  t_err="$(jq -rn --argjson t "$(( $(date +%s) - 300 ))" '$t | todate')"
  t_mid="$(jq -rn --argjson t "$(( $(date +%s) - 120 ))" '$t | todate')"
  # a: a report after the error, before the escalation came: resumed.
  printf '%s progress: back on the parser after the error\n' "$t_mid" >>"$(log_of "$a")"
  # b: a report in the error's own second is not after it.
  printf '%s progress: the importer is starting\n' "$t_err" >>"$(log_of "$b")"
  # c: the second mate's own steer, taken, before it gave up and escalated: its handling, no resume.
  printf '%s steered: [second-mate] retry the failing step\n%s agent: prompt-received sig=ab12 len=24\n' "$t_mid" "$t_mid" >>"$(log_of "$c")"
  esa="$(escalate --task "$a" --reason blocked --summary "Auto-escalated (failed): judgment timed out after 90s — $t_err note: probe: hc: agent reported an error; read its screen (chartroom peek $a)")"
  esb="$(escalate --task "$b" --reason blocked --summary "Auto-escalated (failed): judgment timed out after 90s — $t_err note: probe: hc: agent reported an error; read its screen (chartroom peek $b)")"
  esc="$(escalate --task "$c" --reason blocked --summary "Auto-escalated (failed): handler died — $t_err note: probe: hc: agent reported an error; read its screen (chartroom peek $c)")"
  run cr watch --once --timeout 3
  [ "$status" -eq 0 ]
  [ "$(count "$esa")" -eq 0 ]
  [ "$(count "[second-mate $esb]")" -eq 1 ]
  [ "$(count "[second-mate $esc]")" -eq 1 ]
}

@test "a closed task's records of what was said leave the cursor" {
  # (one task's state wake and another's escalation: either given for one task forgets the other's)
  local a b es; a="$(quiet_task)"; b="$(quiet_task)"
  run cr watch --once --timeout 1
  printf '%s agent: out-of-usage: claude resets 4pm; available: none\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$a")"
  run cr watch --once --timeout 3
  [ "$(count "agent: out-of-usage")" -eq 1 ]
  fake_second_mate; heartbeat 0
  es="$(escalate --task "$b" --reason stuck --summary "the build machine has not been heard from for 12 min")"
  run cr watch --once --timeout 3
  [ "$(count "[second-mate $es]")" -eq 1 ]
  grep -q "^@said:$a"$'\t' "$CHARTROOM_HOME/.watch-cursor"
  grep -q "^@said:es:$b:stuck"$'\t' "$CHARTROOM_HOME/.watch-cursor"
  cr close "$a" >/dev/null; cr close "$b" >/dev/null
  run cr watch --once --timeout 2
  [ "$(grep -c '^@said:' "$CHARTROOM_HOME/.watch-cursor")" -eq 0 ]
}

@test "an always answer on the brief's fixed script line covers every later run, whatever the script holds" {
  local wt s line out p
  id="$(new_task --backend command --command "$STUB {id}")"
  wt="$(cr worktree "$id")"
  s="$BATS_TEST_TMPDIR/scratch"; mkdir -p "$s"
  line="S=$s; bash \$S/job.sh > \$S/job.txt 2>&1; cat \$S/job.txt"
  printf 'git status\n' >"$s/job.sh"
  ( jq -cn --arg c "$line" --arg cwd "$wt" '{tool_name: "Bash", tool_input: {command: $c, description: "Run the scratch script"}, cwd: $cwd, session_id: "s-1"}' \
      | "$CHARTROOM" hook "$id" permission >"$BATS_TEST_TMPDIR/hook.out" 3>&- ) &
  for _ in $(seq 1 40); do p="$(ls "$CHARTROOM_HOME/permits/$id" 2>/dev/null | grep -E '^p-[0-9a-f]+\.json$' | head -1)"; [[ -n "$p" ]] && break; sleep 0.25; done
  p="${p%.json}"; [ -n "$p" ]
  # The card offers the line itself, exactly.
  jq -e --arg l "$line" '.pattern == $l' "$CHARTROOM_HOME/permits/$id/$p.json"
  as_commander permit answer "$p" always >/dev/null
  wait
  [ "$(jq -r '.hookSpecificOutput.decision.behavior' "$BATS_TEST_TMPDIR/hook.out")" = allow ]
  # The script changes; the line does not: allowed by that always record, with no new card.
  printf 'bats test/core.bats\nrm -f /tmp/elsewhere\n' >"$s/job.sh"
  out="$(jq -cn --arg c "$line" --arg cwd "$wt" '{tool_name: "Bash", tool_input: {command: $c, description: "Run the scratch script"}, cwd: $cwd, session_id: "s-1"}' | cr hook "$id" pre-tool)"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")" = allow ]
  events "$id" | grep -qF "by the commander's always rule ($p)"
  # Another line is not covered.
  out="$(jq -cn --arg c "S=$s; bash \$S/other.sh" --arg cwd "$wt" '{tool_name: "Bash", tool_input: {command: $c, description: "Run another script"}, cwd: $cwd, session_id: "s-1"}' | cr hook "$id" pre-tool)"
  [ "$(jq -r '.hookSpecificOutput.permissionDecision // "none"' <<<"$out")" != allow ]
}
