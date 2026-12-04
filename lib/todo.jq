# todo.jq - the commander's next steps, from the board. Input: the board (lanes.jq's output);
# output: the board plus .todo. Argument:
#   $artifacts  the open artifacts (artifacts_json --open), every one, on a card or not
# Routing is shared with lanes.jq and lib/app/snapshot.jq through lib/route.jq.
#
# .todo = {focus, count, held, items}. An item is one thing the commander owes:
#   inbox                       an open "Waiting on the commander" item: a question, or their own (`todo add`)
#   decision, blocked, failed   a task waiting on their word
#   ready                       finished work in review: a PR or a report to read, until they accept or close it
#   message, runbook            an open draft whose owner has no open ask (F2); one owned by an open ask
#                               folds inside that ask's .artifacts (F1)
# Each is {ref, type, kind, owner, project, title, text, label, why, since, due, breaking, held,
# tickable, path, artifacts}: ref is what `todo done` takes (null on an untagged inbox line), owner
# what `show` and /continue take, label the one line the views print, path an artifact's text, and
# artifacts the folded message/runbook drafts attached to the ask.
#
# Order: breaking first (a "[breaking] " or "[urgent] " mark, the card's breaking, or the word
# urgent or asap), then by the earliest date in the text still ahead of the item (2026-10-22,
# 2026-10-19 06:00Z; a date alone is its midnight UTC), then oldest first.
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
def verb: {decision: "decide: ", blocked: "blocked: ", failed: "failed: ", message: "send: ", runbook: "run: "}[.] // "";

. as $b
| ($b.focus // null) as $f
| [$b.lanes[][]] as $cards
| [$b.lanes.needs_you[] | select(.type == "task")] as $desk_tasks
| [$b.lanes.needs_you[] | select(.type == "inbox") | {short_id, text: (.text // .title), re: (.re // null), breaking: (.breaking // false)}] as $desk_inboxes
| task_asks($desk_tasks; $desk_inboxes; []) as $task_asks
| def card_of($a):
    first($cards[] | select(.type == $a.owner_type
      and (if .type == "task" then .id else .short_id end) == $a.owner))
    // (if $a.owner_type == "task" then first($cards[] | .reviews[]? | select(.id == $a.owner)) else null end)
    // null;
  ([$b.lanes.needs_you[] | select(.type == "task" and (route_task({task_asks: $task_asks})).route == "desk")
     | .state as $s
     | if $s == "review" then
         {ref: .short_id, type, kind: "ready", owner: .short_id, project, title, text: .title, why: .reason,
          since: .last_at, held: (.held // false), card_breaking: (.breaking // false), _ask_key: ask_key("task"; .id)}
       else
         {ref: .short_id, type, kind: $s, owner: .short_id, project, title,
          text: ((.last_event // "") | if startswith($s + ": ") then .[($s | length) + 2:] else "" end),
          since: .last_at, held: (.held // false), card_breaking: (.breaking // false), _ask_key: ask_key("task"; .id)}
         | if .text == "" then .text = .title else . end
       end]
   + [$b.lanes.needs_you[] | select(.type == "inbox" and (route_inbox).route == "desk")
     | {ref: .short_id, type, kind: "inbox", owner: .short_id, project, title, text: .title,
        since: .last_at, held: (.held // false), card_breaking: (.breaking // false),
        _ask_key: (if .short_id then ask_key("inbox"; .short_id) else null end)}]) as $asks
| open_asks($desk_tasks; $desk_inboxes) as $open_asks
| ([$artifacts[] | . as $a | ($a | route_artifact($open_asks)) as $r | select($r.route == "fold")
    | {into: $r.into, art: {ref: $a.ref, kind: $a.kind, title: $a.title, path: ($a.path // null)}}]
   | group_by(.into) | map({key: .[0].into, value: map(.art)}) | from_entries) as $folded
| ([$asks[] | . + {artifacts: (if ._ask_key != null then ($folded[._ask_key] // []) else [] end)} | del(._ask_key)]
   + [$artifacts[] | select((route_artifact($open_asks)).route == "desk")
     | . as $a
     | (first($b.lanes.needs_you[] | select(.type == "artifact" and .id == $a.ref)) // null) as $ac
     | (if $ac == null then card_of($a) else null end) as $c
     | {ref, type: "artifact", kind, owner: (.ref | split("/") | .[0]),
        project: (if $ac != null then $ac.project else (.project // $c.project) end),
        title, text: .title, since: .created, path, artifacts: [],
        card_breaking: (if $ac != null then ($ac.breaking // false) else (($c.breaking // false) or artifact_breaking) end),
        held: (if $ac != null then ($ac.held // false) else artifact_held($f; $c) end)}])
| map(.title = (.title // .ref // .owner // "") | .text = (if (.text // "") == "" then .title else .text end)
    | .breaking = (.card_breaking or (.text | urgent)) | del(.card_breaking)
    | .text |= unmark
    | .due = (.since as $s | .text | due($s))
    | .label = (if .kind == "ready" then "\(.why // "ready"): \(.text)" else (.kind | verb) + .text end)
    | .tickable = ((.type == "inbox" and .ref != null) or .type == "artifact")
    | {ref, type, kind, owner, project: (.project // null), title, text, label, why: (.why // null),
       since: (.since // null), due, breaking, held, tickable, path: (.path // null), artifacts: (.artifacts // [])})
| sort_by([(if .breaking then 0 else 1 end), (if .due then 0 else 1 end), (.due // ""), (.since // "~")])
| . as $items
| [($b.lanes.shipped // [])[]
   | {ref: .short_id, type: "task", kind: "shipped", group: "shipped", rule: "A13",
      owner: .short_id, project: (.project // null), title: (.title // .id),
      label: ("shipped: " + (.title // .id)), since: (.last_at // null)}] as $fyi
| $b + {todo: {focus: $f, count: ([$items[] | select(.held | not)] | length),
               held: ([$items[] | select(.held)] | length), items: $items, fyi: $fyi}}
