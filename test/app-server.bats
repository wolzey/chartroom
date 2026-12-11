#!/usr/bin/env bats
# The app's server (lib/app/server.py): loopback only, the owner's Tailscale identity or nothing,
# no cross-site writes, every write a chartroom verb, every home on the machine, and the stream.
# Invented data only (test/app_fixture.bash). Needs python3 and curl.

load test_helper
load app_fixture

setup() {
  common_setup
  PY="$(type -P python3 || true)"
  [[ -n "$PY" ]] || skip "python3 not available"
  link_tool "$PY" python3
  export CHARTROOM="$REPO_ROOT/bin/chartroom"
  app_fixture "$BATS_TEST_TMPDIR/h" "$PROJECT"
  export CHARTROOM_HOME="$BATS_TEST_TMPDIR/h/acme"
  export CHARTROOM_TAILSCALE=none CHARTROOM_OPENER=echo
}

teardown() {
  cr app stop >/dev/null 2>&1 || true
  local f
  for f in "$BATS_TEST_TMPDIR"/*/kept.pid; do [[ ! -f "$f" ]] || kill "$(awk '{print $1}' "$f")" 2>/dev/null || true; done
}

start() { # [serve args...]: start on a free port; sets PORT
  run cr app serve --daemon --port 0 "$@"
  echo "$output"
  [ "$status" -eq 0 ]
  PORT="$(awk '{print $2}' "$BATS_TEST_TMPDIR/app.pid")"
  [[ "$PORT" =~ ^[0-9]+$ ]]
}
get() { curl -s -o "$BATS_TEST_TMPDIR/body" -w '%{http_code}' "$@"; }
post() { # <path> <json> [curl args...]
  local p="$1" j="$2"; shift 2
  curl -s -o "$BATS_TEST_TMPDIR/body" -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d "$j" "$@" "http://127.0.0.1:$PORT$p"
}
# act <home> <action> <json> [action-id]: a write as the app makes it; prints the HTTP code
act() {
  curl -s -o "$BATS_TEST_TMPDIR/body" -w '%{http_code}' -X POST -H 'Content-Type: application/json' -H 'X-Chartroom-App: 1' \
    ${4:+-H "X-Chartroom-Action: $4"} -d "$3" "http://127.0.0.1:$PORT/api/v1/homes/$1/$2"
}
# outcome <action-id>: waits for the action to finish; prints done or failed, then its error
outcome() {
  local i st
  for i in $(seq 1 150); do
    st="$(curl -s "http://127.0.0.1:$PORT/api/v1/state" | jq -r --arg id "$1" '.actions[$id] | if . == null then "unknown" else "\(.state)\t\(.error // "")" end')"
    case "$st" in done*|failed*) printf '%s\n' "$st"; return 0 ;; esac
    sleep 0.1
  done
  echo "timeout $st"; return 1
}
state() { # waits for both homes' first snapshot
  local i
  for i in $(seq 1 100); do
    curl -s "http://127.0.0.1:$PORT/api/v1/state" >"$BATS_TEST_TMPDIR/app-state"
    jq -e '[.homes[] | select(.snapshot != null)] | length == 2' "$BATS_TEST_TMPDIR/app-state" >/dev/null 2>&1 && return 0
    sleep 0.2
  done
  cat "$BATS_TEST_TMPDIR/app-state"; return 1
}

@test "serve: without CHARTROOM_APP_USER it refuses to start, unless --no-auth" {
  run cr app serve --daemon --port 0
  [ "$status" -ne 0 ]
  [[ "$output" == *"CHARTROOM_APP_USER"* ]]
  start --no-auth
  [ "$(get "http://127.0.0.1:$PORT/healthz")" = 200 ]
}

@test "auth: only the configured Tailscale login gets in; /healthz needs nobody" {
  printf 'CHARTROOM_APP_USER=owner@example.com\n' >"$CHARTROOM_CONFIG"
  start
  [ "$(get "http://127.0.0.1:$PORT/healthz")" = 200 ]
  [ "$(get "http://127.0.0.1:$PORT/api/v1/state")" = 403 ]
  [ "$(get -H 'Tailscale-User-Login: someone@example.com' "http://127.0.0.1:$PORT/api/v1/state")" = 403 ]
  [ "$(get -H 'Tailscale-User-Login: Owner@Example.com' "http://127.0.0.1:$PORT/")" = 200 ]
  grep -q '<title>Chartroom</title>' "$BATS_TEST_TMPDIR/body"
  [ "$(post /api/v1/homes/acme/tell '{"text":"hi"}' -H 'X-Chartroom-App: 1')" = 403 ]
}

@test "auth: --no-auth serves only requests made straight to 127.0.0.1, never through a proxy" {
  start --no-auth
  [ "$(get "http://127.0.0.1:$PORT/api/v1/state")" = 200 ]
  [ "$(get "http://localhost:$PORT/api/v1/state")" = 200 ]
  [ "$(get -H 'X-Forwarded-For: 100.64.0.9' "http://127.0.0.1:$PORT/api/v1/state")" = 403 ]
  [ "$(get -H 'Tailscale-User-Login: owner@example.com' "http://127.0.0.1:$PORT/api/v1/state")" = 403 ]
  [ "$(get -H 'Host: studio.example.ts.net' "http://127.0.0.1:$PORT/api/v1/state")" = 403 ]
}

@test "state: every home on the machine, a client home left out" {
  mkdir -p "$BATS_TEST_TMPDIR/h/client"
  CHARTROOM_HOME="$BATS_TEST_TMPDIR/h/client" cr init >/dev/null
  printf 'CHARTROOM_BRAIN=studio\n' >>"$BATS_TEST_TMPDIR/h/client/config"
  cr homes add client "$BATS_TEST_TMPDIR/h/client" >/dev/null
  start --no-auth
  state
  [ "$(jq -r '[.homes[].name] | join(" ")' "$BATS_TEST_TMPDIR/app-state")" = "acme globex" ]
  [ "$(jq -r '[.homes[].snapshot.counts.needs] | add' "$BATS_TEST_TMPDIR/app-state")" -eq 13 ]
}

@test "writes: only from the app (its header, JSON, same origin)" {
  start --no-auth
  state
  [ "$(post /api/v1/homes/acme/tell '{"text":"hi"}')" = 403 ]
  [ "$(post /api/v1/homes/acme/tell '{"text":"hi"}' -H 'X-Chartroom-App: 1' -H 'Sec-Fetch-Site: cross-site')" = 403 ]
  [ "$(post /api/v1/homes/acme/tell '{"text":"hi"}' -H 'X-Chartroom-App: 1' -H 'Origin: http://evil.example')" = 403 ]
  [ "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'X-Chartroom-App: 1' -H 'Content-Type: text/plain' -d hi "http://127.0.0.1:$PORT/api/v1/homes/acme/tell")" = 403 ]
  [ "$(cr tell list --all --json | jq '[.[] | select(.text == "hi")] | length')" -eq 0 ]
  [ "$(post /api/v1/homes/acme/tell '{"text":"hi from the app","re":"i-1234"}' -H 'X-Chartroom-App: 1' -H 'X-Chartroom-Action: a-test-0001' -H "Origin: http://127.0.0.1:$PORT")" = 202 ]
  [ "$(outcome a-test-0001)" = "done	" ]
  [ "$(cr tell list --json | jq -r '.[0] | "\(.via) \(.re) \(.text)"')" = "app i-1234 hi from the app" ]
}

@test "writes: an answer runs ask answer in that home; a second answer is refused" {
  start --no-auth
  state
  card="$(jq -r '.homes[] | select(.name == "globex") | .snapshot.needs[] | select(.title | test("Rate limits")) | .card' "$BATS_TEST_TMPDIR/app-state")"
  [ "$(act globex answer "{\"card\":\"$card\",\"answers\":[{\"q\":1,\"choice\":\"Per partner\"}]}" a-test-0002)" = 202 ]
  [ "$(outcome a-test-0002)" = "done	" ]
  [ "$(CHARTROOM_HOME="$BATS_TEST_TMPDIR/h/globex" cr ask show "$card" --json | jq -r '.answer.answers[0].choice')" = "Per partner" ]
  [ "$(act globex answer "{\"card\":\"$card\",\"answers\":[{\"q\":1,\"note\":\"x\"}]}" a-test-0003)" = 202 ]
  [[ "$(outcome a-test-0003)" == "failed	"*"already answered"* ]]
  # a card id that is not one is refused before anything runs
  [ "$(post /api/v1/homes/globex/answer '{"card":"../../etc"}' -H 'X-Chartroom-App: 1')" = 400 ]
}

@test "writes: snooze, accept and mark done go through their verbs" {
  start --no-auth
  state
  ref="$(jq -r '.homes[0].snapshot.needs[] | select(.title | test("Gift cards")) | .ref' "$BATS_TEST_TMPDIR/app-state")"
  [ "$(act acme snooze "{\"ref\":\"$ref\",\"for\":\"1h\"}" a-test-0004)" = 202 ]
  [ "$(outcome a-test-0004)" = "done	" ]
  [ "$(cr snooze list --json | jq -r --arg r "$ref" '.[$r] != null')" = true ]
  task="$(jq -r '.homes[0].snapshot.needs[] | select(.kind == "review") | .task' "$BATS_TEST_TMPDIR/app-state")"
  [ "$(act acme accept "{\"task\":\"$task\"}" a-test-0005)" = 202 ]
  [ "$(outcome a-test-0005)" = "done	" ]
  events "$task" | grep -q ' note: accepted'
  inbox="$(jq -r '[.homes[0].snapshot.needs[] | select(.kind == "inbox") | .ref] | first' "$BATS_TEST_TMPDIR/app-state")"
  cr artifact add "$inbox" --kind message --title "Launch note" - <<<"hello team" >/dev/null
  [ "$(act acme "done" "{\"ref\":\"$inbox/launch-note\"}" a-test-0006a)" = 202 ]
  [ "$(outcome a-test-0006a)" = "done	" ]
  [ "$(cr artifact list --json | jq -r --arg r "$inbox/launch-note" 'any(.[]; .ref == $r)')" = false ]
  grep -q "$inbox" "$CHARTROOM_HOME/inbox.md"
  [ "$(act acme "done" "{\"ref\":\"$inbox\"}" a-test-0006)" = 202 ]
  [ "$(outcome a-test-0006)" = "done	" ]
  run grep -q "$inbox" "$CHARTROOM_HOME/inbox.md"
  [ "$status" -ne 0 ]
  [ "$(post /api/v1/homes/acme/close '{"task":"--discard"}' -H 'X-Chartroom-App: 1')" = 400 ]
}

@test "writes: Keep and Drop on an item gone cold go through snooze and done; Drop tells the XO, and on a task only tells it" {
  # an inbox item asked 20 days ago, with its draft, and one asked 21 days ago (invented)
  local d20 d21
  d20="$(jq -rn 'now - 20 * 86400 | todate | .[0:10]')"; d21="$(jq -rn 'now - 21 * 86400 | todate | .[0:10]')"
  perl -0pi -e "s/(## Waiting on the commander\n)/\$1- [i-0d20] $d20 — [shop] Renew the shop's domain before it lapses\n- [i-0d21] $d21 — [shop] Pick a photo for the about page\n/" "$CHARTROOM_HOME/inbox.md"
  cr artifact add i-0d20 --kind message --title "Note to the registrar" - <<<"please renew" >/dev/null
  start --no-auth
  state
  [ "$(jq -c '[.homes[] | select(.name == "acme") | .snapshot.needs[] | select(.ref == "i-0d20" or .ref == "i-0d21")
       | [.ref, (.cold_at <= (now | todate))]] | sort' "$BATS_TEST_TMPDIR/app-state")" = '[["i-0d20",true],["i-0d21",true]]' ]
  [ "$(jq -r '.homes[] | select(.name == "acme") | .snapshot.counts.cold' "$BATS_TEST_TMPDIR/app-state")" = 2 ]

  # Keep: snooze's keep; its age starts again, so it is no longer cold
  [ "$(act acme snooze '{"ref":"i-0d21","keep":true}' a-test-cold1)" = 202 ]
  [ "$(outcome a-test-cold1)" = "done	" ]
  [ "$(cr app snapshot --json | jq -c '.needs[] | select(.ref == "i-0d21") | [(.kept_at != null), (.cold_at > (now | todate)), .snoozed_until]')" = '[true,true,null]' ]
  # Drop: done's drop; the item and its draft are ticked off, and the XO is told it was dropped
  [ "$(act acme "done" '{"item":"i-0d20","drop":true}' a-test-cold2)" = 202 ]
  [ "$(outcome a-test-cold2)" = "done	" ]
  run grep -q 'i-0d20' "$CHARTROOM_HOME/inbox.md"
  [ "$status" -ne 0 ]
  [ "$(cr artifact list --json | jq -r 'any(.[]; .owner == "i-0d20")')" = false ]
  [ "$(cr tell list --json | jq -c '[.[] | select(.re == "i-0d20") | [.via, (.text | startswith("The commander dropped inbox item i-0d20 from the desk"))]]')" = '[["app",true]]' ]
  [ "$(cr app snapshot --json | jq -r '[.needs[] | select(.ref == "i-0d20")] | length')" = 0 ]

  # Drop on a task (finished work to review): the XO is told to close or park it, nothing is closed,
  # and the snapshot shows it sent until the XO acts
  local task ref
  task="$(jq -r '[.homes[] | select(.name == "acme") | .snapshot.needs[] | select(.kind == "review") | .task] | first' "$BATS_TEST_TMPDIR/app-state")"
  ref="$(jq -r --arg t "$task" '[.homes[] | select(.name == "acme") | .snapshot.needs[] | select(.task == $t) | .ref] | first' "$BATS_TEST_TMPDIR/app-state")"
  [ "$(act acme "done" "{\"item\":\"$ref\",\"drop\":true}" a-test-cold3)" = 202 ]
  [ "$(outcome a-test-cold3)" = "done	" ]
  [ "$(cr status --json | jq -r --arg t "$task" '.[] | select(.id == $t) | .state')" = review ]
  [ "$(cr tell list --json | jq -c --arg t "$task" '[.[] | select(.re == $t) | [.via, (.text | startswith("The commander dropped task "))]]')" = '[["app",true]]' ]
  [ "$(cr app snapshot --json | jq -c --arg r "$ref" '.needs[] | select(.ref == $r) | [.sent.dropped, .sent.via]')" = '[true,"app"]' ]
  # a second Drop (a stale page) is refused by the verb: nobody more is told
  [ "$(act acme "done" "{\"item\":\"$ref\",\"drop\":true}" a-test-cold4)" = 202 ]
  [[ "$(outcome a-test-cold4)" == "failed	"*"dropped already"* ]]

  # what they cannot take is refused before any verb runs
  [ "$(act acme snooze '{"ref":"i-0d21","keep":"yes"}')" = 400 ]
  [ "$(act acme snooze '{"ref":"i-0d21","keep":true,"for":"1h"}')" = 400 ]
  [ "$(act acme "done" '{"ref":"i-0d21","drop":false}')" = 400 ]
  [ "$(act acme "done" '{"item":"not a ref","drop":true}')" = 400 ]
  # Drop's ref comes as "item": a server older than Drop reads only "ref", so it answers this 400
  # (the page shows the error) and never ticks the item off as a plain done
  [ "$(act acme "done" '{"item":"i-0d21"}')" = 400 ]
  grep -q 'i-0d21' "$CHARTROOM_HOME/inbox.md"
  [ "$(cr tell list --json | jq -r '[.[] | select(.text | startswith("The commander dropped"))] | length')" = 2 ]
}

@test "files: the app's own files and a task's records; nothing outside them" {
  start --no-auth
  state
  [ "$(get "http://127.0.0.1:$PORT/app/src/model.js")" = 200 ]
  [ "$(get "http://127.0.0.1:$PORT/app/shared/eventfmt.js")" = 200 ]
  [ "$(get --path-as-is "http://127.0.0.1:$PORT/app/../lib/app/server.py")" = 404 ]
  [ "$(get "http://127.0.0.1:$PORT/app/%2e%2e/lib/app/server.py")" = 404 ]
  [ "$(get "http://127.0.0.1:$PORT/shared/server.py")" = 404 ]
  task="$(jq -r '.homes[0].snapshot.tasks[0].id' "$BATS_TEST_TMPDIR/app-state")"
  [ "$(get "http://127.0.0.1:$PORT/api/v1/homes/acme/tasks/$task/files/brief.md")" = 200 ]
  [ "$(get "http://127.0.0.1:$PORT/api/v1/homes/acme/tasks/$task/files/meta.json")" = 404 ]
  # its events, from its events.log or (a store task's) from the store
  [ "$(get "http://127.0.0.1:$PORT/api/v1/homes/acme/tasks/$task/files/events.log")" = 200 ]
  grep -q ' note: created' "$BATS_TEST_TMPDIR/body"
  plain="$(jq -r '.homes[0].snapshot.tasks[] | select(.title | test("Pick a cache")) | .id' "$BATS_TEST_TMPDIR/app-state")"
  [ "$(get "http://127.0.0.1:$PORT/api/v1/homes/acme/tasks/$plain/files/report.md")" = 204 ]
  [ "$(get "http://127.0.0.1:$PORT/api/v1/homes/acme/tasks/..%2F..%2Fx/files/brief.md")" = 404 ]
}

@test "page: the page and the state carry one hash of the app's files; a changed file changes the state's" {
  # a copy of the app under a root of its own, so a file of it can change
  mkdir -p "$BATS_TEST_TMPDIR/root/lib"
  cp -R "$REPO_ROOT/app" "$BATS_TEST_TMPDIR/root/app"
  run "$PY" - "$REPO_ROOT/lib/app/server.py" "$BATS_TEST_TMPDIR/root" <<'PYEOF'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("server", sys.argv[1]); s = importlib.util.module_from_spec(spec); spec.loader.exec_module(s)
app = os.path.join(sys.argv[2], "app")
p = s.Page(app)
a = p.rev(); f = os.path.join(app, "src", "model.js")
assert len(a) == 12 and p.rev() == a
os.utime(f, (1, 1)); assert p.rev() == a, "a new time alone is the same page"
open(f, "a").write("// newer\n"); b = p.rev(); assert b != a
open(os.path.join(app, "src", "new.js"), "w").write("//\n"); assert p.rev() not in (a, b)
PYEOF
  echo "$output"; [ "$status" -eq 0 ]
  start --no-auth
  state
  rev="$(jq -r .page "$BATS_TEST_TMPDIR/app-state")"
  [[ "$rev" =~ ^[0-9a-f]{12}$ ]]
  [ "$(get "http://127.0.0.1:$PORT/")" = 200 ]
  grep -q "<body data-page=\"$rev\" data-screen=\"needs\">" "$BATS_TEST_TMPDIR/body"
  get "http://127.0.0.1:$PORT/index.html" >/dev/null
  grep -q "data-page=\"$rev\"" "$BATS_TEST_TMPDIR/body"
}

@test "stream: a write in a home reaches the stream as a new version" {
  start --no-auth
  state
  v0="$(jq -r .version "$BATS_TEST_TMPDIR/app-state")"
  ( curl -s -N --max-time 8 "http://127.0.0.1:$PORT/api/v1/stream" >"$BATS_TEST_TMPDIR/sse" 3>&- & )
  sleep 0.5
  cr tell "a new note" >/dev/null
  for _ in $(seq 1 40); do
    v="$(grep '^data: ' "$BATS_TEST_TMPDIR/sse" | tail -1 | sed 's/^data: //')"
    [[ -n "$v" && "$v" -gt "$v0" ]] && break
    sleep 0.2
  done
  [[ -n "$v" && "$v" -gt "$v0" ]]
}

@test "sweep: the app server is not a daemon for sweep to reap, wherever it was started" {
  # started from a task's worktree: sweep reaps what still runs there once the task closes
  task="$(cr status --json | jq -r '.[] | select(.title | test("stock badge")) | .id')"
  wt="$(cr worktree "$task" | tail -1)"
  cd "$wt"
  start --no-auth
  pid="$(awk '{print $1}' "$BATS_TEST_TMPDIR/app.pid")"
  cd "$BATS_TEST_TMPDIR"
  cr close "$task" >/dev/null
  run cr sweep --json
  [ "$status" -eq 0 ]
  [ "$(jq --argjson p "$pid" '[.items[] | select((.pids // [.pid]) | index($p))] | length' <<<"$output")" -eq 0 ]
}

# The automatic sweep (Sweeper in lib/app/server.py). A review task idle since 2025 with a clean
# worktree, which sweep --apply releases, in the home CHARTROOM_HOME names; prints the worktree.
stale_worktree() {
  local id wt old="2025-01-01T00:00:00Z"
  id="$(sed -n 's/^id=//p' <<<"$(cr new --project "$PROJECT" --title "old work" --backend command --command true)")"
  cr worktree "$id" >/dev/null
  wt="$(jq -r .worktree "$CHARTROOM_HOME/tasks/$id/meta.json")"
  set_meta "$id" ".dispatched=\"$old\" | .updated=\"$old\" | .created=\"$old\""
  printf '%s done: waiting in review\n' "$old" >"$CHARTROOM_HOME/tasks/$id/events.log"
  printf '%s' "$wt"
}

@test "auto sweep: every home on its timer, one home at a time, never a client home; a line in the log only where something was freed" {
  export CHARTROOM_SWEEP_ONLY_UNDER="$BATS_TEST_TMPDIR"
  mkdir -p "$BATS_TEST_TMPDIR/h/client" "$BATS_TEST_TMPDIR/sw"
  CHARTROOM_HOME="$BATS_TEST_TMPDIR/h/client" cr init >/dev/null
  printf 'CHARTROOM_BRAIN=studio\n' >>"$BATS_TEST_TMPDIR/h/client/config"
  cr homes add client "$BATS_TEST_TMPDIR/h/client" >/dev/null
  wt="$(stale_worktree)"
  # chartroom, but each sweep takes over a second (longer than the timer) and says when it began and ended
  calls="$BATS_TEST_TMPDIR/sw/calls"; : >"$calls"
  printf '#!/usr/bin/env bash\nif [[ "${1:-}" == sweep ]]; then\n  echo "begin ${CHARTROOM_HOME##*/} $*" >>"%s"; sleep 1.2\n  "%s" "$@"; rc=$?\n  echo "end ${CHARTROOM_HOME##*/}" >>"%s"; exit $rc\nfi\nexec "%s" "$@"\n' \
    "$calls" "$CHARTROOM" "$calls" "$CHARTROOM" >"$BATS_TEST_TMPDIR/sw/chartroom"
  chmod +x "$BATS_TEST_TMPDIR/sw/chartroom"
  ( python3 "$REPO_ROOT/lib/app/server.py" --port 0 --pidfile "$BATS_TEST_TMPDIR/sw/app.pid" --bin "$BATS_TEST_TMPDIR/sw/chartroom" \
      --root "$REPO_ROOT" --no-auth --sweep-interval 1 >"$BATS_TEST_TMPDIR/sw/log" 2>&1 3>&- & echo $! >"$BATS_TEST_TMPDIR/sw/kept.pid" )
  # the timer's start is kept, and the first pass comes an interval later, not at once
  for i in $(seq 1 50); do [[ -f "$BATS_TEST_TMPDIR/sw/auto-sweep" ]] && break; sleep 0.1; done
  [[ "$(sed -n 1p "$BATS_TEST_TMPDIR/sw/auto-sweep")" =~ ^[0-9]+$ ]]
  [ ! -s "$calls" ]
  # two whole passes
  for i in $(seq 1 150); do [ "$(grep -c '^end ' "$calls")" -ge 4 ] && break; sleep 0.2; done
  cat "$calls"
  [ "$(grep -c '^end ' "$calls")" -ge 4 ]
  # a plain sweep --apply, in the homes the app shows only, in their order
  [ "$(grep '^begin ' "$calls" | sort -u | tr '\n' '|')" = "begin acme sweep --apply|begin globex sweep --apply|" ]
  [ "$(sed -n '1,4p' "$calls" | awk '{print $1, $2}' | tr '\n' '|')" = "begin acme|end acme|begin globex|end globex|" ]
  # never two at once, though each takes longer than the timer: every begin is followed by its own end
  awk '$1 == "begin" { if (open != "") exit 1; open = $2 } $1 == "end" { if (open != $2) exit 1; open = "" }' "$calls"
  # what it freed, by the sweep's own rules
  [ ! -d "$wt" ]
  grep -q 'released worktree: ' "$CHARTROOM_HOME/sweep.log"
  [ ! -e "$BATS_TEST_TMPDIR/h/client/sweep.log" ]
  # the server's log: one line for the home where something was freed, none for the rest
  cat "$BATS_TEST_TMPDIR/sw/log"
  [ "$(grep -c '^auto-sweep ' "$BATS_TEST_TMPDIR/sw/log")" -eq 1 ]
  grep -q '^auto-sweep acme: freed 1 stale worktree(s) released; needs a human: ' "$BATS_TEST_TMPDIR/sw/log"
  for i in $(seq 1 50); do grep -q 'home(s)' "$BATS_TEST_TMPDIR/sw/auto-sweep" && break; sleep 0.1; done
  [[ "$(sed -n 2p "$BATS_TEST_TMPDIR/sw/auto-sweep")" =~ ^[0-9T:Z-]+:\ 2\ home\(s\),\ [01]\ with\ something\ freed,\ 0\ failed$ ]]
  # the server answered throughout
  port="$(awk '{print $2}' "$BATS_TEST_TMPDIR/sw/app.pid")"
  [ "$(get "http://127.0.0.1:$port/healthz")" = 200 ]
}

@test "auto sweep: CHARTROOM_AUTO_SWEEP_HOURS sets the timer, 0 turns it off, a restart keeps it; a failed sweep is said; doctor shows it" {
  export CHARTROOM_SWEEP_ONLY_UNDER="$BATS_TEST_TMPDIR"
  # off: nothing is swept and no timer is kept
  wt="$(stale_worktree)"
  CHARTROOM_AUTO_SWEEP_HOURS=0 CHARTROOM_AUTO_SWEEP_SECONDS='' start --no-auth
  state
  sleep 2
  [ -d "$wt" ]
  [ ! -e "$CHARTROOM_HOME/sweep.log" ] && [ ! -e "$BATS_TEST_TMPDIR/auto-sweep" ]
  run env CHARTROOM_AUTO_SWEEP_HOURS=0 "$CHARTROOM" doctor
  [[ "$output" == *"sweep:    automatic sweep off (CHARTROOM_AUTO_SWEEP_HOURS=0)"* ]]
  cr app stop >/dev/null
  # the default: every 6 hours, the first pass an interval after the first start
  start --no-auth
  for i in $(seq 1 50); do [[ -f "$BATS_TEST_TMPDIR/auto-sweep" ]] && break; sleep 0.1; done
  began="$(sed -n 1p "$BATS_TEST_TMPDIR/auto-sweep")"
  run cr app doctor
  [[ "$output" == *"sweep: automatic every 6h by the app server (CHARTROOM_AUTO_SWEEP_HOURS; 0 turns it off); first pass due "* ]]
  [ -d "$wt" ]
  cr app stop >/dev/null
  run cr doctor
  [[ "$output" == *"sweep:    automatic every 6h (CHARTROOM_AUTO_SWEEP_HOURS), but the app server runs it and it is not running"* ]]
  # a restart keeps the timer: a pass that was due while the server was down runs now, once
  printf '%s\n\n' "$((began - 6 * 3600))" >"$BATS_TEST_TMPDIR/auto-sweep"
  # (globex's sweep fails: its own config has a setting sweep refuses)
  printf 'CHARTROOM_SWEEP_SETTLE_MINUTES=soon\n' >>"$BATS_TEST_TMPDIR/h/globex/config"
  start --no-auth
  for i in $(seq 1 150); do grep -q 'home(s)' "$BATS_TEST_TMPDIR/auto-sweep" && break; sleep 0.2; done
  cat "$BATS_TEST_TMPDIR/app.log" "$BATS_TEST_TMPDIR/auto-sweep"
  [ ! -d "$wt" ]
  [ "$(sed -n 1p "$BATS_TEST_TMPDIR/auto-sweep")" -ge "$began" ]
  [[ "$(sed -n 2p "$BATS_TEST_TMPDIR/auto-sweep")" == *": 2 home(s), 1 with something freed, 1 failed" ]]
  grep -q '^auto-sweep acme: freed 1 stale worktree(s) released' "$BATS_TEST_TMPDIR/app.log"
  grep -q '^auto-sweep globex: failed (exit 1): ' "$BATS_TEST_TMPDIR/app.log"
  [ "$(grep -c 'released worktree: ' "$CHARTROOM_HOME/sweep.log")" -eq 1 ]
  run cr doctor
  [[ "$output" == *"sweep:    automatic every 6h by the app server (CHARTROOM_AUTO_SWEEP_HOURS; 0 turns it off); last pass "*": 2 home(s), 1 with something freed, 1 failed"* ]]
  # a value that is no number: the app still starts, with the sweep off, and says so
  cr app stop >/dev/null
  CHARTROOM_AUTO_SWEEP_HOURS=often run cr app serve --daemon --port 0 --no-auth
  [ "$status" -eq 0 ]
  [[ "$output" == *"CHARTROOM_AUTO_SWEEP_HOURS is not a whole number of hours: the automatic sweep is off"* ]]
}

@test "open: this machine's browser gets 127.0.0.1 only from a --no-auth server; otherwise Serve's URL" {
  printf 'CHARTROOM_APP_USER=owner@example.com\n' >"$CHARTROOM_CONFIG"
  start
  run cr app open
  [ "$status" -ne 0 ]
  [[ "$output" == *"not pointed at it yet"* ]]
  # a fake Serve pointed at the app
  printf '#!/bin/sh\nprintf "https://brain.example.ts.net (tailnet only)\\n|-- / proxy http://127.0.0.1:%%s\\n" "%s"\n' "$PORT" >"$BIN/fake-ts"
  chmod +x "$BIN/fake-ts"
  CHARTROOM_TAILSCALE="$BIN/fake-ts" run cr app open
  [ "$status" -eq 0 ]
  [ "$output" = "app open: https://brain.example.ts.net" ]
  CHARTROOM_TAILSCALE="$BIN/fake-ts" run cr app doctor
  [[ "$output" == *"tailscale serve: on: https://brain.example.ts.net"* ]]
  cr app stop >/dev/null
  run cr app open --no-auth --port 0
  [ "$status" -eq 0 ]
  [[ "${lines[${#lines[@]}-1]}" == "app open: http://127.0.0.1:"* ]]
}

@test "actions: accepted at once and run in the background; the same id never runs twice, even after a restart" {
  start --no-auth
  state
  # accepted before the verb has run: the answer is 202 and the action is queued or running
  [ "$(act acme tell '{"text":"one"}' a-dedupe-0001)" = 202 ]
  [[ "$(jq -r .state "$BATS_TEST_TMPDIR/body")" =~ ^(queued|running|done)$ ]]
  [ "$(outcome a-dedupe-0001)" = "done	" ]
  # a retry of the same action (the page lost the answer, say) is the same action
  [ "$(act acme tell '{"text":"one"}' a-dedupe-0001)" = 202 ]
  [ "$(jq -r .state "$BATS_TEST_TMPDIR/body")" = "done" ]
  [ "$(cr tell list --json | jq '[.[] | select(.text == "one")] | length')" -eq 1 ]
  # the journal keeps it across a restart
  cr app stop >/dev/null
  start --no-auth
  state
  [ "$(act acme tell '{"text":"one"}' a-dedupe-0001)" = 202 ]
  [ "$(jq -r .state "$BATS_TEST_TMPDIR/body")" = "done" ]
  [ "$(cr tell list --json | jq '[.[] | select(.text == "one")] | length')" -eq 1 ]
  # a failure is reported, not hidden
  [ "$(act acme close '{"task":"no-such-task-0000"}' a-fail-0001)" = 202 ]
  [[ "$(outcome a-fail-0001)" == "failed	"*"no-such-task-0000"* ]]
}

@test "actions: one accepted but never run (the server stopped first) runs when the server starts again" {
  start --no-auth
  state
  cr app stop >/dev/null
  printf '%s\n' '{"id":"a-replay-0001","home":"acme","action":"tell","argv":["tell","--via","app","-"],"stdin":"left in the journal","cleanup":null,"state":"queued","error":null,"at":"2026-01-01T00:00:00Z","done_at":null}' >>"$BATS_TEST_TMPDIR/app-actions.ndjson"
  start --no-auth
  state
  [ "$(outcome a-replay-0001)" = "done	" ]
  [ "$(cr tell list --json | jq '[.[] | select(.text == "left in the journal")] | length')" -eq 1 ]
}

@test "bulk close: one entry per item; a task with work it cannot keep refuses on its own and says why" {
  ok_task="$(cr status --json | jq -r '.[] | select(.title | test("stock badge")) | .id')"
  dirty="$(cr status --json | jq -r '.[] | select(.title | test("Gift cards")) | .id')"
  wt="$(cr worktree "$dirty" | tail -1)"
  echo "unsaved work" >"$wt/notes.txt"
  start --no-auth
  state
  [ "$(act acme close "{\"task\":\"$ok_task\"}" a-bulk-0001)" = 202 ]
  [ "$(act acme close "{\"task\":\"$dirty\"}" a-bulk-0002)" = 202 ]
  [ "$(outcome a-bulk-0001)" = "done	" ]
  out="$(outcome a-bulk-0002)"
  [[ "$out" == "failed	refusing to close $dirty: uncommitted work in "* ]]
  [ -f "$wt/notes.txt" ]
  [ -z "$(meta_of "$dirty" closed)" ]
}

@test "delivery: the state says when the XOs' own chartroom cannot read what the app sends" {
  # an older chartroom: no tell, so no XO would ever wake on an answer from the app
  printf '#!/bin/sh\necho "usage: chartroom new ... chartroom relay ..."\n' >"$BIN/old-chartroom"
  chmod +x "$BIN/old-chartroom"
  CHARTROOM_XO_BIN="$BIN/old-chartroom" start --no-auth
  state
  [ "$(jq -r '.xo.reads_app' "$BATS_TEST_TMPDIR/app-state")" = false ]
  cr app stop >/dev/null
  CHARTROOM_XO_BIN="$CHARTROOM" start --no-auth
  state
  [ "$(jq -r '.xo.reads_app' "$BATS_TEST_TMPDIR/app-state")" = true ]
}

@test "remove and restore: an item leaves every view and comes back, one queued action each; a bad ref is refused" {
  task="$(cr status --json | jq -r '.[] | select(.title | test("stock badge")) | .id')"
  item="$(cr inbox list --json | jq -r '.waiting[0].short_id')"
  start --no-auth
  state
  [ "$(act acme remove "{\"ref\":\"$task\",\"why\":\"not needed\"}" a-rm-0001)" = 202 ]
  [ "$(act acme remove "{\"ref\":\"$item\"}" a-rm-0002)" = 202 ]
  [ "$(outcome a-rm-0001)" = "done	" ]; [ "$(outcome a-rm-0002)" = "done	" ]
  [ "$(cr status --json | jq --arg t "$task" 'map(select(.id == $t)) | length')" = 0 ]
  [ "$(cr inbox list --json | jq --arg i "$item" '[.waiting[] | select(.short_id == $i)] | length')" = 0 ]
  [ "$(cr removed --json | jq -r --arg t "$task" '.[] | select(.ref == $t) | .why')" = "not needed" ]
  [ "$(act acme restore "{\"ref\":\"$task\"}" a-rm-0003)" = 202 ]
  [ "$(outcome a-rm-0003)" = "done	" ]
  [ "$(cr status --json | jq --arg t "$task" 'map(select(.id == $t)) | length')" = 1 ]
  [ "$(post /api/v1/homes/acme/remove '{"ref":"../x"}' -H 'X-Chartroom-App: 1')" = 400 ]
}

@test "a write refused before its body is read ends its connection: a reused one never reads that body as a request" {
  printf 'CHARTROOM_APP_USER=owner@example.com\n' >"$CHARTROOM_CONFIG"
  start
  # as Tailscale Serve does: one kept-alive connection, a refused POST with a body, then a GET
  run python3 - "$PORT" <<'PY'
import http.client, sys
c = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=10)
c.request("POST", "/api/v1/homes/acme/tell", body=b'{"text":"x"}', headers={"Content-Type": "application/json"})
r = c.getresponse(); r.read()
print("first", r.status, r.getheader("Connection"))
try:
    c.request("GET", "/healthz"); r2 = c.getresponse(); print("second", r2.status, r2.read().decode().strip())
except (http.client.HTTPException, OSError):
    c = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=10)
    c.request("GET", "/healthz"); r2 = c.getresponse(); print("second (new connection)", r2.status, r2.read().decode().strip())
PY
  echo "$output"
  [[ "$output" == *"first 403 close"* ]]
  [[ "$output" == *"200 ok"* ]]
  [[ "$output" != *"501"* ]]
}

@test "stop: another config's stop leaves the LaunchAgent running; its own boots it out" {
  # a launchctl that runs the service as launchd would: its plist's command, up until it is booted out
  cat >"$BIN/launchctl" <<'FAKE'
#!/usr/bin/env bash
case "$1" in
  print) [[ -f "$LC_DIR/loaded" ]] ;;
  bootstrap) : >"$LC_DIR/loaded"; CHARTROOM_CONFIG="$LC_DIR/config" nohup "$CHARTROOM" app serve >"$LC_DIR/app.log" 2>&1 </dev/null 3>&- & ;;
  bootout) echo "$*" >>"$LC_DIR/bootouts"; rm -f "$LC_DIR/loaded"; kill "$(awk '{print $1}' "$LC_DIR/app.pid")" ;;
esac
FAKE
  chmod +x "$BIN/launchctl"
  mkdir -p "$BATS_TEST_TMPDIR/a&b" "$BATS_TEST_TMPDIR/other"
  ln -s "$BATS_TEST_TMPDIR/a&b" "$BATS_TEST_TMPDIR/same"
  export LC_DIR="$BATS_TEST_TMPDIR/a&b" CHARTROOM_LAUNCHCTL="$BIN/launchctl"
  export CHARTROOM_APP_USER=me@example.com CHARTROOM_APP_PORT=0
  run env CHARTROOM_CONFIG="$LC_DIR/config" "$CHARTROOM" app service on 3>&-
  echo "$output"; [ "$status" -eq 0 ]
  local svc other; svc="$(awk '{print $1}' "$LC_DIR/app.pid")"
  run env CHARTROOM_CONFIG="$BATS_TEST_TMPDIR/other/config" "$CHARTROOM" app serve --daemon --port 0 --no-auth 3>&-
  echo "$output"; [ "$status" -eq 0 ]
  other="$(awk '{print $1}' "$BATS_TEST_TMPDIR/other/app.pid")"
  echo "$svc" >"$BATS_TEST_TMPDIR/a&b/kept.pid"; echo "$other" >"$BATS_TEST_TMPDIR/other/kept.pid" # for teardown: a stop drops app.pid

  # the other config's stop: its own server goes, the service stays
  run env CHARTROOM_CONFIG="$BATS_TEST_TMPDIR/other/config" "$CHARTROOM" app stop
  echo "$output"; [ "$status" -eq 0 ]
  [[ "$output" == "app stopped (pid $other,"* ]]
  [ ! -f "$LC_DIR/bootouts" ]
  kill -0 "$svc"
  run kill -0 "$other"; [ "$status" -ne 0 ]
  # and again with nothing of its own running, as a script's stray stop is
  run env CHARTROOM_CONFIG="$BATS_TEST_TMPDIR/other/config" "$CHARTROOM" app stop
  [ "$output" = "app not running" ]
  [ ! -f "$LC_DIR/bootouts" ]
  kill -0 "$svc"

  # its own config's stop, the directory spelled another way, boots it out
  run env CHARTROOM_CONFIG="$BATS_TEST_TMPDIR/same/config" "$CHARTROOM" app stop
  echo "$output"; [ "$status" -eq 0 ]
  [[ "$output" == "app stopped (its LaunchAgent"* ]]
  [ "$(cat "$LC_DIR/bootouts")" = "bootout gui/$(id -u)/dev.chartroom.app" ]
  run kill -0 "$svc"; [ "$status" -ne 0 ]
}
