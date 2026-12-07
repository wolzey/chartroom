# todo.jq - the commander's next steps, from the board. Input: the board (lanes.jq's output);
# output: the board plus .todo. Arguments:
#   $artifacts  the open artifacts (artifacts_json --open), every one, on a card or not
#   $kept       {ref: kept_at}: when the commander last kept an item gone cold (lib/snooze.sh);
#               optional, none kept without it
#   $drops      {ref: drop}: what the commander dropped and the XO was told of (lib/todo.sh,
#               drops_json); optional. A dropped item is left out (lib/route.jq drop_of), as the
#               app's Needs me shows it sent, until the XO acts; .todo.dropped lists them.
#               An inbox line is ticked off and writes no drop record, so it is not one.
#   $asked      {task id: when its open ask was written} (lib/todo.sh, todo_asked_json, from
#               app_last_ask, as the app's snapshot dates a task's ask); optional. A task waiting
#               on a decision, a blocker or a failure counts from its ask, not from its last event
#   $snoozes    {ref: until}, snoozes still in force (lib/snooze.sh); optional. An item snoozed
#               under the same ref Needs me uses is left off the list. The board passes those
#               asks on as snoozed_tasks and snoozed_inbox, and they are used only to fold the
#               draft the ask owns. Missing: none.
#   $answers    {ask ref: answer} (lib/ask.sh answers_json); optional. An inbox line, or a task
#               ask already answered, is left off the list at the same moment Needs me marks it
#               sent. The board passes that ask on as answered_tasks and answered_inbox, used
#               only to fold the draft the ask owns. Missing: none.
# Routing is shared with lanes.jq and lib/app/snapshot.jq through lib/route.jq.
#
# .todo = {focus, count, held, cold, dropped, items}. An item is one thing the commander owes:
#   inbox                       an open "Waiting on the commander" item: a question, or their own (`todo add`)
#   decision, blocked, failed   a task waiting on their word
#   ready                       finished work in review: a PR or a report to read, until they accept or close it
#   message, runbook            an open draft whose owner has no open ask (F2); one owned by an open ask
#                               folds inside that ask's .artifacts (F1)
#   permission                  a permission card the router has put on the desk. Not ticked from
#                               the list: it clears when it is answered with
#                               `chartroom permit answer <p-id> once|always|deny`. Its command is
#                               not scanned for urgent or a due date. The label names the decision.
#   card                        an open posted card the router put on the desk. An answered or
#                               withdrawn card is not listed. A typed card the board folded into
#                               its row is not listed again. It is answered with
#                               `chartroom ask show` and `chartroom ask answer`, not ticked here.
#   stories                     proposed initiative stories the router put on the desk. Approved
#                               on the initiative page (`chartroom initiative show`), not ticked here.
# Each is {ref, type, kind, owner, project, title, text, label, why, since, due, breaking, held,
# tickable, path, artifacts, kept_at, cold_at, cold}: ref is what `todo done` takes (null on an
# untagged inbox line), owner what `show` and /continue take, label the one line the views print,
# path an artifact's text, artifacts the folded message/runbook drafts attached to the ask, and
# cold whether it has gone cold (lib/route.jq cold_at, the rule the app's Needs me folds by: 14
# days from when it was asked, or from kept_at).
#
# Order: a live blocking permission card first (nearest expiry), then breaking (a "[breaking] "
# or "[urgent] " mark, the card's breaking, or the word urgent or asap), then by the earliest
# date in the text still ahead of the item (2026-10-22, 2026-10-19 06:00Z; a date alone is its
# midnight UTC), then oldest. What has gone cold comes last. A permission card is never cold,
# and its command is not scanned for urgent or a due date.
#
# Focus mode (lib/focus.sh) decides what is held; this only reads it: each card's held, in_focus
# and breaking, and the board's .focus. An artifact is held when its owner's card is out of focus;
# one whose owner is on no card (a closed task, an answered inbox line) by focus_item; never one
# marked "[breaking] " or on a breaking card. Urgency only orders the list: an urgent item focus
# mode holds stays held. count is what is not held, held what is. Without focus mode no card
# carries a mark and nothing is held.

