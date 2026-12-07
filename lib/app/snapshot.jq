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
# A flag token sits after the kind (and after [breaking] when that leads). Readers that
# only split "<time> <kind>: <text>" never see it; the desk text drops it.
def strip_flag:
  if type != "string" then .
  elif test("^\\[breaking\\] \\[(class|needs|on|phase):[a-z0-9-]+\\] ") then sub("\\[(class|needs|on|phase):[a-z0-9-]+\\] "; "")
  else sub("^\\[(class|needs|on|phase):[a-z0-9-]+\\] "; "") end;
# Display only. The event line keeps the token. Kind and an optional [breaking] stay.
def strip_flag_display:
  sub("^(?<pre>([a-z-]+: )?(\\[breaking\\] )?)\\[(class|needs|on|phase):[a-z0-9-]+\\] "; "\(.pre)");
# Only a token right after the kind (and after [breaking] when that leads). The same
# token later in the sentence is words, not a flag.
def flag_of($text; $name):
  if ($text | type) != "string" then null
  else ($text | capture("^(?:\\[breaking\\] )?\\[" + $name + ":(?<v>[a-z0-9-]+)\\]")? | .v) // null
  end;
def paren_depth($s; $i):
  reduce range(0; $i) as $j (0;
    if $s[$j:$j+1] == "(" then . + 1
    elif $s[$j:$j+1] == ")" then . - 1
    else . end);
def marker_v($n):
  if $n | test("^[0-9]+$") then ($n | tonumber)
  else ($n | explode[0]) as $c
    | if $c >= 65 and $c <= 90 then $c - 64
      elif $c >= 97 and $c <= 122 then $c - 96
      else 0 end
  end;
def same_style($a; $b):
  (($a | test("^[0-9]+$")) and ($b | test("^[0-9]+$")))
  or (($a | test("^[A-Z]$")) and ($b | test("^[A-Z]$")))
  or (($a | test("^[a-z]$")) and ($b | test("^[a-z]$")));
# The brief's "Options: (1) RECOMMENDED ..." list. One run of markers, in order, from 1 or A.
# A word in parentheses inside an option stays in that option. Recommended first.
def choose_options($text):
  if ($text | test("(?i)(^|\\s)Options:")) | not then []
  else
    ($text | sub("(?s)^.*?(?i)Options:\\s*"; "") | sub("(?i)\\s+(Need|Report|Details|Cause|Storage):.*$"; "")) as $body
    | [ $body | match("\\((?<n>[0-9]{1,2}|[A-Za-z])(?:\\)|, *(?<w>recommended|preferred|default)\\))"; "gi")
        | select(paren_depth($body; .offset) == 0)
        | {n: .captures[0].string, w: .captures[1].string, v: marker_v(.captures[0].string), at: .offset, end: (.offset + .length)} ] as $marks
    | (reduce range(0; ($marks | length)) as $s ({best: null};
        if ($marks[$s].v != 1) then .
        else
          ([ $marks[$s] ] | . as $run
            | reduce range($s + 1; ($marks | length)) as $k ($run;
                if length >= 12 then .
                else (.[length - 1]) as $last
                  | if same_style($marks[$k].n; $last.n) and ($marks[$k].v == ($last.v + 1))
                    then . + [ $marks[$k] ] else . end
                end)) as $run
          | if ($run | length) < 2 then .
            elif .best == null
              or ($run | length) > (.best | length)
              or (($run | length) == (.best | length) and $run[0].at < .best[0].at)
            then .best = $run else . end
        end
      ) | .best) as $run
    | if $run == null then []
      else
        [ range(0; ($run | length)) as $k
          | $body[$run[$k].end : (if $k + 1 < ($run | length) then $run[$k + 1].at else ($body | length) end)]
          | gsub("^\\s+|\\s+$"; "") | sub("[;,.]\\s*$"; "") | sub("[.\\s]+$"; "")
          | select(length > 0)
          | . as $raw
          | ($run[$k].w != null) as $markrec
          | ($raw | test("(?i)^\\(?(?:RECOMMENDED|recommended|preferred)\\)?[:,]?\\s+")) as $lead
          | ($raw | test("(?i)\\s+\\((?:RECOMMENDED|recommended|preferred)\\)\\s*$|\\s+(?:RECOMMENDED|recommended|preferred)\\s*$")) as $trail
          | ($raw | sub("(?i)^\\(?(?:RECOMMENDED|recommended|preferred)\\)?[:,]?\\s+"; "")
                  | sub("(?i)\\s+\\((?:RECOMMENDED|recommended|preferred)\\)\\s*$"; "")
                  | sub("(?i)\\s+(?:RECOMMENDED|recommended|preferred)\\s*$"; "")) as $label
          | ($label | sub("[;,.]\\s*$"; "") | sub("[.\\s]+$"; "")) as $label
          | {label: $label, rec: ($markrec or $lead or $trail), note: false} ]
        | sort_by(if .rec then 0 else 1 end)
      end
  end;
