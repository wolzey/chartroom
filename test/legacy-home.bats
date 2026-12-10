#!/usr/bin/env bats
# A home from before the permission broker was removed: a permits/ folder with an open card, a
# task whose last word is a `permit: asks` nobody answered, and the broker's keys in its config.
# Every read of that home works as if none of it were there: the task is working, nothing is on
# the desk, nothing wakes the XO, and nothing under permits/ is read, written or removed. The
# verbs and hook names the broker had still answer, and say or do nothing harmful.

load test_helper

setup() {
  common_setup
  CHARTROOM_DB="$BATS_TEST_TMPDIR/state/chartroom/chartroom.db"
}

# The broker's leftovers around one dispatched task. Sets id.
legacy_home() {
  local now p
  mkdir -p "$CHARTROOM_HOME"
  cat >>"$CHARTROOM_HOME/config" <<'EOF'
CHARTROOM_DEFAULT_GRANTS=push-branch,open-pr
CHARTROOM_PERMIT_WAIT_SECONDS=900
CHARTROOM_PERMIT_ESCALATE_DIRECT=desk
CHARTROOM_SECOND_MATE_PERMIT_MODEL=some-model
EOF
  id="$(new_task --backend subagent)"
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  set_meta "$id" '.dispatched = (now | todate)'
  legacy_line "$id" "note: dispatched via subagent"
  legacy_line "$id" "permit: asks p-0c01: Bash git status (commander:elsewhere, outside the worktree) [15m]"
  legacy_line "$id" "permit: p-0c01 allowed once by commander"
  legacy_line "$id" "permit: asks p-0c02: Bash git push origin HEAD (commander:outward, git-push) [15m]"
  p="$CHARTROOM_HOME/permits/$id"; mkdir -p "$p"
  jq -n --arg t "$id" --arg at "$now" '{id:"p-0c02", task:$t, created:$at, created_epoch:(now|floor),
    expires_epoch:((now|floor) + 900), blocking:true, tool:"Bash", input:{command:"git push origin HEAD"},
    desc:"git push origin HEAD", rule:"commander:outward", reason:"git-push", state:"open"}' >"$p/p-0c02.json"
  jq -n '{answer:"once", by:"commander"}' >"$p/p-0c01.answer.json"
  printf '["push-branch"]\n' >"$p/grants.json"
  printf 'not json at all\n' >"$p/p-0c03.json"
}

# One line as an older chartroom left it: `event` refuses the kind, so it goes where a worker's
# fallback line goes (the log, or the store's spool, which the next read takes in).
legacy_line() { # <id> <line without its time>
  local f="$CHARTROOM_HOME/tasks/$1/events.log"
  [[ -f "$f" ]] || f="$CHARTROOM_HOME/tasks/$1/events.spool"
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" >>"$f"
}

# Every read of the home, with nothing on stderr.
reads_clean() {
  local err="$BATS_TEST_TMPDIR/err" out before
  before="$(snapshot "$CHARTROOM_HOME/permits")"
  out="$(cr status --json 2>"$err")"
  [ ! -s "$err" ] || { cat "$err"; false; }
  [ "$(jq -r --arg id "$id" '.[] | select(.id == $id) | .state' <<<"$out")" = working ]
  cr status >/dev/null 2>"$err"
  [ ! -s "$err" ] || { cat "$err"; false; }
  out="$(cr board --json 2>"$err")"
  [ ! -s "$err" ] || { cat "$err"; false; }
  jq -e '[.. | objects | select(.type? == "permit" or .kind? == "permission")] | length == 0' <<<"$out"
  jq -e --arg id "$id" '[.. | objects | select(.id? == $id and (.lane? // "") == "needs_you")] | length == 0' <<<"$out"
  cr board >/dev/null 2>"$err"
  [ ! -s "$err" ] || { cat "$err"; false; }
  out="$(cr todo --json 2>"$err")"
  [ ! -s "$err" ] || { cat "$err"; false; }
  jq -e '[.. | objects | select(.type? == "permit" or .kind? == "permission")] | length == 0' <<<"$out"
  out="$(cr app snapshot --json 2>"$err")"
  [ ! -s "$err" ] || { cat "$err"; false; }
  jq -e '(.needs | map(select(.kind == "permission")) | length) == 0 and (has("holding") | not)' <<<"$out"
  jq -e --arg id "$id" '[.needs[] | select(.task == $id)] | length == 0' <<<"$out"
  out="$(cr show "$id" --json 2>"$err")"
  [ ! -s "$err" ] || { cat "$err"; false; }
  jq -e '.state == "working"' <<<"$out"
  [ "$(events "$id" | grep -c " permit: ")" = 3 ]
  # the watch: the old lines are no wake, so it times out with nothing to say
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [[ "$output" != *"permit"* && "$output" != *"p-0c0"* ]]
  [ "$(snapshot "$CHARTROOM_HOME/permits")" = "$before" ]
}

