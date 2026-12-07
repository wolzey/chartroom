# lanes.jq - classify status rows into the board's lanes. Input: the array of task rows built
# by board_json (status_rows + task_extra_json). Arguments:
#   $inbox    {waiting:[{short_id,date,project,text}], approvals:[...]} from inbox.md, and
#             relays:[{id,from,at,text,re,project,...}], the open relays from other homes
#             (lib/relay.sh): not cards, since they are the XO's to weigh, not the commander's
#   $prs      {url: {state, reviewDecision, isDraft}} (empty when gh is absent or disabled)
#   $hours    how far back "Recently finished" reaches
#   $artifacts        the open artifacts (artifacts_json --open); each card carries its own
#   $artifact_counts  {open, message, runbook, note}
#   $home, $version
#   $home_name  the home's name in the list of homes (lib/homes.sh), "" when it has none
#   $focus    focus mode's {projects, since, until}, or null (lib/focus.sh)
#   $permits      permission cards (lib/permit.sh's rows). null counts as none.
#   $permit_at    epoch seconds for that hold. Not a number: jq's now.
#   $permit_hold  seconds (CHARTROOM_APP_PUSH_HOLD). Not a number: 120.
#                 A caller that passes none gets these defaults ($ARGS.named).
#   $drops        optional {ref: {at, via, told, words}}. A posted card or a task the
#                 commander dropped is left out, as todo leaves it out. An inbox line
#                 is ticked off and is not stashed. Missing: none.
#   $snoozes      optional {ref: until}, snoozes still in force (lib/snooze.sh). An item
#                 snoozed under the same ref Needs me uses is left off Needs you. Missing: none.
#   $asks         optional {task id: its open ask id, ev-<task>-<offset>}. That is the ref
#                 a decision, blocker or failure is snoozed under. Missing: none.
#   $asked        optional {task id: when its open ask was written}. A drop is compared
#                 with that time, as todo does. A later progress line is not a newer ask.
#                 Missing: the task's last event time.
#   $answers      optional {ask ref: answer}. An inbox line, or a task ask the commander
#                 already answered, is left off Needs you at the same moment Needs me
#                 marks it sent. The task or the inbox line is kept for todo, which uses
#                 it only so the draft that ask owns stays folded. Missing: none.
#
# Rules (docs/dashboard.md, "The board", documents the same table; needs_you follows lib/route.jq):
#   needs_you    decision, blocked, failed, review (a worker reported done; it waits on the
#                commander's accept or close); any --breaking task or [breaking] draft (A20, even
#                a cold review); inbox "Waiting ..." items; unowned message/runbook artifacts (F2);
#                an open posted card (an answered, withdrawn or dropped card is not; a typed card
#                linked to a desk row's current ask is folded into that row, except a review row,
#                the same way the app folds it), proposed initiative stories, and a permission
#                card the router has put on the desk. That card replaces a decision that is not
#                breaking; the decision
#                stays on the card (its .decision) when the card is blocking and still open.
#                A card still inside the hold is on no lane. A snoozed item is left off.
#                A dropped task is left off. Its folded drafts stay folded: the task is
#                kept for todo, which then leaves it out of the list. A task ask or an
#                inbox line the commander already answered is left off the same way, and
#                kept for that fold. A snoozed desk task or inbox ask is kept the same
#                way, and todo uses it only so the draft that ask owns stays folded. An
#                inbox line the commander ticks off is gone.
#                Live blocking permission cards lead the lane, nearest expiry first.
#                Non-breaking cold reviews (review_of set, B1) stay off the desk; awaiting-input
#                (A5), approvals (E3) and non-breaking drafts owned by an open ask (F1) never land
#                here.
#   in_progress  working, drafting, awaiting-input (for the second mate / XO), or waiting (a
#                stopped worker inside its `waiting` window; the card carries what it waits on
#                and until when)
#   on_hold      stopped-silent or waiting-overdue; non-breaking cold reviews in failed, blocked
#                or decision (finished cold reviews in review/done stay out of the lanes, under
#                their parent); working/done whose last event (other than the worker's own
#                `waiting` event) says it waits on a person; done with an open PR that still needs
#                someone's review (from gh)
#   ready        done (accepted by the commander), not closed, nothing above applies
#   recent       closed within $hours, or done with every known PR merged/closed (gh)
#
# Every card carries in_focus and held from its row or inbox item (lib/focus.sh), and breaking
# (a `--breaking` report or inbox item: first in Needs you). The top-level
# focus is $focus plus held, the count of held cards (null while focus is off).

