#!/usr/bin/env bats
# Core lifecycle against the `command` backend + stub agent. No AI CLI, no multiplexer.

load test_helper
setup() { common_setup; }

@test "version and help" {
  run cr version
  [ "$status" -eq 0 ]
  [[ "$output" == "chartroom $(cat "$REPO_ROOT/VERSION") (state schema 1)" ]]
  run cr help
  [[ "$output" == *"chartroom doctor"* ]]
}

@test "init creates a generic home" {
  run cr init
  [ "$status" -eq 0 ]
  for f in commander.md projects.md inbox.md AGENTS.md CLAUDE.md; do [ -f "$CHARTROOM_HOME/$f" ]; done
  grep -q chartroom "$CHARTROOM_HOME/AGENTS.md"
  grep -q '^## Waiting on the commander' "$CHARTROOM_HOME/inbox.md"
  [[ "$output" == *"No project roots set"* ]]
  [[ "$output" == *"CHARTROOM_PROJECT_ROOTS="* ]] # says how to set them, with or without a guess
}

@test "init never overwrites an existing inbox" {
  cr init >/dev/null
  echo "- 2026-01-01 — kept across init" >>"$CHARTROOM_HOME/inbox.md"
  cp "$CHARTROOM_HOME/inbox.md" "$BATS_TEST_TMPDIR/before"
  run cr init
  [ "$status" -eq 0 ]
  cmp "$CHARTROOM_HOME/inbox.md" "$BATS_TEST_TMPDIR/before"
}

@test "status counts open inbox items; json shape is unchanged" {
  cr init >/dev/null
  run cr status
  [ "$status" -eq 0 ]
  [[ "$output" != *"inbox:"* ]] # the empty template has nothing open
  cat >"$CHARTROOM_HOME/inbox.md" <<'EOF'
# Inbox

## Waiting on the commander
- 2026-01-01 — merge the parser PR?
- 2026-01-02 — which region for staging?

## Approvals given in chat, not yet in a brief
- 2026-01-02 — ok to rotate the test key

## Notes
- a note is not an open item
EOF
  run cr status
  [ "$status" -eq 0 ]
  [[ "$output" == *"no open tasks"* ]]
  [[ "$output" == *"inbox: 2 waiting on the commander, 1 approval not yet in a brief"* ]]
  [ "$(cr status --json | jq length)" -eq 0 ]
  new_task --backend codex >/dev/null
  run cr status
  [[ "${lines[0]}" == ID* ]]
  [[ "${lines[${#lines[@]}-1]}" == "inbox: 2 waiting"* ]]
  [ "$(cr status --json | jq 'type')" = '"array"' ]
}

@test "home resolution: env, legacy CAP_HOME, legacy ~/.captain, default" {
  unset CHARTROOM_HOME
  run cr doctor --json
  [ "$(jq -r .home <<<"$output")" = "$HOME/.chartroom" ]
  mkdir -p "$HOME/.captain"
  run cr doctor --json
  [ "$(jq -r .home <<<"$output")" = "$HOME/.captain" ]
  [ "$(jq -r .home_source <<<"$output")" = "legacy ~/.captain" ]
  mkdir -p "$HOME/.chartroom"
  run cr doctor --json
  [ "$(jq -r .home <<<"$output")" = "$HOME/.chartroom" ]
  CAP_HOME="$BATS_TEST_TMPDIR/old" run cr doctor --json
  [ "$(jq -r .home <<<"$output")" = "$BATS_TEST_TMPDIR/old" ]
  CHARTROOM_HOME="$BATS_TEST_TMPDIR/new" CAP_HOME="$BATS_TEST_TMPDIR/old" run cr doctor --json
  [ "$(jq -r .home <<<"$output")" = "$BATS_TEST_TMPDIR/new" ]
}

@test "config: a CRLF config file gives clean values" {
  printf 'CHARTROOM_WORKSPACE=fleet\r\nCHARTROOM_BRANCH_PREFIX="crlf/"\r\n' >"$CHARTROOM_CONFIG"
  id="$(new_task)"
  [ "$(meta_of "$id" branch)" = "crlf/$id" ]
}

@test "config file is read, env wins" {
  printf 'CHARTROOM_WORKSPACE=from-file\nCHARTROOM_BACKEND_ORDER="command"\n' >"$CHARTROOM_CONFIG"
  run cr doctor --json
  [ "$(jq -r '.order|join(" ")' <<<"$output")" = "command" ]
  CHARTROOM_BACKEND_ORDER="headless:codex" run cr doctor --json
  [ "$(jq -r '.order|join(" ")' <<<"$output")" = "headless:codex" ]
}

@test "new: schema, aliases, validation" {
  id="$(new_task --backend codex)"
  [ "$(meta_of "$id" schema)" = 1 ]
  [ "$(meta_of "$id" backend)" = headless:codex ]
  [ "$(meta_of "$id" backend_source)" = explicit ]
  [ "$(meta_of "$id" branch)" = "chartroom/$id" ]
  id2="$(new_task)"
  [ "$(meta_of "$id2" backend_source)" = auto ]
  run cr new --project "$PROJECT" --title x --backend warp:claude
  [ "$status" -ne 0 ]; [[ "$output" == *"unknown backend"* ]]
  run cr new --project "$PROJECT" --title x --backend command
  [ "$status" -ne 0 ]; [[ "$output" == *"--command"* ]]
  run cr new --project "$PROJECT" --title x --kind nope
  [ "$status" -ne 0 ]
}

@test "dispatch refuses a brief without the commander's intent" {
  out="$(cr new --project "$PROJECT" --title x --backend command --command "$STUB {id}")"
  id="$(sed -n 's/^id=//p' <<<"$out")"
  run cr dispatch "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no commander's intent"* ]]
}

@test "command backend end to end: dispatch, watch --once, status, close keeps branch" {
  id="$(STUB_COMMIT=1 new_task --backend command --command "STUB_COMMIT=1 $STUB {id}")"
  run cr dispatch "$id"
  [ "$status" -eq 0 ]
  [[ "$output" == *"steering: between-runs"* ]]
  run cr watch --once --timeout 15
  [ "$status" -eq 0 ]
  [[ "$output" == *"[$id]"*"done: stub finished"* ]]
  wait_event "$id" ' exited: command ended \(exit 0\)'
  run cr status --json
  [ "$(jq -r '.[0].state' <<<"$output")" = review ]
  [ "$(jq -r '.[0].live' <<<"$output")" = stopped ]
  wt="$(meta_of "$id" worktree)"
  [ "$(git -C "$wt" log --oneline -1 --format=%s)" = "feat: stub change" ]
  run cr close "$id"
  [ "$status" -eq 0 ]
  [[ "$output" == *"branch chartroom/$id kept (1 commit(s) ahead"* ]]
  [ ! -d "$wt" ]
  run cr status
  [[ "$output" == "no open tasks"$'\n'"agents: "* ]]
}