def group_of($type):
  if $type == "do" then "unblock"
  elif $type == "approve" then "approve"
  elif $type == "read" then "read"
  else "decide" end;
def controls($type; $options):
  if $type == "do" then ["Done it", "Couldn't do it"]
  elif $type == "choose" then [$options[].label]
  elif $type == "approve" then ["Yes", "No"]
  elif $type == "read" then ["Got it"]
  else [] end;
def answer_obj($type; $options; $returns; $guessed; $why):
  {type: $type, options: $options,
   returns: (if $returns == "output" then "output" else false end),
   guessed: $guessed, why: $why, controls: controls($type; $options)};
def opt_pub: map({label, rec: (.rec == true), note: (.note == true)}) | sort_by(if .rec then 0 else 1 end);
# Old events, with no typed ask. Never a text box: type stays null when none of these match.
# Blocked and failed are a do first, even when the words look like a plan. Plan wording is a
# guessed approve only on a decision. An explicit [class:plan] is an approve and not a guess.
# An untyped blocked or failed line stays a do and stays guessed, including [needs:human].
# An explicit class other than plan wins over wording.
def guess_answer($kind; $text):
  (flag_of($text; "class")) as $class
  | (flag_of($text; "needs")) as $needs
  | (choose_options($text)) as $opts
  | if $class == "plan" then answer_obj("approve"; []; false; false; null)
    elif $kind == "blocked" or $kind == "failed" then answer_obj("do"; []; false; true; null)
    elif $kind == "decision" and $class == null and ($text | plan_ask) then answer_obj("approve"; []; false; ($needs != "human"); null)
    elif ($opts | length) >= 2 then answer_obj("choose"; $opts; false; ($needs != "human"); null)
    elif $kind == "review" and ($text | test("(?i)(^|\\s)Need:")) then answer_obj("do"; []; false; ($needs != "human"); null)
    else {type: null, options: [], returns: false, guessed: true, why: null, controls: []} end;
