# route.jq - the single desk router, included by lib/app/snapshot.jq, lib/lanes.jq and lib/todo.jq.
# Every signal that can reach the commander is routed to one of four destinations:
#   desk   a real ask on the commander's desk
#   fyi    shipped, an outcome or an alert (no action)
#   below  visible on its task or initiative, never on the desk
#   fold   shown inside the open ask it belongs to (e.g. a draft attached to its ask)
#
# Built so later stories add rows to `route($ctx)` here, never to the three callers.
# Rules active now (all other rows keep today's routing):
#   A20 anything `--breaking` reaches the desk first (even a cold review or landed work)
#   A13 a ship task in `review` whose work has landed on main (with no open ask on it) goes to
#       FYI · Shipped (`route: "fyi"`, `group: "shipped"`), not the desk
#   C0  an open permission card inside its hold is off the desk (below)
#   C4  a card the XO handed to the commander is on the desk at once
#   C5  an open card past the hold, or with no more than the hold left on its clock, is on the desk
#   B1  a cold review task (`review_of` set), in any state, is never on the desk (below)
#   E3  "Approvals not yet in a brief" (recorded chat approvals) leave the desk (below)
#   A5  `awaiting-input` leaves the desk; the second mate or the XO handles it (below)
#   F1  a message or runbook artifact owned by an open ask folds inside that ask (fold)
#   F2  a message or runbook artifact whose owner has no open ask stays on the desk (desk)

