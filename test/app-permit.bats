#!/usr/bin/env bats
# The permission card in Needs me (the permission broker's cards, lib/permit.sh): built from the
# broker's rows by lib/app/snapshot.jq, and answered through the app with
# `chartroom permit answer <p-id> once|always|deny --by app`. The snapshot rules are tested on their
# own; the end-to-end tests need the broker (`chartroom permit`) and skip without it.

load test_helper
load app_fixture

setup() {
  common_setup
  export CHARTROOM="$REPO_ROOT/bin/chartroom" CHARTROOM_TAILSCALE=none
}

teardown() { cr app stop >/dev/null 2>&1 || true; }

has_broker() { cr help 2>/dev/null | grep -q 'chartroom permit'; }

# Answers go through the app server, as the commander's do. (A `permit answer` run straight from a
# worker's session, as this suite may be, is refused by the broker itself.)
serve() {
  run cr app serve --daemon --port 0 --no-auth
  [ "$status" -eq 0 ]
  PORT="$(awk '{print $2}' "$BATS_TEST_TMPDIR/app.pid")"
  for _ in $(seq 1 100); do curl -s "http://127.0.0.1:$PORT/api/v1/state" | jq -e '[.homes[] | select(.snapshot)] | length == 2' >/dev/null && break; sleep 0.2; done
}
post() { curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -H 'X-Chartroom-App: 1' -H "X-Chartroom-Action: $1" -d "$2" "http://127.0.0.1:$PORT/api/v1/homes/acme/permit"; }
outcome() { curl -s "http://127.0.0.1:$PORT/api/v1/state" | jq -r --arg a "$1" '.actions[$a] | "\(.state)\t\(.error // "")"'; }
settle() { for _ in $(seq 1 100); do [[ "$(outcome "$1")" == done* || "$(outcome "$1")" == failed* ]] && break; sleep 0.1; done; }

# A card as the broker writes it (permit_card in lib/permit.sh), in <home>/permits/<task>/<p-id>.json
write_card() { # <home> <task> <p-id> <blocking true|false> <expires in s>
  local now; now="$(date +%s)"
  mkdir -p "$1/permits/$2"
  jq -n --arg id "$3" --arg task "$2" --argjson b "$4" --argjson now "$now" --argjson exp "$5" \
    '{id: $id, task: $task, created: ($now | todate), created_epoch: $now, expires_epoch: ($now + $exp), event: "PreToolUse",
      blocking: $b, tool: "Bash", input: {command: "git push origin feature/gift-cards", description: "Push the gift-card branch"},
      sig: ("sig-" + $id), desc: "Bash \"git push origin feature/gift-cards\"", cwd: "/work/shop", why: "Push the gift-card branch",
      rule: "commander:outward", reason: "git-push", pattern: "git push:*", reason_denied: (if $b then null else "[Unsanctioned Communication]" end),
      session_id: null, transcript: null, transcript_off: 0}' >"$1/permits/$2/$3.json"
}