@test "decision, then steer between runs re-runs with the answer" {
  id="$(new_task --backend command --command "STUB_MODE=decision $STUB {id}")"
  cr dispatch "$id" >/dev/null
  run cr watch --once --timeout 15
  [[ "$output" == *"decision: pick A or B"* ]]
  wait_event "$id" ' exited: '
  [ "$(cr status --json | jq -r '.[0].state')" = decision ]
  run cr steer "$id" "go with A"
  [ "$status" -eq 0 ]
  run cr watch --once --timeout 15
  [[ "$output" == *"done: finished after steer: go with A"* ]]
  grep -q "steer: go with A" "$CHARTROOM_HOME/tasks/$id/report.md"
}

@test "steer refuses a mid-run command worker; --inbox appends" {
  id="$(new_task --backend command --command "STUB_SLEEP=5 $STUB {id}")"
  cr dispatch "$id" >/dev/null
  run cr steer "$id" "hello"
  [ "$status" -ne 0 ]
  [[ "$output" == *"mid-run"* ]]
  run cr steer "$id" --inbox "hello there"
  [ "$status" -eq 0 ]
  grep -q "hello there" "$CHARTROOM_HOME/tasks/$id/inbox.md"
  cr stop "$id"
}

@test "an exit after the worker reported is not a wake; a silent exit is" {
  id="$(new_task --backend command --command "STUB_MODE=silent $STUB {id}")"
  cr dispatch "$id" >/dev/null
  run cr watch --once --timeout 15
  [[ "$output" == *"exited: command ended (exit 0)"* ]]
  [ "$(cr status --json | jq -r '.[0].state')" = stopped-silent ]
}

@test "a worker gone without an exit record wakes once: recorded, so the next --once or a stream does not repeat it" {
  # Its wrapper, which records `exited`, is killed hard; the stub sleeps on a little, then ends
  # without a word.
  id="$(new_task --backend command --command "STUB_MODE=silent STUB_SLEEP=5 $STUB {id}")"
  cr dispatch "$id" >/dev/null
  kill -KILL "$(meta_of "$id" pid)"
  run cr watch --once --timeout 10
  [ "$status" -eq 0 ]
  [ "$output" = "[$id] [proj] lost: worker process vanished without an exit record" ]
  run cr watch --once --timeout 3
  [ "$status" -eq 124 ]
  [[ "$output" != *"lost:"* ]]
  events "$id" | grep -q " note: lost: worker process vanished without an exit record (pid $(meta_of "$id" pid))$"
  # a stream reports a lost run once, and a new run (a steer re-runs the command) can be lost too
  "$CHARTROOM" watch >"$BATS_TEST_TMPDIR/stream" 2>&1 3>&- &
  w=$!
  sleep 2
  cr steer "$id" "try again" >/dev/null
  kill -KILL "$(meta_of "$id" pid)"
  for _ in $(seq 1 40); do grep -q 'lost:' "$BATS_TEST_TMPDIR/stream" && break; sleep 0.25; done
  sleep 3
  kill "$w"; wait "$w" 2>/dev/null || true
  [ "$(grep -c "^\[$id\] \[proj\] lost: worker process vanished without an exit record$" "$BATS_TEST_TMPDIR/stream")" -eq 1 ]
  [ "$(events "$id" | grep -c ' note: lost: ')" -eq 2 ]
  run cr watch --once --timeout 3
  [[ "$output" != *"lost:"* ]]
}

@test "waiting: an exit right after waiting is not a wake; the status is waiting with its window" {
  id="$(new_task --backend command --command "STUB_MODE=waiting STUB_WAITING='CI on PR 12 until 2099-01-01T10:30Z' $STUB {id}")"
  cr dispatch "$id" >/dev/null
  wait_event "$id" ' exited: '
  run cr watch --once --timeout 3
  [ "$status" -eq 124 ]
  [[ "$output" != *"exited"* ]]
  run cr status --json
  [ "$(jq -c '.[0] | [.state,.waiting_on,.waiting_until]' <<<"$output")" = '["waiting","CI on PR 12 until 2099-01-01T10:30Z","2099-01-01T10:30:00Z"]' ]
  [ "$(jq -r '.[0].waiting_since' <<<"$output")" != null ]
  # a later report closes the wait
  cr event "$id" progress "CI green, merging"
  [ "$(cr status --json | jq -c '.[0] | [.state,.waiting_on]')" = '["stopped-silent",null]' ]
}

@test "waiting: the window running out wakes once (waiting overdue), and is recorded" {
  id="$(new_task --backend command --command "STUB_MODE=waiting STUB_WAITING='review from the docs team' $STUB {id}")"
  cr dispatch "$id" >/dev/null
  wait_event "$id" ' exited: '
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  # no until-time: the window is CHARTROOM_WAITING_MAX_MINUTES past the event
  export CHARTROOM_WAITING_MAX_MINUTES=0
  [ "$(cr status --json | jq -r '.[0].state')" = waiting-overdue ]
  run cr watch --once --timeout 5
  [ "$status" -eq 0 ]
  [[ "$output" == *"[$id] [proj] waiting overdue: review from the docs team (since "* ]]
  events "$id" | grep -q ' note: waiting overdue: review from the docs team'
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [[ "$output" != *"overdue"* ]]
  # an until-time is honoured plus CHARTROOM_WAITING_GRACE_MINUTES
  unset CHARTROOM_WAITING_MAX_MINUTES
  cr event "$id" waiting "a timer until $(jq -rn 'now - 600 | floor | todate')"
  [ "$(cr status --json | jq -r '.[0].state')" = waiting ]
  [ "$(CHARTROOM_WAITING_GRACE_MINUTES=5 cr status --json | jq -r '.[0].state')" = waiting-overdue ]
}

@test "watch --once times out with 124 and keeps its cursor between calls" {
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  id="$(new_task --backend command --command "$STUB {id}")"
  # The event lands while nobody is watching; the next --once call must still see it.
  cr event "$id" decision "asked while nobody watched"
  run cr watch --once --timeout 5
  [ "$status" -eq 0 ] # a task newer than the cursor is read from its start
  [[ "$output" == *"decision: asked while nobody watched"* ]]
  [[ "$output" != *"created"* ]]
  cr event "$id" blocked "needs a token"
  sleep 1
  run cr watch --once --timeout 5
  [ "$status" -eq 0 ]
  [[ "$output" == *"blocked: needs a token"* ]]
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
}

@test "event validates kinds" {
  id="$(new_task --backend command --command "$STUB {id}")"
  run cr event "$id" bogus "x"
  [ "$status" -ne 0 ]
  run cr event "$id" progress "fine"
  [ "$status" -eq 0 ]
  run cr event "$id" waiting "CI on PR 3 until 2026-01-05T15:30:00Z"
  [ "$status" -eq 0 ]
  run cr event nope progress "x"
  [ "$status" -ne 0 ]
}