@test "legacy home: permits/, permit: lines and the broker's config keys change no read" {
  legacy_home
  [ -f "$CHARTROOM_HOME/tasks/$id/events.log" ]
  reads_clean
  # the card's id is no item
  run cr show p-0c02
  [ "$status" -ne 0 ]
  run cr resolve p-0c02 --json
  [ "$status" -ne 0 ]
}

@test "legacy home in the store: the same reads, from the database" {
  command -v python3 >/dev/null || skip "the store needs python3"
  mkdir -p "$CHARTROOM_HOME"
  printf 'CHARTROOM_STORE=sqlite\n' >>"$CHARTROOM_HOME/config"
  legacy_home
  [ ! -e "$CHARTROOM_HOME/tasks/$id/events.log" ]
  # a table of the broker's own, as a database from before could hold: left as it is
  python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); c.execute("create table if not exists permits (id text, task text, body text)"); c.execute("insert into permits values (?,?,?)", ("p-0c02", sys.argv[2], "{}")); c.commit()' "$CHARTROOM_DB" "$id"
  reads_clean
  [ "$(python3 -c 'import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute("select count(*) from permits").fetchone()[0])' "$CHARTROOM_DB")" = 1 ]
}

@test "legacy home: the broker's verbs say it is gone, and a grant is ignored" {
  legacy_home
  local before; before="$(snapshot "$CHARTROOM_HOME/permits")"
  run cr permit ls
  [ "$status" -ne 0 ]
  [[ "$output" == *"chartroom permit is gone"* ]]
  run cr permit answer p-0c02 once
  [ "$status" -ne 0 ]
  [[ "$output" == *"chartroom permit is gone"* ]]
  run cr rule permit r-0001 --tool Bash
  [ "$status" -ne 0 ]
  [[ "$output" == *"permission broker"* ]]
  run cr event "$id" permit "asks p-0c09: forged"
  [ "$status" -ne 0 ]
  run cr steer "$id" --allow-merge "merge it"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--allow-merge"* ]]
  run cr new --project "$PROJECT" --title "with a grant" --kind ship --backend subagent --grant push-branch
  [ "$status" -eq 0 ]
  [[ "$output" == *"--grant"*"ignored"* ]]
  [ "$(snapshot "$CHARTROOM_HOME/permits")" = "$before" ]
  # the task closes like any other; its old cards stay where they were
  run cr close "$id"
  [ "$status" -eq 0 ]
  [ "$(snapshot "$CHARTROOM_HOME/permits")" = "$before" ]
}

