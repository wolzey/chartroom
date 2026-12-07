#!/usr/bin/env bats
# The shared desk router (lib/route.jq) across all three surfaces: lib/app/snapshot.jq,
# lib/lanes.jq and lib/todo.jq. Invented data only.

load test_helper

setup() {
  common_setup
  cr init >/dev/null
}

@test "route.jq: A20, B1, E3, A5, F1 and F2 return the expected destination, rule and fold target" {
  out="$(jq -nc -L "$REPO_ROOT/lib" '
    include "route";
    {"task:t-ask": true, "inbox:i-10a1": true} as $open
    | [
        ({surface: "task", id: "r-brk", state: "blocked", review_of: "t-ask", breaking: true} | route({open_asks: $open})),
        ({surface: "task", id: "r1", state: "review", review_of: "t-ask"} | route({open_asks: $open})),
        ({surface: "task", id: "r2", state: "failed", review_of: "t-ask"} | route({open_asks: $open})),
        ({surface: "task", id: "r3", state: "stopped-silent", review_of: "t-ask"} | route({open_asks: $open})),
        ({surface: "permit", review_of: "t-ask", state: "open", blocking: true, created_epoch: 1000, expires_epoch: 1900} | route({open_asks: $open, now: 1000, hold: 120})),
        ({surface: "permit", review_of: "t-ask", state: "open", blocking: true, created_epoch: 1000, expires_epoch: 1900} | route({open_asks: $open, now: 1200, hold: 120})),
        ({surface: "approval"} | route({open_asks: $open})),
        ({surface: "task", id: "t-p", state: "awaiting-input"} | route({open_asks: $open})),
        ({surface: "artifact", kind: "message", owner_type: "inbox", owner: "i-10a1"} | route({open_asks: $open})),
        ({surface: "artifact", kind: "runbook", owner_type: "task", owner: "t-ask"} | route({open_asks: $open})),
        ({kind: "message", owner_type: "task", owner: "t-ask", title: "[breaking] Send outage notice"} | route_artifact($open)),
        ({kind: "note", owner_type: "task", owner: "t-ask", title: "[breaking] Scratch"} | route_artifact($open)),
        ({surface: "artifact", kind: "message", owner_type: "task", owner: "t-work"} | route({open_asks: $open})),
        ({surface: "artifact", kind: "page", owner_type: "task", owner: "t-ask"} | route({open_asks: $open})),
        ({surface: "artifact", kind: "note", owner_type: "task", owner: "t-ask"} | route({open_asks: $open}))
      ]
    | map([.rule, .route, (.into // null)])')"
  [ "$out" = '[["A20","desk",null],["B1","below",null],["B1","below",null],["B1","below",null],["C0","below",null],["C5","desk",null],["E3","below",null],["A5","below",null],["F1","fold","inbox:i-10a1"],["F1","fold","task:t-ask"],["A20","desk",null],["F4","below",null],["F2","desk",null],["F3","below",null],["F4","below",null]]' ]
}

@test "route.jq: an open permission card follows the hold, and a cold review's card still fails open" {
  out="$(jq -nc -L "$REPO_ROOT/lib" '
    include "route";
    def sig($extra): {surface: "permit", state: "open", blocking: true, created_epoch: 1000, expires_epoch: 1900} + $extra;
    def at($now; $hold): {now: $now, hold: $hold};
    [
      (sig({}) | route(at(1000; 120))),
      (sig({}) | route(at(1120; 120))),
      (sig({escalated: {by: "xo", note: "yours"}}) | route(at(1000; 120))),
      (sig({escalated: {note: "yours"}}) | route(at(1000; 120))),
      (sig({escalated: {}}) | route(at(1000; 120))),
      (sig({escalated: {by: "second-mate"}}) | route(at(1000; 120))),
      (sig({escalated: true}) | route(at(1000; 120))),
      (sig({review_of: "t-parent"}) | route(at(1000; 120))),
      (sig({review_of: "t-parent"}) | route(at(1120; 120))),
      (sig({created_epoch: null}) | route(at(1000; 120))),
      (sig({expires_epoch: 1120}) | route(at(1000; 120))),
      (sig({state: "expired"}) | route(at(1000; 120))),
      (sig({state: "lapsed"}) | route(at(1000; 120))),
      (sig({blocking: false, expires_epoch: 1000}) | route(at(1000; 120))),
      (sig({}) | route(at(1000; 0)))
    ] | map([.rule, .route])')"
  [ "$out" = '[["C0","below"],["C5","desk"],["C4","desk"],["C4","desk"],["C4","desk"],["C0","below"],["C0","below"],["C0","below"],["C5","desk"],["C5","desk"],["C5","desk"],["hour","desk"],["hour","desk"],["C0","below"],["C5","desk"]]' ]
}

@test "parity: snapshot.jq, lanes.jq and todo.jq produce the exact same desk set on one fixture" {
  local rows inbox artifacts snap_in snap board todo
  rows='[
    {"id":"t-decide","short_id":"t-decide","title":"Pick cache","project":"shop","kind":"ship","backend":"subagent","state":"decision","live":"working","created":"2026-01-01T00:00:00Z","last":"decision: LRU or Redis?","last_at":"2026-01-02T00:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"t-blocked","short_id":"t-blocked","title":"Need sandbox key","project":"shop","kind":"ship","backend":"subagent","state":"blocked","live":"stopped","created":"2026-01-01T00:00:00Z","last":"blocked: sandbox key expired","last_at":"2026-01-02T01:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"t-failed","short_id":"t-failed","title":"Migration failed","project":"api","kind":"ship","backend":"subagent","state":"failed","live":"stopped","created":"2026-01-01T00:00:00Z","last":"failed: schema mismatch","last_at":"2026-01-02T02:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"t-review","short_id":"t-review","title":"Stock badge fix","project":"shop","kind":"ship","backend":"subagent","state":"review","live":"done","created":"2026-01-01T00:00:00Z","last":"done: PR ready","last_at":"2026-01-02T03:00:00Z","prs":[],"files":["report.md"],"has_report":true,"breaking":false,"in_focus":true,"held":false},
    {"id":"t-prompt","short_id":"t-prompt","title":"At a prompt","project":"shop","kind":"ship","backend":"hc:codex","state":"awaiting-input","live":"blocked","created":"2026-01-01T00:00:00Z","last":"agent: awaiting-input: allow edit?","last_at":"2026-01-02T04:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"t-working","short_id":"t-working","title":"Indexing","project":"shop","kind":"ship","backend":"subagent","state":"working","live":"working","created":"2026-01-01T00:00:00Z","last":"progress: halfway","last_at":"2026-01-02T05:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"t-silent","short_id":"t-silent","title":"Quiet worker","project":"shop","kind":"ship","backend":"command","state":"stopped-silent","live":"stopped","created":"2026-01-01T00:00:00Z","last":"progress: started","last_at":"2026-01-02T06:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"r-rev","short_id":"r-rev","title":"Review 1 of badge","project":"shop","kind":"scout","backend":"headless","state":"review","live":"done","review_of":"t-review","created":"2026-01-01T00:00:00Z","last":"done: Rework","last_at":"2026-01-02T07:00:00Z","prs":[],"files":["report.md"],"has_report":true,"breaking":false,"in_focus":true,"held":false},
    {"id":"r-fail","short_id":"r-fail","title":"Review 2 of badge","project":"shop","kind":"scout","backend":"headless","state":"failed","live":"stopped","review_of":"t-review","created":"2026-01-01T00:00:00Z","last":"failed: runner timed out","last_at":"2026-01-02T08:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"r-silent","short_id":"r-silent","title":"Review 3 of badge","project":"shop","kind":"scout","backend":"headless","state":"stopped-silent","live":"stopped","review_of":"t-review","created":"2026-01-01T00:00:00Z","last":"progress: reading diff","last_at":"2026-01-02T09:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"r-brk","short_id":"r-brk","title":"Review 4 breaking","project":"shop","kind":"scout","backend":"headless","state":"blocked","live":"stopped","review_of":"t-review","created":"2026-01-01T00:00:00Z","last":"blocked: [breaking] live secret exposed in diff","last_at":"2026-01-02T10:00:00Z","prs":[],"files":[],"has_report":false,"breaking":true,"in_focus":true,"held":false}
  ]'
  inbox='{
    "waiting": [{"short_id":"i-10a1","date":"2026-01-02","project":"shop","text":"Start the sale on Monday?","in_focus":true,"held":false}],
    "approvals": [{"short_id":null,"date":"2026-01-03","project":"shop","text":"ok to rotate the staging key"}],
    "relays": []
  }'
  artifacts='[
    {"ref":"i-10a1/launch-note","owner_type":"inbox","owner":"i-10a1","slug":"launch-note","title":"Launch note","kind":"message","project":"shop","created":"2026-01-02T01:00:00Z","updated":"2026-01-02T01:00:00Z","path":"/x/launch-note.md"},
    {"ref":"t-review/deploy-steps","owner_type":"task","owner":"t-review","slug":"deploy-steps","title":"Deploy steps","kind":"runbook","project":"shop","created":"2026-01-02T02:00:00Z","updated":"2026-01-02T02:00:00Z","path":"/x/deploy-steps.md"},
    {"ref":"t-working/standalone-msg","owner_type":"task","owner":"t-working","slug":"standalone-msg","title":"Status update to send","kind":"message","project":"shop","created":"2026-01-02T03:00:00Z","updated":"2026-01-02T03:00:00Z","path":"/x/standalone-msg.md"},
    {"ref":"t-gone/orphan-runbook","owner_type":"task","owner":"t-gone","slug":"orphan-runbook","title":"Cleanup steps","kind":"runbook","project":"api","created":"2026-01-02T04:00:00Z","updated":"2026-01-02T04:00:00Z","path":"/x/orphan-runbook.md"},
    {"ref":"t-review/summary-page","owner_type":"task","owner":"t-review","slug":"summary-page","title":"Summary page","kind":"page","project":"shop","created":"2026-01-02T05:00:00Z","updated":"2026-01-02T05:00:00Z","path":"/x/summary-page.html"},
    {"ref":"t-review/scratch-note","owner_type":"task","owner":"t-review","slug":"scratch-note","title":"Scratch note","kind":"note","project":"shop","created":"2026-01-02T06:00:00Z","updated":"2026-01-02T06:00:00Z","path":"/x/scratch-note.md"}
  ]'

  # A typed card linked to the blocked row's current ask folds into that row. A typed
  # card linked to the review row stays its own item. The three desks must agree.
  rows="$(jq -c '
    map(if .id == "t-blocked" then . + {ask: {id: "ev-t-blocked-10", line: "2026-01-02T01:00:00Z blocked: sandbox key expired", kind: "blocked"}}
        elif .id == "t-review" then . + {ask: {id: "ev-t-review-30", line: "2026-01-02T03:00:00Z done: PR ready", kind: "done"}}
        else . end)' <<<"$rows")"
  local cards='[
    {"id":"q-0b21","task":"t-blocked","type":"do","asked_by":"worker","asked_at":"2026-01-02T01:00:01Z","for":"ev-t-blocked-10","title":"Plug the lead back in","questions":[{"id":1,"text":"Plug the lead back in","type":"do","options":[]}],"answer":null},
    {"id":"q-0b22","task":"t-review","type":"do","asked_by":"worker","asked_at":"2026-01-02T03:00:01Z","for":"ev-t-review-30","title":"Shipped the bins.","questions":[{"id":1,"text":"Shipped the bins.","type":"do","options":[]}],"answer":null}
  ]'
  inbox="$(jq -c --argjson cards "$cards" '. + {cards: $cards}' <<<"$inbox")"
  snap_in="$(jq -nc --argjson rows "$rows" --argjson inbox "$inbox" --argjson artifacts "$artifacts" --argjson cards "$cards" '
    {home:"/h/acme",home_name:"acme",machine:"desk",version:"0.1.0",rows:$rows,inbox:$inbox,
     artifacts:$artifacts,cards:$cards,answers:{},tells:[],snoozes:{},focus:null,requests:[],initiatives:[],permits:[]}')"
  snap="$(jq -c -f "$REPO_ROOT/lib/app/snapshot.jq" <<<"$snap_in")"
  board="$(jq -c --argjson inbox "$inbox" --argjson prs '{}' --argjson hours 48 \
    --argjson artifacts "$artifacts" --argjson artifact_counts '{"open":6,"message":2,"runbook":2,"note":1,"page":1}' \
    --arg home "/h/acme" --arg home_name "acme" --arg version "0.1.0" --argjson focus null \
    --argjson permits '[]' --argjson permit_at 0 --argjson permit_hold 120 \
    --argjson asks '{"t-blocked":"ev-t-blocked-10","t-review":"ev-t-review-30"}' \
    -f "$REPO_ROOT/lib/lanes.jq" <<<"$rows")"
  todo="$(jq -c --argjson artifacts "$artifacts" -f "$REPO_ROOT/lib/todo.jq" <<<"$board")"

  local want='["i-10a1","q-0b22","r-brk","t-blocked","t-decide","t-failed","t-gone/orphan-runbook","t-review","t-working/standalone-msg"]'
  local snap_desk board_desk todo_desk
  snap_desk="$(jq -c '[.needs[] | if .type == "task" then .task else .id end] | sort' <<<"$snap")"
  board_desk="$(jq -c '[.lanes.needs_you[] | if .type == "inbox" then .short_id else .id end] | sort' <<<"$board")"
  todo_desk="$(jq -c '[.todo.items[] | .ref] | sort' <<<"$todo")"

  [ "$snap_desk" = "$want" ]
  [ "$board_desk" = "$want" ]
  [ "$todo_desk" = "$want" ]
  # The blocked row carries the linked card. That card is not a second desk item.
  [ "$(jq -r '.needs[] | select(.task == "t-blocked" and .type == "task") | .card' <<<"$snap")" = q-0b21 ]
  [ "$(jq '[.lanes.needs_you[] | select(.id == "q-0b21")] | length' <<<"$board")" -eq 0 ]
  [ "$(jq '[.todo.items[] | select(.ref == "q-0b21")] | length' <<<"$todo")" -eq 0 ]

  # B1: cold reviews stay in snapshot.tasks with review_of intact; non-breaking failed/blocked/decision
  # cold reviews get app status "waiting" (never "needs"); finished ones stay out of board lanes
  [ "$(jq -c '[.tasks[] | select(.review_of == "t-review") | .id] | sort' <<<"$snap")" = '["r-brk","r-fail","r-rev","r-silent"]' ]
  [ "$(jq -r '.tasks[] | select(.id == "r-fail") | [.status, .warning] | @tsv' <<<"$snap")" = $'waiting\tcold review (failed)' ]
  [ "$(jq -r '.tasks[] | select(.id == "r-brk") | .status' <<<"$snap")" = "needs" ]
  [ "$(jq -r '.lanes.ready | length' <<<"$board")" -eq 0 ]
  [ "$(jq '[.lanes[][] | select(.id == "r-rev")] | length' <<<"$board")" -eq 0 ]
  [ "$(jq -c '.lanes.needs_you[] | select(.id == "t-review") | [.reviews[].id] | sort' <<<"$board")" = '["r-brk","r-fail","r-rev","r-silent"]' ]
  [ "$(jq -r '.lanes.on_hold[] | select(.id == "r-fail") | .reason' <<<"$board")" = "cold review (failed)" ]
  [ "$(jq -r '.lanes.on_hold[] | select(.id == "r-silent") | .reason' <<<"$board")" = "stopped without reporting" ]
  # A5: awaiting-input leaves needs_you for in_progress on the board and working in the app
  [ "$(jq -r '.lanes.in_progress[] | select(.id == "t-prompt") | .reason' <<<"$board")" = "at a prompt (XO)" ]
  [ "$(jq -r '.tasks[] | select(.id == "t-prompt") | .status' <<<"$snap")" = "working" ]
  # E3: approvals stay off the desk while remaining in board.inbox.approvals
  [ "$(jq -r '.inbox.approvals | length' <<<"$board")" -eq 1 ]
  [ "$(jq '[.needs[] | select(.type == "approval")] | length' <<<"$snap")" -eq 0 ]
  # F1/F2: drafts owned by open asks fold inside those asks; unowned F2 drafts appear once on the board (not duplicated on their owner card)
  [ "$(jq -c '.needs[] | select(.id == "i-10a1") | .artifacts | map(.ref)' <<<"$snap")" = '["i-10a1/launch-note"]' ]
  [ "$(jq -c '.lanes.needs_you[] | select(.short_id == "i-10a1") | .artifacts | map(.ref)' <<<"$board")" = '["i-10a1/launch-note"]' ]
  [ "$(jq -c '.lanes.in_progress[] | select(.id == "t-working") | .artifacts' <<<"$board")" = '[]' ]
  [ "$(jq -c '.todo.items[] | select(.ref == "i-10a1") | .artifacts | map(.ref)' <<<"$todo")" = '["i-10a1/launch-note"]' ]
  [ "$(jq -c '.todo.items[] | select(.ref == "t-review") | .artifacts | map(.ref)' <<<"$todo")" = '["t-review/deploy-steps"]' ]
}

@test "gone cold: the rule in route.jq (13 days stays, 14 folds, a keep starts the age again), the same in snapshot and todo" {
  out="$(jq -nc -L "$REPO_ROOT/lib" '
    include "route";
    ("2026-03-01T00:00:00Z" | fromdateiso8601) as $now
    | def ago($d): $now - $d * 86400 | todate;
    [cold_days,
     ({cold_at: cold_at(ago(13); null)} | gone_cold($now)),
     ({cold_at: cold_at(ago(14); null)} | gone_cold($now)),
     # asked 20 days ago, kept today: back for 14 days, cold again on the 14th
     ({cold_at: cold_at(ago(20); ago(0))} | gone_cold($now), gone_cold($now + 13 * 86400), gone_cold($now + 14 * 86400)),
     # a keep older than the ask (a task asked again since) counts from the ask
     cold_at(ago(1); ago(30)) == cold_at(ago(1); null),
     cold_at(null; null), ({cold_at: null} | gone_cold($now)),
     ({ref: "i-1", kind: "inbox"} | cold_eligible), ({ref: "i-1", kind: "inbox", breaking: true} | cold_eligible),
     ({ref: null, kind: "approval"} | cold_eligible), ({ref: "p-1", kind: "permission"} | cold_eligible),
     kept_at_of({"t-1": ago(5), "ev-t-1-40": ago(3), "ev-t-10-9": ago(1)}; ["ev-t-1-90"]; "t-1") == ago(3)]')"
  [ "$out" = '[14,false,true,false,false,true,true,null,false,true,false,false,false,true]' ]

  # One desk, through the app's snapshot and chartroom todo: the same items have gone cold.
  local rows inbox artifacts kept snap board todo
  rows="$(jq -nc '(now | floor) as $n | def ago($d): $n - $d * 86400 | todate; [
    {id:"t-old",short_id:"t-old",title:"Old review",project:"shop",kind:"ship",backend:"subagent",state:"review",live:"done",created:ago(40),last:"done: report ready",last_at:ago(30),prs:[],files:["report.md"],has_report:true,breaking:false,in_focus:true,held:false},
    {id:"t-new",short_id:"t-new",title:"New decision",project:"shop",kind:"ship",backend:"subagent",state:"decision",live:"working",created:ago(2),last:"decision: A or B?",last_at:ago(1),prs:[],files:[],has_report:false,breaking:false,in_focus:true,held:false},
    {id:"t-kept",short_id:"t-kept",title:"Kept review",project:"shop",kind:"ship",backend:"subagent",state:"review",live:"done",created:ago(40),last:"done: report ready",last_at:ago(20),prs:[],files:["report.md"],has_report:true,breaking:false,in_focus:true,held:false}]')"
  inbox="$(jq -nc '(now | floor) as $n | def day($d): $n - $d * 86400 | todate | .[0:10]; {
    waiting: [{short_id:"i-0013",date:day(13),project:"shop",text:"Thirteen days old",in_focus:true,held:false},
              {short_id:"i-0015",date:day(15),project:"shop",text:"Fifteen days old",in_focus:true,held:false},
              {short_id:"i-0b0b",date:day(30),project:"shop",text:"[breaking] Old but breaking",in_focus:true,held:false}],
    approvals: [], relays: []}')"
  artifacts="$(jq -nc '(now | floor) as $n | def ago($d): $n - $d * 86400 | todate; [
    {ref:"t-gone/old-runbook",owner_type:"task",owner:"t-gone",slug:"old-runbook",title:"Old steps",kind:"runbook",project:"shop",created:ago(30),updated:ago(30),path:"/x/old-runbook.md"}]')"
  kept="$(jq -nc '{"t-kept": (now | todate)}')"
  snap="$(jq -nc --argjson rows "$rows" --argjson inbox "$inbox" --argjson artifacts "$artifacts" --argjson kept "$kept" '
    {home:"/h/acme",home_name:"acme",machine:"desk",version:"0.1.0",rows:$rows,inbox:$inbox,artifacts:$artifacts,
     cards:[],answers:{},tells:[],snoozes:{},kept:$kept,focus:null,requests:[],initiatives:[],permits:[]}' |
    jq -c -f "$REPO_ROOT/lib/app/snapshot.jq")"
  board="$(jq -c --argjson inbox "$inbox" --argjson prs '{}' --argjson hours 48 \
    --argjson artifacts "$artifacts" --argjson artifact_counts '{"open":1,"runbook":1}' \
    --arg home "/h/acme" --arg home_name "acme" --arg version "0.1.0" --argjson focus null \
    -f "$REPO_ROOT/lib/lanes.jq" <<<"$rows")"
  todo="$(jq -c --argjson artifacts "$artifacts" --argjson kept "$kept" -f "$REPO_ROOT/lib/todo.jq" <<<"$board")"
  local want='["i-0015","t-gone/old-runbook","t-old"]'
  [ "$(jq -c '[.needs[] | select(.cold_at != null and (.cold_at | fromdateiso8601) <= now) | if .type == "task" then .task else .id end] | sort' <<<"$snap")" = "$want" ]
  [ "$(jq -c '[.todo.items[] | select(.cold) | .ref] | sort' <<<"$todo")" = "$want" ]
  [ "$(jq -r '.counts.cold' <<<"$snap")" = 3 ]
  [ "$(jq -r '.todo.cold' <<<"$todo")" = 3 ]
  # what was kept counts from its keep; a breaking item never folds
  [ "$(jq -r '.needs[] | select(.task == "t-kept") | .kept_at != null and .cold_at > (now | todate)' <<<"$snap")" = true ]
  [ "$(jq -r '.needs[] | select(.id == "i-0b0b") | .cold_at' <<<"$snap")" = null ]
  [ "$(jq -r '.todo.items[] | select(.ref == "i-0b0b") | .cold_at' <<<"$todo")" = null ]
  # todo lists what has gone cold last
  [ "$(jq -c '[.todo.items[] | .cold]' <<<"$todo")" = '[false,false,false,false,true,true,true]' ]
}