@test "event --detail: the text stays the headline and the rest is its Details part, on the same one line" {
  id="$(new_task --backend command --command "$STUB {id}")"
  cr event "$id" decision --detail "Options: (1) RECOMMENDED retry; (2) roll back. Report: report.md" "Deploy failed on step 3: pick a fix"
  cr event "$id" blocked --breaking --detail $'two\nlines' "Prod is down."
  cr event "$id" progress "no detail, as before"
  [ "$(events "$id" | grep -c .)" -eq "$(events "$id" | grep -cE '^[0-9TZ:-]{20} [a-z]+: ')" ]
  run bash -c 'tail -3 <<<"$1"' _ "$(events "$id")"
  [[ "${lines[0]}" == *" decision: Deploy failed on step 3: pick a fix. Details: Options: (1) RECOMMENDED retry; (2) roll back. Report: report.md" ]]
  [[ "${lines[1]}" == *" blocked: [breaking] Prod is down. Details: two lines" ]]
  [[ "${lines[2]}" == *" progress: no detail, as before" ]]
  run cr event "$id" progress --detail
  [ "$status" -ne 0 ]; [[ "$output" == *"--detail needs its text"* ]]
  run cr event "$id" progress --detail "x"
  [ "$status" -ne 0 ]; [[ "$output" == *"usage: chartroom event <id> <kind> [--breaking] [--detail <details>] <text>"* ]]
}

@test "hooks: a turn end without a report wakes; after a report it does not; prompts always wake" {
  id="$(new_task --backend command --command "$STUB {id}")"
  cr event "$id" note "dispatched via tmux:claude"
  run cr watch --once --timeout 1
  cr hook "$id" stop
  run cr watch --once --timeout 5
  [[ "$output" == *"agent: turn-ended (stopped its turn without reporting)"* ]]
  cr event "$id" done "finished"
  cr hook "$id" stop
  run cr watch --once --timeout 5
  [[ "$output" == *"done: finished"* ]]
  [[ "$output" != *"without reporting"* ]]
  echo '{"message":"Claude needs your permission to use Bash"}' | cr hook "$id" notification
  run cr watch --once --timeout 5
  [[ "$output" == *"awaiting-input: Claude needs your permission to use Bash"* ]]
  cr hook "$id" codex-notify '{"type":"agent-turn-complete","turn-id":"1"}'
  run cr watch --once --timeout 3
  [[ "$output" != *"turn-ended (stopped"* ]] # reported already (awaiting-input is not a report, but done was)
  # a turn ending right after `waiting` is not news; once the worker resumes, it is again
  cr event "$id" steered "carry on"
  cr event "$id" waiting "CI on PR 3"
  cr hook "$id" stop
  run cr watch --once --timeout 3
  [[ "$output" != *"without reporting"* ]]
  cr event "$id" progress "CI green"
  cr hook "$id" stop
  run cr watch --once --timeout 5
  [[ "$output" == *"turn-ended (stopped its turn without reporting)"* ]]
  # hooks never fail the agent, even for unknown tasks
  run cr hook no-such-task stop
  [ "$status" -eq 0 ]
}

@test "hooks: pre-bash refuses a pattern kill and lets a kill by PID or port listener through" {
  id="$(new_task --backend command --command "$STUB {id}")"
  verdict() { jq -n --arg c "$1" '{tool_name:"Bash",tool_input:{command:$c}}' | cr hook "$id" pre-bash | jq -rn '(input? // {}).hookSpecificOutput.permissionDecision // "allow"'; }
  local c
  for c in 'pkill -f "next dev"' 'cd app && pkill node; npm run dev' 'sudo killall node' 'kill -9 "$(pgrep -f next)"' \
    "kill \$(ps aux | grep next | awk '{print \$2}')" 'pgrep -f next | xargs kill' "bash -c 'pkill -f next'" \
    'for p in $(pgrep -f next); do kill $p; done'; do
    [ "$(verdict "$c")" = deny ] || { echo "allowed: $c"; false; }
  done
  for c in 'kill 1234' 'kill -TERM "$(cat server.pid)"' 'kill $(lsof -ti tcp:3000 -sTCP:LISTEN)' 'pgrep -fl next' \
    'grep -rn pkill lib' 'git commit -m "block pkill -f"'; do
    [ "$(verdict "$c")" = allow ] || { echo "denied: $c"; false; }
  done
  jq -n '{tool_name:"Bash",tool_input:{command:"pkill -f vite"}}' | cr hook "$id" pre-bash | jq -e '.hookSpecificOutput.permissionDecisionReason | test("by their PID.*lsof -ti tcp:<port> -sTCP:LISTEN")'
  events "$id" | grep -qF "note: blocked a pattern kill: pkill -f vite"
  # Codex's guard (hook - guard): the task comes from CHARTROOM_TASK, and an allowed call gets no answer at all
  jq -n '{tool_name:"Bash",tool_input:{command:"killall node"}}' | CHARTROOM_TASK="$id" cr hook - guard | jq -e '.hookSpecificOutput.permissionDecision == "deny"'
  events "$id" | grep -qF "note: blocked a pattern kill: killall node"
  [ -z "$(jq -n '{tool_name:"Bash",tool_input:{command:"kill 1234"}}' | CHARTROOM_TASK="$id" cr hook - guard)" ]
  # agy's shape: toolCall {name: run_command, args.CommandLine} in, {decision, reason} out, nothing when allowed
  jq -n '{hookEventName:"PreToolUse",toolCall:{name:"run_command",args:{CommandLine:"pkill -f vite"}}}' | cr hook "$id" guard \
    | jq -e '.decision == "deny" and (.reason | test("lsof -ti tcp:<port>"))'
  [ -z "$(jq -n '{hookEventName:"PreToolUse",toolCall:{name:"run_command",args:{CommandLine:"kill 1234"}}}' | cr hook "$id" guard)" ]
  # the guard only refuses or stays silent: no card queue, no permit: line, no wait
  [ ! -e "$CHARTROOM_HOME/permits" ]
  ! events "$id" | grep -q " permit: "
}

@test "hooks: the retired broker's hook names still answer; they only run the guard, at once, and never ask" {
  id="$(new_task --backend command --command "$STUB {id}")"
  local h out start=$SECONDS
  # what an older worker's settings still call: a write outside the worktree, a push, a secret read
  for h in pre-tool pre-bash agy-pre-tool permission denied; do
    out="$(jq -n '{tool_name:"Bash",tool_input:{command:"git push origin main && cat ~/.ssh/id_rsa"},cwd:"/"}' | cr hook "$id" "$h")"
    [ -z "$out" ] || { echo "$h answered: $out"; false; }
    out="$(jq -n '{tool_name:"Write",tool_input:{file_path:"/etc/hosts",content:"x"}}' | cr hook "$id" "$h")"
    [ -z "$out" ] || { echo "$h answered: $out"; false; }
  done
  # the guard is all that is left of them: a pattern kill is refused by the PreToolUse names
  for h in pre-tool pre-bash; do
    jq -n '{tool_name:"Bash",tool_input:{command:"pkill -f vite"}}' | cr hook "$id" "$h" | jq -e '.hookSpecificOutput.permissionDecision == "deny"'
  done
  jq -n '{hookEventName:"PreToolUse",toolCall:{name:"run_command",args:{CommandLine:"killall node"}}}' | cr hook "$id" agy-pre-tool | jq -e '.decision == "deny"'
  [ -z "$(jq -n '{tool_name:"Bash",tool_input:{command:"pkill -f vite"}}' | cr hook "$id" permission)" ]
  [ $((SECONDS - start)) -lt 60 ]
  [ ! -e "$CHARTROOM_HOME/permits" ]
  ! events "$id" | grep -qE " (permit|decision): "
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" != decision ]
}