@test "legacy home: a worker still on the broker's hook names gets the guard and nothing else" {
  legacy_home
  local before lines h out
  before="$(snapshot "$CHARTROOM_HOME/permits")"
  lines="$(events "$id" | wc -l | tr -d ' ')"
  # an outward call the broker would have carded: no answer, at once, from every old name
  for h in pre-tool pre-bash guard; do
    out="$(jq -n '{tool_name:"Bash",tool_input:{command:"git push origin HEAD"}}' | cr hook "$id" "$h")"
    [ -z "$out" ] || { echo "$h answered: $out"; false; }
  done
  out="$(jq -n '{tool_name:"Write",tool_input:{file_path:"/etc/hosts",content:"x"}}' | cr hook "$id" pre-tool)"
  [ -z "$out" ]
  out="$(jq -n '{hookEventName:"PreToolUse",toolCall:{name:"run_command",args:{CommandLine:"git push origin HEAD"}}}' | cr hook "$id" agy-pre-tool)"
  [ -z "$out" ]
  for h in permission denied; do
    out="$(jq -n '{tool_name:"Bash",tool_input:{command:"git push origin HEAD"}}' | cr hook "$id" "$h")"
    [ -z "$out" ] || { echo "$h answered: $out"; false; }
  done
  [ "$(events "$id" | wc -l | tr -d ' ')" = "$lines" ]
  # the guard is still there under the old names
  jq -n '{tool_name:"Bash",tool_input:{command:"killall node"}}' | cr hook "$id" pre-tool \
    | jq -e '.hookSpecificOutput.permissionDecision == "deny"'
  jq -n '{hookEventName:"PreToolUse",toolCall:{name:"run_command",args:{CommandLine:"pgrep -f vite | xargs kill"}}}' | cr hook "$id" agy-pre-tool \
    | jq -e '.decision == "deny"'
  events "$id" | grep -qF "note: blocked a pattern kill: killall node"
  ! events "$id" | tail -n +"$((lines + 1))" | grep -q ' permit: '
  [ "$(snapshot "$CHARTROOM_HOME/permits")" = "$before" ]
}

@test "legacy home: the second mate's card records are read as history, and an old card escalation is acked like any other" {
  legacy_home
  local now err="$BATS_TEST_TMPDIR/err" out
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  mkdir -p "$CHARTROOM_HOME/second-mate" "$CHARTROOM_HOME/relays"
  # what its audit log and the XO's mailbox held while it still triaged cards
  jq -cn --arg t "$id" --arg ts "$now" '
    {ts:$ts, task:$t, wake_kind:"permit", tier:"judgment", action:"permit_answer", card:"p-0c01", decision:"once", ruling:"r-0001"},
    {ts:$ts, task:$t, wake_kind:"permit", tier:"fast-escalate", action:"permit_escalate", card:"p-0c02"}' >"$CHARTROOM_HOME/second-mate/audit.ndjson"
  jq -cn --arg t "$id" --arg at "$now" '{id:"es-0c01", kind:"escalation", at:$at, task:$t, project:"proj", reason:"permit",
    ref:"p-0c02", breaking:false, summary:"card p-0c02 needs the commander: git push origin HEAD"}' >"$CHARTROOM_HOME/relays/inbox.ndjson"
  out="$(cr second-mate status --json 2>"$err")"
  [ ! -s "$err" ] || { cat "$err"; false; }
  jq -e 'type == "object" and (has("permit_model") | not)' <<<"$out"
  cr second-mate status >/dev/null 2>"$err"
  [ ! -s "$err" ] || { cat "$err"; false; }
  out="$(cr second-mate log --json 2>"$err")"
  [ ! -s "$err" ] || { cat "$err"; false; }
  [ "$(jq -r 'map(.action) | sort | join(",")' <<<"$out")" = "permit_answer,permit_escalate" ]
  cr second-mate log --kind permit >/dev/null 2>"$err"
  [ ! -s "$err" ] || { cat "$err"; false; }
  out="$(cr second-mate escalations --json 2>"$err")"
  [ ! -s "$err" ] || { cat "$err"; false; }
  [ "$(jq -r '.[] | "\(.id) \(.reason) \(.ref)"' <<<"$out")" = "es-0c01 permit p-0c02" ]
  # nothing answers that card now: the XO acks the escalation, and it is gone
  run cr second-mate ack es-0c01
  # (a suite run beneath a Claude worker is refused the ack, as any worker is: nothing to check then)
  if [[ "$output" != *"a worker may not"* ]]; then
    [ "$status" -eq 0 ]
    [ "$(cr second-mate escalations --json | jq length)" = 0 ]
  fi
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = working ]
}