@test "gone cold: never a story approval (an initiative 20 days old, a story proposed now); a task's keep reaches only its own asks" {
  local snap ago20 ago1
  ago20="$(jq -rn 'now - 20 * 86400 | todate')"; ago1="$(jq -rn 'now - 86400 | todate')"
  # the initiative is 20 days old, its story was proposed now; a card about task t-fix was asked 20
  # days ago, and t-fix itself was kept a day ago
  snap="$(jq -nc --arg a20 "$ago20" --arg a1 "$ago1" '
    {home:"/h/acme",home_name:"acme",machine:"desk",version:"0.1.0",rows:[],inbox:{waiting:[],approvals:[],relays:[]},
     artifacts:[],answers:{},tells:[],snoozes:{},focus:null,requests:[],permits:[],
     initiatives:[{id:"in-0c01",name:"Faster search",created:$a20,progress:{proposed:1}}],
     cards:[{id:"q-0c01",title:"Which index?",project:"shop",task:"t-fix",asked_at:$a20,questions:[{id:1,text:"One index or two?"}],answer:null}],
     kept:{"t-fix":$a1}}' | jq -c -f "$REPO_ROOT/lib/app/snapshot.jq")"
  [ "$(jq -c '.needs[] | select(.kind == "stories") | [.ref, .cold_at]' <<<"$snap")" = '["stories-in-0c01",null]' ]
  # the card is not the task: the task's keep is not the card's, so the card has gone cold
  [ "$(jq -c '.needs[] | select(.ref == "q-0c01") | [.kept_at, (.cold_at <= (now | todate))]' <<<"$snap")" = '[null,true]' ]
  [ "$(jq -r '.counts.cold' <<<"$snap")" = 1 ]
  # a task's own asks are ev-<task>-<offset>: a task whose id extends this one is someone else
  [ "$(jq -nc -L "$REPO_ROOT/lib" 'include "route";
    [kept_at_of({"ev-fix-2-120": "2026-03-01T00:00:00Z"}; ["ev-fix-77"]; "fix"),
     kept_at_of({"ev-fix-120": "2026-03-01T00:00:00Z"}; ["ev-fix-77"]; "fix"),
     kept_at_of({"fix-2": "2026-03-01T00:00:00Z"}; ["ev-fix-77"]; "fix")]')" = '[null,"2026-03-01T00:00:00Z",null]' ]
  # a drop (todo drop on a task, its ask or a card) holds for the item it was made on: a task's own
  # asks find it as a keep is found, a newer ask does not, and a card is only its own
  [ "$(jq -nc -L "$REPO_ROOT/lib" 'include "route";
    {"fix": {at: "2026-03-02T00:00:00Z", told: "cm-0d01"}} as $d
    | [drop_of($d; ["ev-fix-77"]; "fix"; "2026-03-01T00:00:00Z").told,
       drop_of($d; ["ev-fix-90"]; "fix"; "2026-03-03T00:00:00Z"),
       drop_of($d; ["ev-fix-2-90"]; "fix-2"; "2026-03-01T00:00:00Z"),
       drop_of($d; ["q-0c01"]; null; "2026-03-01T00:00:00Z")]')" = '["cm-0d01",null,null,null]' ]
}

@test "gone cold: an item still in the push's hold carries kept_at and cold_at as Needs me's do (a card never goes cold)" {
  local now snap
  now="$(date +%s)"
  snap="$(jq -nc --argjson now "$now" '
    {home:"/h/acme",home_name:"acme",machine:"desk",version:"0.1.0",now:$now,hold:120,
     inbox:{waiting:[],approvals:[],relays:[]},artifacts:[],cards:[],answers:{},tells:[],snoozes:{},
     kept:{},focus:null,requests:[],initiatives:[],
     rows:[{id:"t-work",short_id:"t-work",title:"Work",project:"shop",state:"working",live:"working",prs:[]}],
     permits:[{id:"p-0c01",task:"t-work",created:"2026-01-01T00:00:00Z",created_epoch:$now,
               expires_epoch:($now + 900),blocking:true,tool:"Bash",input:{command:"git status"},
               desc:"Bash",cwd:"/w",why:"look",rule:"commander:elsewhere",reason:"outside",
               pattern:"git status:*",state:"open",escalated:null}]}' | jq -c -f "$REPO_ROOT/lib/app/snapshot.jq")"
  [ "$(jq -c '[.holding[] | [.id, has("kept_at"), has("cold_at"), .kept_at, .cold_at]]' <<<"$snap")" = '[["p-0c01",true,true,null,null]]' ]
  [ "$(jq -c '[.counts.cold, .cold_days, (.needs | map(select(.kind == "permission")) | length)]' <<<"$snap")" = '[0,14,0]' ]
}

@test "parity: permission cards, posted cards, stories, untagged inbox and focus mode" {
  local now rows inbox artifacts focus permits cards initiatives snap_in snap board todo
  now="$(date +%s)"
  focus='{"projects":["shop"],"scope":[],"since":"2026-01-01T00:00:00Z","until":null}'
  rows='[
    {"id":"t-work","short_id":"t-work","title":"Running job","project":"shop","kind":"ship","backend":"hc:claude","state":"working","live":"working","created":"2026-01-01T00:00:00Z","last":"progress: going","last_at":"2026-01-02T00:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"t-dec","short_id":"t-dec","title":"Push branch","project":"shop","kind":"ship","backend":"hc:claude","state":"decision","live":"working","created":"2026-01-01T00:00:00Z","last":"decision: push?","last_at":"2026-01-02T01:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"t-api-prompt","short_id":"t-api-prompt","title":"API prompt","project":"api","kind":"ship","backend":"hc:codex","state":"awaiting-input","live":"blocked","created":"2026-01-01T00:00:00Z","last":"agent: awaiting-input: allow?","last_at":"2026-01-02T02:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":false,"held":false}
  ]'
  inbox='{
    "waiting": [
      {"short_id":"i-20b1","date":"2026-01-02","project":"shop","text":"Approve copy?","in_focus":true,"held":false},
      {"short_id":null,"date":"2026-01-02","project":"shop","text":"Untagged note","in_focus":true,"held":false}
    ],
    "approvals": [],
    "relays": []
  }'
  artifacts='[
    {"ref":"t-work/note","owner_type":"task","owner":"t-work","slug":"note","title":"Working task draft","kind":"message","project":"shop","created":"2026-01-02T01:00:00Z","updated":"2026-01-02T01:00:00Z","path":"/x/note.md"},
    {"ref":"t-work/pg","owner_type":"task","owner":"t-work","slug":"pg","title":"Working task page","kind":"page","project":"shop","created":"2026-01-02T01:30:00Z","updated":"2026-01-02T01:30:00Z","path":"/x/pg.html"},
    {"ref":"t-dec/steps","owner_type":"task","owner":"t-dec","slug":"steps","title":"Push steps","kind":"runbook","project":"shop","created":"2026-01-02T02:00:00Z","updated":"2026-01-02T02:00:00Z","path":"/x/steps.md"},
    {"ref":"t-old/api-draft","owner_type":"task","owner":"t-old","slug":"api-draft","title":"API release note","kind":"message","project":"api","created":"2026-01-02T03:00:00Z","updated":"2026-01-02T03:00:00Z","path":"/x/api-draft.md"}
  ]'
  permits="$(jq -nc --argjson now "$now" '[
    {id:"p-work",task:"t-work",created:"2026-01-02T00:05:00Z",created_epoch:$now,expires_epoch:($now+300),blocking:true,tool:"Bash",input:{command:"git push"},desc:"Bash",cwd:"/w",why:"push",rule:"commander:outward",reason:"git-push",pattern:"git push:*",state:"open"},
    {id:"p-dec",task:"t-dec",created:"2026-01-02T01:05:00Z",created_epoch:$now,expires_epoch:($now+300),blocking:true,tool:"Bash",input:{command:"git push"},desc:"Bash",cwd:"/w",why:"push",rule:"commander:outward",reason:"git-push",pattern:"git push:*",state:"open"}
  ]')"
  cards="$(jq -nc --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '[
    {id:"q-1111",title:"Scope check",project:"shop",asked_at:"2026-01-02T04:00:00Z",questions:[{id:1,text:"Ship now?"}],answer:null},
    {id:"q-2222",title:"Refund window",project:"shop",asked_at:$at,questions:[{id:1,text:"How long?"}],answer:{at:$at,via:"terminal",withdrawn:false,words:"30 days"}},
    {id:"q-3333",title:"Old copy",project:"shop",asked_at:$at,questions:[{id:1,text:"Keep it?"}],answer:{at:$at,via:"terminal",withdrawn:true,words:"withdrawn"}}
  ]')"
  answers="$(jq -c '[.[] | select(.answer != null) | {key: .id, value: .answer}] | from_entries' <<<"$cards")"
  initiatives='[{"id":"in-1111","name":"Checkout","created":"2026-01-02T05:00:00Z","progress":{"proposed":2}}]'

  snap_in="$(jq -nc --argjson rows "$rows" --argjson inbox "$inbox" --argjson artifacts "$artifacts" \
    --argjson focus "$focus" --argjson permits "$permits" --argjson cards "$cards" --argjson answers "$answers" --argjson initiatives "$initiatives" '
    {home:"/h/acme",home_name:"acme",machine:"desk",version:"0.1.0",rows:$rows,inbox:$inbox,
     artifacts:$artifacts,cards:$cards,answers:$answers,tells:[],snoozes:{},focus:$focus,requests:[],initiatives:$initiatives,permits:$permits}')"
  snap="$(jq -c -f "$REPO_ROOT/lib/app/snapshot.jq" <<<"$snap_in")"
  board="$(jq -c --argjson inbox "$(jq -c --argjson cards "$cards" --argjson initiatives "$initiatives" '. + {cards: $cards, initiatives: $initiatives}' <<<"$inbox")" --argjson prs '{}' --argjson hours 48 \
    --argjson artifacts "$artifacts" --argjson artifact_counts '{"open":3,"message":2,"runbook":1,"note":0,"page":0}' \
    --arg home "/h/acme" --arg home_name "acme" --arg version "0.1.0" --argjson focus "$focus" \
    --argjson permits "$permits" --argjson permit_at "$now" --argjson permit_hold 120 \
    -f "$REPO_ROOT/lib/lanes.jq" <<<"$rows")"
  todo="$(jq -c --argjson artifacts "$artifacts" -f "$REPO_ROOT/lib/todo.jq" <<<"$board")"

  # A working task with an open blocking permission card does NOT swallow or duplicate its draft (nor attach pages).
  # The card is still inside the hold, so it is off Needs me, the board and todo. The decision stays.
  [ "$(jq -c '[.needs[] | select(.type == "artifact") | .id] | sort' <<<"$snap")" = '["t-old/api-draft","t-work/note"]' ]
  [ "$(jq -c '[.lanes.needs_you[] | select(.type == "artifact") | .id] | sort' <<<"$board")" = '["t-old/api-draft","t-work/note"]' ]
  [ "$(jq -c '[.todo.items[] | select(.type == "artifact") | .ref] | sort' <<<"$todo")" = '["t-old/api-draft","t-work/note"]' ]
  [ "$(jq '[.needs[] | select(.permit == "p-work")] | length' <<<"$snap")" -eq 0 ]
  [ "$(jq -c '.holding[] | select(.permit == "p-work") | .artifacts' <<<"$snap")" = '[]' ]
  [ "$(jq '[.lanes.needs_you[] | select(.type == "permit")] | length' <<<"$board")" -eq 0 ]
  [ "$(jq '[.todo.items[] | select(.type == "permit")] | length' <<<"$todo")" -eq 0 ]
  [ "$(jq '[.lanes.needs_you[] | select(.id == "t-dec")] | length' <<<"$board")" -eq 1 ]

  # A decision task's draft folds identically on the board and todo, and rides on its permission card.
  # During the hold the card is in holding and the decision stays on Needs me, as the board and todo list it.
  [ "$(jq -c '.holding[] | select(.permit == "p-dec") | .artifacts | map(.ref)' <<<"$snap")" = '["t-dec/steps"]' ]
  [ "$(jq -c '[.needs[] | select(.task == "t-dec" and .type == "task") | .id]' <<<"$snap")" = '["t-dec"]' ]
  [ "$(jq -c '.lanes.needs_you[] | select(.id == "t-dec") | .artifacts | map(.ref)' <<<"$board")" = '["t-dec/steps"]' ]
  [ "$(jq -c '.todo.items[] | select(.ref == "t-dec") | .artifacts | map(.ref)' <<<"$todo")" = '["t-dec/steps"]' ]

  # Focus mode: out-of-focus unowned draft is held identically in app, board and todo; in-focus is not
  [ "$(jq -r '.needs[] | select(.id == "t-old/api-draft") | .held' <<<"$snap")" = true ]
  [ "$(jq -r '.lanes.needs_you[] | select(.id == "t-old/api-draft") | .held' <<<"$board")" = true ]
  [ "$(jq -r '.todo.items[] | select(.ref == "t-old/api-draft") | .held' <<<"$todo")" = true ]
  [ "$(jq -r '.needs[] | select(.id == "t-work/note") | .held' <<<"$snap")" = false ]
  [ "$(jq -r '.counts.held' <<<"$snap")" -eq 1 ]
  [ "$(jq -r '.focus.held' <<<"$board")" -eq 1 ]
  [ "$(jq -r '.todo.held' <<<"$todo")" -eq 1 ]

  # The three desks list the same ids. An untagged inbox line stays on the board and todo
  # (snapshot needs a tag) and is the one id dropped from the comparison.
  local desk_ids='["i-20b1","q-1111","stories-in-1111","t-dec","t-old/api-draft","t-work/note"]'
  # Needs me keeps an answered card for 48 hours and marks it sent. The board and todo list
  # only the open card, so the desk set is Needs me with sent left out.
  [ "$(jq -c '[.needs[] | select(.sent == null) | .id] | sort' <<<"$snap")" = "$desk_ids" ]
  [ "$(jq -c '[.needs[] | select(.id == "q-2222" or .id == "q-3333") | select(.sent != null) | .id] | sort' <<<"$snap")" = '["q-2222","q-3333"]' ]
  [ "$(jq -r '.needs[] | select(.id == "q-2222") | .sent.withdrawn' <<<"$snap")" = false ]
  [ "$(jq -r '.needs[] | select(.id == "q-3333") | .sent.withdrawn' <<<"$snap")" = true ]
  [ "$(jq -c '[.lanes.needs_you[] | if .type == "inbox" then .short_id else .id end | select(. != null)] | sort' <<<"$board")" = "$desk_ids" ]
  [ "$(jq -c '[.lanes.needs_you[] | select(.type == "card") | .id]' <<<"$board")" = '["q-1111"]' ]
  [ "$(jq -c '[.todo.items[].ref | select(. != null)] | sort' <<<"$todo")" = "$desk_ids" ]
  [ "$(jq -c '[.todo.items[] | select(.type == "card") | .ref]' <<<"$todo")" = '["q-1111"]' ]
  [ "$(jq '[.needs[] | select(.type == "inbox")] | length' <<<"$snap")" -eq 1 ]
  [ "$(jq '[.lanes.needs_you[] | select(.type == "inbox")] | length' <<<"$board")" -eq 2 ]
  [ "$(jq '[.todo.items[] | select(.type == "inbox")] | length' <<<"$todo")" -eq 2 ]

  # A drop newer than the ask leaves that task off all three. A drop record for an
  # inbox ref does not: nothing writes one, and the tagged line stays. The untagged
  # line has no ref, so it stays. The card still inside the hold stays there.
  local drops remain
  drops='{"t-dec":{"at":"2026-01-03T00:00:00Z","via":"terminal","told":"cm-d1","words":"dropped"},"i-20b1":{"at":"2026-01-03T00:00:00Z","via":"terminal","told":"cm-d2","words":"dropped"}}'
  remain='["i-20b1","q-1111","stories-in-1111","t-old/api-draft","t-work/note"]'
  snap_in="$(jq -nc --argjson rows "$rows" --argjson inbox "$inbox" --argjson artifacts "$artifacts" \
    --argjson focus "$focus" --argjson permits "$permits" --argjson cards "$cards" --argjson answers "$answers" --argjson initiatives "$initiatives" --argjson drops "$drops" '
    {home:"/h/acme",home_name:"acme",machine:"desk",version:"0.1.0",rows:$rows,inbox:$inbox,
     artifacts:$artifacts,cards:$cards,answers:$answers,tells:[],snoozes:{},drops:$drops,focus:$focus,requests:[],initiatives:$initiatives,permits:$permits}')"
  snap="$(jq -c -f "$REPO_ROOT/lib/app/snapshot.jq" <<<"$snap_in")"
  board="$(jq -c --argjson inbox "$(jq -c --argjson cards "$cards" --argjson initiatives "$initiatives" '. + {cards: $cards, initiatives: $initiatives}' <<<"$inbox")" --argjson prs '{}' --argjson hours 48 \
    --argjson artifacts "$artifacts" --argjson artifact_counts '{"open":3,"message":2,"runbook":1,"note":0,"page":0}' \
    --arg home "/h/acme" --arg home_name "acme" --arg version "0.1.0" --argjson focus "$focus" \
    --argjson permits "$permits" --argjson permit_at "$now" --argjson permit_hold 120 \
    --argjson drops "$drops" \
    -f "$REPO_ROOT/lib/lanes.jq" <<<"$rows")"
  todo="$(jq -c --argjson artifacts "$artifacts" --argjson drops "$drops" -f "$REPO_ROOT/lib/todo.jq" <<<"$board")"
  [ "$(jq -c '[.needs[] | select(.sent == null) | .id] | sort' <<<"$snap")" = "$remain" ]
  [ "$(jq -c '[.needs[] | select(.sent.dropped == true) | .id] | sort' <<<"$snap")" = '["t-dec"]' ]
  [ "$(jq -c '[.lanes.needs_you[] | if .type == "inbox" then .short_id else .id end | select(. != null)] | sort' <<<"$board")" = "$remain" ]
  [ "$(jq '[.lanes.needs_you[] | select(.type == "inbox" and .short_id == null)] | length' <<<"$board")" -eq 1 ]
  [ "$(jq -c '[.todo.items[].ref | select(. != null)] | sort' <<<"$todo")" = "$remain" ]
  [ "$(jq -c '.holding[] | select(.permit == "p-dec") | .permit' <<<"$snap")" = '"p-dec"' ]
}