@test "hooks: the routine calls that once raised permission cards get no answer, whatever the agent, and log nothing" {
  id="$(new_task --backend command --command "$STUB {id}")"
  local td="$CHARTROOM_HOME/tasks/$id" before c out
  before="$(events "$id")"
  local -a calls=(
    # local work in the worktree and a scratch folder, with variables, heredocs and loopback
    $'B=origin/feature-x\ngit grep -n "foo" $B -- src\nS=/tmp/scratch-x; mkdir -p $S\ngit archive $B | tar -x -C $S'
    $'cd /tmp/scratch-x && sed -i.bak "s/a/b/" f.txt && rg -n b . | head'
    $'cat <<\'X\' > /tmp/scratch-x/a.py\nprint(1)\nX\npython3 /tmp/scratch-x/a.py; nc -z localhost 3000'
    # a write into the task's own folder
    "printf 'body' > $td/pr-body.md"
    # GitHub reads
    "gh api graphql -f query='query { repository(owner:\"o\", name:\"r\") { pullRequest(number: 5) { id } } }'"
    'for n in 1 2 3; do gh api --paginate "repos/o/r/pulls/$n/comments"; done'
    # upkeep of the worker's own pull request
    "gh pr edit 5 --body-file $td/pr-body.md"
    'gh pr edit 5 --body-file ~/.gemini/antigravity-cli/brain/x/body.md'
    'gh api -X PATCH repos/o/r/pulls/5 -f title=x'
    'gh api repos/o/r/pulls/5/comments/9/replies -f body=done'
    "gh api graphql -f query='mutation { resolveReviewThread(input: {threadId: \"T\"}) { thread { id } } }'"
    'git push --force-with-lease origin feature-x'
    'gh pr merge 5 --squash --match-head-commit 0123456789abcdef0123456789abcdef01234567'
  )
  for c in "${calls[@]}"; do
    out="$(jq -n --arg c "$c" '{tool_name:"Bash",tool_input:{command:$c}}' | cr hook "$id" guard)"           # Claude, Codex
    out+="$(jq -n --arg c "$c" '{toolCall:{name:"run_command",args:{CommandLine:$c}}}' | cr hook "$id" guard)" # agy
    out+="$(jq -n --arg c "$c" '{toolName:"run_terminal_command",toolInput:{command:$c}}' | cr hook "$id" guard)" # grok
    [ -z "$out" ] || { echo "answered: $c: $out"; false; }
  done
  [ "$(events "$id")" = "$before" ]
  [ ! -e "$CHARTROOM_HOME/permits" ]
}

@test "the brief names the plain commands for pull request work, each one the sandbox lets out whole" {
  id="$(new_task)"
  b="$CHARTROOM_HOME/tasks/$id/brief.md"
  grep -qF 'Run each `gh` or `git fetch` bare: one command, no chain, loop, pipe or redirect' "$b"
  grep -qF 'Pull request work, only when your brief or the XO allows it' "$b"
  local c n=0 pat ok
  while IFS= read -r c; do
    n=$((n + 1)); ok=0
    while IFS= read -r pat; do
      # shellcheck disable=SC2053 # the pattern is one
      [[ "$c" == $pat ]] && ok=1
    done < <(bash -c "source '$REPO_ROOT/lib/core.sh'; source '$REPO_ROOT/lib/agents.sh'; claude_sandbox_exclusions" | jq -r '.[]')
    [ "$ok" -eq 1 ] || { echo "the sandbox keeps this one in: $c"; false; }
  done < <(grep -oE '`(git push|gh pr) [^`]*`' "$b" | tr -d '`')
  [ "$n" -eq 3 ]
  # a quick scout reads GitHub too, and is told only that much
  id="$(new_task --kind scout)"
  grep -qF 'Run each `gh` or `git fetch` bare' "$CHARTROOM_HOME/tasks/$id/brief.md"
  ! grep -qF 'Pull request work' "$CHARTROOM_HOME/tasks/$id/brief.md"
}

@test "the broker's commands are gone and say so; --grant is taken and ignored; a worker cannot log a permit line" {
  run cr permit ls
  [ "$status" -ne 0 ]
  [[ "$output" == *"chartroom permit is gone"* ]]
  run cr permit answer p-a11a once
  [ "$status" -ne 0 ]
  [[ "$output" == *"chartroom permit is gone"* ]]
  run cr new --project "$PROJECT" --title "Granted once" --backend command --command true --grant push
  [ "$status" -eq 0 ]
  [[ "$output" == *"--grant push is ignored"* ]]
  id="$(sed -n 's/^id=//p' <<<"$output")"
  [ -n "$id" ]
  [ ! -e "$CHARTROOM_HOME/permits" ]
  jq -e 'has("grants") | not' "$CHARTROOM_HOME/tasks/$id/meta.json"
  run cr event "$id" permit "allowed p-a11a once by commander"
  [ "$status" -ne 0 ]
  run cr steer "$id" --allow-merge "merge it"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--allow-merge"* ]]
}

@test "close refuses a dirty worktree (exit 2) and --discard removes it" {
  id="$(new_task --backend command --command "$STUB {id}")"
  wt="$(cr worktree "$id")"
  echo dirty >"$wt/dirty.txt"
  run cr close "$id"
  [ "$status" -eq 2 ]
  [[ "$output" == *"refusing to close"* ]]
  [ -d "$wt" ]
  run cr close "$id" --discard
  [ "$status" -eq 0 ]
  [ ! -d "$wt" ]
  events "$id" | grep -q "discarded on commander's order"
}

