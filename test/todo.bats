#!/usr/bin/env bats
# `chartroom todo`: the commander's next steps from the inbox, the artifacts and the tasks waiting
# on them; its order; ticking items off; and how it follows focus mode's marks.

load test_helper

setup() {
  common_setup
  cr init >/dev/null
}

ago() { jq -rn --argjson s "$1" 'now - $s | floor | todate'; }

# task <id> <secs ago> <kind: text>: a dispatched task record whose last event is that line.
task() {
  local d="$CHARTROOM_HOME/tasks/$1"
  mkdir -p "$d"
  jq -n --arg id "$1" --arg c "$(ago 9000)" --arg disp "$(ago 7200)" \
    '{schema:1,id:$id,title:("Task " + $id),kind:"ship",backend:"subagent",project:"/srv/code/shop",created:$c,updated:$c,dispatched:$disp}' >"$d/meta.json"
  printf '%s note: dispatched via subagent\n%s %s\n' "$(ago 7200)" "$(ago "$2")" "$3" >"$d/events.log"
}

@test "todo: what the commander owes, breaking first, then dates in the text, then oldest" {
  # a date 30 days ahead (`ago` of a negative age), so it is a due date on any day
  local due; due="$(ago -2592000)"; due="${due:0:10}"
  task t-decision 600 "decision: pick A or B before $due (recommend A)"
  task t-blocked 6000 "blocked: [breaking] prod is down, need the DB password"
  task t-ready 400 "done: PR https://github.com/acme/shop/pull/7 ready"
  task t-failed 300 "failed: tests do not build"
  task t-working 120 "progress: halfway"
  cat >"$CHARTROOM_HOME/inbox.md" <<'EOF'
# Inbox

## Waiting on the commander
- [i-0a01] 2026-01-02 — [shop] merge the parser PR?
- [i-0a02] 2026-01-05 — renew the cert asap
- [i-0a03] 2026-01-06 — [legal] sign the NDA, not before 2026-10-22 09:00Z
- [i-0a04] 2026-01-07 — this one is not urgent (asked 2026-01-07, after 2026-01-02)

## Approvals given in chat, not yet in a brief
- 2026-01-03 — ok to rotate the test key
EOF
  # (asked in January, so each would have gone cold by now: kept, they are back on the desk, and
  # this test orders the desk alone; the cold split has its own test below)
  local i; for i in i-0a01 i-0a02 i-0a03 i-0a04; do cr todo keep "$i" >/dev/null; done
  cr artifact add t-ready --kind message --title "Reply to the review" - <<<"thanks" >/dev/null
  cr artifact add i-0a01 --kind runbook --title "Merge steps" - <<<"git merge" >/dev/null
  cr artifact add t-working --kind message --title "Status update" - <<<"halfway" >/dev/null
  cr artifact add t-ready --kind note --title "Just a note" - <<<"fyi" >/dev/null
  # the unowned message on t-working (not an open ask) is older than t-ready; the folded drafts stay on their asks
  local m="$CHARTROOM_HOME/tasks/t-working/artifacts/status-update.json"
  jq '.created = "2026-01-03T00:00:00Z"' "$m" >"$m.tmp" && mv "$m.tmp" "$m"
  run cr todo --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.items[].ref] | join(" ")' <<<"$output")" = \
    "i-0a02 t-blocked i-0a03 t-decision i-0a01 t-working/status-update i-0a04 t-ready t-failed" ]
  [ "$(jq -c '[.count, .held, .focus]' <<<"$output")" = '[9,0,null]' ]
  [ "$(jq -c '[.items[] | [.kind, .label]][0:4]' <<<"$output")" = \
    '[["inbox","renew the cert asap"],["blocked","blocked: prod is down, need the DB password"],["inbox","sign the NDA, not before 2026-10-22 09:00Z"],["decision","decide: pick A or B before '"$due"' (recommend A)"]]' ]
  [ "$(jq -c '[.items[] | select(.due) | [.ref, .due]]' <<<"$output")" = \
    '[["i-0a03","2026-10-22T09:00:00Z"],["t-decision","'"$due"'T00:00:00Z"]]' ]
  [ "$(jq -c '[.items[] | select(.breaking) | .ref]' <<<"$output")" = '["i-0a02","t-blocked"]' ]
  [ "$(jq -c '[.items[] | select(.type != "inbox") | [.ref, .owner, .tickable]]' <<<"$output")" = \
    '[["t-blocked","t-blocked",false],["t-decision","t-decision",false],["t-working/status-update","t-working",true],["t-ready","t-ready",false],["t-failed","t-failed",false]]' ]
  # F1: drafts owned by open asks fold inside those asks instead of duplicating top-level lines
  [ "$(jq -c '.items[] | select(.ref == "i-0a01") | .artifacts | map(.ref)' <<<"$output")" = '["i-0a01/merge-steps"]' ]
  [ "$(jq -c '.items[] | select(.ref == "t-ready") | .artifacts | map(.ref)' <<<"$output")" = '["t-ready/reply-to-the-review"]' ]
  [ "$(jq -r '.items[] | select(.kind == "ready") | .label' <<<"$output")" = "PR to review: Task t-ready" ]
  [ "$(jq -r '.items[] | select(.ref == "t-failed") | .label' <<<"$output")" = "failed: tests do not build" ]
  # the board carries the same list, for the crew views and the dashboard
  [ "$(cr board --json | jq -c '[.todo.items[].ref]')" = "$(jq -c '[.items[].ref]' <<<"$output")" ]
  run cr todo --no-color
  [ "$status" -eq 0 ]
  # 9 desk items + 2 folded draft sub-lines
  [ "${#lines[@]}" -eq 11 ]
  [[ "${lines[0]}" == "☐ i-0a02 "*" renew the cert asap  breaking  "* ]]
  [[ "${lines[2]}" == "☐ i-0a03 "*"[legal] sign the NDA, not before 2026-10-22 09:00Z  due 2026-10-22 09:00Z  "* ]]
  [[ "$output" == *"  ↳ i-0a01/merge-steps  run: Merge steps"* ]]
  [[ "$output" == *"  ↳ t-ready/reply-to-the-review  send: Reply to the review"* ]]
}