@test "end-to-end: status_rows carries review_of, parent ticket lists reviews, and CLI snapshot, board and todo agree" {
  local parent rev_done rev_fail rev_brk work tag snap board todo
  parent="$(TITLE="Ship badge" new_task --backend command --command true)"
  set_meta "$parent" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$parent" done "PR ready" >/dev/null

  rev_done="$(TITLE="Cold review 1" new_task --kind scout --backend command --command true)"
  set_meta "$rev_done" ".dispatched = \"2026-01-01T00:00:00Z\" | .review_of = \"$parent\""
  cr event "$rev_done" done "Verdict: Rework" >/dev/null

  rev_fail="$(TITLE="Cold review 2" new_task --kind scout --backend command --command true)"
  set_meta "$rev_fail" ".dispatched = \"2026-01-01T00:00:00Z\" | .review_of = \"$parent\""
  cr event "$rev_fail" failed "runner failed" >/dev/null

  rev_brk="$(TITLE="Cold review breaking" new_task --kind scout --backend command --command true)"
  set_meta "$rev_brk" ".dispatched = \"2026-01-01T00:00:00Z\" | .review_of = \"$parent\""
  cr event "$rev_brk" blocked --breaking "live credential exposed" >/dev/null

  work="$(TITLE="Background job" new_task --backend command --command true)"
  set_meta "$work" '.dispatched = "2026-01-01T00:00:00Z"'

  tag="$(cr inbox add --project shop "Send the release note?")"
  printf '\n## Approvals given in chat, not yet in a brief\n- 2026-01-03 — ok to ship patch releases\n' >>"$CHARTROOM_HOME/inbox.md"
  cr artifact add "$tag" --kind message --title "Release note" - <<<"hello" >/dev/null
  cr artifact add "$work" --kind runbook --title "Cleanup steps" - <<<"make clean" >/dev/null

  local psid rbsid wsid
  psid="$(cr status --json | jq -r --arg id "$parent" '.[] | select(.id == $id) | .short_id')"
  rbsid="$(cr status --json | jq -r --arg id "$rev_brk" '.[] | select(.id == $id) | .short_id')"
  wsid="$(cr status --json | jq -r --arg id "$work" '.[] | select(.id == $id) | .short_id')"
  [ "$(cr status --json | jq -r --arg id "$rev_done" '.[] | select(.id == $id) | .review_of')" = "$parent" ]

  snap="$(cr app snapshot --json)"
  board="$(cr board --json)"
  todo="$(cr todo --json)"

  local want_snap want_todo
  want_snap="$(jq -nc --arg p "$parent" --arg rb "$rev_brk" --arg t "$tag" --arg a "$wsid/cleanup-steps" '[$p, $rb, $t, $a] | sort')"
  want_todo="$(jq -nc --arg p "$psid" --arg rb "$rbsid" --arg t "$tag" --arg a "$wsid/cleanup-steps" '[$p, $rb, $t, $a] | sort')"

  [ "$(jq -c '[.needs[] | if .type == "task" then .task else .id end] | sort' <<<"$snap")" = "$want_snap" ]
  [ "$(jq -c '[.lanes.needs_you[] | if .type == "inbox" then .short_id else .id end] | sort' <<<"$board")" = "$want_snap" ]
  [ "$(jq -c '[.items[] | .ref] | sort' <<<"$todo")" = "$want_todo" ]
  [ "$(jq -c --arg t "$tag" '.items[] | select(.ref == $t) | .artifacts | map(.ref)' <<<"$todo")" = "[\"$tag/release-note\"]" ]

  # Non-breaking cold reviews stay visible on their parent's ticket and board card; finished ones stay out of on_hold and ready
  [ "$(cr app task "$parent" --json | jq -c '[.reviews[].id] | sort')" = "$(jq -nc --arg a "$rev_done" --arg b "$rev_fail" --arg c "$rev_brk" '[$a, $b, $c] | sort')" ]
  [ "$(cr app task "$rev_fail" --json | jq -r '[.status, .warning] | @tsv')" = $'waiting\tcold review (failed)' ]
  [ "$(cr app task "$rev_brk" --json | jq -r '.status')" = "needs" ]
  [ "$(jq '.lanes.ready | length' <<<"$board")" -eq 0 ]
  [ "$(jq --arg id "$rev_done" '[.lanes[][] | select(.id == $id)] | length' <<<"$board")" -eq 0 ]
  [ "$(jq -c --arg id "$parent" '.lanes.needs_you[] | select(.id == $id) | [.reviews[].id] | sort' <<<"$board")" = "$(jq -nc --arg a "$rev_done" --arg b "$rev_fail" --arg c "$rev_brk" '[$a, $b, $c] | sort')" ]
  [ "$(jq -r --arg id "$rev_fail" '.lanes.on_hold[] | select(.id == $id) | .reason' <<<"$board")" = "cold review (failed)" ]
  # Terminal board text shows cold reviews under their parent card and shows unowned F2 drafts only once
  local btxt
  btxt="$(cr board --no-color)"
  grep -qE "^  $psid .*\[reviews: .*(review|failed)" <<<"$btxt"
  [ "$(grep -c "$wsid/cleanup-steps" <<<"$btxt")" -eq 1 ]

  # Focus mode does not hold non-breaking cold reviews, and status/board/todo/app agree on held count
  cr focus other >/dev/null
  [ "$(cr status --json | jq -r --arg id "$rev_done" '.[] | select(.id == $id) | .held')" = false ]
  [ "$(cr status --json | jq -r --arg id "$rev_brk" '.[] | select(.id == $id) | .held')" = false ]
  local st_held b_held t_held a_held
  st_held="$(cr status | sed -n '1s/.* · \([0-9]*\) held.*/\1/p')"
  b_held="$(cr board --json | jq -r '.focus.held')"
  t_held="$(cr todo --json | jq -r '.held')"
  a_held="$(cr app snapshot --json | jq -r '.counts.held')"
  [ "$st_held" = "$b_held" ]
  [ "$b_held" = "$t_held" ]
  [ "$t_held" = "$a_held" ]
}

@test "breaking draft on a held open ask reaches the desk unheld, and awaiting-input ask kind maps to input" {
  local focus rows inbox artifacts snap_in snap board todo
  focus='{"projects":["shop"],"scope":[],"since":"2026-01-01T00:00:00Z","until":null}'
  rows='[
    {"id":"t-held","short_id":"t-held","title":"Held API ask","project":"api","kind":"ship","backend":"subagent","state":"decision","live":"working","created":"2026-01-01T00:00:00Z","last":"decision: pick option","last_at":"2026-01-02T00:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":false,"held":true},
    {"id":"t-blk-in","short_id":"t-blk-in","title":"Blocked at prompt","project":"shop","kind":"ship","backend":"hc:codex","state":"blocked","live":"blocked","created":"2026-01-01T00:00:00Z","last":"blocked: needs creds","last_at":"2026-01-02T01:00:00Z","ask":{"id":"ev-t-blk-in-1","kind":"awaiting-input","line":"2026-01-02T01:00:00Z agent: awaiting-input: allow?"},"prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"t-prompt","short_id":"t-prompt","title":"Pure prompt","project":"shop","kind":"ship","backend":"hc:codex","state":"awaiting-input","live":"blocked","created":"2026-01-01T00:00:00Z","last":"agent: awaiting-input: allow?","last_at":"2026-01-02T02:00:00Z","ask":{"id":"ev-t-prompt-1","kind":"awaiting-input","line":"2026-01-02T02:00:00Z agent: awaiting-input: allow?"},"prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false}
  ]'
  inbox='{"waiting":[],"approvals":[],"relays":[]}'
  artifacts='[
    {"ref":"t-held/outage","owner_type":"task","owner":"t-held","slug":"outage","title":"[breaking] Send outage notice","kind":"message","project":"api","created":"2026-01-02T03:00:00Z","updated":"2026-01-02T03:00:00Z","path":"/x/outage.md"},
    {"ref":"t-held/normal","owner_type":"task","owner":"t-held","slug":"normal","title":"Follow-up note","kind":"message","project":"api","created":"2026-01-02T03:05:00Z","updated":"2026-01-02T03:05:00Z","path":"/x/normal.md"}
  ]'
  snap_in="$(jq -nc --argjson rows "$rows" --argjson inbox "$inbox" --argjson artifacts "$artifacts" --argjson focus "$focus" '
    {home:"/h/acme",home_name:"acme",machine:"desk",version:"0.1.0",rows:$rows,inbox:$inbox,
     artifacts:$artifacts,cards:[],answers:{},tells:[],snoozes:{},focus:$focus,requests:[],initiatives:[],permits:[]}')"
  snap="$(jq -c -f "$REPO_ROOT/lib/app/snapshot.jq" <<<"$snap_in")"
  board="$(jq -c --argjson inbox "$inbox" --argjson prs '{}' --argjson hours 48 \
    --argjson artifacts "$artifacts" --argjson artifact_counts '{"open":2,"message":2,"runbook":0,"note":0,"page":0}' \
    --arg home "/h/acme" --arg home_name "acme" --arg version "0.1.0" --argjson focus "$focus" \
    --argjson permits '[]' --argjson permit_at 0 --argjson permit_hold 120 \
    -f "$REPO_ROOT/lib/lanes.jq" <<<"$rows")"
  todo="$(jq -c --argjson artifacts "$artifacts" -f "$REPO_ROOT/lib/todo.jq" <<<"$board")"

  # A20: [breaking] draft leads the desk unheld across all three surfaces, while the non-breaking draft stays folded
  [ "$(jq -r '.needs[0] | [.id, .breaking, .held] | @tsv' <<<"$snap")" = $'t-held/outage\ttrue\tfalse' ]
  [ "$(jq -r '.lanes.needs_you[0] | [.id, .breaking, .held] | @tsv' <<<"$board")" = $'t-held/outage\ttrue\tfalse' ]
  [ "$(jq -r '.todo.items[0] | [.ref, .breaking, .held] | @tsv' <<<"$todo")" = $'t-held/outage\ttrue\tfalse' ]
  [ "$(jq -c '.needs[] | select(.task == "t-held") | .artifacts | map(.ref)' <<<"$snap")" = '["t-held/normal"]' ]
  [ "$(jq -c '.lanes.needs_you[] | select(.id == "t-held") | .artifacts | map(.ref)' <<<"$board")" = '["t-held/normal"]' ]
  [ "$(jq -c '.todo.items[] | select(.ref == "t-held") | .artifacts | map(.ref)' <<<"$todo")" = '["t-held/normal"]' ]
  [ "$(jq -c '.tasks[] | select(.id == "t-held") | .artifacts | map(.ref) | sort' <<<"$snap")" = '["t-held/normal","t-held/outage"]' ]

  # awaiting-input ask kind still maps to "input" for blocked tasks, while state == awaiting-input stays off Needs me
  [ "$(jq -r '.needs[] | select(.task == "t-blk-in") | .kind' <<<"$snap")" = "input" ]
  [ "$(jq '[.needs[] | select(.task == "t-prompt")] | length' <<<"$snap")" -eq 0 ]
}