@test "snapshot: a card first, with the call, why and the always pattern; it replaces the task's bare decision; retry, missed and a closed task's" {
  now="$(date +%s)"
  s="$(jq -n --argjson now "$now" '
    def card($id; $task; $b; $exp; $state): {id: $id, task: $task, created: "2026-01-01T00:00:00Z", created_epoch: $now, expires_epoch: ($now + $exp),
      blocking: $b, tool: "Bash", input: {command: "git push origin main"}, desc: "Bash \"git push origin main\"", cwd: "/w", why: "Push it",
      rule: "commander:outward", reason: "git-push", pattern: "git push:*", reason_denied: null, state: $state, answer: null, late: null};
    {home: "/h/acme", home_name: "acme", machine: "m", version: "x", now: $now, hold: 120,
     inbox: {}, artifacts: [], cards: [], answers: {}, tells: [],
     snoozes: {}, focus: null, requests: [], initiatives: [],
     rows: [{id: "t-push", short_id: "abcd", title: "Ship gift cards", project: "shop", state: "decision", live: "working", prs: [],
             ask: {id: "ev-t-push-0", kind: "decision", line: "2025-12-31T00:00:00Z decision: an older question"}},
            {id: "t-other", short_id: "efgh", title: "Sitemap", project: "shop", state: "working", live: "working", prs: []},
            {id: "t-gone", short_id: "ijkl", title: "Old", project: "shop", state: "closed", live: null, prs: []}],
     permits: [card("p-aaaa"; "t-push"; true; 600; "open"), card("p-bbbb"; "t-other"; false; 0; "open"),
               card("p-cccc"; "t-other"; true; -60; "expired"), card("p-dddd"; "t-gone"; true; 600; "open"),
               card("p-eeee"; "t-push"; true; 120; "open")]}' | jq -c -f "$REPO_ROOT/lib/app/snapshot.jq")"
  # inside the hold: off the desk. On the desk: the card whose clock is inside the hold, and the
  # expired one (still listed for the hour). Live blocking first.
  [ "$(jq -r '[.needs[] | .permit // .id] | join(" ")' <<<"$s")" = "p-eeee p-cccc" ]
  [ "$(jq -r '[.holding[] | .id] | sort | join(" ")' <<<"$s")" = "p-aaaa p-bbbb" ]
  [ "$(jq -r '.needs[] | select(.permit == "p-eeee") | "\(.kind) \(.group) \(.task) \(.title) \(.command) | \(.cwd) | \(.why) | \(.reason) (\(.rule)) | \(.pattern) | \(.ref)"' <<<"$s")" = \
    "permission decide t-push Ship gift cards git push origin main | /w | Push it | git-push (commander:outward) | git push:* | null" ]
  [ "$(jq -r '.needs[] | select(.permit == "p-eeee") | .created_epoch' <<<"$s")" = "$now" ]
  [ "$(jq -r '.holding[] | select(.permit == "p-aaaa") | .created_epoch' <<<"$s")" = "$now" ]
  [ "$(jq -r '.needs[] | select(.permit == "p-cccc") | "\(.blocking):\(.missed)"' <<<"$s")" = "true:true" ]
  [ "$(jq -r '.holding[] | select(.permit == "p-bbbb") | "\(.blocking):\(.missed)"' <<<"$s")" = "false:false" ]
  # p-eeee is on the desk, so it replaces t-push's decision. A closed task has no item.
  [ "$(jq -r '[.needs[] | select(.type == "task")] | length' <<<"$s")" -eq 0 ]
  [ "$(jq -r '.counts.needs' <<<"$s")" -eq 2 ]
  # a second-mate record is no hand-over, so a fresh card stays off the desk
  se="$(jq -n --argjson now "$now" '
    {home: "/h/acme", home_name: "acme", machine: "m", version: "x", now: $now, hold: 120,
     inbox: {}, artifacts: [], cards: [], answers: {}, tells: [],
     snoozes: {}, focus: null, requests: [], initiatives: [],
     rows: [{id: "t-push", short_id: "abcd", title: "Ship gift cards", project: "shop", state: "decision", live: "working", prs: []}],
     permits: [{id: "p-sm11", task: "t-push", created: "2026-01-01T00:00:00Z", created_epoch: $now, expires_epoch: ($now + 600),
                blocking: true, tool: "Bash", input: {command: "git push origin main"}, desc: "Bash \"git push origin main\"", cwd: "/w", why: "Push it",
                rule: "commander:outward", reason: "git-push", pattern: "git push:*", reason_denied: null, state: "open", answer: null, late: null,
                escalated: {"at": "2026-01-01T00:00:05Z", "by": "second-mate", "note": "needs commander"}}]}' | jq -c -f "$REPO_ROOT/lib/app/snapshot.jq")"
  [ "$(jq '[.needs[] | select(.permit == "p-sm11")] | length' <<<"$se")" -eq 0 ]
  [ "$(jq -r '.holding[] | select(.permit == "p-sm11") | .escalated' <<<"$se")" = null ]
  # the card is still in holding, so the task's decision stays on Needs me
  [ "$(jq -c '[.needs[] | select(.type == "task") | .id]' <<<"$se")" = '["t-push"]' ]
  # the XO's hand-over (by defaults to xo) is on the desk at once, and the card says so
  se="$(jq -n --argjson now "$now" '
    {home: "/h/acme", home_name: "acme", machine: "m", version: "x", now: $now, hold: 120,
     inbox: {}, artifacts: [], cards: [], answers: {}, tells: [],
     snoozes: {}, focus: null, requests: [], initiatives: [],
     rows: [{id: "t-push", short_id: "abcd", title: "Ship gift cards", project: "shop", state: "decision", live: "working", prs: []}],
     permits: [{id: "p-sm11", task: "t-push", created: "2026-01-01T00:00:00Z", created_epoch: $now, expires_epoch: ($now + 600),
                blocking: true, tool: "Bash", input: {command: "git push origin main"}, desc: "Bash \"git push origin main\"", cwd: "/w", why: "Push it",
                rule: "commander:outward", reason: "git-push", pattern: "git push:*", reason_denied: null, state: "open", answer: null, late: null,
                escalated: {"at": "2026-01-01T00:00:05Z", "note": "needs you"}}]}' | jq -c -f "$REPO_ROOT/lib/app/snapshot.jq")"
  [ "$(jq -r '.needs[] | select(.permit == "p-sm11") | "\(.escalated.by) \(.escalated.note)"' <<<"$se")" = "xo needs you" ]
  [ "$(jq '[.holding[] | select(.permit == "p-sm11")] | length' <<<"$se")" -eq 0 ]
  # the listed card replaces the decision
  [ "$(jq '[.needs[] | select(.type == "task")] | length' <<<"$se")" -eq 0 ]
}

