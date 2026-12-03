# route.jq - the single desk router, included by lib/app/snapshot.jq, lib/lanes.jq and lib/todo.jq.
# Every signal that can reach the commander is routed to one of four destinations:
#   desk   a real ask on the commander's desk
#   fyi    shipped, an outcome or an alert (no action)
#   below  visible on its task or initiative, never on the desk
#   fold   shown inside the open ask it belongs to (e.g. a draft attached to its ask)
#
# Built so later stories add rows to `route($ctx)` here, never to the three callers.
# Rules active now (all other rows keep today's routing):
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

# Route one signal against $ctx ({open_asks: {"task:<id>": true, "inbox:<short_id>": true}}).
# Signal shape:
#   {surface: "task"|"review"|"inbox"|"approval"|"artifact"|"card"|"stories"|"permit"|"escalation"|"relay"|"tell"|"login",
#    id?, state?, review_of?, breaking?, kind?, owner_type?, owner?, re?}
def route($ctx):
  ($ctx.open_asks // {}) as $open
  | if .surface == "review" or ((.review_of // "") != "") then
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
         | if $k != null and (($open[$k] // false) or ((.owner // "") != "" and ($open[.owner] // false))) then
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
      if .breaking == true then _routed("A20"; "desk"; "you"; null)
      else _routed("E2"; "desk"; "you"; null)
      end
    elif .surface == "card" then
      _routed("G1"; "desk"; "you"; null)
    elif .surface == "stories" then
      _routed("G2"; "desk"; "you"; null)
    elif .surface == "permit" then
      # Hold filtering (C0/C4/C5) is a later story; open/recent cards stay on the desk today.
      _routed("C4"; "desk"; "you"; null)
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
        elif .breaking == true and ($st == "decision" or $st == "blocked" or $st == "failed") then
          _routed("A20"; "desk"; "you"; null)
        elif $st == "decision" then _routed("A7"; "desk"; "you"; null)
        elif $st == "blocked" then _routed("A10"; "desk"; "you"; null)
        elif $st == "failed" then _routed("A12"; "desk"; "you"; null)
        elif $st == "review" then
          # Landed/shipped routing (A13/A14/A17) comes later; non-review tasks in review stay on desk.
          _routed("A15"; "desk"; "you"; null)
        elif $st == "done" or $st == "closed" then _routed("A19"; "below"; "none"; null)
        else _routed("Z"; "below"; "xo"; null)
        end
    else
      _routed("Z"; "below"; "xo"; null)
    end;

def route: route({});

def route_task:
  {surface: "task", id: (.id // null), state: (.state // ""),
   review_of: (.review_of // null), breaking: (.breaking // false)} | route;

def route_inbox:
  {surface: "inbox", id: (.short_id // .id // null),
   breaking: (.breaking // ((.text // "") | startswith("[breaking] ")))} | route;

def route_approval:
  {surface: "approval"} | route;

def route_artifact($open_asks):
  {surface: "artifact", kind: (.kind // ""), owner_type: (.owner_type // ""),
   owner: (.owner // ""), re: (.re // null)} | route({open_asks: $open_asks});