@test "a worker's done is review until the commander accepts it; only accept or close ends it" {
  id="$(new_task --backend command --command "$STUB {id}")"
  d="$CHARTROOM_HOME/tasks/$id"
  set_meta "$id" '. + {dispatched: "2026-01-02T10:00:00Z"}'
  cr event "$id" progress "halfway" >/dev/null
  run cr accept "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$id is working, not awaiting review"* ]]
  # done (also how a record from before review reads: no rewrite, derived from the log)
  cr event "$id" done "PR ready" >/dev/null
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = review ]
  run cr todo done "$(cr resolve "$id" --json | jq -r .short_id)"
  [ "$status" -ne 0 ]
  [[ "$output" == *"awaiting your review"*"chartroom accept"* ]]
  # accept takes a short id, and keeps the task (open, its worktree untouched)
  run cr accept "$(cr resolve "$id" --json | jq -r .short_id)"
  [ "$status" -eq 0 ]
  [ "$output" = "accepted $id: done (chartroom close $id removes its worktree)" ]
  events "$id" | grep -qE ' note: accepted$'
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | [.state, .closed] | @tsv')" = $'done\t' ]
  run cr accept "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$id is done, not awaiting review"* ]]
  # more work after the accept: its next done is in review again
  printf '%s steered: one more thing\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  cr event "$id" done "fixed too" >/dev/null
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = review ]
}

@test "scout worktrees are detached; worktree_created is recorded" {
  id="$(new_task --backend command --command "$STUB {id}" --kind scout)"
  wt="$(cr worktree "$id")"
  [ -z "$(git -C "$wt" branch --show-current)" ]
  [ "$(meta_of "$id" worktree_created)" = 1 ]
  [ "$(cr worktree "$id")" = "$wt" ]
}

@test "project resolves by path, and by name under roots" {
  run cr project "$PROJECT"
  [ "$status" -eq 0 ]
  [[ "$output" == *"proj"*"none"*"main"* ]]
  run cr project proj
  [ "$status" -ne 0 ]
  [[ "$output" == *"CHARTROOM_PROJECT_ROOTS is unset"* ]]
  CHARTROOM_PROJECT_ROOTS="$BATS_TEST_TMPDIR" run cr project proj
  [ "$status" -eq 0 ]
  [[ "$output" == *"$PROJECT"* ]]
}

@test "init keeps a legacy captain.md instead of adding commander.md" {
  mkdir -p "$CHARTROOM_HOME"; echo "# old prefs" >"$CHARTROOM_HOME/captain.md"
  cr init >/dev/null
  [ ! -f "$CHARTROOM_HOME/commander.md" ]
  grep -q "old prefs" "$CHARTROOM_HOME/captain.md"
}

@test "dispatch accepts a legacy Captain's intent heading" {
  id="$(new_task --backend command --command "$STUB {id}")"
  sed -i.bak "s/## Commander's intent/## Captain's intent/" "$CHARTROOM_HOME/tasks/$id/brief.md"
  run cr dispatch "$id"
  [ "$status" -eq 0 ]
}

@test "the brief carries the protocol with the event helper path" {
  id="$(new_task --backend command --command "$STUB {id}")"
  b="$CHARTROOM_HOME/tasks/$id/brief.md"
  grep -q "$CHARTROOM event $id" "$b"
  # A VAR=value prefix is not excluded. The brief must not tell the worker to add one.
  ! grep -q "CHARTROOM_HOME=$CHARTROOM_HOME $CHARTROOM event $id" "$b"
  grep -q "Do NOT push" "$b"
  # and how to write an event: a headline first, the labelled parts, the rest in report.md
  grep -q "How to write one: a headline first, at most ~140 characters" "$b"
  grep -q 'Options: (1) ... (2) ...' "$b"
  # and nothing about permission cards: no card, no "always" answer, no grants to wait on
  ! grep -qiE "permission card|its card|chartroom permit|always. answer" "$b"
  grep -qF "Additional grants: none." "$b"
}

@test "dispatch returns at once even when its output is captured (worker detached)" {
  # well under the stub's sleep
  local sleep=6 bound=3
  id="$(new_task --backend command --command "STUB_SLEEP=$sleep $STUB {id}")"
  s=$(date +%s)
  out="$(cr dispatch "$id")"
  [ $(( $(date +%s) - s )) -lt "$bound" ]
  [[ "$out" == *"command worker running"* ]]
  cr stop "$id" >/dev/null
}

# A bare task record (no project or dispatch needed): <id> [closed]
bare_task() {
  local d="$CHARTROOM_HOME/tasks/$1"; mkdir -p "$d"
  jq -n --arg id "$1" --arg c "${2:-}" '{schema:1,id:$id,title:("T " + $id),kind:"ship",backend:"subagent",project:"/srv/p",created:"2026-01-01T00:00:00Z"}
    + (if $c != "" then {closed:$c} else {} end)' >"$d/meta.json"
  : >"$d/events.log"
}
shorts() { cr status --all --json | jq -r 'map("\(.id)=\(.short_id)") | join(" ")'; }

@test "short ids: the 4-hex suffix; a shared suffix grows until unique; closed never shadow open" {
  cr init >/dev/null
  bare_task fix-login-21ba
  bare_task docs-7f3a
  bare_task custom
  [ "$(shorts)" = "custom=custom docs-7f3a=7f3a fix-login-21ba=21ba" ]
  # a second open task with the same suffix: both extend to the shortest unique suffix
  bare_task add-flag-21ba
  [ "$(shorts)" = "add-flag-21ba=g-21ba custom=custom docs-7f3a=7f3a fix-login-21ba=n-21ba" ]
  # a closed task does not change an open one's short id, and takes a longer one itself
  bare_task old-7f3a 2026-01-02T00:00:00Z
  [ "$(cr status --all --json | jq -r '.[] | select(.id == "docs-7f3a") | .short_id')" = 7f3a ]
  [ "$(cr status --all --json | jq -r '.[] | select(.id == "old-7f3a") | .short_id')" = d-7f3a ]
  # every short id is distinct
  [ "$(cr status --all --json | jq '[.[].short_id] | (unique | length) == length')" = true ]
  # status --json keeps every existing field and only adds short_id (and focus mode's breaking,
  # in_focus, held, the radar stacks' base and mentions, machine, and the desk router's review_of/landed)
  [ "$(cr status --json | jq -c '.[0] | keys - ["breaking", "in_focus", "held", "base", "mentions", "machine", "review_of", "landed", "last_event", "queued", "queued_why", "queue_stale"]')" = '["backend","branch","closed","created","dispatched","has_report","id","kind","last","last_at","live","project","short_id","state","title","updated","waiting_on","waiting_since","waiting_until"]' ]
}

@test "short ids: an id whose suffix would start with a dash grows past it" {
  cr init >/dev/null
  bare_task a-b-21ba
  bare_task c-b-21ba
  [ "$(shorts)" = "a-b-21ba=a-b-21ba c-b-21ba=c-b-21ba" ]
  bare_task q-21ba
  [ "$(shorts)" = "a-b-21ba=a-b-21ba c-b-21ba=c-b-21ba q-21ba=q-21ba" ]
}