@test "focus parity: a draft owned by a finished cold review has the same held state in app, board and todo" {
  local focus rows inbox artifacts snap_in snap board todo
  focus='{"projects":["shop"],"scope":["IR-6"],"since":"2026-01-01T00:00:00Z","until":null}'
  rows='[
    {"id":"r-in","short_id":"r-in","title":"Cold review: Fix IR-6 outage","project":"shop","kind":"scout","backend":"headless","state":"review","live":"done","review_of":"t-parent-gone","created":"2026-01-01T00:00:00Z","last":"done: Ship","last_at":"2026-01-02T00:00:00Z","prs":[],"files":[],"has_report":true,"breaking":false,"in_focus":true,"held":false},
    {"id":"r-out","short_id":"r-out","title":"Cold review: Other work","project":"shop","kind":"scout","backend":"headless","state":"review","live":"done","review_of":"t-parent-gone","created":"2026-01-01T00:00:00Z","last":"done: Ship","last_at":"2026-01-02T01:00:00Z","prs":[],"files":[],"has_report":true,"breaking":false,"in_focus":false,"held":false}
  ]'
  inbox='{"waiting":[],"approvals":[],"relays":[]}'
  artifacts='[
    {"ref":"r-in/follow-up","owner_type":"task","owner":"r-in","slug":"follow-up","title":"Follow-up message","kind":"message","project":"shop","created":"2026-01-02T02:00:00Z","updated":"2026-01-02T02:00:00Z","path":"/x/follow-up.md"},
    {"ref":"r-out/other-note","owner_type":"task","owner":"r-out","slug":"other-note","title":"Other message","kind":"message","project":"shop","created":"2026-01-02T03:00:00Z","updated":"2026-01-02T03:00:00Z","path":"/x/other-note.md"}
  ]'
  snap_in="$(jq -nc --argjson rows "$rows" --argjson inbox "$inbox" --argjson artifacts "$artifacts" --argjson focus "$focus" '
    {home:"/h/acme",home_name:"acme",machine:"desk",version:"0.1.0",rows:$rows,inbox:$inbox,
     artifacts:$artifacts,cards:[],answers:{},tells:[],snoozes:{},focus:$focus,requests:[],initiatives:[],permits:[]}')"
  snap="$(jq -c -f "$REPO_ROOT/lib/app/snapshot.jq" <<<"$snap_in")"
  board="$(jq -c --argjson inbox "$inbox" --argjson prs '{}' --argjson hours 48 \
    --argjson artifacts "$artifacts" --argjson artifact_counts '{"open":2,"message":2,"runbook":0,"note":0,"page":0}' \
    --arg home "/h/acme" --arg home_name "acme" --arg version "0.1.0" --argjson focus "$focus" \
    --argjson permits '[]' --argjson permit_at 0 --argjson permit_hold 120 \
    -f "$REPO_ROOT/lib/lanes.jq" <<<"$rows")"
  todo="$(jq -c --argjson artifacts "$artifacts" -f "$REPO_ROOT/lib/todo.jq" <<<"$board")"

  local want='[["r-in/follow-up",false],["r-out/other-note",true]]'
  [ "$(jq -c '[.needs[] | [.id, .held]] | sort' <<<"$snap")" = "$want" ]
  [ "$(jq -c '[.lanes.needs_you[] | [.id, .held]] | sort' <<<"$board")" = "$want" ]
  [ "$(jq -c '[.todo.items[] | [.ref, .held]] | sort' <<<"$todo")" = "$want" ]
  [ "$(jq -r '.counts.held' <<<"$snap")" -eq 1 ]
  [ "$(jq -r '.focus.held' <<<"$board")" -eq 1 ]
  [ "$(jq -r '.todo.held' <<<"$todo")" -eq 1 ]
}

@test "focus --scope held count agrees across status, board, todo and app for a draft on a recently closed in-scope task" {
  local closed_t
  closed_t="$(TITLE="Fix IR-006 outage" new_task --backend command --command true)"
  set_meta "$closed_t" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$closed_t" done "fixed" >/dev/null
  cr artifact add "$closed_t" --kind message --title "Send status update" - <<<"all clear" >/dev/null
  cr close "$closed_t" >/dev/null

  cr focus proj --scope IR-006 >/dev/null
  local st_held b_held t_held a_held
  st_held="$(cr status | sed -n '1s/.* · \([0-9]*\) held.*/\1/p')"
  b_held="$(cr board --json | jq -r '.focus.held')"
  t_held="$(cr todo --json | jq -r '.held')"
  a_held="$(cr app snapshot --json | jq -r '.counts.held')"
  [ "$st_held" = "0" ]
  [ "$b_held" = "0" ]
  [ "$t_held" = "0" ]
  [ "$a_held" = "0" ]
}

@test "parity: permission cards follow the hold, and a cold review's card past the hold is on the desk" {
  local now rows inbox artifacts permits snap_in snap board todo desk
  now="$(date +%s)"
  rows='[
    {"id":"t-parent","short_id":"t-parent","title":"Parent work","project":"shop","kind":"ship","backend":"hc:claude","state":"review","live":"done","created":"2026-01-01T00:00:00Z","last":"done: PR ready","last_at":"2026-01-02T00:00:00Z","prs":[],"files":["report.md"],"has_report":true,"breaking":false,"in_focus":true,"held":false},
    {"id":"r-perm","short_id":"r-perm","title":"Cold review 1","project":"shop","kind":"scout","backend":"hc:claude","state":"decision","live":"working","review_of":"t-parent","created":"2026-01-01T00:00:00Z","last":"decision: allow tool?","last_at":"2026-01-02T01:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"r-esc","short_id":"r-esc","title":"Cold review escalated","project":"shop","kind":"scout","backend":"hc:claude","state":"decision","live":"working","review_of":"t-parent","created":"2026-01-01T00:00:00Z","last":"decision: allow tool?","last_at":"2026-01-02T01:30:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"r-brk-perm","short_id":"r-brk-perm","title":"Cold review breaking","project":"shop","kind":"scout","backend":"hc:claude","state":"decision","live":"working","review_of":"t-parent","created":"2026-01-01T00:00:00Z","last":"decision: [breaking] secret leaked","last_at":"2026-01-02T02:00:00Z","prs":[],"files":[],"has_report":false,"breaking":true,"in_focus":true,"held":false},
    {"id":"t-push","short_id":"t-push","title":"Push the branch","project":"shop","kind":"ship","backend":"hc:claude","state":"decision","live":"working","created":"2026-01-01T00:00:00Z","last":"decision: push?","last_at":"2026-01-02T03:00:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false},
    {"id":"t-wait","short_id":"t-wait","title":"Wait on the note","project":"shop","kind":"ship","backend":"hc:claude","state":"decision","live":"working","created":"2026-01-01T00:00:00Z","last":"decision: which note?","last_at":"2026-01-02T03:30:00Z","prs":[],"files":[],"has_report":false,"breaking":false,"in_focus":true,"held":false}
  ]'
  inbox='{"waiting":[],"approvals":[],"relays":[]}'
  artifacts='[
    {"ref":"t-push/note","owner_type":"task","owner":"t-push","slug":"note","title":"Push note","kind":"message","project":"shop","created":"2026-01-02T03:10:00Z","updated":"2026-01-02T03:10:00Z","path":"/x/note.md"},
    {"ref":"t-wait/note","owner_type":"task","owner":"t-wait","slug":"note","title":"Wait note","kind":"message","project":"shop","created":"2026-01-02T03:40:00Z","updated":"2026-01-02T03:40:00Z","path":"/x/wait.md"}
  ]'
  permits="$(jq -nc --argjson now "$now" '[
    {id:"p-rev",task:"r-perm",created:"2026-01-02T01:05:00Z",created_epoch:$now,expires_epoch:($now+300),blocking:true,tool:"Bash",input:{command:"git status"},desc:"Bash",cwd:"/w",why:"elsewhere",rule:"commander:elsewhere",reason:"outside",pattern:"git status:*",state:"open"},
    {id:"p-cold",task:"r-perm",created:"2026-01-02T01:05:00Z",created_epoch:($now-200),expires_epoch:($now+900),blocking:true,tool:"Bash",input:{command:"git diff"},desc:"Bash",cwd:"/w",why:"elsewhere",rule:"commander:elsewhere",reason:"outside",pattern:"git diff:*",state:"open"},
    {id:"p-esc",task:"r-esc",created:"2026-01-02T01:35:00Z",created_epoch:$now,expires_epoch:($now+300),blocking:true,tool:"Bash",input:{command:"git push"},desc:"Bash",cwd:"/w",why:"elsewhere",rule:"commander:elsewhere",reason:"outside",pattern:"git push:*",state:"open",escalated:{at:"2026-01-02T01:36:00Z",by:"xo",note:"needs your call"}},
    {id:"p-brk",task:"r-brk-perm",created:"2026-01-02T02:05:00Z",created_epoch:$now,expires_epoch:($now+300),blocking:true,tool:"Bash",input:{command:"git status"},desc:"Bash",cwd:"/w",why:"elsewhere",rule:"commander:elsewhere",reason:"outside",pattern:"git status:*",state:"open"},
    {id:"p-push",task:"t-push",created:"2026-01-02T03:05:00Z",created_epoch:($now-200),expires_epoch:($now+900),blocking:true,tool:"Bash",input:{command:"ls"},desc:"git commit -m \"urgent fix\" && find . -newermt 2027-03-01",cwd:"/w",why:"see the tree",rule:"commander:elsewhere",reason:"outside",pattern:"ls:*",state:"open"},
    {id:"p-wait",task:"t-wait",created:"2026-01-02T03:35:00Z",created_epoch:$now,expires_epoch:($now+900),blocking:true,tool:"Bash",input:{command:"pwd"},desc:"Bash",cwd:"/w",why:"where",rule:"commander:elsewhere",reason:"outside",pattern:"pwd:*",state:"open"},
    {id:"p-lapse",task:"t-wait",created:"2026-01-02T03:40:00Z",created_epoch:($now-4000),expires_epoch:($now-100),blocking:true,tool:"Bash",input:{command:"pwd"},desc:"Bash \"pwd\"",cwd:"/w",why:"where",rule:"commander:elsewhere",reason:"outside",pattern:"pwd:*",state:"lapsed"}
  ]')"
  snap_in="$(jq -nc --argjson rows "$rows" --argjson inbox "$inbox" --argjson artifacts "$artifacts" --argjson permits "$permits" --argjson now "$now" '
    {home:"/h/acme",home_name:"acme",machine:"desk",version:"0.1.0",rows:$rows,inbox:$inbox,
     artifacts:$artifacts,cards:[],answers:{},tells:[],snoozes:{},focus:null,requests:[],initiatives:[],permits:$permits,
     now:$now,hold:120}')"
  snap="$(jq -c -f "$REPO_ROOT/lib/app/snapshot.jq" <<<"$snap_in")"
  board="$(jq -c --argjson inbox "$inbox" --argjson prs '{}' --argjson hours 48 \
    --argjson artifacts "$artifacts" --argjson artifact_counts '{"open":2,"message":2,"runbook":0,"note":0,"page":0}' \
    --arg home "/h/acme" --arg home_name "acme" --arg version "0.1.0" --argjson focus null \
    --argjson permits "$permits" --argjson permit_at "$now" --argjson permit_hold 120 \
    -f "$REPO_ROOT/lib/lanes.jq" <<<"$rows")"
  todo="$(jq -c --argjson artifacts "$artifacts" -f "$REPO_ROOT/lib/todo.jq" <<<"$board")"

  # Inside the hold the card is off the desk (holding) and the task's decision stays, including a
  # breaking one. The XO's hand-over, a cold review's card past the hold, and a decision's card
  # past the hold are on the desk. A listed card replaces a decision that is not breaking. The
  # board and todo list those same cards. A cold review stays on hold beside its card.
  local desk='["p-cold","p-esc","p-lapse","p-push","r-brk-perm","t-parent","t-wait"]'
  [ "$(jq -c '[.needs[] | select(.type != "permit") | .task // .id] | sort' <<<"$snap")" = '["r-brk-perm","t-parent","t-wait"]' ]
  [ "$(jq -r '.needs[] | select(.id == "r-brk-perm") | .breaking' <<<"$snap")" = true ]
  [ "$(jq -c '[.needs[] | select(.type == "permit") | .id] | sort' <<<"$snap")" = '["p-cold","p-esc","p-lapse","p-push"]' ]
  [ "$(jq -c '[.holding[] | .id] | sort' <<<"$snap")" = '["p-brk","p-rev","p-wait"]' ]
  [ "$(jq -r '.needs[] | select(.id == "p-esc") | .escalated.by' <<<"$snap")" = "xo" ]
  [ "$(jq -r '.needs[] | select(.id == "p-esc") | [.route, .rule] | @tsv' <<<"$snap")" = $'desk\tcommander:elsewhere' ]
  [ "$(jq -r '.holding[] | select(.id == "p-rev") | .route' <<<"$snap")" = "below" ]
  [ "$(jq '[.needs[] | select(.task == "r-perm" and .type == "task")] | length' <<<"$snap")" -eq 0 ]
  [ "$(jq '[.needs[] | select(.task == "t-push" and .type == "task")] | length' <<<"$snap")" -eq 0 ]
  [ "$(jq -c '[.lanes.needs_you[] | .id] | sort' <<<"$board")" = "$desk" ]
  [ "$(jq -c '[.todo.items[] | .ref] | sort' <<<"$todo")" = "$desk" ]
  [ "$(jq -c '[.todo.items[] | select(.ref == "p-esc") | [.type, .kind, .tickable]]' <<<"$todo")" = '[["permit","permission",false]]' ]
  [ "$(jq -c '.needs[] | select(.id == "p-push") | [.route, (.artifacts | map(.ref))]' <<<"$snap")" = '["desk",["t-push/note"]]' ]
  [ "$(jq -c '.lanes.needs_you[] | select(.id == "p-push") | .artifacts | map(.ref)' <<<"$board")" = '["t-push/note"]' ]
  [ "$(jq -c '.todo.items[] | select(.ref == "p-push") | .artifacts | map(.ref)' <<<"$todo")" = '["t-push/note"]' ]
  [ "$(jq '[.todo.items[] | select(.ref == "t-push/note")] | length' <<<"$todo")" -eq 0 ]
  # A lapsed card does not replace the decision, and the folded draft stays on the task only.
  [ "$(jq '[.lanes.needs_you[] | select(.id == "t-wait" or .id == "p-lapse")] | length' <<<"$board")" -eq 2 ]
  [ "$(jq -c '.todo.items[] | select(.ref == "t-wait") | .artifacts | map(.ref)' <<<"$todo")" = '["t-wait/note"]' ]
  [ "$(jq -c '.todo.items[] | select(.ref == "p-lapse") | .artifacts | map(.ref)' <<<"$todo")" = '[]' ]
  [ "$(jq '[.todo.items[] | select(.ref == "t-wait/note")] | length' <<<"$todo")" -eq 0 ]
  # Live blocking cards lead, nearest expiry first. A permit command is not an urgent due date.
  [ "$(jq -c '[.lanes.needs_you[0:3][].id]' <<<"$board")" = '["p-esc","p-cold","p-push"]' ]
  [ "$(jq -c '[.todo.items[0:3] | .[].ref]' <<<"$todo")" = '["p-esc","p-cold","p-push"]' ]
  [ "$(jq -r '.todo.items[] | select(.ref == "p-push") | .breaking' <<<"$todo")" = false ]
  [ "$(jq -r '.todo.items[] | select(.ref == "p-push") | .due' <<<"$todo")" = null ]
  [[ "$(jq -r '.todo.items[] | select(.ref == "p-push") | .label' <<<"$todo")" == *"push?"* ]]
  [ "$(jq '[.lanes.needs_you[] | select(.id == "t-push" or .id == "p-wait" or .id == "p-rev" or .id == "p-brk")] | length' <<<"$board")" -eq 0 ]
  [ "$(jq -r '.tasks[] | select(.id == "r-perm") | [.status, .warning] | @tsv' <<<"$snap")" = $'waiting\tcold review (decision)' ]
  [ "$(jq -r '.lanes.on_hold[] | select(.id == "r-perm") | .reason' <<<"$board")" = "cold review (decision)" ]
}

@test "focus rules in lib/route.jq match FOCUS_JQ in lib/focus.sh" {
  local a b
  norm() { tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }
  a="$(awk '/^def focus_in\(\$f\):/,/^def focus_dur:/' "$REPO_ROOT/lib/focus.sh" | grep -v '^def focus_dur:' | norm)"
  b="$(awk '/^def focus_in\(\$f\):/,/^# Whether an artifact/' "$REPO_ROOT/lib/route.jq" | grep -v '^#' | norm)"
  [ -n "$a" ]
  [ "$a" = "$b" ]
}