@test "todo done removes an inbox line or marks an artifact done; a task is never ticked; add" {
  files_only "inbox.md's own lines (test/store-marks.bats: the same as store rows)"
  task t-decision 600 "decision: pick A or B"
  local a b ref
  a="$(cr todo add --project shop "renew the cert")"
  b="$(cr todo add "call the bank")"
  [[ "$a" =~ ^i-[0-9a-f]{4}$ ]]
  grep -qE "^- \[$a\] [0-9-]{10} — \[shop\] renew the cert$" "$CHARTROOM_HOME/inbox.md"
  ref="$(cr artifact add "$b" --kind message --title "Note to the bank" - <<<"hello")"
  # $ref folds inside open inbox ask $b, not a separate top-level item
  [ "$(cr todo --json | jq -c '[.items[].ref] | sort')" = "$(jq -nc --arg a "$a" --arg b "$b" '[$a, $b, "t-decision"] | sort')" ]
  [ "$(cr todo --json | jq -c --arg b "$b" '.items[] | select(.ref == $b) | .artifacts | map(.ref)')" = "[\"$ref\"]" ]

  run cr todo done "$a"
  [ "$status" -eq 0 ]; [ "$output" = "done $a: [shop] renew the cert" ]
  run cr todo done "$ref"
  [ "$status" -eq 0 ]; [ "$output" = "done $ref: Note to the bank" ]
  [ "$(cr todo --json | jq -c --arg b "$b" '.items[] | select(.ref == $b) | .artifacts')" = '[]' ]
  # the last Waiting line gone, the section reads "(none)" again, as the template has it
  run cr todo done "$b"
  [ "$status" -eq 0 ]
  [ "$(sed -n '/^## Waiting/,/^## Approvals/p' "$CHARTROOM_HOME/inbox.md")" = $'## Waiting on the commander\n- (none)\n\n## Approvals given in chat, not yet in a brief' ]
  run cr todo done "$b"
  [ "$status" -ne 0 ]; [[ "$output" == *"unknown id '$b'"* ]]
  # a decision clears when the XO relays the answer, so it stays
  run cr todo done t-decision
  [ "$status" -ne 0 ]
  [[ "$output" == *"t-decision waits on your decision: it clears when the XO relays your answer (/continue t-decision)"* ]]
  run cr todo done p-a11a
  [ "$status" -ne 0 ]
  [[ "$output" == *"no such task"* ]]
  [[ "$output" != *"permit answer"* ]]
  [ "$(cr todo --json | jq -c '[.items[].ref]')" = '["t-decision"]' ]
}