include "route" {search: "./"};

# Flag tokens stay in the event line. The board and the todo list show the words.
def strip_flag_display:
  sub("^(?<pre>([a-z-]+: )?(\\[breaking\\] )?)\\[(class|needs|on|phase):[a-z0-9-]+\\] "; "\(.pre)");
def ts: if . == null or . == "" then null else (try fromdateiso8601 catch null) end;
def waits_on_person:
  (. // "") | test("waiting (on|for)|awaiting (review|approval|response|reply|feedback|merge|sign-?off)|pending (review|approval)|on hold|blocked on (a |the )?(review|approval|person|human)"; "i");
def priority: {"decision": 0, "blocked": 1, "failed": 2, "review": 3}[.] // 4;
# Attach only artifacts that do NOT promote to their own Needs you card (F1 folded drafts, F3
# pages, F4 notes); desk-routed F2 / A20 drafts appear once as their own Needs you card.
def attached($type; $owner; $open): [$artifacts[]
  | select(.owner_type == $type and .owner == $owner and (route_artifact($open)).route != "desk")
  | {ref, owner_type, owner, slug, title, kind, updated}];

now as $now
| ($now - ($hours * 3600)) as $since
| . as $raw_rows
| task_asks($raw_rows; ($inbox.waiting // []); ($inbox.cards // [])) as $task_asks
| open_asks($raw_rows; ($inbox.waiting // []); ($inbox.cards // [])) as $open_asks
| ([$raw_rows[] | select((.review_of // "") != "" and .state != "closed")
    | {parent: .review_of,
       item: {id, short_id: (.short_id // .id), title, state,
              in_focus: (.in_focus != false), breaking: (.breaking // false),
              last_event: (.last_event // .last),
              last_at: (.last_event_at // .last_at // .dispatched // .created),
              has_report}}]
   | group_by(.parent) | map({key: .[0].parent, value: map(.item)}) | from_entries) as $reviews_by_parent
# Callers that predate the desk cards pass no permit arguments. $permits is a compile
# error when it was never set; $ARGS.named is null for a missing name.
| (if (($ARGS.named.permits // null) | type) == "array" then $ARGS.named.permits else [] end) as $pin
| (if (($ARGS.named.permit_at // null) | type) == "number" then $ARGS.named.permit_at else $now end) as $pc
| (if (($ARGS.named.permit_hold // null) | type) == "number" then $ARGS.named.permit_hold else 120 end) as $ph
| (if (($ARGS.named.drops // null) | type) == "object" then $ARGS.named.drops else {} end) as $drops
| (if (($ARGS.named.snoozes // null) | type) == "object" then $ARGS.named.snoozes else {} end) as $snoozes
| (if (($ARGS.named.asks // null) | type) == "object" then $ARGS.named.asks else {} end) as $asks
| (if (($ARGS.named.asked // null) | type) == "object" then $ARGS.named.asked else {} end) as $asked
| (if (($ARGS.named.answers // null) | type) == "object" then $ARGS.named.answers else {} end) as $answers
| def snooze_hit($ref): ($ref | type) == "string" and (($snoozes[$ref] // null) | type) == "string";
  def answer_hit($ref): ($ref | type) == "string" and (($answers[$ref] // null) | type) == "object";
  def task_ref:
    if (.state | IN("decision", "blocked", "failed", "awaiting-input")) and ((.ask_id // null) | type) == "string"
    then .ask_id else .id end;
  def drop_at:
    if (.state | IN("decision", "blocked", "failed", "awaiting-input")) and (($asked[.id] // null) | type) == "string"
    then $asked[.id] else .last_at end;
  ([$raw_rows[] | {key: .id, value: .}] | from_entries) as $by_id
| [$pin[] | . as $p
   | ($by_id[$p.task] // null) as $t
   | select($t != null and (($t.state // "") | IN("done", "closed") | not))
   | ({surface: "permit", state: ($p.state // "open"), escalated: $p.escalated,
       created_epoch: $p.created_epoch, expires_epoch: $p.expires_epoch,
       blocking: ($p.blocking == true)} | route({now: $pc, hold: $ph})) as $rt
   | select($rt.route == "desk")
   | {type: "permit", id: $p.id, short_id: $p.id, task: $t.id, task_short: ($t.short_id // $t.id),
      title: ($t.title // $p.id), desc: ($p.desc // ""), project: ($t.project // null),
      kind: "permission", state: "permission", reason: "permission", lane: "needs_you",
      last_event: ($p.desc // ""), last_at: ($p.created // null),
      expires_epoch: ($p.expires_epoch // null),
      decision: (if ($p.blocking == true) and (($p.state // "open") == "open") then
                  ((($t.last_event // $t.last // "")) as $ev | if ($ev | startswith("decision: ")) then $ev[10:] else null end)
                else null end),
      blocking: ($p.blocking == true), missed: (($p.state // "open") != "open"),
      held: ($t.held // false), in_focus: ($t.in_focus != false), breaking: false,
      prs: [], files: [], reviews: [],
      artifacts: [$artifacts[]
        | select(.owner_type == "task" and .owner == $t.id and (route_artifact($open_asks)).route == "fold")
        | {ref, owner_type, owner, slug, title, kind, updated, path: (.path // null)}],
      escalated: (if ($p | permit_xo_handover) then {at: $p.escalated.at, by: ($p.escalated.by // "xo"), note: ($p.escalated.note // "")} else null end),
      route: "desk"}] as $desk_permits
| ([$desk_permits[] | select(.blocking and (.missed | not)) | .task] | unique) as $replace
| map(
    . as $t
    | ($t | route_task({task_asks: $task_asks})) as $rt
    | ($t.prs | map({url: .} + ($prs[.] // {}) | .state = ((.state // "unknown") | ascii_upcase))) as $pr
    | (($t.last_event // $t.last) | if type == "string" then strip_flag_display else . end) as $ev
    | (($ev // "") | startswith("waiting: ")) as $said_waiting
    | (($t.closed | ts) // null) as $closed_at
    | ($pr | length > 0 and all(.[]; .state == "MERGED" or .state == "CLOSED") and any(.[]; .state == "MERGED")) as $merged
    | ($pr | any(.[]; .state == "OPEN" and (.reviewDecision == "REVIEW_REQUIRED" or .reviewDecision == "CHANGES_REQUESTED"))) as $in_review
    | ($t | board_task_lane($rt; ($closed_at != null and $closed_at >= $since); $merged; $in_review; ($ev | waits_on_person); $said_waiting)) as $lane
    | (($t.in_focus == false) and ($rt.route == "desk")) as $held
    | {type: "task", id, short_id: ($t.short_id // $t.id), title, project, kind, backend, state, live, created, closed,
       review_of: ($t.review_of // null),
       landed: ($t.landed // false),
       has_open_ask: ($task_asks[$t.id] // false),
       ask_id: ($asks[$t.id] // null),
       reviews: ($reviews_by_parent[$t.id] // []),
       last_event: $ev, last_at: ($t.last_event_at // $t.last_at // $t.dispatched // $t.created),
       prs: $pr, files, has_report, waiting_on: ($t.waiting_on // null), waiting_until: ($t.waiting_until // null),
       artifacts: attached("task"; $t.id; $open_asks),
       breaking: ($t.breaking // false), in_focus: ($t.in_focus != false), held: $held,
       lane: $lane,
       reason: ($t | board_task_reason($rt; $lane; ($pr | length); $merged; $in_review))}
    | if ((.breaking // false) | not) and .state == "decision" and .lane == "needs_you" and (.id | IN($replace[])) then .lane = null else . end
    | select(.lane != null))
| . as $tasks
| ($tasks | map(select(
    .lane == "needs_you"
    and (drop_of($drops; [task_ref]; .id; drop_at) != null)
    and (snooze_hit(task_ref) | not)
    and (answer_hit(task_ref) | not)))) as $drop_tasks
| ($tasks | map(select(
    .lane == "needs_you"
    and answer_hit(task_ref)
    and (snooze_hit(task_ref) | not)))) as $answered_tasks
| ($tasks | map(select(.lane == "needs_you" and snooze_hit(task_ref)))) as $snoozed_tasks
| ($inbox.waiting | to_entries | map(select((.value | route_inbox).route == "desk")
    | {type: "inbox", id: ("inbox-" + (.key | tostring)), short_id: (.value.short_id // null), project: (.value.project // null), title: .value.text,
       date: .value.date, last_at: (if .value.date then .value.date + "T00:00:00Z" else null end),
       lane: "needs_you", state: "inbox", reason: "waiting on you (inbox)", prs: [], files: [],
       artifacts: (if .value.short_id then attached("inbox"; .value.short_id; $open_asks) else [] end),
       breaking: (.value.text | startswith("[breaking] ")), in_focus: (.value.in_focus != false), held: (.value.held // false)}
    )) as $inbox_desk
| ($inbox_desk | map(select((snooze_hit(.short_id) | not) and (answer_hit(.short_id) | not)))) as $waiting
| ($inbox_desk | map(select(answer_hit(.short_id) and (snooze_hit(.short_id) | not)))) as $answered_inbox
| ($inbox_desk | map(select(snooze_hit(.short_id)))) as $snoozed_inbox
| [$artifacts[]
    | select((route_artifact($open_asks)).route == "desk")
    | . as $a
    | (first($raw_rows[] | select(.id == $a.owner and $a.owner_type == "task")) // null) as $oc
    | (artifact_breaking or ($oc.breaking // false)) as $brk
    | artifact_held($focus; $oc) as $held
    | {type: "artifact", id: .ref, short_id: .ref, kind: .kind,
       owner_type: .owner_type, owner: .owner, slug: .slug,
       project: (.project // $oc.project // null), title: (.title // .ref),
       last_at: (.updated // .created // null),
       lane: "needs_you", state: "artifact",
       reason: (if .kind == "message" then "draft to send" else "runbook to run" end),
       prs: [], files: [], artifacts: [],
       breaking: $brk, in_focus: ($held | not), held: $held}
    | select(snooze_hit(.id) | not)] as $desk_artifacts
# The app folds one typed card into a desk row that is not a review: the card linked to
# that row's current ask (oldest still open, or the last when every one is answered).
# A listed permission card that replaced the row carries that same card. Either way the
# card is not also its own Needs you item. A review row does not fold.
| (def primary_id:
     (sort_by([.asked_at // "", .id // ""])) as $cs
     | (([$cs[] | select((.answer.at // null) == null)][0]) // $cs[-1]).id;
   def linked($tid; $ask):
     [$inbox.cards[]?
       | select(.inbox != true and (.task // "") == $tid
           and (.type != null or any(.questions[]?; .type != null))
           and (.for // "") == $ask and ((.answer.withdrawn // false) | not))];
   ([$tasks[]
      | select(.lane == "needs_you" and (app_task_status != "review") and ((.ask_id // "") != ""))
      | . as $t
      | linked($t.id; $t.ask_id)
      | select(length > 0)
      | primary_id]
    + [$desk_permits[]
      | select(.blocking == true and (.missed | not))
      | . as $p
      | select([$tasks[] | select(.id == $p.task and .lane == "needs_you")] | length == 0)
      | ($asks[$p.task] // "") as $ask
      | select($ask != "")
      | linked($p.task; $ask)
      | select(length > 0)
      | primary_id])
 ) as $folded
| [$inbox.cards[]?
    | select(.answer == null)
    | select(({surface: "card"} | route).route == "desk")
    | select(drop_of($drops; [.id]; null; .asked_at) == null)
    | select(snooze_hit(.id) | not)
    # index's argument is read against the folded ids, so the card id is bound first.
    | (.id as $cid | select(($folded | index($cid)) | not))
    | {type: "card", id, short_id: .id, task: (.task // null), answer: (.answer // null),
       title, project: (.project // null),
       text: (.context // (if ((.questions // []) | length) == 1 then (.questions[0].text // .questions[0].context) else null end) // .title),
       questions: (.questions // []),
       last_at: (.asked_at // null),
       lane: "needs_you", state: "card",
       reason: (if ((.questions // []) | length) > 1 then "round" else "posted card" end),
       prs: [], files: [], artifacts: [],
       breaking: false, in_focus: true, held: false}] as $desk_cards
| [$inbox.initiatives[]?
    | select((.progress.proposed // 0) > 0)
    | select(({surface: "stories"} | route).route == "desk")
    | select(snooze_hit("stories-" + .id) | not)
    | {type: "initiative", id: ("stories-" + .id), short_id: ("stories-" + .id), initiative: .id,
       title: ("Approve the stories of " + (.name // .id)),
       text: ("The XO proposes \(.progress.proposed) \(if .progress.proposed == 1 then "story" else "stories" end): edit, drop, add, order and approve them."),
       project: null, last_at: (.created // null),
       lane: "needs_you", state: "initiative", reason: "stories",
       prs: [], files: [], artifacts: [],
       breaking: false, in_focus: true, held: false}] as $desk_stories
| def by_recent: sort_by(.last_at // "") | reverse;
  # Live blocking cards first (nearest expiry), then breaking. Everything else keeps
  # the order it was built in: decision, blocked, failed, review, then inbox.
  # The index is the tie break: jq's sort is not stable.
  def board_desk_order:
    to_entries
    | sort_by(
        .value as $v
        | (($v.type == "permit") and ($v.blocking == true) and (($v.missed // false) | not)) as $clock
        | [(if $clock then 0 else 1 end),
           (if $clock then ($v.expires_epoch // 0) else 0 end),
           (if ($v.breaking // false) then 0 else 1 end),
           .key])
    | map(.value);
  def lane($l): $tasks | map(select(.lane == $l));
  {
    generated_at: ($now | todate),
    home: $home,
    home_name: (if $home_name == "" then null else $home_name end),
    version: $version,
    recent_hours: $hours,
    lanes: {
      needs_you: (((lane("needs_you")
                   | map(select(
                       (drop_of($drops; [task_ref]; .id; drop_at) == null)
                       and (snooze_hit(task_ref) | not)
                       and (answer_hit(task_ref) | not)))
                   | sort_by([(.state | priority), (.last_at // "")]))
                   + $waiting + $desk_artifacts + $desk_permits + $desk_cards + $desk_stories) | board_desk_order),
      in_progress: (lane("in_progress") | by_recent),
      on_hold: (lane("on_hold") | by_recent),
      ready: (lane("ready") | by_recent),
      shipped: (lane("shipped") | by_recent),
      recent: ((lane("recent") | map(.finished_at = (.closed // .last_at))) | sort_by(.finished_at // "") | reverse)
    },
    inbox: {waiting: ($inbox.waiting | length), approvals: $inbox.approvals, relays: ($inbox.relays // [])},
    artifacts: $artifact_counts
  }
| .counts = (.lanes | map_values(length))
| if ($drop_tasks | length) > 0 then .dropped_tasks = $drop_tasks else . end
| if ($answered_tasks | length) > 0 then .answered_tasks = $answered_tasks else . end
| if ($answered_inbox | length) > 0 then .answered_inbox = $answered_inbox else . end
| if ($snoozed_tasks | length) > 0 then .snoozed_tasks = $snoozed_tasks else . end
| if ($snoozed_inbox | length) > 0 then .snoozed_inbox = $snoozed_inbox else . end
| .focus = (if $focus == null then null else $focus + {held: ([.lanes[][] | select(.held)] | length)} end)
