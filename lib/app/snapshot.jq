# snapshot.jq - one home as the app sees it: every task with its app status (the seven of the
# design), and Needs me, built from the records alone. Input (lib/app.sh, app_snapshot_json):
#   {home, home_name, machine, version, rows: [status rows + extras], inbox: {waiting, approvals},
#    artifacts: [open artifacts], cards: [open posted cards], answers: {id: answer}, tells: [told
#    messages, newest last], snoozes: {ref: until}, kept: {ref: kept_at} (lib/snooze.sh, keeps_json),
#    drops: {ref: {at, via, told, words}} (lib/todo.sh, drops_json),
#    focus: {projects, since, until} | null,
#    requests, initiatives, permits: [permission cards, lib/permit.sh's rows],
#    now: epoch seconds, hold: seconds (CHARTROOM_APP_PUSH_HOLD, default 120)}
# The server only caches and serves this; what an item means is decided here.
#
# App status (the design's seven) from a task's state (lib/route.jq app_task_status):
#   drafting                                  -> drafting
#   working                                   -> working   (stalled: a warning, never a status)
#   waiting, waiting-overdue, stopped-silent  -> waiting   (overdue / stopped without reporting: a warning)
#   decision, blocked, failed                 -> needs     (waiting for non-breaking cold reviews: a warning)
#   awaiting-input                            -> working   (at a prompt: a warning; the XO's to handle,
#                                                           never in Needs me: it shows nothing to answer)
#   review                                    -> review
#   done                                      -> done      (accepted)
#   closed                                    -> closed
# queued has no source until initiatives hold stories (slice 4) or remote dispatch places work.
#
# Needs me groups: decide (worker decisions, posted cards, inbox questions), approve (plan
# approvals, proposed initiative stories), unblock (blocked, failed), read (a done report or PR to
# review, unowned drafts to send or run). What reaches Needs me is decided by lib/route.jq (shared
# with lanes.jq and todo.jq): cold reviews (B1), recorded chat approvals (E3), awaiting-input (A5)
# and drafts owned by an open ask (F1, kept on the ask's .artifacts) stay off the desk. An item
# answered from the app (or the terminal) leaves the list for "sent" until the XO acts on it; a
# snoozed item leaves it until its time; an item focus mode holds is counted, not listed. Every item
# that can go cold carries cold_at (lib/route.jq: 14 days from when it was asked, or from when the
# commander last kept it, kept_at); the app folds it under "Gone cold" once that time has passed.

include "route" {search: ".."};