@test "a snoozed ask leaves the board and todo, and snoozing its short id does not" {
  task t-stay 600 "decision: keep this"
  task t-snooze 500 "decision: hide this ask"
  local snap ref n0 n1 inbox msg book
  snap="$(cr app snapshot --json)"
  ref="$(jq -r '.needs[] | select(.task == "t-snooze") | .ref' <<<"$snap")"
  [[ "$ref" == ev-t-snooze-* ]]
  n0="$(jq -r .counts.needs <<<"$snap")"
  run cr snooze t-snooze --for 2d
  [ "$status" -eq 0 ]
  [ "$(jq --arg id t-snooze '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$(cr board --json)")" -eq 1 ]
  [ "$(jq '[.items[] | select(.ref == "t-snooze")] | length' <<<"$(cr todo --json)")" -eq 1 ]
  snap="$(cr app snapshot --json)"
  n1="$(jq -r .counts.needs <<<"$snap")"
  [ "$n0" = "$n1" ]
  [ "$(jq -r '.needs[] | select(.task == "t-snooze") | .snoozed_until' <<<"$snap")" = null ]
  run cr snooze off t-snooze
  [ "$status" -eq 0 ]
  inbox="$(cr todo add --project shop "which region?")"
  [[ "$inbox" =~ ^i-[0-9a-f]{4}$ ]]
  msg="$(cr artifact add "$inbox" --kind message --title "Reply about region" - <<<"hello")"
  book="$(cr artifact add t-snooze --kind runbook --title "Push steps" - <<<"tag it")"
  [ "$(jq --arg id "$inbox" '[.lanes.needs_you[] | select(.short_id == $id)] | length' <<<"$(cr board --json)")" -eq 1 ]
  [ "$(jq -c --arg i "$inbox" --arg m "$msg" '.items[] | select(.ref == $i) | .artifacts | map(.ref)' <<<"$(cr todo --json)")" = "[\"$msg\"]" ]
  [ "$(jq -c --arg b "$book" '.items[] | select(.ref == "t-snooze") | .artifacts | map(.ref)' <<<"$(cr todo --json)")" = "[\"$book\"]" ]
  [ "$(jq --arg m "$msg" --arg b "$book" '[.items[] | select(.ref == $m or .ref == $b)] | length' <<<"$(cr todo --json)")" -eq 0 ]
  snap="$(cr app snapshot --json)"
  n0="$(jq -r .counts.needs <<<"$snap")"
  run cr snooze "$ref" --for 2d
  [ "$status" -eq 0 ]
  run cr snooze "$inbox" --for 2d
  [ "$status" -eq 0 ]
  [ "$(jq --arg id t-snooze '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$(cr board --json)")" -eq 0 ]
  [ "$(jq --arg id t-stay '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$(cr board --json)")" -eq 1 ]
  [ "$(jq --arg id "$inbox" '[.lanes.needs_you[] | select(.short_id == $id)] | length' <<<"$(cr board --json)")" -eq 0 ]
  [ "$(jq --arg m "$msg" --arg b "$book" '[.lanes.needs_you[] | select(.id == $m or .id == $b)] | length' <<<"$(cr board --json)")" -eq 0 ]
  [ "$(jq -c --arg i "$inbox" --arg m "$msg" --arg b "$book" '[.items[].ref] | map(select(. == "t-snooze" or . == $i or . == $m or . == $b))' <<<"$(cr todo --json)")" = '[]' ]
  [ "$(jq '[.items[] | select(.ref == "t-stay")] | length' <<<"$(cr todo --json)")" -eq 1 ]
  snap="$(cr app snapshot --json)"
  [ "$(jq -r --arg r "$ref" '.needs[] | select(.ref == $r) | .snoozed_until' <<<"$snap")" != null ]
  [ "$(jq --arg m "$msg" --arg b "$book" --arg i "$inbox" '[.needs[] | select(.id == $m or .id == $b or .id == $i) | select(.snoozed_until == null)] | length' <<<"$snap")" -eq 0 ]
  [ "$(jq -r .counts.needs <<<"$snap")" -lt "$n0" ]
  [ "$(jq -r .counts.snoozed <<<"$snap")" -ge 1 ]
  run cr snooze off "$ref"
  [ "$status" -eq 0 ]
  [ "$(jq --arg id t-snooze '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$(cr board --json)")" -eq 1 ]
  [ "$(jq -c --arg b "$book" '.items[] | select(.ref == "t-snooze") | .artifacts | map(.ref)' <<<"$(cr todo --json)")" = "[\"$book\"]" ]
  [ "$(jq --arg b "$book" '[.items[] | select(.ref == $b)] | length' <<<"$(cr todo --json)")" -eq 0 ]
  [ "$(jq --arg id "$inbox" '[.items[] | select(.ref == $id)] | length' <<<"$(cr todo --json)")" -eq 0 ]
}