def declared_answer($card):
  ($card.questions[0] // {}) as $q
  | answer_obj($q.type // $card.type; (($q.options // []) | opt_pub); $card.returns; false; ($q.why // null));
# A card already answered does not offer live controls. answered_at and sent say so.
def with_answered($card):
  if ($card.answer.at // null) == null then .
  else .answered_at = $card.answer.at | .controls = [] | .sent = true end;
# A card is typed when it carries a type, or any question does. Mixed questions leave
# the card's own type unset and still count.
def card_typed:
  .type != null or any(.questions[]?; .type != null);
# Oldest unanswered card, or the last one when every card is answered.
def primary_card:
  (sort_by([.asked_at // "", .id // ""])) as $cs
  | ([$cs[] | select((.answer.at // null) == null)][0]) // $cs[-1];
# Every card still open. When every card is answered, the last one, so the row can show sent.
def folded_cards:
  if length == 0 then []
  else (map(select((.answer.at // null) == null))) as $open
    | if ($open | length) > 0 then $open else [primary_card] end
  end;
def fold_questions:
  [.[] | . as $c | ($c.questions // [])[]
    | . + {card: $c.id,
         returns: (if $c.returns == "output" then "output" else false end),
         options: ((.options // []) | opt_pub),
         controls: controls(.type; ((.options // []) | opt_pub))}
    | if ($c.answer.at // null) == null then .
      else .answered_at = $c.answer.at | .controls = [] end];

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
  # A review row stays until it is accepted. A permission card stays until it is answered there:
  # a typed card folded onto either must not mark it sent. A drop still does. Each item also
  # carries its snooze, its keep, and when it goes cold.
  def marked:
    . + {sent: (if .kind == "review" or .kind == "permission" then dropped
                else ((if .card then sent(.card) else null end) // dropped) end),
         snoozed_until: (if .ref and $snoozes[.ref] then $snoozes[.ref] else null end),
         kept_at: kept_at_of($kept; [.ref]; (if .type == "task" then .task else null end))}
    | .cold_at = (if cold_eligible then cold_at(.at; .kept_at) else null end);

[$in.rows[]? | . as $t
  | {id, short_id: (.short_id // .id), title, project, kind, backend, state, live,
     status: ($t | app_task_status), warning: ($t | app_task_warning),
     created, dispatched: (.dispatched // null), closed: (.closed // null),
     last_event: ((.last_event // .last) | if type == "string" then strip_flag_display else . end), last_at: (.last_event_at // .last_at // .dispatched // .created),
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
      # the XO handed it over (permit escalate): listed and pushed at once, and the card says so.
      # (The second mate hands cards to the XO, never to the commander: an old record of its own is
      # no hand-over.)
      escalated: (if $p.escalated and ($p.escalated.by // "xo") != "second-mate" then {at: $p.escalated.at, by: ($p.escalated.by // "xo"), note: ($p.escalated.note // "")} else null end),
      breaking: false, held: $t.held}}] as $permit_routed
| [$permit_routed[] | select(.where == "desk") | .item] as $permits
| [$permit_routed[] | select(.where == "below") | .item] as $holding_items
# Only a card on the desk replaces its task's decision. A card still in holding does not,
# and a breaking task stays even when its card is listed.
| ([$permits[] | select(.blocking and (.missed | not)) | .task] | unique) as $permit_tasks

# A typed card folds onto the ask it was posted for, except a review row. A card linked
# to a done stays its own item on the desk and in the ticket. The review row stays kind
# review, so Accept remains, and it does not carry that card's questions or controls.
# pending names the open linked card that still blocks Accept all: the first open
# non-read, or the first open card when every one is a read. A live row folds every
# open card linked to its current ask. The row's card is the oldest still open, or the
# last when every one is answered. On that row the group, and kind where the app keys
# on it, come from that card's declared type. Questions of different types leave the
# card's type unset. The row's answer is that card's first question, and each question
# carries its own controls, whether that card returns output, and its options with the
# recommended one first. An untyped review row still guesses. When a declared card is
# linked to that done, answered or not, the review row uses that card's type and does
# not guess, and the card stays its own item so Accept stays. Answering a live
# row marks it sent. An open card linked to a different ask is its own item.
# An inbox card is its own item even
# when it names a task. A card linked to the current ask of a task whose row is not on
# the desk stays off with that row. When a listed permission card replaces the task
# row, it carries every open card linked to that ask.
| [$tasks[] | select((route_task({task_asks: $task_asks})).route == "desk")
    | select(.breaking == true or .state != "decision" or (.id | IN($permit_tasks[]) | not))
    | . as $t
    | ($t.ask) as $ask
    | (if $t.status == "review" then ($t.last_event // "")
       elif $ask == null then ($t.last_event // "")
       else ($ask.line | askline) end) as $raw
    | (if $ask == null then null else $ask.id end) as $ask_id
    | (if $ask_id == null then []
       else [$in.cards[]? | select(.inbox != true and .task == $t.id and card_typed and .for == $ask_id and ((.answer.withdrawn // false) | not))]
         | sort_by([.asked_at // "", .id // ""])
       end) as $linked
    | (if $t.status == "review" or ($linked | length) == 0 then {decl: false, card: null, cards: [], ty: null}
       else
         ($linked | folded_cards) as $cards
         | ($cards | primary_card) as $card
         | {decl: true, card: $card, cards: $cards, ty: ($card.questions[0].type // $card.type)}
       end) as $decl
    # Accept all cannot see a card that is its own item. pending is only that signal.
    | (if $t.status != "review" then null
       else
         ([$linked[] | select((.answer.at // null) == null)]) as $open
         | ([$open[] | select((.questions[0].type // .type) != "read")][0] // $open[0] // null) as $p
         | if $p == null then null else {id: $p.id, type: ($p.questions[0].type // $p.type)} end
       end) as $pending
    | (if $t.status == "review" then
         {kind: "review", group: "read",
          sub: (if ($t.prs | length) > 0 then "PR to review" elif $t.has_report then "report to read" else "awaiting review" end),
          ref: $t.id, summary: ($t.last_event | strip_flag | cut(900))}
       elif $ask == null then
         {kind: (if $t.state == "decision" then "decide" elif $t.state == "awaiting-input" then "input" else $t.state end),
          group: (if $t.state == "decision" then "decide" else "unblock" end), ref: $t.id, summary: ($t.last_event | strip_flag | cut(900))}
       else ($raw | strip_flag) as $text
         | (flag_of($raw; "class")) as $class
         | (if $ask.kind == "decision" and ($class == "plan" or ($class == null and ($text | plan_ask))) then "approve"
            elif $ask.kind == "decision" then "decide"
            elif $ask.kind == "awaiting-input" then "input" else $ask.kind end) as $k
         | {kind: $k, group: (if $k == "approve" then "approve" elif $ask.kind == "decision" then "decide" else "unblock" end),
            ref: $ask.id, card: $ask.id, text: $text, summary: ($text | cut(4000)), asked_at: $ask.line[0:20]} end) as $it
    | (if $decl.decl then
         ((if $it.kind == "approve" and $decl.ty != "approve"
             and (flag_of($raw; "class") == null) and (($raw | strip_flag) | plan_ask)
          then $it | .kind = "decide" | .group = "decide" else $it end)
          | if .kind == "review" or .kind == "permission" then .
            else (.group = group_of($decl.ty)
              | if $decl.ty == "approve" then .kind = "approve" else . end)
            end)
         + {questions: ($decl.cards | fold_questions),
            answer: (declared_answer($decl.card) | with_answered($decl.card)),
            card: $decl.card.id}
       elif $t.status == "review" and ($linked | length) > 0 then
         ($linked | primary_card) as $card
         | $it + {answer: {type: ($card.questions[0].type // $card.type),
                           options: [], returns: false, guessed: false,
                           why: null, controls: []}}
       else $it + {answer: guess_answer(if $t.status == "review" then "review" else ($ask.kind // $t.state) end; $raw)}
         | if .answer.type == "approve" and .kind == "decide" then .kind = "approve" | .group = "approve" else . end end) as $it
    | {row: ($it + {id: $it.ref, type: "task", task: $t.id, short_id: $t.short_id, title: $t.title, project: $t.project,
             at: ($it.asked_at // $t.last_at), breaking: $t.breaking, held: $t.held,
             prs: $t.prs, has_report: $t.has_report, files: $t.files, intent: $t.intent,
             artifacts: [$t.artifacts[] | select((route_artifact($open_asks)).route != "desk")],
             live: $t.live, state: $t.state}
             | if $pending == null then . else . + {pending: $pending} end),
       fold: ($decl.cards | map(.id))}] as $desk_built
# A listed permission card that replaced the task row carries that ask's typed cards.
# A card still in holding does not, and neither does a permit beside a task row that is
# already on the desk: the row has them. A missed card does not replace the decision.
| ([$desk_built[].row.task]) as $on_desk
| [$permits[] | . as $p
    | if (($on_desk | index($p.task)) != null or ($p.blocking | not) or $p.missed) then {item: $p, fold: []}
      else
        (($by_id[$p.task].ask.id) // null) as $ask_id
        | (if $ask_id == null then []
           else [$in.cards[]?
             | select(.inbox != true and .task == $p.task and card_typed and .for == $ask_id and ((.answer.withdrawn // false) | not))]
             | sort_by([.asked_at // "", .id // ""])
           end) as $linked
        | if ($linked | length) == 0 then {item: $p, fold: []}
          else
            ($linked | folded_cards) as $cards
            | ($cards | primary_card) as $card
            | {item: ($p
                + {questions: ($cards | fold_questions),
                   answer: (declared_answer($card) | with_answered($card)),
                   card: $card.id}),
               fold: ($cards | map(.id))}
          end
      end] as $permit_built
| [$permit_built[].item] as $permits
| ([$desk_built[].fold[]] + [$permit_built[].fold[]]) as $folded
| ([$desk_built[].row]) as $desk_tasks
| [$in.cards[]?
    | . as $c
    | (($by_id[$c.task // ""].ask.id) // null) as $ask_id
    # Folded cards are dropped below. A worker's card linked to the current ask of a task
    # whose row is not on the desk stays with that row. A card posted from outside the
    # worker stays on the desk. Any other open card is its own item.
    # An inbox card, and a card with no task, always are.
    | select(
        ($c.inbox == true)
        or (($c.task // "") == "")
        or (
          (($c.answer.withdrawn // false) | not)
          and (((($c.for // "") != "") and ($c.for == $ask_id) and (($on_desk | index($c.task)) == null) and ($c.asked_by == "worker")) | not)))
    | select(({surface: "card"} | route).route == "desk")
    | select(.answer == null or ((.answer.at | fromdateiso8601? // 0) > now - 48 * 3600))
    | .id as $cid | select(($folded | index($cid)) | not)
    | . as $c
    | (if ($c.questions | length) > 1 then "round"
       elif $c.type == "approve" then "approve"
       else "decide" end) as $k
    | {id, type: "card", kind: $k,
       group: (if $c.type == null or $k == "round" then "decide" else group_of($c.type) end),
       ref: .id, card: .id, title, project, task, initiative, at: .asked_at,
       asked_by: (.asked_by // null), for: (.for // null),
       round, context,
       questions: [($c.questions // [])[]
         | . + {controls: (if ($c.answer.at // null) == null then controls(.type; ((.options // []) | opt_pub)) else [] end)}],
       summary: (.context // (if (.questions | length) == 1 then .questions[0].context else null end)),
       breaking: false, held: false,
       answer: (if ($c | card_typed) then (declared_answer($c) | with_answered($c)) else null end)}
    | if .answer == null then del(.answer) else . end] as $desk_cards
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