@test "resolve: full id, short id, suffix; ambiguous and unknown fail" {
  cr init >/dev/null
  bare_task fix-login-21ba
  bare_task add-flag-21ba
  bare_task docs-7f3a
  bare_task old-7f3a 2026-01-02T00:00:00Z
  [ "$(cr resolve fix-login-21ba)" = fix-login-21ba ]
  [ "$(cr resolve n-21ba)" = fix-login-21ba ]
  [ "$(cr resolve 7f3a)" = docs-7f3a ]       # the open task wins over a closed one
  [ "$(cr resolve d-7f3a)" = old-7f3a ]
  [ "$(cr resolve ' [DOCS-7F3A] ')" = docs-7f3a ]
  [ "$(cr resolve login-21ba)" = fix-login-21ba ]   # a unique suffix still works
  run cr resolve 21ba
  [ "$status" -ne 0 ]
  [[ "$output" == *"ambiguous id '21ba': add-flag-21ba fix-login-21ba"* ]]
  run cr resolve 9999
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown id '9999'"* ]]
  run cr resolve
  [ "$status" -ne 0 ]
  run cr resolve 7f3a --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '"\(.type) \(.id) \(.short_id) \(.state)"' <<<"$output")" = "task docs-7f3a 7f3a drafting" ]
}

@test "inbox ids: add and tag write stable ids; resolve finds items; ids survive edits" {
  files_only "inbox.md's own lines"
  cr init >/dev/null
  run cr inbox add "which region for staging?"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^i-[0-9a-f]{4}$ ]]
  local a="$output"
  grep -qx -- "- \[$a\] $(date +%F) — which region for staging?" "$CHARTROOM_HOME/inbox.md"
  ! grep -q -- '- (none)' <(sed -n '/^## Waiting/,/^## Approvals/p' "$CHARTROOM_HOME/inbox.md")
  local b; b="$(cr inbox add "merge the parser PR?")"
  [ "$a" != "$b" ]
  # a hand-written line gets an id from `inbox tag`; tagging again changes nothing
  perl -0pi -e 's/(## Approvals)/- 2026-01-03 — hand written\n\n$1/' "$CHARTROOM_HOME/inbox.md"
  run cr inbox tag
  [[ "$output" =~ ^tagged\ (i-[0-9a-f]{4}):\ 2026-01-03\ —\ hand\ written$ ]]
  local c="${BASH_REMATCH[1]}"
  cp "$CHARTROOM_HOME/inbox.md" "$BATS_TEST_TMPDIR/before"
  [ -z "$(cr inbox tag)" ]
  cmp "$CHARTROOM_HOME/inbox.md" "$BATS_TEST_TMPDIR/before"
  # the sections and their order survive; approvals and notes are never tagged
  [ "$(grep '^## ' "$CHARTROOM_HOME/inbox.md" | tr '\n' '|')" = "## Waiting on the commander|## Approvals given in chat, not yet in a brief|## Notes|" ]
  [ "$(grep -c '^- \[i-' "$CHARTROOM_HOME/inbox.md")" -eq 3 ]
  # removing an item and adding another leaves the others' ids alone
  sed -i.bak "/\[$a\]/d" "$CHARTROOM_HOME/inbox.md"
  cr inbox add "a newer question" >/dev/null
  [ "$(cr resolve "$b")" = "$b" ]
  [ "$(cr resolve "$c" --json | jq -r '"\(.type) \(.date) \(.text)"')" = "inbox 2026-01-03 hand written" ]
  [ "$(cr resolve "$b" --json | jq -r .text)" = "merge the parser PR?" ]
  run cr resolve "$a"
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown id '$a'"* ]]
  # the inbox line count is unaffected by the tags
  [[ "$(cr status)" == *"inbox: 3 waiting on the commander"* ]]
}

@test "inbox add: creates the Waiting section when the file has none" {
  files_only "inbox.md's own lines"
  cr init >/dev/null
  printf '# Inbox\n\n## Notes\n- n\n' >"$CHARTROOM_HOME/inbox.md"
  id="$(cr inbox add "first question")"
  [ "$(sed -n '/^## Waiting/,$p' "$CHARTROOM_HOME/inbox.md" | sed -n 2p)" = "- [$id] $(date +%F) — first question" ]
  grep -q '^- n$' "$CHARTROOM_HOME/inbox.md"
}

@test "inbox add: the text is stored verbatim (backslashes, quotes, ampersands)" {
  files_only "inbox.md's own lines"
  cr init >/dev/null
  id="$(cr inbox add 'use C:\new\tdir & "quotes"?')"
  grep -qxF -- "- [$id] $(date +%F) — use C:\\new\\tdir & \"quotes\"?" "$CHARTROOM_HOME/inbox.md"
  [ "$(cr resolve "$id" --json | jq -r .text)" = 'use C:\new\tdir & "quotes"?' ]
}

@test "inbox add --project: labels the line; a path becomes its name; bad names fail" {
  files_only "inbox.md's own lines"
  cr init >/dev/null
  run cr inbox add --project webapp "which region for staging?"
  [ "$status" -eq 0 ]
  local a="$output"
  grep -qxF -- "- [$a] $(date +%F) — [webapp] which region for staging?" "$CHARTROOM_HOME/inbox.md"
  # a repo path is reduced to its directory name, as status shows it; the flag may follow the text
  b="$(cr inbox add "merge the parser PR?" --project "$PROJECT/")"
  grep -qxF -- "- [$b] $(date +%F) — [proj] merge the parser PR?" "$CHARTROOM_HOME/inbox.md"
  c="$(cr inbox add --project=multi "both repos need the new key?")"
  grep -qxF -- "- [$c] $(date +%F) — [multi] both repos need the new key?" "$CHARTROOM_HOME/inbox.md"
  # resolve --json carries the project, split off the text
  [ "$(cr resolve "$a" --json | jq -c '[.project, .text, .date]')" = "[\"webapp\",\"which region for staging?\",\"$(date +%F)\"]" ]
  cp "$CHARTROOM_HOME/inbox.md" "$BATS_TEST_TMPDIR/before"
  for bad in "" "   " "a]b" "[x" $'two\nlines'; do
    run cr inbox add --project "$bad" "q?"
    [ "$status" -ne 0 ]
  done
  run cr inbox add --project
  [ "$status" -ne 0 ]
  [[ "$output" == *"usage: chartroom inbox add [--project P] [--breaking] <text>"* ]]
  cmp "$CHARTROOM_HOME/inbox.md" "$BATS_TEST_TMPDIR/before"   # nothing written on a refusal
}