@test "todo follows focus mode's marks: held items counted apart, an artifact as its owner's card" {
  # The board as focus mode (lib/focus.sh) leaves it: held/in_focus on the cards, .focus on top.
  local board artifacts out
  board='{"focus": {"projects": ["shop"], "scope": ["IR-6"], "since": "2026-10-19T09:00:00Z", "until": null, "held": 2},
    "lanes": {"needs_you": [
      {"type": "task", "id": "t-in", "short_id": "t-in", "project": "shop", "title": "IR-6 containment", "state": "decision",
       "last_event": "decision: roll back?", "last_at": "2026-10-19T10:00:00Z", "in_focus": true, "held": false},
      {"type": "task", "id": "t-out", "short_id": "t-out", "project": "api", "title": "Risk triage", "state": "blocked",
       "last_event": "blocked: need creds", "last_at": "2026-10-19T08:00:00Z", "in_focus": false, "held": true},
      {"type": "task", "id": "t-brk", "short_id": "t-brk", "project": "api", "title": "Outage", "state": "blocked",
       "last_event": "blocked: [breaking] prod down", "last_at": "2026-10-19T11:00:00Z", "in_focus": true, "held": false, "breaking": true},
      {"type": "inbox", "id": "inbox-0", "short_id": "i-0b01", "project": "legal", "title": "sign the NDA",
       "last_at": "2026-10-18T00:00:00Z", "in_focus": false, "held": true}],
    "in_progress": [
      {"type": "task", "id": "t-work-out", "short_id": "t-work-out", "project": "api", "title": "Background sync", "state": "working",
       "in_focus": false, "held": false}],
    "on_hold": [], "ready": [], "recent": []}}'
  artifacts='[
    {"ref": "i-0b01/reply", "owner_type": "inbox", "owner": "i-0b01", "slug": "reply", "title": "Reply to legal", "kind": "message", "project": "legal", "created": "2026-10-18T12:00:00Z", "path": "/x/reply.md"},
    {"ref": "t-in/steps", "owner_type": "task", "owner": "t-in", "slug": "steps", "title": "Rollback steps", "kind": "runbook", "project": "shop", "created": "2026-10-19T10:30:00Z", "path": "/x/steps.md"},
    {"ref": "t-work-out/note", "owner_type": "task", "owner": "t-work-out", "slug": "note", "title": "Sync notice", "kind": "message", "project": "api", "created": "2026-10-17T00:00:02Z", "path": "/x/note.md"},
    {"ref": "t-gone/a", "owner_type": "task", "owner": "t-gone", "slug": "a", "title": "IR-6 status note", "kind": "message", "project": "shop", "created": "2026-10-17T00:00:00Z", "path": "/x/a.md"},
    {"ref": "t-gone/b", "owner_type": "task", "owner": "t-gone", "slug": "b", "title": "Unrelated", "kind": "message", "project": "shop", "created": "2026-10-17T00:00:01Z", "path": "/x/b.md"}]'
  out="$(jq -c --argjson artifacts "$artifacts" -f "$REPO_ROOT/lib/todo.jq" <<<"$board" | jq -c '.todo')"
  [ "$(jq -c '[.count, .held, .focus.projects]' <<<"$out")" = '[3,4,["shop"]]' ]
  [ "$(jq -c '[.items[] | [.ref, .held]]' <<<"$out")" = \
    '[["t-brk",false],["t-gone/a",false],["t-gone/b",true],["t-work-out/note",true],["i-0b01",true],["t-out",true],["t-in",false]]' ]
  [ "$(jq -c '.items[] | select(.ref == "i-0b01") | .artifacts | map(.ref)' <<<"$out")" = '["i-0b01/reply"]' ]
  [ "$(jq -c '.items[] | select(.ref == "t-in") | .artifacts | map(.ref)' <<<"$out")" = '["t-in/steps"]' ]
}