include "route" {search: "./"};

def marked: test("^\\[(breaking|urgent)\\] "; "i");
def unmark: sub("^\\[(breaking|urgent)\\] +"; ""; "i");
def urgent: marked or test("(?<!not )(?<!non-)\\b(urgent|asap)\\b"; "i");
# The earliest date in the text that lies ahead of the item: a date on or before the day it was
# written is a record ("(asked 2026-10-17)"), not a due date; a time later that day still counts.
def due($since):
  [scan("([0-9]{4}-[0-9]{2}-[0-9]{2})(?:[T ]([0-9]{2}:[0-9]{2})(?::[0-9]{2})?Z?)?")
   | {at: (.[0] + "T" + (.[1] // "00:00") + ":00Z"), timed: (.[1] != null)}
   | select((.at | try fromdateiso8601 catch null) != null)
   | select($since == null or (if .timed then .at >= $since else .at[0:10] > $since[0:10] end))
   | .at] | min;
def verb: {decision: "decide: ", blocked: "blocked: ", failed: "failed: ", message: "send: ", runbook: "run: ", permission: "allow: ", round: "decide: ", stories: "approve: "}[.] // "";

. as $b
| ($ARGS.named.kept // {}) as $kept # (optional: a caller that keeps nothing passes none)
| ($ARGS.named.drops // {}) as $drops
| ($ARGS.named.asked // {}) as $asked
| ($ARGS.named.snoozes // {}) as $snoozes
| (if (($ARGS.named.answers // null) | type) == "object" then $ARGS.named.answers else {} end) as $answers
| def snooze_hit($ref): ($ref | type) == "string" and (($snoozes[$ref] // null) | type) == "string";
  def answer_hit($ref): ($ref | type) == "string" and (($answers[$ref] // null) | type) == "object";
  ($b.focus // null) as $f
| [$b.lanes[][]] as $cards
| ([$b.lanes.needs_you[] | select(.type == "task")] + ($b.dropped_tasks // [])) as $desk_tasks
| [$b.lanes.needs_you[] | select(.type == "inbox") | {short_id, text: (.text // .title), re: (.re // null), breaking: (.breaking // false)}] as $desk_inboxes
| [$b.lanes.needs_you[] | select(.type == "card")] as $posted
| task_asks($desk_tasks; $desk_inboxes; $posted) as $task_asks
| def card_of($a):
    first($cards[] | select(.type == $a.owner_type
      and (if .type == "task" then .id else .short_id end) == $a.owner))
    // (if $a.owner_type == "task" then first($cards[] | .reviews[]? | select(.id == $a.owner)) else null end)
    // null;
  ([$desk_tasks[] | select((route_task({task_asks: $task_asks})).route == "desk")
     | select(snooze_hit(if (.state | IN("decision", "blocked", "failed", "awaiting-input")) and ((.ask_id // null) | type) == "string" then .ask_id else .id end) | not)
     | .state as $s
     | if $s == "review" then
         {ref: .short_id, type, kind: "ready", owner: .short_id, project, title, text: .title, why: .reason,
          _task: .id, since: .last_at, held: (.held // false), card_breaking: (.breaking // false), _ask_key: ask_key("task"; .id),
          _answer_ref: .id,
          _kept: kept_at_of($kept; [.id, .short_id]; .id)}
       else
         {ref: .short_id, type, kind: $s, owner: .short_id, project, title, _task: .id,
          text: ((.last_event // "") | if startswith($s + ": ") then .[($s | length) + 2:] else "" end),
          since: ($asked[.id] // .last_at), held: (.held // false), card_breaking: (.breaking // false), _ask_key: ask_key("task"; .id),
          _answer_ref: (if ((.ask_id // null) | type) == "string" then .ask_id else .id end),
          _kept: kept_at_of($kept; [.id, .short_id]; .id)}
         | if .text == "" then .text = .title else . end
       end]
   + [$b.lanes.needs_you[] | select(.type == "inbox")
     | select((route_inbox).route == "desk")
     | select(snooze_hit(.short_id) | not)
     | {ref: .short_id, type, kind: "inbox", owner: .short_id, project, title, text: .title,
        since: .last_at, held: (.held // false), card_breaking: (.breaking // false),
        _ask_key: (if .short_id then ask_key("inbox"; .short_id) else null end),
        _answer_ref: .short_id,
        _kept: kept_at_of($kept; [.short_id]; null)}]
   + [$b.lanes.needs_you[] | select(.type == "card" and .answer == null)
     | select(snooze_hit(.id) | not)
     | {ref: .short_id, type: "card", kind: (if .reason == "round" then "round" else "decide" end),
        owner: (.short_id // null), project, title, text: (.text // .title // ""),
        since: .last_at, held: (.held // false), card_breaking: false, _ask_key: null,
        _kept: kept_at_of($kept; [.short_id]; null)}]
   + [$b.lanes.needs_you[] | select(.type == "initiative")
     | select(snooze_hit(.id) | not)
     | {ref: .short_id, type: "initiative", kind: "stories", owner: .short_id, project, title,
        text: (.text // .title // ""),
        since: .last_at, held: (.held // false), card_breaking: false, _ask_key: null,
        _kept: kept_at_of($kept; [.short_id]; null)}]
   + [$b.lanes.needs_you[] | select(.type == "permit")
     | {ref: (.short_id // .id), type: "permit", kind: "permission", owner: (.task_short // null),
        project, title, text: (.desc // .title // ""),
        call: (.desc // .title // ""), decision: (.decision // null),
        expires_epoch: (.expires_epoch // null), blocking: (.blocking == true), missed: (.missed // false),
        since: .last_at, held: (.held // false), card_breaking: (.breaking // false),
        artifacts: [.artifacts[]? | {ref, kind, title, path: (.path // null)}],
        _ask_key: null}]) as $asks
| ([$asks[] | select(.type == "task") | .ref]) as $listed
| [$asks[]
   | .owner as $o
   | if .type == "permit" and ($o != null) and (($listed | index($o)) != null)
     then .artifacts = [] else . end] as $asks
| ($desk_tasks + ($b.snoozed_tasks // []) + ($b.answered_tasks // [])) as $fold_tasks
| ($desk_inboxes + [($b.snoozed_inbox // [])[] | {short_id, text: (.text // .title), re: (.re // null), breaking: (.breaking // false)}] + [($b.answered_inbox // [])[] | {short_id, text: (.text // .title), re: (.re // null), breaking: (.breaking // false)}]) as $fold_inboxes
| open_asks($fold_tasks; $fold_inboxes; $posted) as $open_asks
| ([$artifacts[] | . as $a | ($a | route_artifact($open_asks)) as $r | select($r.route == "fold")
    | {into: $r.into, art: {ref: $a.ref, kind: $a.kind, title: $a.title, path: ($a.path // null)}}]
   | group_by(.into) | map({key: .[0].into, value: map(.art)}) | from_entries) as $folded
| ([$asks[] | select(.type == "permit") | .artifacts[]?.ref]) as $on_card
| ([$asks[] | . + {artifacts: (if ._ask_key != null then ($folded[._ask_key] // []) else (.artifacts // []) end)} | del(._ask_key)]
   + [$artifacts[] | select((route_artifact($open_asks)).route == "desk")
     | select(snooze_hit(.ref) | not)
     | select(.ref as $r | ($on_card | index($r)) == null)
     | . as $a
     | (first($b.lanes.needs_you[] | select(.type == "artifact" and .id == $a.ref)) // null) as $ac
     | (if $ac == null then card_of($a) else null end) as $c
     | {ref, type: "artifact", kind, owner: (.ref | split("/") | .[0]),
        project: (if $ac != null then $ac.project else (.project // $c.project) end),
        title, text: .title, since: .created, path, artifacts: [],
        _cold_from: (.updated // .created), _kept: kept_at_of($kept; [.ref]; null),
        card_breaking: (if $ac != null then ($ac.breaking // false) else (($c.breaking // false) or artifact_breaking) end),
        held: (if $ac != null then ($ac.held // false) else artifact_held($f; $c) end)}])
| map(.title = (.title // .ref // .owner // "") | .text = (if (.text // "") == "" then .title else .text end)
    # (what may go cold is what the app folds: its breaking is the card's, never a word of urgency)
    | ._cold_ok = ({ref, kind, breaking: .card_breaking} | cold_eligible)
    | .breaking = (if .type == "permit" then (.card_breaking // false) else (.card_breaking or (.text | urgent)) end)
    | del(.card_breaking)
    | .text |= unmark
    | .due = (if .type == "permit" then null else (.since as $s | .text | due($s)) end)
    | .label = (if .type == "permit" then
                 "allow: " + (.call // .text)
                 + (if (.decision // "") != "" then " — " + .decision
                    elif (.title // "") != "" and .title != (.call // .text) then " — " + .title
                    else "" end)
                 + (if .missed then " (missed)" else "" end)
               elif .kind == "ready" then "\(.why // "ready"): \(.text)"
               else (.kind | verb) + .text end)
    | .tickable = ((.type == "inbox" and .ref != null) or .type == "artifact")
    # (an artifact counts from its last edit, as the app's Needs me shows it)
    | .kept_at = (._kept // null)
    | .cold_at = (if ._cold_ok then cold_at(._cold_from // .since; .kept_at) else null end)
    | .cold = gone_cold(now)
    | ._dropped = (if ._task then drop_of($drops; [._task]; ._task; .since)
                 elif .type == "card" then drop_of($drops; [.ref]; null; .since)
                 else null end)
    | ._answered = (answer_hit(._answer_ref))
    | {ref, type, kind, owner, project: (.project // null), title, text, label, why: (.why // null),
       since: (.since // null), due, breaking, held, tickable, path: (.path // null),
       artifacts: (.artifacts // []),
       kept_at, cold_at, cold, _dropped, _answered,
       expires_epoch: (.expires_epoch // null), blocking: (.blocking // false), missed: (.missed // false)})
| [.[] | select(._dropped != null) | {ref, at: ._dropped.at, told: ._dropped.told}] as $dropped
| map(select(._dropped == null and (._answered | not)) | del(._dropped, ._answered))
| sort_by([
    (if (.type == "permit" and .blocking == true and (.missed | not)) then 0 else 1 end),
    (if (.type == "permit" and .blocking == true and (.missed | not)) then (.expires_epoch // 0) else 0 end),
    (if .cold then 1 else 0 end),
    (if .breaking then 0 else 1 end),
    (if .due then 0 else 1 end),
    (.due // ""),
    (.since // "~")])
| map(del(.expires_epoch, .blocking, .missed))
| . as $items
| [($b.lanes.shipped // [])[]
   | {ref: .short_id, type: "task", kind: "shipped", group: "shipped", rule: "A13",
      owner: .short_id, project: (.project // null), title: (.title // .id),
      label: ("shipped: " + (.title // .id)), since: (.last_at // null)}] as $fyi
| ($b | del(.dropped_tasks, .dropped_inbox, .snoozed_tasks, .snoozed_inbox, .answered_tasks, .answered_inbox)) + {todo: {focus: $f, count: ([$items[] | select(.held | not)] | length),
               held: ([$items[] | select(.held)] | length),
               cold: ([$items[] | select(.cold and (.held | not))] | length), dropped: $dropped, items: $items, fyi: $fyi}}