@test "route.jq: A13 routes landed ship review to FYI Shipped, and stays on desk when guarded or breaking" {
  local out
  out="$(jq -nc -L "$REPO_ROOT/lib" '
    include "route";
    {"t-guarded": true} as $ta
    | [
        ({surface: "task", id: "t-landed", kind: "ship", state: "review", landed: true, last_event: "done: merged to main, tests green"} | route({task_asks: $ta})),
        ({surface: "task", id: "t-url-q", kind: "ship", state: "review", landed: true, last_event: "done: merged https://example.com/pull/7/files?w=1 CI green"} | route({task_asks: $ta})),
        ({surface: "task", id: "t-url-ask", kind: "ship", state: "review", landed: true, last_event: "done: merged https://example.com/pull/7/files?w=1 — flip the flag?"} | route({task_asks: $ta})),
        ({surface: "task", id: "t-asking", kind: "ship", state: "review", landed: true, last_event: "done: merged. Please confirm the portal rule"} | route({task_asks: $ta})),
        ({surface: "task", id: "t-qmark", kind: "ship", state: "review", landed: true, last_event: "done: landed, ready to enable the flag?"} | route({task_asks: $ta})),
        ({surface: "task", id: "t-guarded", kind: "ship", state: "review", landed: true} | route({task_asks: $ta})),
        ({surface: "task", id: "t-open", kind: "ship", state: "review", landed: false} | route({task_asks: $ta})),
        ({surface: "task", id: "t-scout", kind: "scout", state: "review", landed: true} | route({task_asks: $ta})),
        ({surface: "task", id: "t-brk", kind: "ship", state: "review", landed: true, breaking: true} | route({task_asks: $ta}))
      ]
    | map([.rule, .route, (.group // null)])')"
  [ "$out" = '[["A13","fyi","shipped"],["A13","fyi","shipped"],["A15","desk",null],["A15","desk",null],["A15","desk",null],["A15","desk",null],["A15","desk",null],["A15","desk",null],["A20","desk",null]]' ]
}

@test "A13 end-to-end: fake origin ancestor of main routes to Shipped across all three surfaces, caches landed, and honors open-ask guard" {
  export CHARTROOM_GH="$BATS_TEST_TMPDIR/no-gh-here"
  local origin="$BATS_TEST_TMPDIR/origin.git"
  git init -q --bare "$origin"
  git -C "$PROJECT" branch -M main
  git -C "$PROJECT" remote add origin "$origin"
  git -C "$PROJECT" push -q origin main
  git -C "$PROJECT" remote set-head origin main

  local id wt b sid snap board todo iid
  id="$(TITLE="Ship cart badge" new_task --backend command --command true)"
  wt="$(cr worktree "$id" 2>/dev/null)"
  b="$(meta_of "$id" branch)"
  echo "badge fix" >"$wt/badge.txt"
  git -C "$wt" add badge.txt
  git -C "$wt" commit -qm "feat: cart badge"
  set_meta "$id" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$id" done "PR ready for review" >/dev/null

  # Pushed only to its own feature branch on origin (unmerged open PR): NOT landed -> stays on desk
  git -C "$PROJECT" push -q origin "$b"
  sid="$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .short_id')"
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .landed')" = false ]
  [ "$(cr app snapshot --json | jq --arg id "$id" '[.needs[] | select(.task == $id)] | length')" -eq 1 ]
  [ "$(cr board --json | jq --arg id "$id" '[.lanes.needs_you[] | select(.id == $id)] | length')" -eq 1 ]
  [ "$(cr todo --json | jq --arg sid "$sid" '[.items[] | select(.owner == $sid or .ref == $sid)] | length')" -eq 1 ]

  # Merge into main and push origin/main: branch is now an ancestor of origin/main
  git -C "$PROJECT" merge -q --ff-only "$b"
  git -C "$PROJECT" push -q origin main

  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .landed')" = true ]
  [ -s "$CHARTROOM_HOME/tasks/$id/.landed.json" ]
  [ "$(jq -r '.landed' "$CHARTROOM_HOME/tasks/$id/.landed.json")" = true ]

  # Cache hit: even if origin is temporarily unreachable, cached landed=true is reused within TTL
  mv "$origin" "$origin.away"
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .landed')" = true ]
  mv "$origin.away" "$origin"

  # All three surfaces agree: off the desk, in A13 / Shipped
  snap="$(cr app snapshot --json)"
  board="$(cr board --json)"
  todo="$(cr todo --json)"
  sid="$(jq -r --arg id "$id" '.tasks[] | select(.id == $id) | .short_id' <<<"$snap")"

  [ "$(jq --arg id "$id" '[.needs[] | select(.task == $id)] | length' <<<"$snap")" -eq 0 ]
  [ "$(jq -r '.counts.needs' <<<"$snap")" -eq 0 ]
  [ "$(jq -r '.counts.fyi' <<<"$snap")" -eq 1 ]
  [ "$(jq -r --arg id "$id" '.fyi[] | select(.task == $id) | [.rule, .group, .kind] | @tsv' <<<"$snap")" = $'A13\tshipped\tshipped' ]

  [ "$(jq --arg id "$id" '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$board")" -eq 0 ]
  [ "$(jq -r '.counts.needs_you' <<<"$board")" -eq 0 ]
  [ "$(jq -r '.counts.shipped' <<<"$board")" -eq 1 ]
  [ "$(jq -r --arg id "$id" '.lanes.shipped[] | select(.id == $id) | .reason' <<<"$board")" = "shipped" ]

  [ "$(jq -r '.count' <<<"$todo")" -eq 0 ]
  [ "$(jq '.items | length' <<<"$todo")" -eq 0 ]
  [ "$(jq -r --arg sid "$sid" '.fyi[] | select(.ref == $sid) | [.rule, .group] | @tsv' <<<"$todo")" = $'A13\tshipped' ]

  run cr board --no-color
  [ "$status" -eq 0 ]
  [[ "$output" == *"FYI · Shipped (1)"* ]]
  run cr todo --no-color
  [ "$status" -eq 0 ]
  [[ "$output" == *"FYI · Shipped (1)"* ]]

  # Guard: an unanswered inbox line about the task keeps it on the desk across all three surfaces
  iid="$(cr inbox add --project proj "Check rollout note for $sid before closing?")"
  snap="$(cr app snapshot --json)"
  board="$(cr board --json)"
  todo="$(cr todo --json)"
  [ "$(jq --arg id "$id" '[.needs[] | select(.task == $id)] | length' <<<"$snap")" -eq 1 ]
  [ "$(jq '.fyi | length' <<<"$snap")" -eq 0 ]
  [ "$(jq --arg id "$id" '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$board")" -eq 1 ]
  [ "$(jq '.lanes.shipped | length' <<<"$board")" -eq 0 ]
  [ "$(jq --arg sid "$sid" '[.items[] | select(.ref == $sid)] | length' <<<"$todo")" -eq 1 ]
  [ "$(jq '.fyi | length' <<<"$todo")" -eq 0 ]

  # Once the inbox ask is answered, the task returns to A13 / Shipped
  cr todo done "$iid" >/dev/null
  [ "$(cr app snapshot --json | jq --arg id "$id" '[.fyi[] | select(.task == $id)] | length')" -eq 1 ]
  [ "$(cr board --json | jq --arg id "$id" '[.lanes.shipped[] | select(.id == $id)] | length')" -eq 1 ]
  [ "$(cr todo --json | jq --arg sid "$sid" '[.fyi[] | select(.ref == $sid)] | length')" -eq 1 ]
}

@test "cascade and guard: accept and close close cold reviews (stopping a running review first), and guard blocks while an ask is open" {
  local parent r_done r_run r_wt_done r_wt_run r_pid sid iid

  # 1. accept cascade + guard
  parent="$(TITLE="Parent accept" new_task --backend command --command true)"
  set_meta "$parent" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$parent" done "ready to accept" >/dev/null
  sid="$(cr status --json | jq -r --arg id "$parent" '.[] | select(.id == $id) | .short_id')"

  r_done="$(TITLE="Review done" new_task --kind scout --backend command --command true)"
  r_wt_done="$(cr worktree "$r_done" 2>/dev/null)"
  set_meta "$r_done" ".dispatched = \"2026-01-01T00:01:00Z\" | .review_of = \"$parent\""
  cr event "$r_done" done "Verdict: Clean" >/dev/null

  r_run="$(TITLE="Review running" new_task --kind scout --backend command --command "STUB_SLEEP=60 $STUB {id}")"
  cr dispatch "$r_run" >/dev/null
  r_wt_run="$(meta_of "$r_run" worktree)"
  r_pid="$(meta_of "$r_run" pid)"
  set_meta "$r_run" ".review_of = \"$parent\""
  kill -0 "$r_pid"

  # Guard: unanswered inbox line about parent refuses accept and leaves reviews open
  iid="$(cr inbox add --project proj "Confirm migration step for $sid?")"
  run cr accept "$parent"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot accept $parent"*"open inbox ask"* ]]
  [ -z "$(meta_of "$r_done" closed)" ]
  [ -z "$(meta_of "$r_run" closed)" ]
  kill -0 "$r_pid"

  # Clear the inbox ask: accept succeeds, stops running review first, closes both reviews & removes worktrees
  cr todo done "$iid" >/dev/null
  run cr accept "$parent"
  [ "$status" -eq 0 ]
  [[ "$output" == *"accepted $parent"* ]]
  [[ "$output" == *"closed cold review $r_done"* ]]
  [[ "$output" == *"closed cold review $r_run"* ]]
  [ -n "$(meta_of "$r_done" closed)" ]
  [ -n "$(meta_of "$r_run" closed)" ]
  [ ! -d "$r_wt_done" ]
  [ ! -d "$r_wt_run" ]
  ! kill -0 "$r_pid" 2>/dev/null
  events "$r_run" | grep -q "note: stopped by XO"
  events "$r_done" | grep -q "note: closed (parent $parent accepted)"

  # 2. close cascade (with a running review stopped first)
  local p2 r2_done r2_run r2_wt_done r2_wt_run r2_pid
  p2="$(TITLE="Parent close" new_task --backend command --command true)"
  set_meta "$p2" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$p2" done "shipped" >/dev/null

  r2_done="$(TITLE="Review 2 done" new_task --kind scout --backend command --command true)"
  r2_wt_done="$(cr worktree "$r2_done" 2>/dev/null)"
  set_meta "$r2_done" ".dispatched = \"2026-01-01T00:01:00Z\" | .review_of = \"$p2\""
  cr event "$r2_done" done "Verdict: Clean" >/dev/null

  r2_run="$(TITLE="Review 2 running" new_task --kind scout --backend command --command "STUB_SLEEP=60 $STUB {id}")"
  cr dispatch "$r2_run" >/dev/null
  r2_wt_run="$(meta_of "$r2_run" worktree)"
  r2_pid="$(meta_of "$r2_run" pid)"
  set_meta "$r2_run" ".review_of = \"$p2\""
  kill -0 "$r2_pid"

  run cr close "$p2"
  [ "$status" -eq 0 ]
  [[ "$output" == *"closed $p2"* ]]
  [[ "$output" == *"closed cold review $r2_done"* ]]
  [[ "$output" == *"closed cold review $r2_run"* ]]
  [ -n "$(meta_of "$r2_done" closed)" ]
  [ -n "$(meta_of "$r2_run" closed)" ]
  [ ! -d "$r2_wt_done" ]
  [ ! -d "$r2_wt_run" ]
  ! kill -0 "$r2_pid" 2>/dev/null
  events "$r2_run" | grep -q "note: stopped by XO"
  events "$r2_done" | grep -q "note: closed (parent $p2 closed)"

  # 3. close guard: while an ask is open on the parent, close does NOT cascade-close its reviews
  local p3 r3 r3_wt
  p3="$(TITLE="Parent blocked" new_task --backend command --command true)"
  set_meta "$p3" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$p3" blocked "need vault token" >/dev/null
  r3="$(TITLE="Review 3" new_task --kind scout --backend command --command true)"
  r3_wt="$(cr worktree "$r3" 2>/dev/null)"
  set_meta "$r3" ".dispatched = \"2026-01-01T00:01:00Z\" | .review_of = \"$p3\""
  cr event "$r3" done "Verdict: Rework" >/dev/null

  run cr close "$p3"
  [ "$status" -eq 0 ]
  [[ "$output" == *"closed $p3"* ]]
  [[ "$output" == *"kept cold reviews of $p3 open ($p3 has an open blocked)"* ]]
  [ -n "$(meta_of "$p3" closed)" ]
  [ -z "$(meta_of "$r3" closed)" ]
  [ -d "$r3_wt" ]

  # 4. blocked and failed cold reviews ARE closed by accept/close cascade; inbox-guarded sibling stays open
  local p4 r4_blk r4_fail r4_ask wt4_blk wt4_fail wt4_ask r4_ask_sid iid4
  p4="$(TITLE="Parent with blocked reviews" new_task --backend command --command true)"
  set_meta "$p4" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$p4" done "ready" >/dev/null

  r4_blk="$(TITLE="Review blocked" new_task --kind scout --backend command --command true)"
  wt4_blk="$(cr worktree "$r4_blk" 2>/dev/null)"
  set_meta "$r4_blk" ".dispatched = \"2026-01-01T00:01:00Z\" | .review_of = \"$p4\""
  cr event "$r4_blk" blocked "diff unavailable" >/dev/null

  r4_fail="$(TITLE="Review failed" new_task --kind scout --backend command --command true)"
  wt4_fail="$(cr worktree "$r4_fail" 2>/dev/null)"
  set_meta "$r4_fail" ".dispatched = \"2026-01-01T00:02:00Z\" | .review_of = \"$p4\""
  cr event "$r4_fail" failed "runner timed out" >/dev/null

  r4_ask="$(TITLE="Review guarded by inbox" new_task --kind scout --backend command --command true)"
  wt4_ask="$(cr worktree "$r4_ask" 2>/dev/null)"
  set_meta "$r4_ask" ".dispatched = \"2026-01-01T00:03:00Z\" | .review_of = \"$p4\""
  cr event "$r4_ask" done "Verdict: Rework" >/dev/null
  r4_ask_sid="$(cr status --json | jq -r --arg id "$r4_ask" '.[] | select(.id == $id) | .short_id')"
  iid4="$(cr inbox add --project proj "Confirm remaining items from $r4_ask_sid?")"

  # accept refuses while a review has an open inbox ask; close closes parent without closing r4_ask
  run cr accept "$p4"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot accept $p4"*"cold review"*"open inbox ask ($iid4)"* ]]

  run cr close "$p4"
  [ "$status" -eq 0 ]
  [[ "$output" == *"closed cold review $r4_blk"* ]]
  [[ "$output" == *"closed cold review $r4_fail"* ]]
  [[ "$output" == *"kept cold review $r4_ask open"* ]]
  [ -n "$(meta_of "$r4_blk" closed)" ]; [ ! -d "$wt4_blk" ]
  [ -n "$(meta_of "$r4_fail" closed)" ]; [ ! -d "$wt4_fail" ]
  [ -z "$(meta_of "$r4_ask" closed)" ]; [ -d "$wt4_ask" ]

  # Also verify accept closes blocked/failed cold reviews when no review has a desk ask
  local p5 r5_blk wt5_blk
  p5="$(TITLE="Parent accept blocked review" new_task --backend command --command true)"
  set_meta "$p5" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$p5" done "ready" >/dev/null
  r5_blk="$(TITLE="Review 5 blocked" new_task --kind scout --backend command --command true)"
  wt5_blk="$(cr worktree "$r5_blk" 2>/dev/null)"
  set_meta "$r5_blk" ".dispatched = \"2026-01-01T00:01:00Z\" | .review_of = \"$p5\""
  cr event "$r5_blk" blocked "hc:claude could not start" >/dev/null
  run cr accept "$p5"
  [ "$status" -eq 0 ]
  [[ "$output" == *"closed cold review $r5_blk"* ]]
  [ -n "$(meta_of "$r5_blk" closed)" ]; [ ! -d "$wt5_blk" ]
}

@test "P1/P2/P3 rework: read paths never call gh, landed=true has no TTL, stacked base needs main, asking done stays on desk, status held matches board" {
  local origin="$BATS_TEST_TMPDIR/origin.git"
  git init -q --bare "$origin"
  git -C "$PROJECT" branch -M main
  git -C "$PROJECT" remote add origin "$origin"
  git -C "$PROJECT" push -q origin main
  git -C "$PROJECT" remote set-head origin main

  # Fake gh that records every invocation and returns a squash-merged PR when FAKE_GH_MERGED is set
  printf '#!/bin/sh\necho called >> "%s/gh.calls"\ncat "${FAKE_GH_MERGED:-/dev/null}" 2>/dev/null || echo "[]"\n' "$BATS_TEST_TMPDIR" >"$BIN/gh"
  chmod +x "$BIN/gh"
  export CHARTROOM_GH="$BIN/gh"

  # 1. Ship task whose PR is squash-merged on GitHub (not in local origin/main):
  #    read paths (status, board, app snapshot) MUST NOT call gh; sweep --apply refreshes .landed.json
  local sq wt_sq b_sq sha_sq
  sq="$(TITLE="Squash merged fix" new_task --backend command --command true)"
  wt_sq="$(cr worktree "$sq" 2>/dev/null)"
  b_sq="$(meta_of "$sq" branch)"
  echo "squash change" >"$wt_sq/sq.txt"
  git -C "$wt_sq" add sq.txt; git -C "$wt_sq" commit -qm "feat: squash fix"
  sha_sq="$(git -C "$PROJECT" rev-parse "$b_sq")"
  set_meta "$sq" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$sq" done "PR ready" >/dev/null
  printf '[{"number": 77, "headRefName": "%s", "headRefOid": "%s", "baseRefName": "main"}]\n' "$b_sq" "$sha_sq" >"$BATS_TEST_TMPDIR/merged.json"
  export FAKE_GH_MERGED="$BATS_TEST_TMPDIR/merged.json"

  [ "$(cr status --json | jq -r --arg id "$sq" '.[] | select(.id == $id) | .landed')" = false ]
  cr board --json >/dev/null
  cr app snapshot --json >/dev/null
  [ ! -e "$BATS_TEST_TMPDIR/gh.calls" ]

  # sweep --apply refreshes .landed.json via gh -> now landed=true
  run cr sweep --apply
  [ "$status" -eq 0 ]
  [ -s "$BATS_TEST_TMPDIR/gh.calls" ]
  [ "$(cr status --json | jq -r --arg id "$sq" '.[] | select(.id == $id) | .landed')" = true ]

  # landed=true is final for that SHA with no TTL: even with checked_at=1 and TTL=1, read stays true and never calls gh
  rm -f "$BATS_TEST_TMPDIR/gh.calls"
  jq '.checked_at = 1' "$CHARTROOM_HOME/tasks/$sq/.landed.json" >"$BATS_TEST_TMPDIR/l.tmp" && mv "$BATS_TEST_TMPDIR/l.tmp" "$CHARTROOM_HOME/tasks/$sq/.landed.json"
  CHARTROOM_LANDED_CACHE_TTL=1 run cr status --json
  [ "$status" -eq 0 ]
  [ "$(jq -r --arg id "$sq" '.[] | select(.id == $id) | .landed' <<<"$output")" = true ]
  [ ! -e "$BATS_TEST_TMPDIR/gh.calls" ]

  # 2. Stacked task merged into its parent feature branch (not origin/main) is NOT landed until merged into origin/main
  local base_t wt_base b_base stacked wt_st b_st
  base_t="$(TITLE="Base feature" new_task --backend command --command true)"
  wt_base="$(cr worktree "$base_t" 2>/dev/null)"
  b_base="$(meta_of "$base_t" branch)"
  echo "base" >"$wt_base/base.txt"; git -C "$wt_base" add base.txt; git -C "$wt_base" commit -qm "feat: base"

  stacked="$(TITLE="Stacked change" new_task --base "$b_base" --backend command --command true)"
  wt_st="$(cr worktree "$stacked" 2>/dev/null)"
  b_st="$(meta_of "$stacked" branch)"
  echo "stack" >"$wt_st/stack.txt"; git -C "$wt_st" add stack.txt; git -C "$wt_st" commit -qm "feat: stack"
  set_meta "$stacked" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$stacked" done "stacked PR ready" >/dev/null
  # Merge stacked into parent feature branch only (NOT origin/main)
  git -C "$wt_base" merge -q --ff-only "$b_st"
  [ "$(cr status --json | jq -r --arg id "$stacked" '.[] | select(.id == $id) | .landed')" = false ]
  # Now merge into main and push origin/main -> landed=true
  git -C "$PROJECT" merge -q --ff-only "$b_base"
  git -C "$PROJECT" push -q origin main
  [ "$(cr status --json | jq -r --arg id "$stacked" '.[] | select(.id == $id) | .landed')" = true ]

  # 3. Landed ship task whose done line asks something stays on the desk (A15) across all three surfaces
  local ask_t wt_ask b_ask ask_sid snap board todo
  ask_t="$(TITLE="Landed asking task" new_task --backend command --command true)"
  wt_ask="$(cr worktree "$ask_t" 2>/dev/null)"
  b_ask="$(meta_of "$ask_t" branch)"
  echo "ask" >"$wt_ask/ask.txt"; git -C "$wt_ask" add ask.txt; git -C "$wt_ask" commit -qm "feat: ask"
  git -C "$PROJECT" merge -q --ff-only "$b_ask"; git -C "$PROJECT" push -q origin main
  set_meta "$ask_t" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$ask_t" done "PR merged. Please confirm the rollout rule?" >/dev/null
  ask_sid="$(cr status --json | jq -r --arg id "$ask_t" '.[] | select(.id == $id) | .short_id')"

  snap="$(cr app snapshot --json)"
  board="$(cr board --json)"
  todo="$(cr todo --json)"
  [ "$(jq --arg id "$ask_t" '[.needs[] | select(.task == $id)] | length' <<<"$snap")" -eq 1 ]
  [ "$(jq --arg id "$ask_t" '[.fyi[] | select(.task == $id)] | length' <<<"$snap")" -eq 0 ]
  [ "$(jq --arg id "$ask_t" '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$board")" -eq 1 ]
  [ "$(jq --arg id "$ask_t" '[.lanes.shipped[] | select(.id == $id)] | length' <<<"$board")" -eq 0 ]
  [ "$(jq --arg sid "$ask_sid" '[.items[] | select(.ref == $sid)] | length' <<<"$todo")" -eq 1 ]
  [ "$(jq --arg sid "$ask_sid" '[.fyi[] | select(.ref == $sid)] | length' <<<"$todo")" -eq 0 ]

  # 4. Focus mode parity: status --json held matches board when an out-of-focus landed task has an open inbox ask
  local sq_sid
  sq_sid="$(cr status --json | jq -r --arg id "$sq" '.[] | select(.id == $id) | .short_id')"
  cr focus otherproj >/dev/null
  # Without inbox ask: landed task routes to FYI, so held=false on both status and board
  [ "$(cr status --json | jq -r --arg id "$sq" '.[] | select(.id == $id) | .held')" = false ]
  [ "$(cr board --json | jq -r --arg id "$sq" '.lanes.shipped[] | select(.id == $id) | .held')" = false ]
  # With inbox ask naming sq_sid: guard keeps it on desk, so held=true on BOTH status and board
  cr inbox add --project proj "Double check $sq_sid rollout?" >/dev/null
  [ "$(cr status --json | jq -r --arg id "$sq" '.[] | select(.id == $id) | .held')" = true ]
  [ "$(cr board --json | jq -r --arg id "$sq" '.lanes.needs_you[] | select(.id == $id) | .held')" = true ]
}

@test "A13 landed PR check requires baseRefName matching default branch (stacked and main-based)" {
  local origin="$BATS_TEST_TMPDIR/origin.git"
  git init -q --bare -b main "$origin"
  git -C "$PROJECT" remote add origin "$origin"
  git -C "$PROJECT" push -q origin main
  git -C "$PROJECT" remote set-head origin main

  use_fake gh
  export FAKE_GH_MERGED="$BATS_TEST_TMPDIR/merged.json"

  # 1. Task based on origin/main whose PR merged into a non-default release branch
  local main_t wt_m b_m sha_m
  main_t="$(TITLE="Backport into release" new_task --base origin/main --backend command --command true)"
  wt_m="$(cr worktree "$main_t" 2>/dev/null)"
  b_m="$(meta_of "$main_t" branch)"
  echo "release fix" >"$wt_m/rel.txt"
  git -C "$wt_m" add rel.txt; git -C "$wt_m" commit -qm "fix: backport"
  sha_m="$(git -C "$PROJECT" rev-parse "$b_m")"
  set_meta "$main_t" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$main_t" done "backport PR merged" >/dev/null

  # 2. Stacked task based on a feature branch whose PR merged into that parent feature branch
  local parent_t wt_p b_p stacked_t wt_s b_s sha_s
  parent_t="$(TITLE="Feature parent" new_task --backend command --command true)"
  wt_p="$(cr worktree "$parent_t" 2>/dev/null)"
  b_p="$(meta_of "$parent_t" branch)"
  echo "parent" >"$wt_p/parent.txt"
  git -C "$wt_p" add parent.txt; git -C "$wt_p" commit -qm "feat: parent"

  stacked_t="$(TITLE="Stacked child" new_task --base "$b_p" --backend command --command true)"
  wt_s="$(cr worktree "$stacked_t" 2>/dev/null)"
  b_s="$(meta_of "$stacked_t" branch)"
  echo "child" >"$wt_s/child.txt"
  git -C "$wt_s" add child.txt; git -C "$wt_s" commit -qm "feat: child"
  sha_s="$(git -C "$PROJECT" rev-parse "$b_s")"
  set_meta "$stacked_t" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$stacked_t" done "stacked PR merged" >/dev/null

  # Fake gh reports both PRs as merged, but into non-default branches (release/v1 and $b_p)
  jq -cn --arg bm "$b_m" --arg sm "$sha_m" --arg bs "$b_s" --arg ss "$sha_s" --arg bp "$b_p" \
    '[{number: 81, headRefName: $bm, headRefOid: $sm, baseRefName: "release/v1"},
      {number: 82, headRefName: $bs, headRefOid: $ss, baseRefName: $bp}]' >"$FAKE_GH_MERGED"

  run cr sweep --apply
  [ "$status" -eq 0 ]
  grep -q 'baseRefName' "$FAKE_LOG"

  # Neither task is landed on main, and neither moves to the shipped board lane
  local st board
  st="$(cr status --json)"
  board="$(cr board --json)"
  [ "$(jq -r --arg id "$main_t" '.[] | select(.id == $id) | .landed' <<<"$st")" = false ]
  [ "$(jq -r --arg id "$stacked_t" '.[] | select(.id == $id) | .landed' <<<"$st")" = false ]
  [ "$(jq --arg id "$main_t" '[.lanes.shipped[] | select(.id == $id)] | length' <<<"$board")" -eq 0 ]
  [ "$(jq --arg id "$main_t" '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$board")" -eq 1 ]
  [ "$(jq --arg id "$stacked_t" '[.lanes.shipped[] | select(.id == $id)] | length' <<<"$board")" -eq 0 ]
  [ "$(jq --arg id "$stacked_t" '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$board")" -eq 1 ]

  # Close still treats a PR merged into a non-default branch as saved work (deletes the branch)
  git -C "$PROJECT" show-ref --verify --quiet "refs/heads/$b_s"
  run cr close "$stacked_t"
  [ "$status" -eq 0 ]
  run git -C "$PROJECT" show-ref --verify --quiet "refs/heads/$b_s"
  [ "$status" -ne 0 ]

  # Once a PR at main_t's commit merges into main (baseRefName == "main"), sweep --apply marks it landed -> shipped
  jq -cn --arg bm "$b_m" --arg sm "$sha_m" \
    '[{number: 81, headRefName: $bm, headRefOid: $sm, baseRefName: "release/v1"},
      {number: 83, headRefName: $bm, headRefOid: $sm, baseRefName: "main"}]' >"$FAKE_GH_MERGED"
  CHARTROOM_LANDED_CACHE_TTL=0 run cr sweep --apply
  [ "$status" -eq 0 ]
  [ "$(cr status --json | jq -r --arg id "$main_t" '.[] | select(.id == $id) | .landed')" = true ]
  [ "$(cr board --json | jq --arg id "$main_t" '[.lanes.shipped[] | select(.id == $id)] | length')" -eq 1 ]
}

@test "P3 review 3: status focus held matches board after trailing exited line, and landed uses remote default ref" {
  local origin="$BATS_TEST_TMPDIR/origin.git"
  git init -q --bare -b main "$origin"
  git -C "$PROJECT" remote add origin "$origin"
  git -C "$PROJECT" push -q origin main
  git -C "$PROJECT" remote set-head origin main

  # 1. Focus held parity with trailing exited: line after an asking done line
  local t_ask wt_a b_a
  t_ask="$(TITLE="Landed ask with exit" new_task --backend command --command true)"
  wt_a="$(cr worktree "$t_ask" 2>/dev/null)"
  b_a="$(meta_of "$t_ask" branch)"
  echo "ask exit" >"$wt_a/ask.txt"
  git -C "$wt_a" add ask.txt; git -C "$wt_a" commit -qm "feat: ask exit"
  git -C "$PROJECT" merge -q --ff-only "$b_a"
  git -C "$PROJECT" push -q origin main
  set_meta "$t_ask" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$t_ask" done "Merged to main. Should I also enable the flag?" >/dev/null
  cr event "$t_ask" exited "process ended (exit 0)" >/dev/null

  cr focus otherproj >/dev/null
  local st board snap
  st="$(cr status --json)"
  board="$(cr board --json)"
  snap="$(cr app snapshot --json)"
  [ "$(jq -r --arg id "$t_ask" '.[] | select(.id == $id) | .landed' <<<"$st")" = true ]
  [ "$(jq -r --arg id "$t_ask" '.[] | select(.id == $id) | .held' <<<"$st")" = true ]
  [ "$(jq -r --arg id "$t_ask" '.lanes.needs_you[] | select(.id == $id) | .held' <<<"$board")" = true ]
  [ "$(jq -r '.focus.held' <<<"$board")" = 1 ]
  [ "$(jq -r '.counts.held' <<<"$snap")" = 1 ]
  [ "$(jq -r '.counts.fyi' <<<"$snap")" = 0 ]
  run cr status
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 held"* ]]

  cr focus off >/dev/null

  # 2. Consistent remote default ref: both main-based and SHA-pinned tasks require origin/main (not local-only main)
  local head_sha t_main wt_m b_m t_sha wt_s b_s
  head_sha="$(git -C "$PROJECT" rev-parse HEAD)"
  t_main="$(TITLE="Main based task" new_task --base main --backend command --command true)"
  wt_m="$(cr worktree "$t_main" 2>/dev/null)"
  b_m="$(meta_of "$t_main" branch)"
  echo "m1" >"$wt_m/m1.txt"; git -C "$wt_m" add m1.txt; git -C "$wt_m" commit -qm "feat: m1"
  set_meta "$t_main" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$t_main" done "ready" >/dev/null

  t_sha="$(TITLE="SHA pinned task" new_task --base "$head_sha" --backend command --command true)"
  wt_s="$(cr worktree "$t_sha" 2>/dev/null)"
  b_s="$(meta_of "$t_sha" branch)"
  echo "s1" >"$wt_s/s1.txt"; git -C "$wt_s" add s1.txt; git -C "$wt_s" commit -qm "feat: s1"
  set_meta "$t_sha" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$t_sha" done "ready" >/dev/null

  # Merge both into local main only (NOT pushed to origin/main): both stay landed=false
  git -C "$PROJECT" merge -q --no-edit "$b_m"
  git -C "$PROJECT" merge -q --no-edit "$b_s"
  st="$(cr status --json)"
  [ "$(jq -r --arg id "$t_main" '.[] | select(.id == $id) | .landed' <<<"$st")" = false ]
  [ "$(jq -r --arg id "$t_sha" '.[] | select(.id == $id) | .landed' <<<"$st")" = false ]

  # Once pushed to origin/main: both flip to landed=true
  git -C "$PROJECT" push -q origin main
  st="$(cr status --json)"
  [ "$(jq -r --arg id "$t_main" '.[] | select(.id == $id) | .landed' <<<"$st")" = true ]
  [ "$(jq -r --arg id "$t_sha" '.[] | select(.id == $id) | .landed' <<<"$st")" = true ]

  # 3. Local-only repo (no remote) falls back to local main
  local local_proj="$BATS_TEST_TMPDIR/localproj"
  git init -q "$local_proj"; echo hi >"$local_proj/README"
  git -C "$local_proj" add README; git -C "$local_proj" commit -qm init
  local out t_loc wt_l b_l
  out="$(cr new --project "$local_proj" --title "Local repo task" --backend command --command true)"
  t_loc="$(sed -n 's/^id=//p' <<<"$out")"
  wt_l="$(cr worktree "$t_loc" 2>/dev/null)"
  b_l="$(meta_of "$t_loc" branch)"
  echo "loc" >"$wt_l/loc.txt"; git -C "$wt_l" add loc.txt; git -C "$wt_l" commit -qm "feat: loc"
  set_meta "$t_loc" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$t_loc" done "merged locally" >/dev/null
  [ "$(cr status --json | jq -r --arg id "$t_loc" '.[] | select(.id == $id) | .landed')" = false ]
  git -C "$local_proj" merge -q --ff-only "$b_l"
  [ "$(cr status --json | jq -r --arg id "$t_loc" '.[] | select(.id == $id) | .landed')" = true ]
}

@test "P2 review 4: accept and close stop and close running cold reviews in permit-wait or non-breaking decision" {
  # 1. accept stops & closes both a running review waiting on a permit card AND one in a technical decision
  local p1 r_perm r_dec wt_perm wt_dec pid_perm pid_dec
  p1="$(TITLE="Parent accept review decisions" new_task --backend command --command true)"
  set_meta "$p1" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$p1" done "shipped" >/dev/null

  r_perm="$(TITLE="Review waiting on permit" new_task --kind scout --backend command --command "STUB_SLEEP=60 $STUB {id}")"
  cr dispatch "$r_perm" >/dev/null
  wt_perm="$(meta_of "$r_perm" worktree)"
  pid_perm="$(meta_of "$r_perm" pid)"
  set_meta "$r_perm" ".review_of = \"$p1\""
  printf '%s permit: asks p-1234: Bash "git status" (commander:unlisted, no rule covers it); waits 15m, then denies.\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$r_perm")"
  mkdir -p "$CHARTROOM_HOME/permits/$r_perm"
  printf '{"id":"p-1234","task":"%s","state":"open"}\n' "$r_perm" >"$CHARTROOM_HOME/permits/$r_perm/p-1234.json"
  kill -0 "$pid_perm"
  [ "$(cr status --json | jq -r --arg id "$r_perm" '.[] | select(.id == $id) | .state')" = decision ]

  r_dec="$(TITLE="Review with technical decision" new_task --kind scout --backend command --command "STUB_SLEEP=60 $STUB {id}")"
  cr dispatch "$r_dec" >/dev/null
  wt_dec="$(meta_of "$r_dec" worktree)"
  pid_dec="$(meta_of "$r_dec" pid)"
  set_meta "$r_dec" ".review_of = \"$p1\""
  cr event "$r_dec" decision "Keep old helper or inline?" >/dev/null
  kill -0 "$pid_dec"

  run cr accept "$p1"
  [ "$status" -eq 0 ]
  [[ "$output" == *"accepted $p1"* ]]
  [[ "$output" == *"closed cold review $r_perm"* ]]
  [[ "$output" == *"closed cold review $r_dec"* ]]
  [ -n "$(meta_of "$r_perm" closed)" ]
  [ -n "$(meta_of "$r_dec" closed)" ]
  [ ! -d "$wt_perm" ]
  [ ! -d "$wt_dec" ]
  [ ! -d "$CHARTROOM_HOME/permits/$r_perm" ]
  [ -f "$CHARTROOM_HOME/tasks/$r_perm/permits/p-1234.json" ]
  run kill -0 "$pid_perm"
  [ "$status" -ne 0 ]
  run kill -0 "$pid_dec"
  [ "$status" -ne 0 ]

  # 2. close stops & closes a running review on a permit wait, while a breaking state on the parent still blocks cascade
  local p2 r2_perm wt2_perm pid2_perm p3 r3 wt3
  p2="$(TITLE="Parent close review permit" new_task --backend command --command true)"
  set_meta "$p2" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$p2" done "shipped" >/dev/null
  r2_perm="$(TITLE="Review 2 waiting on permit" new_task --kind scout --backend command --command "STUB_SLEEP=60 $STUB {id}")"
  cr dispatch "$r2_perm" >/dev/null
  wt2_perm="$(meta_of "$r2_perm" worktree)"
  pid2_perm="$(meta_of "$r2_perm" pid)"
  set_meta "$r2_perm" ".review_of = \"$p2\""
  printf '%s permit: asks p-5678: Bash "rg foo" (commander:unlisted, no rule covers it); waits 15m, then denies.\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$r2_perm")"
  kill -0 "$pid2_perm"
  [ "$(cr status --json | jq -r --arg id "$r2_perm" '.[] | select(.id == $id) | .state')" = decision ]

  run cr close "$p2"
  [ "$status" -eq 0 ]
  [[ "$output" == *"closed cold review $r2_perm"* ]]
  [ -n "$(meta_of "$r2_perm" closed)" ]
  [ ! -d "$wt2_perm" ]
  run kill -0 "$pid2_perm"
  [ "$status" -ne 0 ]

  p3="$(TITLE="Parent breaking blocks cascade" new_task --backend command --command true)"
  set_meta "$p3" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$p3" blocked --breaking "prod migration paused" >/dev/null
  r3="$(TITLE="Review on breaking parent" new_task --kind scout --backend command --command true)"
  wt3="$(cr worktree "$r3" 2>/dev/null)"
  set_meta "$r3" ".dispatched = \"2026-01-01T00:01:00Z\" | .review_of = \"$p3\""
  cr event "$r3" done "Verdict: Rework" >/dev/null

  run cr close "$p3"
  [ "$status" -eq 0 ]
  [[ "$output" == *"kept cold reviews of $p3 open"* ]]
  [ -z "$(meta_of "$r3" closed)" ]
  [ -d "$wt3" ]
}

@test "chartroom todo and board list a permission card once the hold has passed" {
  cr help 2>/dev/null | grep -q 'chartroom permit' || skip "needs the permission broker (chartroom permit)"
  # An undispatched task stays drafting (A1, below the desk) even after a decision event.
  # The hold is pinned so an ambient CHARTROOM_APP_PUSH_HOLD cannot move the fresh card onto the desk.
  export CHARTROOM_APP_PUSH_HOLD=120
  local past fresh now past_sid fresh_sid board todo
  past="$(TITLE="Check the tree" new_task --backend command --command true)"
  fresh="$(TITLE="Leave the note" new_task --backend command --command true)"
  set_meta "$past" '.dispatched = "2026-01-02T10:00:00Z"'
  set_meta "$fresh" '.dispatched = "2026-01-02T10:00:00Z"'
  cr event "$past" decision "which file?" >/dev/null
  cr event "$fresh" decision "which note?" >/dev/null
  now="$(date +%s)"
  mkdir -p "$CHARTROOM_HOME/permits/$past" "$CHARTROOM_HOME/permits/$fresh"
  jq -n --arg id p-a11a --arg task "$past" --argjson created "$((now - 200))" --argjson now "$now" --arg cmd "git status" \
    --arg desc 'Bash "git status"' --arg why "see the tree" --arg pattern "git status:*" \
    '{id: $id, task: $task, created: ($created | todate), created_epoch: $created, expires_epoch: ($now + 900),
      event: "PreToolUse", blocking: true, tool: "Bash", input: {command: $cmd},
      sig: ("sig-" + $id), desc: $desc, cwd: "/work/shop", why: $why,
      rule: "commander:elsewhere", reason: "outside", pattern: $pattern,
      reason_denied: null, session_id: null, transcript: null, transcript_off: 0}' \
    >"$CHARTROOM_HOME/permits/$past/p-a11a.json"
  jq -n --arg id p-b22b --arg task "$fresh" --argjson created "$now" --argjson now "$now" --arg cmd "pwd" \
    --arg desc 'Bash "pwd"' --arg why "where" --arg pattern "pwd:*" \
    '{id: $id, task: $task, created: ($created | todate), created_epoch: $created, expires_epoch: ($now + 900),
      event: "PreToolUse", blocking: true, tool: "Bash", input: {command: $cmd},
      sig: ("sig-" + $id), desc: $desc, cwd: "/work/shop", why: $why,
      rule: "commander:elsewhere", reason: "outside", pattern: $pattern,
      reason_denied: null, session_id: null, transcript: null, transcript_off: 0}' \
    >"$CHARTROOM_HOME/permits/$fresh/p-b22b.json"
  past_sid="$(cr status --json | jq -r --arg id "$past" '.[] | select(.id == $id) | .short_id')"
  fresh_sid="$(cr status --json | jq -r --arg id "$fresh" '.[] | select(.id == $id) | .short_id')"
  board="$(cr board --json)"
  todo="$(cr todo --json)"
  [ "$(jq -c '[.lanes.needs_you[] | select(.type == "permit") | .id] | sort' <<<"$board")" = '["p-a11a"]' ]
  [ "$(jq --arg id "$past" '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$board")" -eq 0 ]
  [ "$(jq --arg id "$fresh" '[.lanes.needs_you[] | select(.id == $id and .state == "decision")] | length' <<<"$board")" -eq 1 ]
  run cr show "$past_sid"
  [ "$status" -eq 0 ]
  [[ "$output" == *"lane: none"* ]]
  [[ "$output" == *"card: p-a11a"* ]]
  [ "$(jq -c '[.items[] | select(.type == "permit") | [.ref, .kind, .tickable, .owner]]' <<<"$todo")" = "$(jq -nc --arg s "$past_sid" '[["p-a11a","permission",false,$s]]')" ]
  [ "$(jq --arg s "$past_sid" '[.items[] | select(.ref == $s and .type == "task")] | length' <<<"$todo")" -eq 0 ]
  [ "$(jq --arg s "$fresh_sid" '[.items[] | select(.ref == $s and .type == "task")] | length' <<<"$todo")" -eq 1 ]
  [ "$(jq '[.items[] | select(.ref == "p-b22b")] | length' <<<"$todo")" -eq 0 ]
  run cr todo done p-a11a
  [ "$status" -ne 0 ]
  [[ "$output" == *"chartroom permit answer p-a11a once|always|deny"* ]]
  [[ "$(jq -r '.items[] | select(.ref == "p-a11a") | .label' <<<"$todo")" == *"which file?"* ]]
  grep -q p-a11a <<<"$(cr board --no-color)"
  run cr show p-a11a
  [ "$status" -eq 0 ]
  [[ "$output" == *"which file?"* ]]
  [[ "$output" == *"chartroom permit answer p-a11a once|always|deny"* ]]
  [[ "$output" == *"lane: needs_you"* ]]
  run cr resolve p-a11a --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .type <<<"$output")" = permit ]
  [ "$(jq -r .task <<<"$output")" = "$past" ]
  [[ "$(jq -r .decision <<<"$output")" == *"which file?"* ]]
  run cr resolve p-a11a
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown id 'p-a11a'"* ]]
  [[ "$output" != *"permit answer"* ]]
  run cr todo drop p-a11a
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown id 'p-a11a'"* ]]
  [[ "$output" != *"is open"* ]]
  [[ "$output" != *"not waiting"* ]]
  run cr close p-a11a
  [ "$status" -ne 0 ]
  [[ "$output" == *"chartroom permit answer p-a11a once|always|deny"* ]]
  [ -z "$(meta_of "$past" closed)" ]
  run cr accept p-a11a
  [ "$status" -ne 0 ]
  [[ "$output" == *"chartroom permit answer p-a11a once|always|deny"* ]]
  [ -z "$(meta_of "$past" closed)" ]

  # A later progress event means the decision is no longer the task's last event.
  cr event "$past" progress "going with the first file" >/dev/null
  todo="$(cr todo --json)"
  [[ "$(jq -r '.items[] | select(.ref == "p-a11a") | .label' <<<"$todo")" != *"which file?"* ]]
  run cr show p-a11a
  [ "$status" -eq 0 ]
  [[ "$output" != *"which file?"* ]]
  [[ "$output" == *"chartroom permit answer p-a11a once|always|deny"* ]]
  run cr resolve p-a11a --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .decision <<<"$output")" = null ]
}