@test "gone cold: todo lists it last; keep starts its age again; drop ticks it off with its drafts and tells the XO, or only tells it for a task" {
  task t-review 600 "done: report ready"
  local d13 d20 d21 out draft art
  d13="$(ago $((13 * 86400)))"; d20="$(ago $((20 * 86400)))"; d21="$(ago $((21 * 86400)))"
  cat >"$CHARTROOM_HOME/inbox.md" <<EOF
# Inbox

## Waiting on the commander
- [i-0c13] ${d13:0:10} — [shop] pick the sale banner
- [i-0c20] ${d20:0:10} — [shop] write to the bank about the old card
- [i-0c21] ${d21:0:10} — renew the domain

## Approvals given in chat, not yet in a brief
- (none)
EOF
  draft="$(cr artifact add i-0c20 --kind message --title "Note to the bank" - <<<"hello")"
  art="$(cr artifact add t-review --kind runbook --title "Release steps" - <<<"tag it")"
  run cr todo --json
  [ "$status" -eq 0 ]
  # 13 days stays; 14 and more has gone cold, and comes last
  [ "$(jq -c '[.items[] | [.ref, .cold]]' <<<"$output")" = '[["i-0c13",false],["t-review",false],["i-0c21",true],["i-0c20",true]]' ]
  [ "$(jq -r '.cold' <<<"$output")" = 2 ]
  run cr todo --no-color
  [ "$status" -eq 0 ]
  [ "${lines[3]}" = "gone cold, asked 14+ days ago (2): chartroom todo keep <ref> to keep one, todo drop <ref> to drop it" ]
  [[ "${lines[4]}" == "☐ i-0c21 "*"renew the domain  21d" ]]
  # the board marks the same items in its Needs you lane
  run cr board --no-color
  [[ "$(grep ' i-0c21 ' <<<"$output")" == *"· gone cold]"* ]]
  [[ "$(grep ' i-0c13 ' <<<"$output")" != *"gone cold"* ]]

  # keep: its age starts again; it is back on the desk for another 14 days
  run cr todo keep i-0c21
  [ "$status" -eq 0 ]; [[ "$output" == "kept i-0c21 at "*": its age starts again" ]]
  [ "$(cr todo --json | jq -c '.items[] | select(.ref == "i-0c21") | [.cold, (.kept_at != null), (.cold_at > (now | todate))]')" = '[false,true,true]' ]
  # a task is kept under its id, whatever name it was kept by
  cr todo keep t-review >/dev/null
  [ "$(cr todo --json | jq -r '.items[] | select(.ref == "t-review") | .kept_at != null')" = true ]
  # an id typed in upper case is the same item; a ref that names nothing is refused, and nothing is kept
  run cr todo keep I-0C21
  [ "$status" -eq 0 ]; [[ "$output" == "kept i-0c21 at "* ]]
  local keeps; keeps="$(wc -l <"$CHARTROOM_HOME/keeps.ndjson")"
  for r in i-ffff q-ffff ev-t-nope-12 t-nope no/such-thing; do
    run cr todo keep "$r"
    [ "$status" -ne 0 ]; [[ "$output" == *"no item '$r' to keep"* ]]
  done
  run cr snooze keep no/such-thing
  [ "$status" -ne 0 ]
  [ "$(wc -l <"$CHARTROOM_HOME/keeps.ndjson")" = "$keeps" ]
  # a draft is kept by its ref, an inbox item's (i-xxxx/<slug>) or a task's, through either command
  local r; for r in "$draft" "$art"; do
    run cr todo keep "$r"; [ "$status" -eq 0 ]; [[ "$output" == "kept $r at "* ]]
    run cr snooze keep "$r"; [ "$status" -eq 0 ]; [[ "$output" == "kept $r at "* ]]
  done
  [[ "$draft" == i-0c20/* ]]
  [ "$(jq -r .ref "$CHARTROOM_HOME/keeps.ndjson" | grep -cxF -e "$draft" -e "$art")" = 4 ]

  # drop: ticked off as todo done ticks it, its folded draft with it, and the XO told in the commander's words
  run cr todo drop i-0c20
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^dropped\ i-0c20:\ .*write\ to\ the\ bank\ about\ the\ old\ card\ \(told\ the\ XO:\ cm-[0-9a-f]{4,}\)$ ]]
  [ "$(cr todo --json | jq -c '[.items[].ref]')" = '["i-0c21","i-0c13","t-review"]' ]
  [ "$(cr artifact list --json | jq -r --arg r "$draft" 'any(.[]; .ref == $r)')" = false ]
  out="$(cr tell list --json)"
  [ "$(jq -r 'length' <<<"$out")" = 1 ]
  [ "$(jq -r '.[0] | [.re, .project] | @tsv' <<<"$out")" = $'i-0c20\tshop' ]
  [[ "$(jq -r '.[0].text' <<<"$out")" == "The commander dropped inbox item i-0c20 from the desk: they no longer want it ("*"write to the bank about the old card\"); its draft went with it. Withdraw or close whatever it belonged to; nothing more is needed from them." ]]
  # a draft is dropped on its own, and its tell carries its task's project
  run cr todo drop "$art"
  [ "$status" -eq 0 ]
  [ "$(cr artifact list --json | jq -r --arg r "$art" 'any(.[]; .ref == $r)')" = false ]
  [ "$(cr tell list --json | jq -r '.[1] as $t | [$t.re, $t.project, ($t.text | startswith("The commander dropped the draft " + $t.re))] | @tsv')" = "$art	shop	true" ]

  # a task (here finished work to review) is only told about: the XO closes or parks it, and
  # nothing is closed here. It leaves the list (the app shows it sent) until the XO acts.
  local ev_before; ev_before="$(cat "$CHARTROOM_HOME/tasks/t-review/events.log")"
  run cr todo drop t-review
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^dropped\ t-review:\ Task\ t-review\ \(told\ the\ XO:\ cm-[0-9a-f]{4,}\;\ nothing\ is\ closed\ here ]]
  [ "$(cat "$CHARTROOM_HOME/tasks/t-review/events.log")" = "$ev_before" ]
  [ "$(cr status --json | jq -r '.[] | select(.id == "t-review") | .state')" = review ]
  out="$(cr tell list --json)"
  [ "$(jq -r '.[2] | [.re, .project, .via] | @tsv' <<<"$out")" = $'t-review\tshop\tterminal' ]
  [[ "$(jq -r '.[2].text' <<<"$out")" == "The commander dropped task t-review from the desk: they no longer want it (\"Task t-review\"). Close or park t-review, or tell its worker; ask the commander before discarding any work that has not landed. Nothing was closed from the desk, and nothing more is needed from them." ]]
  run cr todo --json
  [ "$(jq -c '[.items[].ref]' <<<"$output")" = '["i-0c21","i-0c13"]' ]
  [ "$(jq -c '[.dropped[] | [.ref, (.told | startswith("cm-"))]]' <<<"$output")" = '[["t-review",true]]' ]
  run cr todo --no-color
  [ "${lines[-1]}" = "dropped, the XO told and not yet acted on (1): t-review" ]

  # never twice, never what is already gone, never a card that is not there; and nobody more is told
  run cr todo drop t-review
  [ "$status" -ne 0 ]; [[ "$output" == *"t-review was dropped already"* ]]
  run cr todo drop q-1a2b
  [ "$status" -ne 0 ]; [[ "$output" == *"no card q-1a2b"* ]]
  run cr todo drop i-0c20
  [ "$status" -ne 0 ]
  run cr todo drop "$art"
  [ "$status" -ne 0 ]; [[ "$output" == *"already done: nothing to drop"* ]]
  [ "$(cr tell list --json | jq -r 'length')" = 3 ]
}

@test "gone cold: a task's ask counts from its own line in todo and the app alike; Drop on an ask or a card tells the XO, closes nothing, and holds until the XO acts" {
  # a decision asked 20 days ago, then a progress line yesterday: the task still waits on that
  # decision, and both views count it from the decision's own line (invented)
  task t-dec $((20 * 86400)) "decision: pick the sale banner, red or blue (recommend red)"
  printf '%s progress: still waiting on the banner\n' "$(ago 86400)" >>"$CHARTROOM_HOME/tasks/t-dec/events.log"
  local snap ask todo ev_before card
  snap="$(cr app snapshot --json)"
  ask="$(jq -r '.needs[] | select(.task == "t-dec") | .ref' <<<"$snap")"
  [[ "$ask" =~ ^ev-t-dec-[0-9]+$ ]]
  [ "$(jq -r --arg r "$ask" '.needs[] | select(.ref == $r) | .cold_at <= (now | todate)' <<<"$snap")" = true ]
  todo="$(cr todo --json)"
  [ "$(jq -c '.items[] | select(.ref == "t-dec") | [.cold, (.since == $snap_at)]' --arg snap_at "$(jq -r --arg r "$ask" '.needs[] | select(.ref == $r) | .at' <<<"$snap")" <<<"$todo")" = '[true,true]' ]

  # Drop on the ask, as the app sends it: the XO is told, the worker is not steered, nothing is closed
  ev_before="$(cat "$CHARTROOM_HOME/tasks/t-dec/events.log")"
  run cr todo drop "$ask" --via app
  [ "$status" -eq 0 ]; [[ "$output" == "dropped $ask: pick the sale banner, red or blue (recommend red) (told the XO: cm-"*"; nothing is closed here, the XO withdraws or closes it)" ]]
  [ "$(cat "$CHARTROOM_HOME/tasks/t-dec/events.log")" = "$ev_before" ]
  [ "$(cr tell list --json | jq -r '.[-1] | [.re, .project, .via, (.text | startswith("The commander dropped t-dec'"'"'s decision from the desk: they no longer want it"))] | @tsv')" = $'t-dec\tshop\tapp\ttrue' ]
  # the app shows it sent (the drop's words), out of Needs me and its cold count; todo leaves it out
  snap="$(cr app snapshot --json)"
  [ "$(jq -c --arg r "$ask" '.needs[] | select(.ref == $r) | [.sent.dropped, .sent.via, (.sent.told | startswith("cm-")), (.sent.words | startswith("The commander dropped"))]' <<<"$snap")" = '[true,"app",true,true]' ]
  [ "$(jq -c '[.counts.needs, .counts.cold, .counts.sent]' <<<"$snap")" = '[0,0,1]' ]
  [ "$(cr todo --json | jq -c '[[.items[].ref], [.dropped[].ref]]')" = '[[],["t-dec"]]' ]
  # never twice, by the ask or by the task
  run cr todo drop t-dec
  [ "$status" -ne 0 ]; [[ "$output" == *"t-dec was dropped already"* ]]
  [ "$(cr tell list --json | jq -r 'length')" = 1 ]

  # the worker asks something newer: that is open again, and the old ask can no longer be dropped
  sleep 1 # (a drop's time is to the second)
  printf '%s decision: and the font, serif or sans?\n' "$(ago 0)" >>"$CHARTROOM_HOME/tasks/t-dec/events.log"
  snap="$(cr app snapshot --json)"
  [ "$(jq -c '.needs[] | select(.task == "t-dec") | [(.ref != $a), .sent]' --arg a "$ask" <<<"$snap")" = '[true,null]' ]
  [ "$(cr todo --json | jq -c '[[.items[].ref], .dropped]')" = '[["t-dec"],[]]' ]
  run cr todo drop "$ask"
  [ "$status" -ne 0 ]; [[ "$output" == *"t-dec has moved on since that question"*"with a newer ask"* ]]

  # a card the XO posted: told, never withdrawn or answered here; sent until the XO withdraws it
  printf '%s\n' '{"title": "Which sale banner?", "project": "shop", "questions": [{"id": 1, "text": "Red or blue?", "options": ["Red", "Blue"]}]}' >"$BATS_TEST_TMPDIR/card.json"
  card="$(cr ask "$BATS_TEST_TMPDIR/card.json")"
  run cr todo drop "$card" --via app
  [ "$status" -eq 0 ]
  [ "$(cr ask show "$card" --json | jq -r '.answer')" = null ]
  [ "$(cr tell list --json | jq -r '.[-1] | [.re, .project, (.text | contains("Withdraw the card (chartroom ask withdraw '"$card"')"))] | @tsv')" = "$card"$'\tshop\ttrue' ]
  [ "$(cr app snapshot --json | jq -c --arg c "$card" '.needs[] | select(.ref == $c) | [.sent.dropped, .sent.withdrawn]')" = '[true,false]' ]
  run cr todo drop "$card"
  [ "$status" -ne 0 ]; [[ "$output" == *"$card was dropped already"* ]]
  # the XO withdraws it: its own answer stands, and it can never be dropped again
  cr ask withdraw "$card" >/dev/null
  [ "$(cr app snapshot --json | jq -c --arg c "$card" '.needs[] | select(.ref == $c) | [.sent.withdrawn, .sent.dropped]')" = '[true,null]' ]
  run cr todo drop "$card"
  [ "$status" -ne 0 ]; [[ "$output" == *"answered or withdrawn already"* ]]
}