@test "snapshot: without the broker, no permission items and nothing breaks" {
  has_broker && skip "this chartroom has the broker"
  app_fixture "$BATS_TEST_TMPDIR/h" "$PROJECT"
  export CHARTROOM_HOME="$BATS_TEST_TMPDIR/h/acme"
  t="$(cr status --json | jq -r '.[0].id')"
  write_card "$CHARTROOM_HOME" "$t" p-1a2b true 600
  [ "$(cr app snapshot --json | jq '[.needs[] | select(.kind == "permission")] | length')" -eq 0 ]
}

@test "the app answers a card through the broker: once by app; a second answer is refused and says who won" {
  has_broker || skip "needs the permission broker (chartroom permit)"
  # hold 0: a fresh card is on the desk at once, so this test can answer it. The default hold is unchanged.
  export CHARTROOM_APP_PUSH_HOLD=0
  app_fixture "$BATS_TEST_TMPDIR/h" "$PROJECT"
  export CHARTROOM_HOME="$BATS_TEST_TMPDIR/h/acme"
  t="$(cr status --json | jq -r '.[] | select(.title | test("stock badge")) | .id')"
  write_card "$CHARTROOM_HOME" "$t" p-1a2b true 600
  [ "$(cr app snapshot --json | jq -r '.needs[0] | "\(.kind) \(.permit) \(.task)"')" = "permission p-1a2b $t" ]
  serve
  [ "$(post a-perm-00000 '{"id":"q-1234","answer":"once"}')" = 400 ]
  [ "$(post a-perm-00000 '{"id":"p-1a2b","answer":"sure"}')" = 400 ]
  [ "$(post a-perm-00001 '{"id":"p-1a2b","answer":"once","note":"ok, \nbut only this once"}')" = 202 ]
  settle a-perm-00001
  [[ "$(outcome a-perm-00001)" == done* ]]
  [ "$(cr permit show p-1a2b | jq -r '"\(.state) \(.answer.answer) \(.answer.by) \(.answer.via) \(.answer.note)"')" = "answered once app app ok, but only this once" ]
  [ "$(post a-perm-00002 '{"id":"p-1a2b","answer":"deny"}')" = 202 ]
  settle a-perm-00002
  [[ "$(outcome a-perm-00002)" == *"already answered: once by app via app"*"(the first answer wins)"* ]]
  # the app names the card's task: another task's card of the same id is not the one it answers
  t2="$(cr status --json | jq -r --arg t "$t" '[.[] | select(.id != $t and .closed != true)][0].id')"
  write_card "$CHARTROOM_HOME" "$t2" p-5c5c true 600; write_card "$CHARTROOM_HOME" "$t" p-5c5c true 600
  [ "$(post a-perm-00003 "{\"id\":\"p-5c5c\",\"task\":\"../$t\",\"answer\":\"once\"}")" = 400 ]
  [ "$(post a-perm-00004 "{\"id\":\"p-5c5c\",\"task\":\"$t\",\"answer\":\"once\"}")" = 202 ]
  settle a-perm-00004
  [[ "$(outcome a-perm-00004)" == done* ]]
  [ -f "$CHARTROOM_HOME/permits/$t/p-5c5c.answer.json" ]; [ ! -e "$CHARTROOM_HOME/permits/$t2/p-5c5c.answer.json" ]
  rm "$CHARTROOM_HOME/permits/$t2/p-5c5c.json"
  # answered, it is out of Needs me
  [ "$(cr app snapshot --json | jq '[.needs[] | select(.kind == "permission")] | length')" -eq 0 ]
}

@test "a card the broker's hook raises shows in Needs me, and the app's allow reaches the waiting call" {
  has_broker || skip "needs the permission broker (chartroom permit)"
  export CHARTROOM_PERMIT_WAIT_SECONDS=30 CHARTROOM_APP_PUSH_HOLD=0
  app_fixture "$BATS_TEST_TMPDIR/h" "$PROJECT"
  export CHARTROOM_HOME="$BATS_TEST_TMPDIR/h/acme"
  t="$(cr status --json | jq -r '.[] | select(.title | test("sitemap")) | .id')"
  serve
  # the prompt Claude would show for an outward call, as its PermissionRequest hook gets it
  jq -cn --arg cwd "$PROJECT" '{tool_name: "Bash", tool_input: {command: "git push origin HEAD", description: "Push the sitemap branch"},
    cwd: $cwd, session_id: "s-1"}' >"$BATS_TEST_TMPDIR/p.json"
  "$CHARTROOM" hook "$t" permission <"$BATS_TEST_TMPDIR/p.json" >"$BATS_TEST_TMPDIR/hook.out" 3>&- &
  hp=$!
  for _ in $(seq 1 100); do
    p="$(curl -s "http://127.0.0.1:$PORT/api/v1/state" | jq -r --arg t "$t" '[.homes[].snapshot.needs[]? | select(.kind == "permission" and .task == $t)][0].permit // empty')"
    [[ -n "$p" ]] && break; sleep 0.2
  done
  [[ "$p" =~ ^p-[0-9a-f]+$ ]]
  [ "$(curl -s "http://127.0.0.1:$PORT/api/v1/state" | jq -r --arg p "$p" '.homes[].snapshot.needs[]? | select(.permit == $p) | "\(.group) \(.blocking) \(.command)"')" = "decide true git push origin HEAD" ]
  [ "$(post a-perm-00010 "{\"id\":\"$p\",\"answer\":\"once\"}")" = 202 ]
  settle a-perm-00010
  [[ "$(outcome a-perm-00010)" == done* ]]
  wait "$hp"
  [ "$(jq -r '.hookSpecificOutput.decision.behavior' "$BATS_TEST_TMPDIR/hook.out")" = allow ]
  events "$t" | grep -qF "allowed $p once"
}

@test "a missed card stays for a late allow (the worker is told to retry); its deny is refused" {
  has_broker || skip "needs the permission broker (chartroom permit)"
  app_fixture "$BATS_TEST_TMPDIR/h" "$PROJECT"
  export CHARTROOM_HOME="$BATS_TEST_TMPDIR/h/acme"
  t="$(cr status --json | jq -r '.[] | select(.title | test("stock badge")) | .id')"
  write_card "$CHARTROOM_HOME" "$t" p-3c4d true -30
  jq -n '{answer: "expired", by: "chartroom", via: "", note: "", at: (now - 30 | todate)}' >"$CHARTROOM_HOME/permits/$t/p-3c4d.answer.json"
  [ "$(cr app snapshot --json | jq -r '.needs[] | select(.permit == "p-3c4d") | "\(.missed) \(.state_permit)"')" = "true expired" ]
  serve
  [ "$(post a-perm-00003 '{"id":"p-3c4d","answer":"deny"}')" = 202 ]
  settle a-perm-00003
  [[ "$(outcome a-perm-00003)" == failed*"already answered: expired by chartroom"* ]]
  [ "$(post a-perm-00004 '{"id":"p-3c4d","answer":"once"}')" = 202 ]
  settle a-perm-00004
  [[ "$(outcome a-perm-00004)" == done* ]]
  [ "$(cr permit show p-3c4d | jq -r '"\(.late.answer) \(.late.by)"')" = "once app" ]
  # recorded as a late allow (the broker then tells the worker to run it again), and out of Needs me
  events "$t" | grep -qF "allowed p-3c4d once (late, after it expired) by app"
  [ "$(cr app snapshot --json | jq '[.needs[] | select(.permit == "p-3c4d")] | length')" -eq 0 ]
}

# Run outside this process tree, as a terminal/daemon would (a test run inside a crew worker
# would otherwise be refused by permit_from_worker's process-tree check).
as_commander() {
  local o="$BATS_TEST_TMPDIR/commander.$RANDOM" i
  ( ( "$CHARTROOM" "$@" >"$o.out" 2>&1; echo $? >"$o.rc" ) 3>&- & )
  for i in $(seq 1 100); do [[ -f "$o.rc" ]] && break; sleep 0.1; done
  cat "$o.out"; return "$(cat "$o.rc" 2>/dev/null || echo 1)"
}

@test "second-mate direct-to-desk escalation pushes at once with direct_desk=true; xo mode and legacy records keep the hold" {
  has_broker || skip "needs the permission broker (chartroom permit)"
  app_fixture "$BATS_TEST_TMPDIR/h" "$PROJECT"
  export CHARTROOM_HOME="$BATS_TEST_TMPDIR/h/acme"
  export CHARTROOM_SECOND_MATE=on
  t="$(cr status --json | jq -r '.[] | select(.title | test("stock badge")) | .id')"
  write_card "$CHARTROOM_HOME" "$t" p-9e8d true 600
  # 1. Explicit CHARTROOM_PERMIT_ESCALATE_DIRECT=xo hands the card to the XO and keeps the push hold.
  CHARTROOM_PERMIT_ESCALATE_DIRECT=xo as_commander permit escalate "$t/p-9e8d" --by second-mate --note "push needs commander" >/dev/null
  [ ! -f "$CHARTROOM_HOME/permits/$t/p-9e8d.escalated.json" ]
  mkdir -p "$CHARTROOM_HOME/second-mate"
  jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg t "$t" \
    '{ts:$ts, task:$t, wake_kind:"permit", mode:"on", tier:"fast-escalate", model:null, action:"escalate", ruling:null, ref:"p-9e8d", duration_ms:12, outcome:"ok", note:"push needs commander"}' \
    >>"$CHARTROOM_HOME/second-mate/audit.ndjson"
  local snap; snap="$(cr app snapshot --json)"
  [ "$(jq '[.needs[] | select(.permit == "p-9e8d")] | length' <<<"$snap")" -eq 0 ]
  [ "$(jq -r '.holding[] | select(.permit == "p-9e8d") | .escalated' <<<"$snap")" = null ]
  [ "$(jq -r '.second_mate | "\(.mode) \(.counts_24h.fast_escalated) \(.recent | length)"' <<<"$snap")" = "on 1 1" ]
  # 2. A legacy second-mate escalated record without direct_desk=true stays off the desk inside the hold.
  printf '%s\n' '{"by":"second-mate","note":"old","at":"2026-12-01T00:00:00Z"}' >"$CHARTROOM_HOME/permits/$t/p-9e8d.escalated.json"
  [ "$(cr app snapshot --json | jq '[.needs[] | select(.permit == "p-9e8d")] | length')" -eq 0 ]
  [ "$(cr app snapshot --json | jq -r '.holding[] | select(.permit == "p-9e8d") | .escalated')" = null ]
  rm -f "$CHARTROOM_HOME/permits/$t/p-9e8d.escalated.json"
  # 3. Default direct-to-desk mode (CHARTROOM_SECOND_MATE=on -> CHARTROOM_PERMIT_ESCALATE_DIRECT=desk):
  #    writes p-xxxx.escalated.json with direct_desk=true, emits zero es-xxxx escalations, and
  #    surfaces immediately on Needs me (bypassing the 120s hold).
  write_card "$CHARTROOM_HOME" "$t" p-9e8e true 600
  as_commander permit escalate "$t/p-9e8e" --by second-mate --note "push needs commander" >/dev/null
  [ -f "$CHARTROOM_HOME/permits/$t/p-9e8e.escalated.json" ]
  [ "$(jq -r '"\(.by) \(.direct_desk) \(.note)"' "$CHARTROOM_HOME/permits/$t/p-9e8e.escalated.json")" = "second-mate true push needs commander" ]
  [ "$(cr second-mate escalations --json --all | jq '[.[] | select(.ref == "p-9e8e")] | length')" -eq 0 ]
  snap="$(cr app snapshot --json)"
  [ "$(jq -r '.needs[] | select(.permit == "p-9e8e") | "\(.escalated.by) \(.escalated.direct_desk) \(.escalated.note)"' <<<"$snap")" = "second-mate true push needs commander" ]
  [ "$(jq '[.holding[] | select(.permit == "p-9e8e")] | length' <<<"$snap")" -eq 0 ]
  # 4. Web Push Pusher: legacy second-mate record waits out the hold; direct_desk=true, XO
  #    hand-over, breaking, and missing created_epoch push at once (0s hold).
  local out
  out="$(python3 - "$REPO_ROOT/lib/app" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
import server
p = server.Pusher.__new__(server.Pusher)
p.hold = 120
now = 1000
card = {"kind": "permission", "title": "Ship fix", "desc": 'Bash "git push"', "blocking": True,
        "created_epoch": now, "expires_epoch": now + 600}
sm_old = dict(card, escalated={"by": "second-mate", "note": "push needs commander"})
sm_direct = dict(card, escalated={"by": "second-mate", "direct_desk": True, "note": "push needs commander"})
xo = dict(card, escalated={"by": "xo", "note": "needs you"})
brk = dict(card, breaking=True)
missing = {k: v for k, v in card.items() if k != "created_epoch"}
def delta(it):
    return int(p.due(it, now, now) - now)
print(delta(card), delta(sm_old), delta(sm_direct), delta(xo), delta(brk), delta(missing))
print(p.payload("acme:p-9e8d", "acme", sm_old)["body"])
print(p.payload("acme:p-9e8e", "acme", sm_direct)["body"])
print(p.payload("acme:p-9e8d", "acme", xo)["body"])
PY
)"
  [ "$(sed -n 1p <<<"$out")" = "120 120 0 0 0 0" ]
  [[ "$(sed -n 2p <<<"$out")" != *"left this one to you"* ]]
  [[ "$(sed -n 3p <<<"$out")" == *"the second mate left this one to you: push needs commander"* ]]
  [[ "$(sed -n 4p <<<"$out")" == *"the XO left this one to you: needs you"* ]]
  # 5. The XO's own escalate still marks the card and pushes it at once.
  as_commander permit escalate "$t/p-9e8d" --note "needs you" >/dev/null
  [ "$(cr app snapshot --json | jq -r '.needs[] | select(.permit == "p-9e8d") | "\(.escalated.by) \(.escalated.note)"')" = "xo needs you" ]
}