# One card file the desk can list. An empty answer file is written by the caller when wanted.
write_open_permit() { # <task> <p-id> <epoch-now>
  local task="$1" pid="$2" now="$3" created=$((now - 200))
  mkdir -p "$CHARTROOM_HOME/permits/$task"
  jq -n --arg id "$pid" --arg task "$task" --argjson created "$created" --argjson now "$now" --arg cmd "git status" \
    --arg desc 'Bash "git status"' --arg why "see the tree" --arg pattern "git status:*" \
    '{id: $id, task: $task, created: ($created | todate), created_epoch: $created, expires_epoch: ($now + 900),
      event: "PreToolUse", blocking: true, tool: "Bash", input: {command: $cmd},
      sig: ("sig-" + $id), desc: $desc, cwd: "/work/shop", why: $why,
      rule: "commander:elsewhere", reason: "outside", pattern: $pattern,
      reason_denied: null, session_id: null, transcript: null, transcript_off: 0}' \
    >"$CHARTROOM_HOME/permits/$task/$pid.json"
}

@test "one empty or unreadable permission answer does not hide the other card" {
  cr help 2>/dev/null | grep -q 'chartroom permit' || skip "needs the permission broker (chartroom permit)"
  export CHARTROOM_APP_PUSH_HOLD=120
  local a b now listed
  a="$(TITLE="Read the tree" new_task --backend command --command true)"
  b="$(TITLE="Read the log" new_task --backend command --command true)"
  set_meta "$a" '.dispatched = "2026-01-02T10:00:00Z"'
  set_meta "$b" '.dispatched = "2026-01-02T10:00:00Z"'
  cr event "$a" decision "which tree?" >/dev/null
  cr event "$b" decision "which log?" >/dev/null
  now="$(date +%s)"
  write_open_permit "$a" p-c33c "$now"
  write_open_permit "$b" p-d44d "$now"
  : >"$CHARTROOM_HOME/permits/$a/p-c33c.answer.json"

  run cr permit ls --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[].id] | sort' <<<"$output")" = '["p-c33c","p-d44d"]' ]
  run cr permit ls --all --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[].id] | sort' <<<"$output")" = '["p-c33c","p-d44d"]' ]
  [ "$(jq -r '.[] | select(.id == "p-c33c") | .state' <<<"$output")" = open ]
  run cr show p-d44d
  [ "$status" -eq 0 ]
  listed="$(cr todo --json)"
  [ "$(jq -c '[.items[] | select(.type == "permit") | .ref] | sort' <<<"$listed")" = '["p-c33c","p-d44d"]' ]

  printf '{' >"$CHARTROOM_HOME/permits/$a/p-c33c.answer.json"
  run cr permit ls --all --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[].id]' <<<"$output")" = '["p-d44d"]' ]
  run cr show p-d44d
  [ "$status" -eq 0 ]
  # Unset alone still sees this worker's claude on the parent chain. The detached
  # command unsets the task env and has no worker parent, as the commander's terminal does.
  run run_outside_worker permit escalate p-d44d
  [ "$status" -eq 0 ]
  [[ "$output" == *"escalated p-d44d"* ]]
  listed="$(cr todo --json)"
  [ "$(jq -c '[.items[] | select(.type == "permit") | .ref]' <<<"$listed")" = '["p-d44d"]' ]
}