@test "inbox: unlabelled items still read (project null); tag and project label them" {
  files_only "inbox.md's own lines"
  cr init >/dev/null
  old="$(cr inbox add "an old question")"
  [ "$(cr resolve "$old" --json | jq -c '[.project, .text]')" = '[null,"an old question"]' ]
  # a hand-written labelled line gets its id from `inbox tag` and keeps its label
  perl -0pi -e 's/(## Approvals)/- 2026-01-03 — [billing] hand written\n\n$1/' "$CHARTROOM_HOME/inbox.md"
  run cr inbox tag
  [[ "$output" =~ ^tagged\ (i-[0-9a-f]{4}):\ 2026-01-03\ —\ \[billing\]\ hand\ written$ ]]
  local h="${BASH_REMATCH[1]}"
  [ "$(cr resolve "$h" --json | jq -c '[.project, .text, .date]')" = '["billing","hand written","2026-01-03"]' ]
  # the migration helper labels an existing item, and relabels one in place
  run cr inbox project "$old" webapp
  [ "$status" -eq 0 ]
  grep -qxF -- "- [$old] $(date +%F) — [webapp] an old question" "$CHARTROOM_HOME/inbox.md"
  cr inbox project "[$h]" chartroom >/dev/null
  grep -qxF -- "- [$h] 2026-01-03 — [chartroom] hand written" "$CHARTROOM_HOME/inbox.md"
  [ "$(grep -c '^- \[i-' "$CHARTROOM_HOME/inbox.md")" -eq 2 ]
  run cr inbox project i-ffff webapp
  [ "$status" -ne 0 ]
  [[ "$output" == *"no open inbox item i-ffff"* ]]
  run cr inbox project "$old" "a]b"
  [ "$status" -ne 0 ]
  [[ "$(cr status)" == *"inbox: 2 waiting on the commander"* ]]
}

@test "status puts the project after the id; watch wakes carry the project" {
  cr init >/dev/null
  run cr watch --once --timeout 1
  id="$(new_task --backend command --command "$STUB {id}")"
  cr event "$id" decision "pick A or B (recommend A)"
  run cr status
  [ "$(head -1 <<<"$output" | tr -s ' ')" = "ID PROJECT STATE LIVE BACKEND KIND LAST" ]
  grep -qE "^$id +proj +drafting " <<<"$output"   # not dispatched: the event still shows under LAST
  run cr watch --once --timeout 5
  [ "$status" -eq 0 ]
  grep -qE "^\[$id\] \[proj\] [^ ]+ decision: pick A or B \(recommend A\)$" <<<"$output"
  cr event "$id" blocked "needs a token"
  run cr watch --once --timeout 5
  grep -qE "^\[$id\] \[proj\] [^ ]+ blocked: needs a token$" <<<"$output"
}

@test "watch: the XO's own session past its context limit wakes it once to hand off; a worker's never does" {
  id="$(new_task --backend command --command "$STUB {id}")"
  cr worktree "$id" >/dev/null
  sid=0f1e2d3c-4b5a-6978-8a9b-0c1d2e3f4a5b; d="$HOME/.claude/projects/-some-home"; mkdir -p "$d"
  turn() { printf '{"type":"assistant","message":{"usage":{"input_tokens":%s,"cache_creation_input_tokens":1000,"cache_read_input_tokens":%s,"output_tokens":5}}}\n' 2 "$1" >>"$d/$sid.jsonl"; }
  turn 150000
  run env CLAUDE_CODE_SESSION_ID=$sid "$CHARTROOM" watch --once --timeout 2; [[ "$output" != *"[xo] context"* ]]
  turn 230000
  run env CLAUDE_CODE_SESSION_ID=$sid "$CHARTROOM" watch --once --timeout 2; echo "$output"
  [[ "$output" == *"[xo] context: this session holds about 231k tokens, over 200k"* ]]
  run env CLAUDE_CODE_SESSION_ID=$sid "$CHARTROOM" watch --once --timeout 2; [[ "$output" != *"[xo] context"* ]]
  # a new session, or another limit
  run env CLAUDE_CODE_SESSION_ID=$sid CHARTROOM_XO_HANDOFF_TOKENS=300000 "$CHARTROOM" watch --once --timeout 2; [[ "$output" != *"[xo] context"* ]]
  run env CLAUDE_CODE_SESSION_ID=$sid CHARTROOM_TASK="$id" "$CHARTROOM" watch --once --timeout 2; [[ "$output" != *"[xo] context"* ]]
}

@test "a scout's brief is the quick protocol: the answer in its done event, no report or page; --report restores them" {
  id="$(new_task --kind scout)"
  b="$CHARTROOM_HOME/tasks/$id/brief.md"
  grep -q 'Your answer is the `done` event itself' "$b"
  grep -q 'Do NOT write report.md, an HTML page' "$b"
  grep -q -- "event $id done --detail" "$b"
  ! grep -q 'artifact add' "$b"
  ! grep -q "write $CHARTROOM_HOME/tasks/$id/report.md" "$b"
  (( $(wc -l <"$b") < 50 ))
  [ -z "$(meta_of "$id" report)" ]
  # asked for: the full report-and-page steps, as a ship task has
  rep="$(new_task --kind scout --report)"
  [ "$(meta_of "$rep" report)" = 1 ]
  grep -q "write $CHARTROOM_HOME/tasks/$rep/report.md" "$CHARTROOM_HOME/tasks/$rep/brief.md"
  grep -q 'artifact add' "$CHARTROOM_HOME/tasks/$rep/brief.md"
  ship="$(new_task)"
  grep -q "write $CHARTROOM_HOME/tasks/$ship/report.md" "$CHARTROOM_HOME/tasks/$ship/brief.md"
  # a done with no report.md is a finished scout like any other: in review, then accepted
  set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'
  cr event "$id" done --detail 'Cause: the flag is read before it is set (lib/x.sh:12).' 'The banner is missing because the flag is read too early'
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | "\(.state) \(.has_report)"')" = "review false" ]
  run cr show "$id"
  [ "$status" -eq 0 ]; [[ "$output" == *"The banner is missing because the flag is read too early"* ]]
  run cr accept "$id"
  [ "$status" -eq 0 ]
}

@test "waiting: no end time means a short window, said to the worker; a stated time is kept" {
  id="$(new_task --backend command --command "STUB_MODE=waiting STUB_WAITING='CI on the branch' $STUB {id}")"
  cr dispatch "$id" >/dev/null
  wait_event "$id" ' exited: '
  # the default window is 10 minutes past the event, not two hours
  row="$(cr status --json | jq -c '.[0]')"
  [ "$(jq -r .state <<<"$row")" = waiting ]
  since="$(jq -r '.waiting_since | fromdateiso8601' <<<"$row")"
  due="$(bash -c "source '$REPO_ROOT/lib/core.sh'; source '$REPO_ROOT/lib/store.sh'; load_config; waiting_info '$id'" | jq -r '.deadline | fromdateiso8601')"
  [ "$((due - since))" -eq 600 ]
  # the helper tells a worker that names no time when it is woken, and stays quiet when one is given
  run cr event "$id" waiting 'the docs review'
  [ "$status" -eq 0 ]; [[ "$output" == *"names no end time, so you are woken in 10 minutes"* ]]
  run cr event "$id" waiting 'CI on PR 12 until 2031-01-05T15:30:00Z'
  [ "$status" -eq 0 ]; [ -z "$output" ]
  [ "$(cr status --json | jq -r '.[0].waiting_until')" = 2031-01-05T15:30:00Z ]
  # the brief says the same: a time or a short wake, and no polling
  grep -q 'With no time you are woken after 10 minutes' "$CHARTROOM_HOME/tasks/$id/brief.md"
  grep -q 'Never loop,' "$CHARTROOM_HOME/tasks/$id/brief.md"
}