def ask_key($type; $id):
  if ($type // "") == "" or ($id // "") == "" then null
  else "\($type):\($id)" end;

def _routed($rule; $where; $handler; $into):
  {rule: $rule, route: $where, handler: $handler}
  + (if $into != null then {into: $into} else {} end);

# Same rule as FOCUS_JQ in lib/focus.sh, shared by snapshot.jq, lanes.jq and todo.jq so unowned
# artifacts follow focus mode identically across all three surfaces.
def focus_in($f):
  (. // "" | ascii_downcase) as $p
  | any($f.projects[]; . as $n | $p == $n or ($p | startswith($n + "-")));

def focus_item($f):
  ([.title, .text, .id] | map(select(type == "string")) | join(" ")) as $t
  | (.project | focus_in($f))
    and (($f.scope // []) | length == 0
         or any(.[]; . as $w | $t | test("(^|[^A-Za-z0-9])" + ($w | gsub("\\."; "\\.")) + "($|[^A-Za-z0-9])"; "i")));

# Whether an artifact is a breaking draft (A20): only actionable drafts (message/runbook) carry
# breaking to the desk; pages and notes stay below.
def artifact_breaking:
  (.kind == "message" or .kind == "runbook")
  and ((.breaking // false) or ((.title // "") | test("^\\[breaking\\] "; "i")));

# Whether a desk artifact (F2 or A20) is held by focus mode $f, given its owner's card (or null).
def artifact_held($f; $owner_card):
  if $f == null or ($owner_card.breaking // false) or artifact_breaking then false
  elif $owner_card != null then ($owner_card.in_focus == false)
  else ({project: (.project // null), title: (.title // "")} | focus_item($f) | not) end;

# A card handed directly to the commander (`chartroom permit escalate` by the XO, or by the
# second mate with direct_desk=true). A missing `by` counts as the XO, the same way the pusher
# reads it. A legacy second-mate record without direct_desk, or a boolean `escalated`, is not a
# hand-over.
def permit_xo_handover:
  (.escalated | type) == "object" and (((.escalated.by // "xo") != "second-mate") or (.escalated.direct_desk == true));

# An open card is past the hold the pusher uses: its age has reached the hold, or it is blocking
# and the clock has no more than the hold left. No created time fails open onto the desk. `$now`
# and `$hold` are epoch seconds and the hold length, from the caller, so the list and the push
# share one clock. A non-open card is not past the hold here; it keeps today's hour on the desk.
def permit_past_hold($now; $hold):
  if (.state // "open") != "open" then false
  elif (.created_epoch | type) != "number" then true
  elif ($now - .created_epoch) >= $hold then true
  elif (.blocking == true) and ((.expires_epoch | type) == "number") and ((.expires_epoch - $now) <= $hold) then true
  else false end;

# Route one signal against $ctx ({open_asks: {"task:<id>": true, "inbox:<short_id>": true},
# task_asks: {"<task_id>": true}, now, hold}).
# Signal shape:
#   {surface: "task"|"review"|"inbox"|"approval"|"artifact"|"card"|"stories"|"permit"|"escalation"|"relay"|"tell"|"login",
#    id?, state?, kind?, landed?, has_open_ask?, last_event?, last?, review_of?, breaking?, owner_type?, owner?, re?,
#    escalated?, created_epoch?, expires_epoch?, blocking?}

# Whether a task's done event line still asks the commander something (matches app/src/model.js ASKS).
# URL tokens (anything containing ://) are stripped first so a ? in a query string never triggers it.
def done_asks:
  ((.last_event // .last // "") | tostring | gsub("\\S*://\\S*"; ""))
  | test("\\?|\\bneeds? (a |your )?(call|decision|answer|go|word|ok)\\b|\\bplease (confirm|decide|answer|check)\\b|\\bdecisions? (for|from) (you|the commander|[A-Z][a-z]+)\\b|\\bon (your|the commander's|[A-Z][a-z]+'s) (word|go)\\b|\\bawaits? (you|your|the commander)\\b|\\bNeed:"; "i");
def route($ctx):
  ($ctx.open_asks // {}) as $open
  | ($ctx.task_asks // {}) as $task_asks
  | if .breaking == true then
      # A20: anything --breaking reaches the desk first (matches prototype/route.js).
      _routed("A20"; "desk"; "you"; null)
    elif .surface == "permit" then
      # C0/C4/C5, before the cold-review check, so a cold review's card keeps the fail-open
      # backstop. An open card stays off the desk for the hold (the second mate or the XO answers
      # it). The XO's hand-over is the commander's at once. A card still open past the hold, or
      # with no more than the hold left on its clock, is on the desk. Expired and lapsed cards
      # stay on the desk for the hour they are still listed. Answered and denied cards never
      # reach the router.
      if (.state // "open") == "open" and permit_xo_handover then
        _routed("C4"; "desk"; "you"; null)
      elif (.state // "open") == "open" and permit_past_hold($ctx.now // now; $ctx.hold // 120) then
        _routed("C5"; "desk"; "you"; null)
      elif (.state // "open") == "open" then
        _routed("C0"; "below"; "second-mate"; null)
      else
        _routed("hour"; "desk"; "you"; null)
      end
    elif .surface == "review" or ((.review_of // "") != "") then
      # B1: a cold review task, in any state, is never on the desk; it stays on its parent's ticket.
      _routed("B1"; "below"; "code"; null)
    elif .surface == "approval" then
      # E3: recorded chat approvals leave the desk (below, on the work they cover).
      _routed("E3"; "below"; "xo"; null)
    elif .surface == "relay" then
      _routed("E4"; "below"; "xo"; null)
    elif .surface == "tell" then
      _routed("E5"; "below"; "xo"; null)
    elif .surface == "escalation" then
      _routed("D1"; "below"; "xo"; null)
    elif .surface == "artifact" then
      if .kind == "page" then _routed("F3"; "below"; "none"; null)
      elif .kind == "note" then _routed("F4"; "below"; "none"; null)
      elif .kind == "message" or .kind == "runbook" then
        ((.re // ask_key(.owner_type // ""; .owner // "")) as $k
         | if $k != null and ($open[$k] // false) then
             # F1: a draft owned by an open ask folds inside that ask.
             _routed("F1"; "fold"; "you"; $k)
           else
             # F2: a draft whose owner has no open ask stays on the desk.
             _routed("F2"; "desk"; "you"; null)
           end)
      else
        _routed("Z"; "below"; "none"; null)
      end
    elif .surface == "inbox" then
      _routed("E2"; "desk"; "you"; null)
    elif .surface == "card" then
      _routed("G1"; "desk"; "you"; null)
    elif .surface == "stories" then
      _routed("G2"; "desk"; "you"; null)
    elif .surface == "login" then
      _routed("G3"; "desk"; "you"; null)
    elif .surface == "task" then
      (.state // "") as $st
      | if $st == "drafting" then _routed("A1"; "below"; "xo"; null)
        elif $st == "working" or $st == "queued" then _routed("A2"; "below"; "worker"; null)
        elif $st == "waiting" then _routed("A3"; "below"; "worker"; null)
        elif $st == "waiting-overdue" or $st == "stopped-silent" or $st == "stalled" or $st == "lost" or $st == "exited" then
          _routed("A4"; "below"; "second-mate"; null)
        elif $st == "awaiting-input" then
          # A5: awaiting-input leaves the desk; the second mate or the XO handles it.
          _routed("A5"; "below"; "second-mate"; null)
        elif $st == "decision" then _routed("A7"; "desk"; "you"; null)
        elif $st == "blocked" then _routed("A10"; "desk"; "you"; null)
        elif $st == "failed" then _routed("A12"; "desk"; "you"; null)
        elif $st == "review" then
          if (.kind // "") == "ship" and (.landed // false) == true
             and ((.has_open_ask // false) | not)
             and (($task_asks[.id // ""] // false) | not)
             and (done_asks | not) then
            # A13: a ship task in review whose work has landed on main (with no open ask on it and
            # whose done report asks nothing) goes to FYI · Shipped, not the desk.
            _routed("A13"; "fyi"; "xo"; null) + {group: "shipped", shipped: true}
          else
            _routed("A15"; "desk"; "you"; null)
          end
        elif $st == "done" or $st == "closed" then _routed("A19"; "below"; "none"; null)
        else _routed("Z"; "below"; "xo"; null)
        end
    else
      _routed("Z"; "below"; "xo"; null)
    end;

def route: route({});

def re_esc:
  gsub("(?<c>[.^$*+?()\\[\\]{}|\\\\])"; "\\\(.c)");

def text_mentions_id($id):
  ($id // "") != ""
  and ((. // "") | test("(^|[^A-Za-z0-9_-])" + ($id | re_esc) + "($|[^A-Za-z0-9_-])"));

def inbox_about_task($t):
  ($t.id // "") as $id
  | ($t.short_id // "") as $sid
  | ((.re // "") as $re
     | ($re != "" and ($re == $id or ($sid != "" and $re == $sid))))
    or ((.text // .title // "") | (text_mentions_id($id) or ($sid != "" and $sid != $id and text_mentions_id($sid))));

def route_task($ctx):
  {surface: "task", id: (.id // null), kind: (.kind // ""), state: (.state // ""),
   landed: (.landed // false), has_open_ask: (.has_open_ask // false),
   last_event: (.last_event // .last // ""),
   review_of: (.review_of // null), breaking: (.breaking // false)} | route($ctx);

def route_task: route_task({});

def route_inbox:
  {surface: "inbox", id: (.short_id // .id // null),
   breaking: (.breaking // ((.text // "") | startswith("[breaking] ")))} | route;

# Tasks that currently have an open ask on them (used by the A13 guard so landed work with an
# open question stays on the desk):
#   - the task's own decision/blocked/failed state (for non-review tasks), or --breaking while open
#   - an open posted card ($cards, .answer == null) whose .task matches the task
#   - an unanswered inbox waiting line ($inboxes) referencing the task (.re, full id or short_id)
#   - an open cold review of the task that itself has a desk ask (breaking, card, inbox)
def task_asks($tasks; $inboxes; $cards):
  ([$inboxes[]? | select((route_inbox).route == "desk")] as $open_in
   | [$cards[]? | select(.answer == null)] as $open_cards
   | [$tasks[]? | . as $t
      | select(
          ((($t.review_of // "") == "") and (($t.state // "") | IN("decision", "blocked", "failed")))
          or (($t.breaking // false) and (($t.state // "") | IN("done", "closed") | not))
          or any($open_cards[]; (.task // "") == $t.id or (($t.short_id // "") != "" and (.task // "") == $t.short_id))
          or any($open_in[]; inbox_about_task($t))
        )
      | $t] as $direct
   | ([$direct[] | {key: .id, value: true}]
      + [$direct[] | select((.review_of // "") != "" and ((.state // "") | IN("done", "closed") | not))
         | {key: .review_of, value: true}])
   | map(select(.key != null and .key != "")) | from_entries);

def route_approval:
  {surface: "approval"} | route;

def route_artifact($open_asks):
  {surface: "artifact", kind: (.kind // ""), owner_type: (.owner_type // ""),
   owner: (.owner // ""), re: (.re // null),
   breaking: artifact_breaking} | route({open_asks: $open_asks});

# Whether a task row or inbox item is in focus / held by focus mode $f.
# Only items that route to the desk (via route_task / route_inbox) can be held, so A13/B1/A5/A20
# and the open-ask guard live here instead of being restated in lib/focus.sh.
def focus_task_marks($f; $ctx):
  if $f == null then {in_focus: true, held: false}
  else ((.breaking // false) or focus_item($f)) as $in
    | {in_focus: $in, held: (($in | not) and ((route_task($ctx)).route == "desk"))}
  end;

def focus_task_marks($f): focus_task_marks($f; {});

def focus_inbox_marks($f):
  if $f == null then {in_focus: true, held: false}
  else ((.breaking // ((.text // "") | startswith("[breaking] "))) or focus_item($f)) as $in
    | {in_focus: $in, held: (($in | not) and ((route_inbox).route == "desk"))}
  end;

# App status (the design's seven) and warning for a task row (shared by lib/app/snapshot.jq and
# lib/ticket.sh). Non-breaking cold reviews in decision, blocked or failed are waiting on the XO or
# second mate, never "needs" ("Needs you" on the Board tab / "Waiting on you" on the ticket).
def app_task_status:
  if ((.review_of // "") != "") and ((.breaking // false) | not)
     and (.state | IN("decision", "blocked", "failed")) then "waiting"
  else
    {"drafting": "drafting", "working": "working", "waiting": "waiting", "waiting-overdue": "waiting",
     "stopped-silent": "waiting", "decision": "needs", "blocked": "needs", "failed": "needs",
     "awaiting-input": "working", "review": "review", "done": "done", "closed": "closed"}[.state] // "working"
  end;

def app_task_warning:
  if .state == "awaiting-input" then "at a prompt in its terminal, for the XO to handle"
  elif .state == "waiting-overdue" then "waiting overdue"
  elif .state == "stopped-silent" then "stopped without reporting"
  elif ((.review_of // "") != "") and ((.breaking // false) | not)
       and (.state | IN("decision", "blocked", "failed")) then "cold review (\(.state))"
  elif (.last_event // "") | startswith("stalled: ") then "stalled"
  else null end;

# Board lane and reason for a task row (used by lib/lanes.jq so B1/A20/A5 placement lives in the
# router, never in the caller). Non-breaking cold reviews (B1): active ones stay in in_progress;
# stalled/failed/blocked/decision ones go to on_hold (for the XO / second mate); finished ones
# (review, done) stay out of the lanes (null) and live under their parent rather than piling into
# On hold or Ready.
def board_task_lane($rt; $closed_recent; $merged; $in_review; $waits_on_person; $said_waiting):
  if .state == "closed" then
    (if $closed_recent then "recent" else null end)
  elif $rt.route == "desk" then "needs_you"
  elif $rt.rule == "A13" then "shipped"
  elif $rt.rule == "B1" then
    (if .state == "review" or .state == "done" then null
     elif .state == "working" or .state == "drafting" or .state == "waiting" or .state == "awaiting-input" then "in_progress"
     else "on_hold" end)
  elif .state == "stopped-silent" or .state == "waiting-overdue" then "on_hold"
  elif .state == "waiting" or .state == "awaiting-input" then "in_progress"
  elif .state == "done" then
    (if $merged then "recent" elif $in_review or $waits_on_person then "on_hold" else "ready" end)
  elif $waits_on_person and ($said_waiting | not) then "on_hold"
  else "in_progress" end;

def board_task_reason($rt; $lane; $pr_count; $merged; $in_review):
  if $lane == "needs_you" and .state == "review" then
    (if $merged then "PR merged" elif $pr_count > 0 then "PR to review" elif .has_report then "report to read" else "awaiting review" end)
  elif $lane == "needs_you" then .state
  elif $lane == "on_hold" then
    (if .state == "stopped-silent" then "stopped without reporting"
     elif .state == "waiting-overdue" then "waiting overdue"
     elif $rt.rule == "B1" then "cold review (\(.state))"
     elif $in_review then "PR awaiting review"
     else "waiting on someone" end)
  elif $lane == "ready" then "accepted"
  elif $lane == "shipped" then "shipped"
  elif $lane == "recent" then (if $merged then "merged" else "closed" end)
  elif .state == "drafting" then "drafting the brief"
  elif .state == "waiting" then "waiting"
  elif .state == "awaiting-input" then "at a prompt (XO)"
  else .live end;

# One shared open-asks set builder, fed the same task, inbox and card arrays by snapshot.jq,
# lanes.jq and todo.jq. Only tasks whose own route is "desk" and tagged inbox waiting items whose
# route is "desk" count as open asks that fold an owned draft (F1); a permission card on a working
# task does not swallow that task's draft, and an A13 Shipped task is FYI, not an open ask.
def open_asks($tasks; $inboxes; $cards):
  task_asks($tasks; $inboxes; $cards) as $ta
  | (([$tasks[]? | select((route_task({task_asks: $ta})).route == "desk") | {key: ask_key("task"; .id), value: true}]
      + [$inboxes[]? | select((.short_id // null) != null) | select((route_inbox).route == "desk")
         | {key: ask_key("inbox"; .short_id), value: true}])
     | map(select(.key != null)) | from_entries);

def open_asks($tasks; $inboxes): open_asks($tasks; $inboxes; []);

# Gone cold (the commander's ruling): an ask 14 days old or more folds under
# "Gone cold" on the desk, with Keep (`chartroom todo keep`: its age starts again) and Drop
# (`chartroom todo drop`: ticked off, and the XO is told). The rule lives here alone: snapshot.jq
# stamps each desk item's cold_at with it and todo.jq each of its items', and the app only
# compares cold_at with its clock. Age counts from when the item was asked ($at) or from when the
# commander last kept it ($kept_at), whichever is later; null when neither is a time.
def cold_days: 14;
def cold_at($at; $kept_at):
  ([$at, $kept_at] | map(select(type == "string") | try fromdateiso8601 catch null | select(. != null)) | max) as $from
  | if $from == null then null else $from + cold_days * 86400 | todate end;
# Whether an item (with its cold_at) has gone cold at $now (epoch seconds).
def gone_cold($now): (.cold_at // null) != null and ((.cold_at | try fromdateiso8601 catch null) // infinite) <= $now;
# What can go cold: an item the commander answers in their own time. Never a permission card (it
# has its own clock), one with no ref (nothing to keep), nor a breaking one (A20 keeps it first).
# Nor an initiative's story approval: nothing records when its stories were proposed (its time is
# the initiative's), so a new proposal on an initiative two weeks old would arrive folded, and
# that approval is what lets the initiative's work start.
def cold_eligible: (.ref // null) != null and .kind != "permission" and .kind != "stories" and ((.breaking // false) | not);
# An item's records in $m ({ref: record}): its own refs, and for a task also the task itself and any
# of its asks (ev-<task>-<offset>, the offset digits only, so a task whose id extends this one is not
# matched). $task is null for anything but a task's own item.
def records_of($m; $refs; $task):
  [$refs[] | select(type == "string") | $m[.] // empty]
  + (if ($task // null) == null then []
     else ("ev-" + $task + "-") as $ask
     | [$m | to_entries[]
        | select(.key == $task or ((.key | startswith($ask)) and (.key[($ask | length):] | test("^[0-9]+$"))))
        | .value] end);
# When the commander last kept an item, from $kept ({ref: kept_at}): the newest, or null.
def kept_at_of($kept; $refs; $task):
  records_of($kept; $refs; $task) | map(select(type == "string")) | max;
# The commander's drop of a task, a task's ask or a card (lib/todo.sh todo drop: the XO is told, and
# nothing is ticked or closed), from $drops ({ref: {at, via, told, words}}): the newest one no older
# than the item itself ($at, when it was asked), or null. A newer ask of the same task is not dropped.
def drop_of($drops; $refs; $task; $at):
  ($at | if type == "string" then (try fromdateiso8601 catch null) else null end) as $t
  | records_of($drops; $refs; $task)
  | map(select(type == "object" and (.at | type) == "string")
        | select($t == null or ((.at | try fromdateiso8601 catch null) // -1) >= $t))
  | max_by(.at);