@test "one unreadable permission file skips only that file, and an empty desk is not cached" {
  cr help 2>/dev/null | grep -q 'chartroom permit' || skip "needs the permission broker (chartroom permit)"
  export CHARTROOM_APP_PUSH_HOLD=120
  local a b now listed root mark
  a="$(TITLE="Read the tree" new_task --backend command --command true)"
  b="$(TITLE="Read the log" new_task --backend command --command true)"
  set_meta "$a" '.dispatched = "2026-01-02T10:00:00Z"'
  set_meta "$b" '.dispatched = "2026-01-02T10:00:00Z"'
  cr event "$a" decision "which tree?" >/dev/null
  cr event "$b" decision "which log?" >/dev/null
  now="$(date +%s)"
  write_open_permit "$a" p-c33c "$now"
  write_open_permit "$b" p-d44d "$now"
  root="$CHARTROOM_HOME/permits"
  mark="$CHARTROOM_RUNTIME_DIR/cr-permit-desk-${root//\//_}"
  mkdir -p "$CHARTROOM_RUNTIME_DIR"
  touch -t 209901010000 "$mark"
  listed="$(cr todo --json)"
  [ "$(jq -c '[.items[] | select(.type == "permit") | .ref] | sort' <<<"$listed")" = '["p-c33c","p-d44d"]' ]
  rm -f "$mark"
  cr board --json >/dev/null
  [ ! -e "$mark" ]

  chmod 000 "$CHARTROOM_HOME/permits/$a/p-c33c.json"
  if cat "$CHARTROOM_HOME/permits/$a/p-c33c.json" >/dev/null 2>&1; then
    chmod 644 "$CHARTROOM_HOME/permits/$a/p-c33c.json"
    skip "this user can still read a mode 000 file"
  fi
  listed="$(cr todo --json)"
  [ "$(jq -c '[.items[] | select(.type == "permit") | .ref]' <<<"$listed")" = '["p-d44d"]' ]
  chmod 644 "$CHARTROOM_HOME/permits/$a/p-c33c.json"
  listed="$(cr todo --json)"
  [ "$(jq -c '[.items[] | select(.type == "permit") | .ref] | sort' <<<"$listed")" = '["p-c33c","p-d44d"]' ]

  printf '{"answer":"once","by":"commander","at":"2026-01-02T10:00:00Z"}\n' >"$CHARTROOM_HOME/permits/$a/p-c33c.answer.json"
  chmod 000 "$CHARTROOM_HOME/permits/$a/p-c33c.answer.json"
  listed="$(cr todo --json)"
  [ "$(jq -c '[.items[] | select(.type == "permit") | .ref] | sort' <<<"$listed")" = '["p-c33c","p-d44d"]' ]
  chmod 644 "$CHARTROOM_HOME/permits/$a/p-c33c.answer.json"
  listed="$(cr todo --json)"
  [ "$(jq -c '[.items[] | select(.type == "permit") | .ref]' <<<"$listed")" = '["p-d44d"]' ]
  [ ! -e "$mark" ]
}

@test "a NUL in an answer read ahead of other cards does not drop them" {
  cr help 2>/dev/null | grep -q 'chartroom permit' || skip "needs the permission broker (chartroom permit)"
  export CHARTROOM_APP_PUSH_HOLD=120
  local t now root first again ans listed board
  t="$(TITLE="Read the tree" new_task --backend command --command true)"
  set_meta "$t" '.dispatched = "2026-01-02T10:00:00Z"'
  cr event "$t" decision "which tree?" >/dev/null
  now="$(date +%s)"
  write_open_permit "$t" p-0001 "$now"
  write_open_permit "$t" p-0002 "$now"
  write_open_permit "$t" p-0003 "$now"
  root="$CHARTROOM_HOME/permits"
  : >"$root/$t/p-0001.answer.json"
  : >"$root/$t/p-0002.answer.json"
  : >"$root/$t/p-0003.answer.json"
  # The desk walks cards in find order. The NUL goes in the first answer, so it
  # is read ahead of the other cards. Writing an existing file does not add a
  # directory entry, and the next find must still name that same card first.
  first="$(find "$root" -mindepth 2 -maxdepth 2 -name 'p-*.json' \
    ! -name 'p-*.answer.json' ! -name 'p-*.late.json' ! -name 'p-*.escalated.json' -print | head -n 1)"
  [ -n "$first" ]
  ans="${first%.json}.answer.json"
  printf '\0' >"$ans"
  again="$(find "$root" -mindepth 2 -maxdepth 2 -name 'p-*.json' \
    ! -name 'p-*.answer.json' ! -name 'p-*.late.json' ! -name 'p-*.escalated.json' -print | head -n 1)"
  [ "$again" = "$first" ]
  [ "$(wc -c <"$ans" | tr -d ' ')" -eq 1 ]
  [ "$(tr -d '\000' <"$ans" | wc -c | tr -d ' ')" -eq 0 ]
  listed="$(cr todo --json)"
  [ "$(jq -c '[.items[] | select(.type == "permit") | .ref] | sort' <<<"$listed")" = '["p-0001","p-0002","p-0003"]' ]
  board="$(cr board --json)"
  [ "$(jq -c '[.lanes.needs_you[] | select(.type == "permit") | .id] | sort' <<<"$board")" = '["p-0001","p-0002","p-0003"]' ]
}

# A command run outside this process's ancestors, with the task env unset.
run_outside_worker() {
  local o="$BATS_TEST_TMPDIR/outw.$RANDOM" i
  (
    unset CHARTROOM_TASK CLAUDECODE CLAUDE_PID CLAUDE_CODE_SESSION_ID
    ( "$CHARTROOM" "$@" >"$o.out" 2>&1; echo $? >"$o.rc" ) 3>&- &
  )
  for i in $(seq 1 100); do [[ -f "$o.rc" ]] && break; sleep 0.1; done
  cat "$o.out" 2>/dev/null || true
  return "$(cat "$o.rc" 2>/dev/null || echo 1)"
}

@test "permission cards are read when perl and python3 are not on PATH" {
  cr help 2>/dev/null | grep -q 'chartroom permit' || skip "needs the permission broker (chartroom permit)"
  local a b e now nopy t p listed stamp
  a="$(TITLE="Read the tree" new_task --backend command --command true)"
  b="$(TITLE="Read the log" new_task --backend command --command true)"
  e="$(TITLE="Read the note" new_task --backend command --command true)"
  now="$(date +%s)"
  write_open_permit "$a" p-c33c "$now"
  write_open_permit "$b" p-d44d "$now"
  write_open_permit "$e" p-e55e "$now"
  printf '   \n' >"$CHARTROOM_HOME/permits/$a/p-c33c.answer.json"
  printf '{' >"$CHARTROOM_HOME/permits/$b/p-d44d.answer.json"
  # Two hours old, so the hour skip sees it. Space alone is no answer, so the card stays listed.
  stamp="$(date -r "$((now - 7200))" +%Y%m%d%H%M.%S 2>/dev/null)" || stamp="$(date -d "@$((now - 7200))" +%Y%m%d%H%M.%S)"
  touch -t "$stamp" "$CHARTROOM_HOME/permits/$a/p-c33c.answer.json"
  nopy="$BATS_TEST_TMPDIR/nopy"
  mkdir -p "$nopy"
  for t in dirname basename readlink mktemp date cat stat tr wc sed awk uname mkdir rm mv cp ls grep ps sort tail head find touch; do
    p="$(command -v "$t" 2>/dev/null || true)"
    [[ -n "$p" ]] && ln -sf "$p" "$nopy/$t"
  done
  # /bin is perl and python3 where /bin and /usr/bin are the same directory. The read uses this PATH only.
  export PATH="$BIN:$nopy"
  run command -v python3
  [ "$status" -ne 0 ]
  run command -v perl
  [ "$status" -ne 0 ]
  run command -v find
  [ "$status" -eq 0 ]
  run command -v touch
  [ "$status" -eq 0 ]
  run cr permit ls --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[].id] | sort' <<<"$output")" = '["p-c33c","p-e55e"]' ]
  run cr permit ls --all --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[].id] | sort' <<<"$output")" = '["p-c33c","p-e55e"]' ]
  [ "$(jq -r '[.[] | select(.id == "p-c33c" or .id == "p-e55e") | .state] | unique[]' <<<"$output")" = open ]
  listed="$(cr todo --json)"
  [ "$(jq -c '[.items[] | select(.type == "permit") | .ref] | sort' <<<"$listed")" = '["p-c33c","p-e55e"]' ]
}