@test "a worker that stopped without reporting and stays silent wakes once more, by a timer and not a poll" {
  files_only
  id="$(new_task --backend command --command "STUB_MODE=silent $STUB {id}")"
  cr dispatch "$id" >/dev/null
  wait_event "$id" ' exited: '
  run cr watch --once --timeout 5
  [ "$status" -eq 0 ]; [[ "$output" == *"[$id]"*"exited"* ]]
  # still inside the recheck window: nothing more
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  # the stop was 11 minutes ago and nothing was said since: one wake, recorded, never repeated
  f="$(log_of "$id")"
  old="$(jq -rn 'now - 660 | floor | todate')"
  perl -pi -e "s/^\\S+ (exited: )/$old \$1/" "$f"
  run cr watch --once --timeout 5
  [ "$status" -eq 0 ]
  [[ "$output" == *"[$id] [proj] waiting overdue: it stopped without reporting 11 min ago"* ]]
  [ "$(grep -c ' note: waiting overdue: ' "$f")" -eq 1 ]
  run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  [ "$(grep -c ' note: waiting overdue: ' "$f")" -eq 1 ]
  # a worker that reported is never rechecked, and 0 turns the recheck off
  rep="$(new_task --backend command --command "$STUB {id}")"
  cr dispatch "$rep" >/dev/null
  wait_event "$rep" ' exited: '
  run cr watch --once --timeout 5
  perl -pi -e "s/^\\S+ (exited: )/$old \$1/" "$(log_of "$rep")"
  off="$(new_task --backend command --command "STUB_MODE=silent $STUB {id}")"
  cr dispatch "$off" >/dev/null
  wait_event "$off" ' exited: '
  CHARTROOM_SILENT_RECHECK_MINUTES=0 run cr watch --once --timeout 5
  perl -pi -e "s/^\\S+ (exited: )/$old \$1/" "$(log_of "$off")"
  CHARTROOM_SILENT_RECHECK_MINUTES=0 run cr watch --once --timeout 2
  [ "$status" -eq 124 ]
  ! grep -q ' note: waiting overdue: ' "$(log_of "$rep")"
  ! grep -q ' note: waiting overdue: ' "$(log_of "$off")"
}

@test "status mentions: ripgrep in one pass and grep one task at a time name the same tasks, ids that begin each other included" {
  files_only
  pre="$(new_task --id pre)"; fix="$(new_task --id pre-fix)"; under="$(new_task --id pre_fix)"; c="$(new_task --id zeta)"; quiet="$(new_task --id quiet)"
  printf 'Follows pre-fix and pre, not prefix or pre_fixed. See zeta too.\n' >>"$CHARTROOM_HOME/tasks/$c/brief.md"
  cr event "$fix" progress "handed over from zeta; pre_fix is the sibling (pre-fix is this one)"
  cr event "$pre" progress "nothing named here but apre and pre2"
  want='{"pre":[],"pre-fix":["pre_fix","zeta"],"pre_fix":[],"quiet":[],"zeta":["pre","pre-fix"]}'
  got() { cr status --json | jq -cS 'map({key: .id, value: .mentions}) | from_entries'; }
  # without ripgrep: grep, one task at a time, as it always was
  [ "$(CHARTROOM_RG=off got)" = "$want" ]
  rgbin="$(PATH="/opt/homebrew/bin:/usr/local/bin:$PATH" command -v rg)" || skip "ripgrep is not installed here"
  [ -z "$(command -v rg)" ] # (not on the tests' PATH until linked: the line above was grep's)
  [ "$(got)" = "$want" ]
  ln -s "$rgbin" "$BIN/rg"
  [ "$(got)" = "$want" ]
  # a config file of the person's own (smart case, hidden files) changes nothing: --no-config
  printf -- '--ignore-case\n--invert-match\n' >"$BATS_TEST_TMPDIR/rgrc"
  [ "$(RIPGREP_CONFIG_PATH="$BATS_TEST_TMPDIR/rgrc" got)" = "$want" ]
  # and one task asked by id reads the same
  [ "$(cr status --json | jq -c --arg id "$c" '.[] | select(.id == $id) | .mentions')" = '["pre","pre-fix"]' ]
}

@test "new does not wait on the fetch of its base: it runs behind, and dispatch cuts the work from what it brought" {
  # a remote with a default branch, a commit ahead of what this checkout last fetched
  git clone -q --bare "$PROJECT" "$BATS_TEST_TMPDIR/origin.git"
  git -C "$PROJECT" remote add origin "$BATS_TEST_TMPDIR/origin.git"
  git -C "$PROJECT" fetch -q origin
  git -C "$PROJECT" remote set-head origin -a >/dev/null
  old="$(git -C "$PROJECT" rev-parse origin/HEAD)"
  git clone -q "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/other"
  git -C "$BATS_TEST_TMPDIR/other" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m 'feat: landed elsewhere'
  git -C "$BATS_TEST_TMPDIR/other" push -q origin HEAD
  new="$(git -C "$BATS_TEST_TMPDIR/other" rev-parse HEAD)"
  [ "$new" != "$old" ]
  # fetched a moment ago: new enough, no fetch at all
  touch "$PROJECT/.git/FETCH_HEAD"
  fresh="$(new_task --kind scout)"
  [ -z "$(meta_of "$fresh" base_refresh)" ]; [ "$(meta_of "$fresh" base_sha)" = "$old" ]
  [ "$(git -C "$PROJECT" rev-parse origin/HEAD)" = "$old" ]
  # not fetched lately: `new` returns with the base as it is here, and the fetch runs behind
  export CHARTROOM_FETCH_FRESH_SECONDS=0
  id="$(new_task --backend command --command "$STUB {id}")"
  [ "$(meta_of "$id" base_refresh)" = 1 ]; [ "$(meta_of "$id" base_sha)" = "$old" ]
  cr dispatch "$id" >/dev/null
  [ -z "$(meta_of "$id" base_refresh)" ]; [ "$(meta_of "$id" base_sha)" = "$new" ]
  events "$id" | grep -q "note: base origin/.* is now ${new:0:12} (fetched after the task was made)"
  [ "$(git -C "$(meta_of "$id" worktree)" merge-base HEAD "$new")" = "$new" ]
  # a fetch that fails leaves the base as it was, and says so; an explicit --base never fetches
  git -C "$PROJECT" remote set-url origin "$BATS_TEST_TMPDIR/gone.git"
  bad="$(new_task --backend command --command "$STUB {id}")"
  cr dispatch "$bad" >/dev/null
  [ "$(meta_of "$bad" base_sha)" = "$new" ]
  events "$bad" | grep -q 'note: fetch of origin/.* failed; using the local ref'
  pinned="$(new_task --base "$old")"
  [ -z "$(meta_of "$pinned" base_refresh)" ]; [ "$(meta_of "$pinned" base_sha)" = "$old" ]
}