def cut($n): if . == null then null elif length > $n then .[0:$n - 1] + "…" else . end;
# Live blocking permission cards first, nearest expiry first; then breaking; then oldest.
def desk_order:
  sort_by((.kind == "permission" and .blocking and (.missed | not)) as $clock
          | [(if $clock then 0 else 1 end), (if $clock then .expires_epoch else 0 end),
             (if .breaking then 0 else 1 end), (.at // "")]);
# a title from free text: the first ~100 characters, at a word boundary
def headline: if . == null then null elif length > 100 then (.[0:100] | sub("[\\s,;:(]+[^\\s]*$"; "")) + "…" else . end;
def plan_ask: test("plan (is )?ready for (your )?approval|approve the plan|plan.md (is )?ready"; "i");
def askline: sub("^[^ ]+ [a-z-]+: ?"; "");

. as $in
| ($in.answers // {}) as $answers
| ($in.snoozes // {}) as $snoozes
| ($in.kept // {}) as $kept
| ($in.drops // {}) as $drops
| ([$in.tells[]? | {key: .id, value: .}] | from_entries) as $tells
| ([$in.artifacts[]? | {ref, owner_type, owner, slug, title, kind, project: (.project // null), updated}]) as $arts
| def arts_of($type; $id): [$arts[] | select(.owner_type == $type and .owner == $id)];
  def sent($id): ($answers[$id] // null) as $a
    | if $a == null then null
      else {at: $a.at, via: $a.via, withdrawn: ($a.withdrawn // false), told: $a.told,
            read_by_xo: (if $a.told then ($tells[$a.told].acked // false) else null end), words: ($a.words | cut(600))} end;
  # A task's or a card's drop (lib/todo.sh todo drop): the XO is told and nothing is closed, so the
  # item shows as sent, its words the drop's, until the XO withdraws or closes it (lib/route.jq drop_of).
  # An inbox line is ticked off and writes no drop record, so a drop object for an inbox ref is not a sent mark.
  def dropped:
    if (.type == "task" or .type == "card") and .ref then
      drop_of($drops; [.ref]; (if .type == "task" then .task else null end); .at) as $d
      | if $d == null then null
        else {at: $d.at, via: $d.via, withdrawn: false, told: $d.told, dropped: true,
              read_by_xo: (if $d.told then ($tells[$d.told].acked // false) else null end), words: ($d.words | cut(600))} end
    else null end;
  # each Needs me (and holding) item's own records: its answer (or its drop), its snooze, its keep,
  # and when it goes cold (lib/route.jq cold_at: 14 days from the later of asked and kept; null if
  # it never does)
  def marked:
    . + {sent: ((if .card then sent(.card) else null end) // dropped),
         snoozed_until: (if .ref and $snoozes[.ref] then $snoozes[.ref] else null end),
         kept_at: kept_at_of($kept; [.ref]; (if .type == "task" then .task else null end))}
    | .cold_at = (if cold_eligible then cold_at(.at; .kept_at) else null end);

[$in.rows[]? | . as $t
  | {id, short_id: (.short_id // .id), title, project, kind, backend, state, live,
     status: ($t | app_task_status), warning: ($t | app_task_warning),
     created, dispatched: (.dispatched // null), closed: (.closed // null),
     last_event: (.last_event // .last), last_at: (.last_event_at // .last_at // .dispatched // .created),
     waiting_on, waiting_until, branch: (.branch // null), prs: (.prs // []), files: (.files // []),
     has_report, breaking: (.breaking // false), in_focus: (.in_focus != false), held: (.held // false),
     landed: (.landed // false),
     ask: (.ask // null), intent: (.intent // null), artifacts: arts_of("task"; .id),
     links: (.links // []), priority: (.priority // null), labels: (.labels // []),
     initiative: (.initiative // null), milestone: (.milestone // null),
     review_of: (.review_of // null), machine: (.machine // null)}] as $tasks0
| task_asks($tasks0; ($in.inbox.waiting // []); ($in.cards // [])) as $task_asks
| [$tasks0[] | . as $t | . + {held: (($t.in_focus == false) and (($t | route_task({task_asks: $task_asks})).route == "desk"))}] as $tasks

# Permission cards (lib/permit.sh): a worker's tool call waiting on the commander (blocking), or a
# retry auto mode refused. An open card stays off Needs me for the hold (the same
# CHARTROOM_APP_PUSH_HOLD the push reads) and is listed in `holding` so the push can track it
# without a second wait. It reaches Needs me when the XO hands it over, when the hold has passed,
# or when a blocking card has no more than the hold left on its clock, including a card on a cold
# review. A card stays for an hour after it expired or lapsed unanswered (missed: only an allow,
# which the worker retries). A card of a task that is done, closed or gone is dropped. While the
# card is still in holding, the task's own decision stays on Needs me, and on the board and todo.
# A card listed on the desk replaces that decision on all three. A breaking task is never dropped.
| ([$tasks[] | {key: .id, value: .}] | from_entries) as $by_id
| open_asks($tasks; ($in.inbox.waiting // []); ($in.cards // [])) as $open_asks
| ($in.now // now) as $now
| (if ($in.hold | type) == "number" then $in.hold else 120 end) as $hold
| [$in.permits[]? | . as $p | ($by_id[$p.task] // null) as $t
   | select($t != null and ($t.status | IN("done", "closed") | not))
   | ({surface: "permit", state: ($p.state // "open"), escalated: $p.escalated,
       created_epoch: $p.created_epoch, expires_epoch: $p.expires_epoch,
       blocking: ($p.blocking == true)} | route({now: $now, hold: $hold})) as $rt
   | select($rt.route == "desk" or $rt.route == "below")
   | {where: $rt.route,
      item: {id: $p.id, type: "permit", kind: "permission", group: "decide", ref: null, permit: $p.id,
      task: $t.id, short_id: $t.short_id, title: $t.title, project: $t.project,
      at: $p.created, created_epoch: $p.created_epoch, expires_epoch: $p.expires_epoch,
      blocking: ($p.blocking == true), missed: ($p.state != "open"),
      state_permit: $p.state, tool: $p.tool, command: (if $p.tool == "Bash" then ($p.input.command // null) else null end),
      input: (if $p.tool == "Bash" then null else ($p.input | tojson | cut(4000)) end),
      desc: $p.desc, why: ($p.why // ""), cwd: ($p.cwd // ""), rule: $p.rule, reason: $p.reason, pattern: $p.pattern,
      reason_denied: ($p.reason_denied // null), summary: $p.desc, live: $t.live, state: $t.state,
      artifacts: [$t.artifacts[] | select((route_artifact($open_asks)).route == "fold")],
      # handed directly to the commander (by the XO, or direct_desk by the second mate): listed and
      # pushed at once, and the card says so. A legacy second-mate record without direct_desk is no
      # hand-over.
      escalated: (if ($p | permit_xo_handover) then ({at: $p.escalated.at, by: ($p.escalated.by // "xo"), note: ($p.escalated.note // "")} + (if $p.escalated.direct_desk == true then {direct_desk: true} else {} end)) else null end),
      breaking: false, held: $t.held}}] as $permit_routed
| [$permit_routed[] | select(.where == "desk") | .item] as $permits
| [$permit_routed[] | select(.where == "below") | .item] as $holding_items
# Only a card on the desk replaces its task's decision. A card still in holding does not,
# and a breaking task stays even when its card is listed.
| ([$permits[] | select(.blocking and (.missed | not)) | .task] | unique) as $permit_tasks

| [$tasks[] | select((route_task({task_asks: $task_asks})).route == "desk")
    | select(.breaking == true or .state != "decision" or (.id | IN($permit_tasks[]) | not))
    | . as $t
    | ($t.ask) as $ask
    | (if $t.status == "review" then
         {kind: "review", group: "read",
          sub: (if ($t.prs | length) > 0 then "PR to review" elif $t.has_report then "report to read" else "awaiting review" end),
          ref: $t.id, summary: ($t.last_event | cut(900))}
       elif $ask == null then
         {kind: (if $t.state == "decision" then "decide" else $t.state end),
          group: (if $t.state == "decision" then "decide" else "unblock" end), ref: $t.id, summary: ($t.last_event | cut(900))}
       else ($ask.line | askline) as $text
         | {kind: (if $ask.kind == "decision" then (if ($text | plan_ask) then "approve" else "decide" end)
                   elif $ask.kind == "awaiting-input" then "input"
                   else $ask.kind end),
            group: (if $ask.kind == "decision" then (if ($text | plan_ask) then "approve" else "decide" end) else "unblock" end),
            ref: $ask.id, card: $ask.id, text: $text, summary: ($text | cut(4000)), asked_at: $ask.line[0:20]} end) as $it
    | $it + {id: $it.ref, type: "task", task: $t.id, short_id: $t.short_id, title: $t.title, project: $t.project,
             at: ($it.asked_at // $t.last_at), breaking: $t.breaking, held: $t.held,
             prs: $t.prs, has_report: $t.has_report, files: $t.files, intent: $t.intent,
             artifacts: [$t.artifacts[] | select((route_artifact($open_asks)).route != "desk")],
             live: $t.live, state: $t.state}] as $desk_tasks
| [$in.cards[]? | select(({surface: "card"} | route).route == "desk")
    | select(.answer == null or ((.answer.at | fromdateiso8601? // 0) > now - 48 * 3600))
    | {id, type: "card", kind: (if (.questions | length) > 1 then "round" else "decide" end), group: "decide",
       ref: .id, card: .id, title, project, task, initiative, at: .asked_at, round, context, questions,
       summary: (.context // (if (.questions | length) == 1 then .questions[0].context else null end)),
       breaking: false, held: false}] as $desk_cards
| [$in.inbox.waiting[]? | select(.short_id != null)
    | select((route_inbox).route == "desk")
    | {id: .short_id, type: "inbox", kind: "inbox", group: "decide", ref: .short_id, card: .short_id,
       title: (.text | headline), text, summary: .text, project, at: (if .date then .date + "T00:00:00Z" else null end),
       breaking: (.text | startswith("[breaking] ")), held: (.held // false),
       artifacts: [arts_of("inbox"; .short_id)[] | select((route_artifact($open_asks)).route != "desk")]}] as $desk_inbox
| [$in.inbox.approvals[]? | select((route_approval).route == "desk")
    | {id: ("approval-" + (.text | @base64 | gsub("[^A-Za-z0-9]"; "") | .[0:20])), type: "approval", kind: "approval", group: "approve",
       ref: null, title: (.text | headline), text, summary: .text, project, at: (if .date then .date + "T00:00:00Z" else null end),
       breaking: false, held: false}] as $desk_approvals
# stories the XO proposed for an initiative: the commander approves them on its page
| [$in.initiatives[]? | select((.progress.proposed // 0) > 0)
    | select(({surface: "stories"} | route).route == "desk")
    | {id: ("stories-" + .id), type: "initiative", kind: "stories", group: "approve", ref: ("stories-" + .id), initiative: .id,
       title: ("Approve the stories of " + .name), summary: "The XO proposes \(.progress.proposed) \(if .progress.proposed == 1 then "story" else "stories" end): edit, drop, add, order and approve them.",
       project: null, at: .created, breaking: false, held: false}] as $desk_stories
| [$arts[] | select((route_artifact($open_asks)).route == "desk")
    | (if .owner_type == "task" then ($by_id[.owner] // null) else null end) as $oc
    | {id: .ref, type: "artifact", kind: "artifact", group: "read", sub: .kind, ref: .ref, title,
       project: (.project // $oc.project // null), owner_type, owner, slug, at: .updated,
       breaking: (($oc.breaking // false) or artifact_breaking),
       held: artifact_held($in.focus; $oc)}] as $desk_artifacts
| [$tasks[] | . as $t
    | ($t | route_task({task_asks: $task_asks})) as $rt
    | select($rt.route == "fyi")
    | {id: $t.id, type: "task", kind: "shipped", group: ($rt.group // "shipped"), route: "fyi", rule: $rt.rule,
       sub: "Shipped", ref: $t.id, task: $t.id, short_id: $t.short_id, title: $t.title, project: $t.project,
       at: $t.last_at, breaking: false, held: false, landed: ($t.landed // false),
       prs: $t.prs, has_report: $t.has_report, files: $t.files, intent: $t.intent,
       summary: ($t.last_event | cut(900)),
       artifacts: [$t.artifacts[] | select((route_artifact($open_asks)).route != "desk")],
       live: $t.live, state: $t.state,
       sent: null,
       snoozed_until: (if $snoozes[$t.id] then $snoozes[$t.id] else null end)}] as $fyi
| ($desk_tasks + $desk_cards + $desk_inbox + $desk_approvals + $desk_stories + $permits + $desk_artifacts) as $all
# `route` is the desk router's destination. Needs me is the desk. Holding is below it. A permit's
# own `rule` stays the policy rule (commander:outward); this does not replace it.
| ($all | map(marked + {route: "desk"})) as $all
| ($holding_items | map(marked + {route: "below"})) as $holding
| {schema: 1, home: $in.home_name, path: $in.home, machine: $in.machine, version: $in.version,
   generated_at: (now | todate), focus: $in.focus,
   counts: {needs: ([$all[] | select(.sent == null and .snoozed_until == null and (.held | not))] | length),
            held: ([$all[] | select(.held and .sent == null)] | length),
            snoozed: ([$all[] | select(.snoozed_until != null and .sent == null)] | length),
            sent: ([$all[] | select(.sent != null)] | length),
            fyi: ([$fyi[] | select(.snoozed_until == null)] | length),
            cold: ([$all[] | select(.sent == null and .snoozed_until == null and (.held | not) and gone_cold($now))] | length)},
   cold_days: cold_days,
   # a live blocking permission card first, nearest expiry first: the only items with a clock.
   # `holding` is the same shape, off the desk: open cards still inside the hold. The push tracks
   # them and sends one only once it is listed in needs. Not counted in counts.needs.
   needs: ($all | desk_order),
   holding: ($holding | desk_order),
   fyi: ($fyi | sort_by(.at // "") | reverse),
   tasks: $tasks,
   tells: ([$in.tells[]? | {id, at, via, re, project, acked, text: (.text | cut(300))}] | .[-30:]),
   # new work asked for from the app, not briefed yet: the board shows it in Drafting
   requests: [$in.requests[]? | {id, title, description: (.description | cut(600)), project, priority, initiative, at}],
   # initiatives in brief: the list, the sidebar, and the board's Queued stories (approved or held, no task yet)
   initiatives: [$in.initiatives[]?]}