@test "an unknown permission id is no such task" {
  run cr close p-deadbeef
  [ "$status" -ne 0 ]
  [[ "$output" == *"no such task"* ]]
  [[ "$output" != *"permit answer"* ]]
  run cr accept p-deadbeef
  [ "$status" -ne 0 ]
  [[ "$output" == *"no such task"* ]]
  [[ "$output" != *"permit answer"* ]]
  run cr todo done p-deadbeef
  [ "$status" -ne 0 ]
  [[ "$output" == *"no such task"* ]]
  [[ "$output" != *"permit answer"* ]]
  run cr resolve p-deadbeef
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown id 'p-deadbeef'"* ]]
  [[ "$output" != *"permit answer"* ]]
  [[ "$output" != *"no such task"* ]]
}

@test "an answered permission card carries its own state" {
  cr help 2>/dev/null | grep -q 'chartroom permit' || skip "needs the permission broker (chartroom permit)"
  export CHARTROOM_APP_PUSH_HOLD=120
  local a now at
  a="$(TITLE="Pick one" new_task --backend command --command true)"
  set_meta "$a" '.dispatched = "2026-01-02T10:00:00Z"'
  cr event "$a" decision "pick one?" >/dev/null
  now="$(date +%s)"
  write_open_permit "$a" p-0007abcd "$now"
  at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  jq -n --arg at "$at" '{answer:"once", by:"commander", at:$at}' >"$CHARTROOM_HOME/permits/$a/p-0007abcd.answer.json"
  run cr resolve p-0007abcd --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .state <<<"$output")" = answered ]
  [ "$(jq -r .decision <<<"$output")" = null ]
  run cr show p-0007abcd
  [ "$status" -eq 0 ]
  [[ "$output" == *"state: answered"* ]]
  [[ "$output" != *"permit answer"* ]]
  [[ "$output" != *"pick one?"* ]]
  run cr show p-0007abcd --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .text <<<"$output")" = "already answered" ]
  [ "$(jq -r .state <<<"$output")" = answered ]
  [ "$(jq -r .decision <<<"$output")" = null ]
  [ "$(jq -r '.answer_cmd // empty' <<<"$output")" = "" ]
}

@test "a non-blocking card does not repeat the decision, and a lapsed card is marked missed" {
  cr help 2>/dev/null | grep -q 'chartroom permit' || skip "needs the permission broker (chartroom permit)"
  export CHARTROOM_APP_PUSH_HOLD=120
  local t now sid todo exp
  t="$(TITLE="Retry the call" new_task --backend command --command true)"
  set_meta "$t" '.dispatched = "2026-01-02T10:00:00Z"'
  cr event "$t" decision "retry it?" >/dev/null
  now="$(date +%s)"
  write_open_permit "$t" p-c33c "$now"
  write_open_permit "$t" p-d44d "$now"
  jq '.blocking = false' "$CHARTROOM_HOME/permits/$t/p-c33c.json" >"$BATS_TEST_TMPDIR/p-c33c.json"
  mv "$BATS_TEST_TMPDIR/p-c33c.json" "$CHARTROOM_HOME/permits/$t/p-c33c.json"
  exp=$((now - 30))
  jq --argjson exp "$exp" '.expires_epoch = $exp' "$CHARTROOM_HOME/permits/$t/p-d44d.json" >"$BATS_TEST_TMPDIR/p-d44d.json"
  mv "$BATS_TEST_TMPDIR/p-d44d.json" "$CHARTROOM_HOME/permits/$t/p-d44d.json"
  sid="$(cr status --json | jq -r --arg id "$t" '.[] | select(.id == $id) | .short_id')"
  todo="$(cr todo --json)"
  [ "$(jq -r --arg id p-c33c '.items[] | select(.ref == $id) | .label | startswith("allow:")' <<<"$todo")" = true ]
  [[ "$(jq -r --arg id p-c33c '.items[] | select(.ref == $id) | .label' <<<"$todo")" != *"retry it?"* ]]
  [[ "$(jq -r --arg s "$sid" '.items[] | select(.ref == $s and .type == "task") | .label' <<<"$todo")" == *"retry it?"* ]]
  [[ "$(jq -r --arg id p-d44d '.items[] | select(.ref == $id) | .label' <<<"$todo")" == *"(missed)"* ]]
  [[ "$(jq -r --arg id p-d44d '.items[] | select(.ref == $id) | .label' <<<"$todo")" != *"retry it?"* ]]
  [ "$(jq -r --arg id p-d44d '.items[] | select(.ref == $id) | .label | startswith("allow:")' <<<"$todo")" = true ]
}

@test "a posted card and proposed stories resolve to the command that opens them" {
  local q init sid
  q="$(cr ask --title "Ship the note?" --option Yes --option No)"
  [[ "$q" =~ ^q-[0-9a-f]{4,}$ ]]
  run cr resolve "$q"
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown id '$q'"* ]]
  run cr artifact add "$q" --kind message --title Reply - <<<"hello"
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown id '$q'"* ]]
  [ ! -e "$CHARTROOM_HOME/tasks/$q" ]
  run cr resolve "$q" --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .type <<<"$output")" = card ]
  [ "$(jq -r .show_cmd <<<"$output")" = "chartroom ask show $q" ]
  [ "$(jq -r .answer_cmd <<<"$output")" = "chartroom ask answer $q" ]
  run cr show "$q"
  [ "$status" -eq 0 ]
  [[ "$output" == *"show: chartroom ask show $q"* ]]
  [[ "$output" == *"answer: chartroom ask answer $q"* ]]
  run cr todo done "$q"
  [ "$status" -ne 0 ]
  [[ "$output" == *"chartroom ask show $q and chartroom ask answer $q"* ]]
  [[ "$output" != *"unknown id"* ]]

  cr ask answer "$q" --pick 1 >/dev/null
  [ "$(jq --arg id "$q" '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$(cr board --json)")" -eq 0 ]
  [ "$(jq --arg id "$q" '[.items[] | select(.ref == $id)] | length' <<<"$(cr todo --json)")" -eq 0 ]
  run cr resolve "$q" --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .type <<<"$output")" = card ]
  run cr todo done "$q"
  [ "$status" -ne 0 ]
  [[ "$output" == *"chartroom ask answer $q"* ]]
  [[ "$output" != *"unknown id"* ]]

  run cr todo done q-0000dead
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown id"* ]]

  init="$(cr initiative new --name Checkout)"
  [[ "$init" =~ ^in-[0-9a-f]{4,}$ ]]
  cr initiative story add "$init" --title "Pay" >/dev/null
  sid="stories-$init"
  [ "$(jq --arg id "$sid" '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$(cr board --json)")" -eq 1 ]
  run cr resolve "$sid"
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown id '$sid'"* ]]
  run cr artifact add "$sid" --kind message --title Reply - <<<"hello"
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown id '$sid'"* ]]
  [ ! -e "$CHARTROOM_HOME/tasks/$sid" ]
  run cr todo drop "$sid"
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown id '$sid'"* ]]
  [[ "$output" != *"initiative"* ]]
  run cr resolve "$sid" --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .type <<<"$output")" = initiative ]
  [ "$(jq -r .page_cmd <<<"$output")" = "chartroom initiative show $init" ]
  [ "$(jq -r .initiative <<<"$output")" = "$init" ]
  run cr show "$sid"
  [ "$status" -eq 0 ]
  [[ "$output" == *"page: chartroom initiative show $init"* ]]
  run cr todo done "$sid"
  [ "$status" -ne 0 ]
  [[ "$output" == *"chartroom initiative show $init"* ]]
  [[ "$output" != *"unknown id"* ]]
  run cr resolve stories-in-0000
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown id"* ]]
}

@test "a task titled P or Q resolves, shows, closes and accepts as that task" {
  local p q p2 other
  p="$(TITLE=P new_task --backend command --command true)"
  q="$(TITLE=Q new_task --backend command --command true)"
  [[ "$p" =~ ^p-[0-9a-f]{4}$ ]]
  [[ "$q" =~ ^q-[0-9a-f]{4}$ ]]
  run cr resolve "$p"
  [ "$status" -eq 0 ]
  [ "$output" = "$p" ]
  run cr resolve "$p" --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .type <<<"$output")" = task ]
  [ "$(jq -r .id <<<"$output")" = "$p" ]
  run cr show "$p"
  [ "$status" -eq 0 ]
  [[ "$output" != *"permission card"* ]]
  run cr show "$q"
  [ "$status" -eq 0 ]
  [[ "$output" != *"ask show"* ]]
  [[ "$output" != *"posted card"* ]]
  run cr resolve "$q" --json
  [ "$status" -eq 0 ]
  [ "$(jq -r .type <<<"$output")" = task ]
  [ "$(jq -r .id <<<"$output")" = "$q" ]
  run cr todo done "$q"
  [ "$status" -ne 0 ]
  [[ "$output" != *"posted card"* ]]
  [[ "$output" != *"unknown id"* ]]
  run cr accept "$q"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$q is "* ]]
  [[ "$output" != *"permission card"* ]]
  other="$(TITLE="Other work" new_task --backend command --command true)"
  run cr accept "$q" "$other"
  [ "$status" -ne 0 ]
  [[ "$output" != *"permission card"* ]]
  [[ "$output" == *"not awaiting review"* ]]
  run cr close "$p"
  [ "$status" -eq 0 ]
  [[ "$output" == *"closed $p"* ]]
  [[ "$output" != *"permission card"* ]]
  [ -n "$(meta_of "$p" closed)" ]
  p2="$(TITLE=P new_task --backend command --command true)"
  run cr close "$p2" "$other"
  [ "$status" -eq 0 ]
  [[ "$output" == *"closed $p2"* ]]
  [[ "$output" == *"closed $other"* ]]
  [[ "$output" != *"permission card"* ]]
  run cr close "$q"
  [ "$status" -eq 0 ]
  [[ "$output" == *"closed $q"* ]]
}

@test "a dropped posted card is off the board and off todo" {
  local q board todo
  q="$(cr ask --title "Ship the note?" --option Yes --option No)"
  [[ "$q" =~ ^q-[0-9a-f]{4,}$ ]]
  [ "$(jq --arg id "$q" '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$(cr board --json)")" -eq 1 ]
  [ "$(jq --arg id "$q" '[.items[] | select(.ref == $id)] | length' <<<"$(cr todo --json)")" -eq 1 ]
  run cr todo drop "$q"
  [ "$status" -eq 0 ]
  board="$(cr board --json)"
  todo="$(cr todo --json)"
  [ "$(jq --arg id "$q" '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$board")" -eq 0 ]
  [ "$(jq --arg id "$q" '[.items[] | select(.ref == $id)] | length' <<<"$todo")" -eq 0 ]
}

@test "an ask answered in the app leaves the board and todo when Needs me marks it sent" {
  local work tag other wsid snap board todo card runbook note ids
  # Dispatched, so the blocked report is on the desk. No terminal is recorded, so the
  # steer dies at once and the answer is only told on.
  work="$(TITLE="Hold the shipment" new_task --backend hc:claude)"
  set_meta "$work" '.dispatched = "2026-01-01T00:00:00Z"'
  cr event "$work" blocked "Which day ships?" >/dev/null
  tag="$(cr inbox add --project shop "Send the release note?")"
  other="$(cr inbox add --project shop "Keep the other question?")"
  [[ "$tag" =~ ^i-[0-9a-f]{4,}$ ]]
  [[ "$other" =~ ^i-[0-9a-f]{4,}$ ]]
  cr artifact add "$work" --kind runbook --title "Cleanup steps" - <<<"make clean" >/dev/null
  cr artifact add "$tag" --kind message --title "Release note" - <<<"hello" >/dev/null
  wsid="$(cr status --json | jq -r --arg id "$work" '.[] | select(.id == $id) | .short_id')"

  snap="$(cr app snapshot --json)"
  board="$(cr board --json)"
  todo="$(cr todo --json)"
  card="$(jq -r --arg id "$work" '.needs[] | select(.type == "task" and .task == $id and .sent == null) | .card' <<<"$snap")"
  runbook="$(jq -r --arg id "$wsid" '.items[] | select(.ref == $id) | .artifacts[0].ref' <<<"$todo")"
  note="$(jq -r --arg id "$tag" '.items[] | select(.ref == $id) | .artifacts[0].ref' <<<"$todo")"
  [[ "$card" == ev-"$work"-* ]]
  [ -n "$runbook" ]
  [ -n "$note" ]
  [ "$runbook" != null ]
  [ "$note" != null ]

  ids="$(jq -nc --arg w "$work" --arg t "$tag" --arg o "$other" '[$w, $t, $o] | sort')"
  [ "$(jq -c '[.needs[] | select(.sent == null) | if .type == "task" then .task else .id end] | sort' <<<"$snap")" = "$ids" ]
  [ "$(jq -c '[.lanes.needs_you[] | if .type == "inbox" then .short_id elif .type == "task" then .id else .id end] | sort' <<<"$board")" = "$ids" ]
  [ "$(jq -nc --arg w "$wsid" --arg t "$tag" --arg o "$other" '[$w, $t, $o] | sort')" = "$(jq -c '[.items[].ref] | sort' <<<"$todo")" ]
  [ "$(jq -c --arg id "$wsid" '.items[] | select(.ref == $id) | [.artifacts[].ref]' <<<"$todo")" = "[\"$runbook\"]" ]
  [ "$(jq -c --arg id "$tag" '.items[] | select(.ref == $id) | [.artifacts[].ref]' <<<"$todo")" = "[\"$note\"]" ]
  [ "$(jq --arg id "$runbook" '[.items[] | select(.ref == $id)] | length' <<<"$todo")" -eq 0 ]
  [ "$(jq --arg id "$note" '[.items[] | select(.ref == $id)] | length' <<<"$todo")" -eq 0 ]
  [ "$(cr status --json | jq -r --arg id "$work" '.[] | select(.id == $id) | .state')" = blocked ]

  CR_ASK_STEER_WAIT=1 run cr ask answer "$card" --via app --note "Wednesday"
  [ "$status" -eq 0 ]
  [[ "$output" == "answered $card (told the XO: "* ]]
  [[ "$output" != *"steered"* ]]
  run cr ask answer "$tag" --via app --note "send it"
  [ "$status" -eq 0 ]
  [[ "$output" == "answered $tag (told the XO: "* ]]
  [[ "$output" != *"steered"* ]]
  [ "$(cr status --json | jq -r --arg id "$work" '.[] | select(.id == $id) | .state')" = blocked ]

  snap="$(cr app snapshot --json)"
  board="$(cr board --json)"
  todo="$(cr todo --json)"
  [ "$(jq --arg id "$work" '[.needs[] | select(.sent == null and .task == $id)] | length' <<<"$snap")" -eq 0 ]
  [ "$(jq --arg id "$tag" '[.needs[] | select(.sent == null and .id == $id)] | length' <<<"$snap")" -eq 0 ]
  [ "$(jq --arg id "$work" '[.needs[] | select(.sent != null and .task == $id)] | length' <<<"$snap")" -eq 1 ]
  [ "$(jq --arg id "$tag" '[.needs[] | select(.sent != null and .id == $id)] | length' <<<"$snap")" -eq 1 ]
  [ "$(jq --arg id "$other" '[.needs[] | select(.sent == null and .id == $id)] | length' <<<"$snap")" -eq 1 ]
  [ "$(jq -c '[.lanes.needs_you[] | if .type == "inbox" then .short_id elif .type == "task" then .id else .id end] | sort' <<<"$board")" = "[\"$other\"]" ]
  [ "$(jq -c '[.items[].ref] | sort' <<<"$todo")" = "[\"$other\"]" ]
  [ "$(jq --arg id "$runbook" '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$board")" -eq 0 ]
  [ "$(jq --arg id "$note" '[.lanes.needs_you[] | select(.id == $id)] | length' <<<"$board")" -eq 0 ]
  [ "$(jq --arg id "$runbook" '[.items[] | select(.ref == $id)] | length' <<<"$todo")" -eq 0 ]
  [ "$(jq --arg id "$note" '[.items[] | select(.ref == $id)] | length' <<<"$todo")" -eq 0 ]

  cr event "$work" blocked "Need a newer call" >/dev/null
  snap="$(cr app snapshot --json)"
  board="$(cr board --json)"
  todo="$(cr todo --json)"
  local card2
  card2="$(jq -r --arg id "$work" '.needs[] | select(.type == "task" and .task == $id and .sent == null) | .card' <<<"$snap")"
  [[ "$card2" == ev-"$work"-* ]]
  [ "$card2" != "$card" ]
  ids="$(jq -nc --arg w "$work" --arg o "$other" '[$w, $o] | sort')"
  [ "$(jq -c '[.needs[] | select(.sent == null) | if .type == "task" then .task else .id end] | sort' <<<"$snap")" = "$ids" ]
  [ "$(jq -c '[.lanes.needs_you[] | if .type == "inbox" then .short_id elif .type == "task" then .id else .id end] | sort' <<<"$board")" = "$ids" ]
  [ "$(jq -nc --arg w "$wsid" --arg o "$other" '[$w, $o] | sort')" = "$(jq -c '[.items[].ref] | sort' <<<"$todo")" ]
  [ "$(jq -c --arg id "$wsid" '.items[] | select(.ref == $id) | [.artifacts[].ref]' <<<"$todo")" = "[\"$runbook\"]" ]
  [ "$(jq --arg id "$runbook" '[.items[] | select(.ref == $id)] | length' <<<"$todo")" -eq 0 ]
  [ "$(jq --arg id "$tag" '[.needs[] | select(.sent == null and .id == $id)] | length' <<<"$snap")" -eq 0 ]
}
