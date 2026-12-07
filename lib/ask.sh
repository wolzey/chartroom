# shellcheck shell=bash
# ask.sh - question cards: `chartroom ask` (the XO's questions for the commander, as cards the app
# shows and answers) and the commander's answers to every kind of card, the first one winning.
#
# Cards, by id:
#   q-xxxx   a card the XO posted: questions/<q-id>.json. A grilling round is one card with several
#            questions, answered and submitted together; a multiple-choice prompt is a card with one.
#   ev-<task>-<offset>
#            a worker's ask: the decision/blocked/failed (or agent awaiting-input) event at that byte
#            offset of the task's events.log. Its options are the event's own words; the app parses
#            them (app/shared/eventfmt.js), so there is no record to write and no migration.
#   i-xxxx   an open "Waiting on the commander" inbox item.
# An answer is questions/<id>.answer.json, created only if absent (noclobber): the first answer
# wins, from the app or the terminal, and a second is refused with who answered and when.
# With the store on (CHARTROOM_STORE=sqlite), a new q- card is a store doc (kind card) instead of
# its file. An answer lives where its card does (ask_place), so the first one wins in one place:
# a file card's in its noclobber file, a store card's as a store doc (kind answer) the store
# inserts only once; a worker's ask follows its task, an inbox item's follows the item. An answer
# from the app is also told to the XO as the commander's words (lib/tell.sh). Relaying the
# commander's answer to a typed ask is `steer --answers <q-id>`: that records only that card,
# via the steer's sender. A plain steer records no answer. It withdraws a worker's typed
# card linked to a strictly earlier ask, and that withdraw is not an answer.
#
# A card the XO posts (stdin or a file, JSON):
#   {"title": "...", "kind": "grill"|"choice", "context": "...", "project": "...", "task": "<id>",
#    "initiative": "<id>", "round": {"n": 2, "of": 4},
#    "questions": [{"text": "...", "context": "...", "why": "...",
#                   "options": ["a", {"label": "b", "detail": "..."}], "recommended": 0 | "b"}]}
# An answer (stdin, JSON): {"answers": [{"q": 1, "choice": "<option label>"|null, "note": "..."}],
#   "action": "approve"|"changes" (a plan approval), "note": "..."}.

CR_ASK_ID_RE='^q-[0-9a-f]{4,}$'
CR_ASK_MAX=65536 # bytes of a card or an answer as given

ask_dir() { printf '%s/questions' "$CR_HOME"; }
ask_usage() {
  cat <<'EOF'
usage: chartroom ask <task|--inbox> do|choose|approve|read|open "<the ask>"
           [--option "<label>" [--recommended] [--note]]... [--returns output]
           [--why "<reason>"] [--attach <owner/slug>]
                                                    declare how an ask is answered; prints its id
       chartroom ask <file|->                       post a card (JSON); prints its id
       chartroom ask --title T [--context C] [--option O]... [--recommend N] [--project P] [--task ID]
                                                    post a one-question card
       chartroom ask answer <id> [--via app|terminal] (<file|-> | --pick N [--note T] | --note T)
       chartroom ask withdraw <q-id> [reason]       the XO no longer needs it
       chartroom ask list [--all] [--json]          open cards (--all: answered ones too)
       chartroom ask show <id> [--json]
A typed ask names how it is answered. Questions that share one type make that the card's
type. Questions of different types stay on one card, each with its own type. choose
needs at least two --option labels
(mark one --recommended; --note on an option asks for a short note with that button). open
needs --why. --returns output asks for a paste after Done it. A worker posts only on its own
task; the XO may also use --inbox for a question that belongs to no task.
A card (JSON):
  {"title": "...", "context": "...", "project": "...", "task": "<id>", "type": "do|choose|approve|read|open",
   "returns": "output", "round": {"n": 1, "of": 3},
   "questions": [{"text": "...", "type": "do|choose|approve|read|open", "context": "...", "why": "...",
                  "options": ["a", {"label": "b", "detail": "...", "note": true}], "recommended": 0}]}
  (recommended: an option's 0-based index or its label; questions that share one type
   make that the card's type; questions of different types stay on one card, each with
   its own type; a question with no type is the older free-text card)
An answer (JSON): {"answers": [{"q": 1, "choice": "<option label>", "note": "..."}]}
  or, for a plan approval: {"action": "approve"|"changes", "note": "..."}
EOF
}

# The kind of card an id names: q, ev, inbox; or nothing.
ask_kind() { # <id>
  if [[ "$1" =~ $CR_ASK_ID_RE ]]; then echo q
  elif [[ "$1" =~ ^ev-(.+)-([0-9]+)$ ]]; then echo ev
  elif [[ "$1" =~ ^i-[0-9a-f]{4,}$ ]]; then echo inbox
  fi
}

# A worker's ask at <task> <offset>: prints "<kind>\t<line>" when the events.log line starting at
# that byte offset is one the commander answers; fails otherwise.
ask_event_at() { # <task> <offset>
  local f; events_path "$1"; f="$EVENTS_PATH"
  [[ -f "$f" ]] || return 1
  local line
  line="$(tail -c +"$(($2 + 1))" "$f" | head -n 1)"
  if (( $2 > 0 )); then [[ "$(head -c "$2" "$f" | tail -c 1 | od -An -tu1 | tr -d ' ')" == 10 ]] || return 1; fi
  case "$line" in
    ????-??-??T??:??:??Z\ decision:\ *) printf 'decision\t%s\n' "$line" ;;
    ????-??-??T??:??:??Z\ blocked:\ *) printf 'blocked\t%s\n' "$line" ;;
    ????-??-??T??:??:??Z\ failed:\ *) printf 'failed\t%s\n' "$line" ;;
    ????-??-??T??:??:??Z\ agent:\ awaiting-input*) printf 'awaiting-input\t%s\n' "$line" ;;
    *) return 1 ;;
  esac
}

# Normalize a posted card (JSON on stdin) or die with what is wrong.
# A question's type (do|choose|approve|read|open), when set, is how that question is answered.
# Questions that share one type make that the card's type. Questions of different types stay
# on one card, each with its own type, and the card has no single type. Absent, the card is
# the older free-text or choice card.
# choose needs two options; open needs why.
# asked_by comes from the caller (xo, or worker when this process is one). The card's own
# asked_by is ignored. A typed card is stamped onto the ask already open.
# A worker's card uses the ask that a later progress or waiting line has not moved past.
# A card posted from outside the worker uses the row's current ask, so a progress or
# waiting line leaves that link in place. A card posted before that ask is logged is
# linked when the ask is logged, by its place in the log. A card that already has a link
# stays there. Never from input. log_off is not copied from input; ask_commit sets it.
ask_normalize() { # <id> <at> <by>
  local out
  out="$(jq -c --arg id "$1" --arg at "$2" --arg by "$3" '
    def s: if type == "string" then gsub("(?![\\n\\t])[[:cntrl:]]"; "") else null end;
    def nonempty: type == "string" and (gsub("\\s"; "") | length) > 0;
    def atype($t):
      if $t == null then null
      elif ($t | type) == "string" and ($t | test("^(do|choose|approve|read|open)$")) then $t
      else error("type is do, choose, approve, read or open") end;
    if type != "object" then error("a card is a JSON object")
    elif (.questions | type) != "array" or (.questions | length) == 0 then error("a card needs at least one question in .questions")
    elif (.questions | length) > 20 then error("a card holds at most 20 questions; ask the rest in the next round")
    elif (.title | nonempty | not) and (.questions | length) > 1 then error("a card of several questions needs a .title")
    else . end
    | . as $card
    | {schema: 1, id: $id, kind: (if (.kind | type) == "string" and (.kind | test("^(grill|choice)$")) then .kind
                                  elif (.questions | length) > 1 then "grill" else "choice" end),
       title: ((.title | s) // .questions[0].text), context: (.context | s),
       project: (.project | s), task: (.task | s), initiative: (.initiative | s),
       round: (if (.round | type) == "object" then {n: (.round.n | numbers? // null), of: (.round.of | numbers? // null)} else null end),
       asked_at: $at, asked_by: (if $by == "worker" then "worker" else "xo" end),
       returns: .returns, inbox: (if .inbox == true then true else null end), attach: .attach,
       questions: [.questions | to_entries[] | .key as $k | .value
         | if type != "object" or (.text | nonempty | not) then error("question \($k + 1) needs .text") else . end
         | (.options // []) as $o
         | if ($o | type) != "array" or ($o | length) > 9 then error("question \($k + 1): .options is a list of at most 9") else . end
         | [$o[] | if type == "string" then {label: ., note: false}
                   elif type == "object" and (.label | nonempty) then {label: .label, detail: (.detail | s), note: (.note == true)}
                   else error("question \($k + 1): each option is a string or {label, detail}") end
             | .label |= s] as $opts
         | (.recommended) as $r
         | (if $r == null then null
            elif ($r | type) == "number" then (if $r >= 0 and $r < ($opts | length) then $r else error("question \($k + 1): .recommended \($r) is not an option index (0-based)") end)
            else ([$opts | to_entries[] | select(.value.label == $r) | .key] | first // error("question \($k + 1): .recommended names no option")) end) as $ri
         | (atype(.type // $card.type)) as $ty
         | if $ty == "choose" and ($opts | length) < 2 then error("question \($k + 1): choose needs at least two options")
           elif $ty == "open" and ((.why | s) // "" | gsub("\\s"; "") | length) == 0 then error("question \($k + 1): open needs why")
           else . end
         | {id: ($k + 1), text: (.text | s), context: (.context | s), why: (.why | s),
            options: [$opts | to_entries[] | .value + {rec: (.key == $ri)}
              | if .note then . else del(.note) end]}
         | if $ty == null then . else . + {type: $ty} end]}
    | ([.questions[].type // empty] | unique) as $ts
    | (if ($ts | length) > 1 then null
       elif ($ts | length) == 1 then $ts[0]
       else atype($card.type) end) as $ct
    | if $ct == null then . else . + {type: $ct} end
    | if (.returns == null or .returns == false) then del(.returns)
      elif .returns == "output" then .
      else error("returns is output") end
    | if .inbox == true then . else del(.inbox) end
    | if .attach == null then del(.attach)
      elif (.attach | type) == "array" and all(.attach[]; type == "string" and test("^[^[:space:]/]+/[^[:space:]/]+$")) then .
      else error("attach is a list of artifact refs (owner/slug)") end' 2>&1)" ||
    die "ask: $(sed -E 's/^jq: error \(at [^)]*\): //' <<<"$out")"
  printf '%s\n' "$out"
}

# Write the card file. 0 when it is there, 1 when the folder would not take it.
ask_file_keep() { # <dir> <id> <json>
  mkdir -p -- "$1" || return 1
  if printf '%s\n' "$3" >"$1/$2.json.tmp" && mv -- "$1/$2.json.tmp" "$1/$2.json"; then
    return 0
  fi
  rm -f -- "$1/$2.json.tmp"
  return 1
}

# Insert a card into the store without exiting. 0 kept, 4 that id is already a card,
# 1 the store refused the write. A 4 is an id clash. Anything else is a write the store
# could not make, and the caller says so.
ask_store_insert() { # <id> <json>
  store_home_ensure || return 1
  local rc=0 err
  err="$(store_py doc-put "${STORE_HOME_ARGS[@]}" --kind card --id "$1" --json "$2" --mode insert 2>&1 >/dev/null)" || rc=$?
  if (( rc == 0 )); then
    store_stamp || true
    return 0
  fi
  if (( rc == 4 )); then return 4; fi
  [[ -z "$err" ]] || printf '%s\n' "$err" >&2
  return 1
}

# The same card again: same task, same asked_at, same question text. A missing asked_at
# matches only another missing one. Anything else that already holds this id is a clash.
ask_same_card() { # <kept json> <incoming json>
  jq -e -n --argjson a "$1" --argjson b "$2" '
    ($a.task // "") == ($b.task // "")
    and ($a.asked_at // "") == ($b.asked_at // "")
    and ([ $a.questions[]?.text ] == [ $b.questions[]?.text ])
  ' >/dev/null 2>&1
}

# The questions folder would not take the card. Leave it, one JSON object per line, in
# the task folder the worker can still write. Nothing to spool (no task, or that folder
# is not writable) is 1, and the caller dies.
ask_spool() { # <task> <json>
  local d="$CR_HOME/tasks/$1"
  [[ -n "$1" && -d "$d" && -w "$d" ]] || return 1
  printf '%s\n' "$2" >>"$d/asks.spool" || return 1
  warn "the questions folder did not take this card; it waits in tasks/$1/asks.spool"
}

# A card counts as typed when it carries a type, or any question does. Questions of
# different types leave the card's own type unset and still count.
ask_is_typed() { # <json>
  jq -e '.type != null or any(.questions[]?; .type != null)' >/dev/null 2>&1 <<<"$1"
}

# A line the questions folder or the store kept. A worker's typed card then retires the
# older cards a dispatch moved past, the same as a card that was kept on the first write.
ask_import_kept() { # <card json>
  local card="$1" by task id
  stamp_changed || true
  by="$(jq -r '.asked_by // empty' <<<"$card" 2>/dev/null || true)"
  [[ "$by" == worker ]] || return 0
  ask_is_typed "$card" || return 0
  task="$(jq -r '.task // empty' <<<"$card")"
  id="$(jq -r '.id // empty' <<<"$card")"
  [[ -n "$task" && -n "$id" ]] || return 0
  ask_supersede_after_dispatch "$task" "$id" || warn "could not retire an older typed ask on $task"
}

# 0 move past this line. 1 leave it, so the next read tries the write again.
# The line is untrusted: the task folder's worker can append it with no card. The task is
# the folder the spool is in. A line over the card size cap, a line that is not a typed
# ask, a line that names another task, the inbox, or a poster other than that task's
# worker is skipped and logged. A line that is kept is rebuilt the way `chartroom ask`
# builds a worker's card: inbox, for, asked_by, log_off, project and initiative come off
# the line. Project and initiative are the task's. An asked_at that is a UTC second and
# not in the future is kept; any other stamp is this import. Normalize and the worker
# fence run as that worker, and for and log_off are stamped from the log, not from the
# file. A check that fails is skipped and logged. A write that fails stays, so the next
# read tries it again.
ask_import_line() { # <spool task> <json line>
  local task="$1" line="$2" id posted rc=0 card at rebuilt msg claim by kind end=0
  local bytes proj init import_at
  bytes="$(printf '%s' "$line" | wc -c | tr -d ' ')"
  if [[ "$bytes" =~ ^[0-9]+$ ]] && (( bytes > CR_ASK_MAX )); then
    warn "ask spool: skipped a line over ${CR_ASK_MAX} bytes"
    return 0
  fi
  if ! jq -e 'type == "object" and (.id | type) == "string"' >/dev/null 2>&1 <<<"$line"; then
    warn "ask spool: skipped a line that is not a card"
    return 0
  fi
  id="$(jq -r '.id // empty' <<<"$line")"
  if [[ ! "$id" =~ ^q-[0-9a-f]{4,}$ ]]; then
    warn "ask spool: skipped a line with no card id"
    return 0
  fi
  claim="$(jq -r '.task // empty' <<<"$line")"
  if [[ -n "$claim" && "$claim" != "$task" ]]; then
    warn "ask spool: skipped $id; it names another task"
    return 0
  fi
  if jq -e '.inbox == true' >/dev/null 2>&1 <<<"$line"; then
    warn "ask spool: skipped $id; a worker may not post to the inbox"
    return 0
  fi
  by="$(jq -r '.asked_by // empty' <<<"$line")"
  if [[ -n "$by" && "$by" != worker ]]; then
    warn "ask spool: skipped $id; it is not this task's worker"
    return 0
  fi
  import_at="$(now)"
  at="$(jq -r '.asked_at // empty' <<<"$line")"
  # A UTC second that is not later than this import is kept, including a past date.
  # A fraction, a future stamp, or any other shape is the import time.
  if [[ "$at" != ????-??-??T??:??:??Z ]] || ( LC_ALL=C; [[ "$at" > "$import_at" ]] ); then
    at="$import_at"
  fi
  proj="$(project_label "$task")"
  init="$(meta "$task" initiative 2>/dev/null || true)"
  rebuilt="$(jq -c --arg task "$task" --arg proj "$proj" --arg init "$init" '
    del(.inbox, .for, .asked_by, .log_off, .project, .initiative)
    | .task = $task
    | .project = (if $proj == "" then null else $proj end)
    | .initiative = (if $init == "" then null else $init end)' <<<"$line" 2>/dev/null)" || {
    warn "ask spool: skipped $id; it is not a card"
    return 0
  }
  # The watch is not a worker. The fence still runs as this task's worker, and a refusal
  # stays in the subshell so the watch keeps going.
  if ! msg="$(CHARTROOM_TASK="$task" ask_worker_fence "$task" 0 2>&1)"; then
    warn "ask spool: skipped $id (${msg#chartroom: })"
    return 0
  fi
  if ! card="$(ask_normalize "$id" "$at" worker <<<"$rebuilt" 2>&1)"; then
    warn "ask spool: skipped $id (${card#chartroom: })"
    return 0
  fi
  card="$(jq -c . <<<"$card" 2>/dev/null)" || {
    warn "ask spool: skipped $id; it is not a card"
    return 0
  }
  if kind="$(relay_secret_kind "$card")"; then
    warn "ask spool: skipped $id; it looks like it holds $kind"
    return 0
  fi
  if ! ask_is_typed "$card"; then
    warn "ask spool: skipped $id; not a typed ask"
    return 0
  fi
  card="$(ask_stamp_for "$card")"
  if events_path "$task" && [[ -n "${EVENTS_PATH:-}" ]]; then
    [[ -f "$EVENTS_PATH" ]] && end="$(ask_log_end "$EVENTS_PATH")"
    card="$(jq -c --argjson n "$end" '. + {log_off: $n}' <<<"$card")"
  fi
  posted="$(ask_posted_card "$id" 2>/dev/null || true)"
  if [[ -n "$posted" ]]; then
    if ask_same_card "$posted" "$card"; then return 0; fi
    warn "ask spool: $id clashes with a different card"
    return 0
  fi
  if store_on; then
    ask_store_insert "$id" "$card" || rc=$?
    if (( rc == 4 )); then
      posted="$(ask_posted_card "$id" 2>/dev/null || true)"
      if [[ -n "$posted" ]] && ask_same_card "$posted" "$card"; then return 0; fi
      warn "ask spool: $id clashes with a different card"
      return 0
    fi
    if (( rc != 0 )); then return 1; fi
  else
    ask_file_keep "$(ask_dir)" "$id" "$card" || return 1
  fi
  ask_import_kept "$card" || true
  return 0
}

# Take whole lines from tasks/<id>/asks.spool into the questions folder or the store.
# The offset is a byte count. A partial last line stays. A line that cannot be kept
# stays too. A line that is already this card is left as it stands, including its link.
ask_import_spool() { # <task>
  local task="$1" f offf off=0 size chunk line blen advanced=0
  f="$CR_HOME/tasks/$task/asks.spool"
  [[ -f "$f" ]] || return 0
  offf="$f.off"
  if [[ -f "$offf" ]]; then off="$(tr -cd '0-9' <"$offf" || true)"; fi
  [[ "$off" =~ ^[0-9]+$ ]] || off=0
  size="$(wc -c <"$f" | tr -d ' ' || true)"
  [[ "$size" =~ ^[0-9]+$ ]] || return 0
  if (( size <= off )); then return 0; fi
  # The trailing mark stays through the substitution, which would otherwise drop the
  # newline and make a finished line look partial.
  chunk="$(tail -c +"$((off + 1))" "$f" 2>/dev/null || true; printf x)"
  chunk="${chunk%x}"
  [[ "$chunk" == *$'\n'* ]] || return 0
  if [[ "$chunk" != *$'\n' ]]; then chunk="${chunk%$'\n'*}"$'\n'; fi
  while IFS= read -r line; do
    if [[ -z "$line" ]]; then
      advanced=$((advanced + 1))
      continue
    fi
    blen="$(printf '%s\n' "$line" | wc -c | tr -d ' ' || true)"
    [[ "$blen" =~ ^[0-9]+$ ]] || blen=0
    if ! ask_import_line "$task" "$line"; then break; fi
    advanced=$((advanced + blen))
  done < <(printf '%s' "$chunk")
  if (( advanced > 0 )); then printf '%s\n' "$((off + advanced))" >"$offf" || true; fi
  return 0
}

# Every task spool, then any hook a worker left because it could not write the questions
# folder. ASK_IMPORTING stops a card kept here from reading the spools again while it
# retires older cards. A worker does not import: importing another task's card can
# withdraw it, and a worker may withdraw only on its own task. The watch still imports.
# A process that cannot write the questions folder leaves the offset where it is and
# does not die.
ask_import_spools() {
  [[ "${ASK_IMPORTING:-}" == 1 ]] && return 0
  if ask_from_worker; then return 0; fi
  ASK_IMPORTING=1
  local f id
  for f in "$CR_HOME"/tasks/*/asks.spool; do
    [[ -f "$f" ]] || continue
    id="${f%/asks.spool}"
    id="${id##*/}"
    ask_import_spool "$id" || true
  done
  for f in "$CR_HOME"/tasks/*/asks.hook; do
    [[ -f "$f" ]] || continue
    id="${f%/asks.hook}"
    id="${id##*/}"
    ask_import_hook "$id" || true
  done
  ASK_IMPORTING=0
  return 0
}

# The hook failed. The event stays. When the questions folder cannot be written, the
# event is left in the task folder for the next read that can write.
ask_hook_miss() { # <task> <kind> <text> <offset or empty>
  warn "could not update typed asks on $1"
  ask_hook_leave "$1" "$2" "$3" "${4:-}" || true
}

# One JSON object per line: the event the hook could not apply. A worker that updated
# the cards never writes this file. Nothing to leave (no task folder) is 1.
ask_hook_leave() { # <task> <kind> <text> <offset or empty>
  local task="$1" kind="$2" text="$3" off="${4:-}" d line="" qd
  qd="$(ask_dir)"
  # A writable questions folder means this failure is not the sandbox. Do not leave a
  # retry that would run again on every later read.
  if [[ -d "$qd" && -w "$qd" ]]; then return 0; fi
  if [[ ! -e "$qd" && -w "$CR_HOME" ]]; then return 0; fi
  d="$CR_HOME/tasks/$task"
  [[ -n "$task" && -d "$d" && -w "$d" ]] || return 1
  case "$kind" in
    decision|blocked|failed|done)
      if [[ ! "$off" =~ ^[0-9]+$ ]]; then
        events_path_fresh "$task" || return 1
        IFS=$'\t' read -r off _ < <(app_last_ask "$task") || return 1
      fi
      [[ "$off" =~ ^[0-9]+$ ]] || return 1
      line="$(jq -nc --arg k "$kind" --argjson o "$off" '{kind:$k, off:$o}')" || return 1
      ;;
    note)
      # A note does not settle a card. Accept and close do that themselves, so a
      # line left here would have nothing to replay.
      return 0
      ;;
    steered)
      line="$(jq -nc '{kind:"steered"}')" || return 1
      ;;
    *) return 0 ;;
  esac
  printf '%s\n' "$line" >>"$d/asks.hook" || return 1
}

# The kind of the log line at this byte offset. 1 when the offset is not a line of
# that shape. The hook file sits in the task folder, so a worker can append it; a
# replay applies only an offset the log actually holds.
ask_hook_log_kind() { # <task> <offset>
  local f line off="$2"
  events_path_fresh "$1" || return 1
  f="$EVENTS_PATH"
  [[ -f "$f" && "$off" =~ ^[0-9]+$ ]] || return 1
  line="$(tail -c +"$((off + 1))" "$f" | head -n 1)"
  if (( off > 0 )); then
    [[ "$(head -c "$off" "$f" | tail -c 1 | od -An -tu1 | tr -d ' ')" == 10 ]] || return 1
  fi
  case "$line" in
    ????-??-??T??:??:??Z\ decision:\ *) printf '%s\n' "decision" ;;
    ????-??-??T??:??:??Z\ blocked:\ *) printf '%s\n' "blocked" ;;
    ????-??-??T??:??:??Z\ failed:\ *) printf '%s\n' "failed" ;;
    ????-??-??T??:??:??Z\ done:\ *) printf '%s\n' "done" ;;
    *) return 1 ;;
  esac
}

# The text of the log line at this byte offset, after "<ts> <kind>: ". Empty when the
# line is not there. The hook file does not keep the words, so a retry reads them here.
ask_hook_log_text() { # <task> <offset> <kind>
  local f line off="$2" kind="$3"
  events_path_fresh "$1" || return 1
  f="$EVENTS_PATH"
  [[ -f "$f" && "$off" =~ ^[0-9]+$ && -n "$kind" ]] || return 1
  line="$(tail -c +"$((off + 1))" "$f" | head -n 1)"
  [[ "$line" == *" ${kind}: "* ]] || return 1
  printf '%s\n' "${line#* ${kind}: }"
}

# Apply one left event against the offset it recorded. Not ask_on_event: that would
# read the newest ask, and a later done would take a card that belonged to the earlier
# line. A write that fails stays, so the next read tries it again. A line that is not
# the event it names is skipped. A line past the end of the log stays, so a render
# that has not caught up is tried again.
ask_hook_apply_line() { # <task> <json line>
  local task="$1" line="$2" kind off evid got end text=""
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$line" || return 0
  kind="$(jq -r '.kind // empty' <<<"$line" 2>/dev/null || true)"
  case "$kind" in
    decision|blocked|failed|done)
      off="$(jq -r '.off // empty' <<<"$line")"
      [[ "$off" =~ ^[0-9]+$ ]] || return 0
      if ! got="$(ask_hook_log_kind "$task" "$off")"; then
        events_path "$task" || return 1
        [[ -f "${EVENTS_PATH:-}" ]] || return 1
        end="$(ask_log_end "$EVENTS_PATH")"
        if [[ "$end" =~ ^[0-9]+$ ]] && (( off < end )); then
          warn "ask hook: skipped a $kind at $off on $task; that log line is not a $kind"
          return 0
        fi
        return 1
      fi
      [[ "$got" == "$kind" ]] || {
        warn "ask hook: skipped a $kind at $off on $task; the log line is a $got"
        return 0
      }
      evid="ev-${task}-${off}"
      # A decision, blocked or failed line chartroom wrote does not link a card. Done still does.
      if [[ "$kind" != "done" ]]; then
        text="$(ask_hook_log_text "$task" "$off" "$kind" || true)"
        if ask_line_is_chartroom "$text"; then
          return 0
        fi
      fi
      ask_bind_open "$task" "$evid" || return 1
      if [[ "$kind" == "done" ]]; then
        ask_supersede_on_done "$task" "$evid" || return 1
      else
        ask_supersede_on_ask "$task" "$evid" || return 1
      fi
      ;;
    note)
      # A note left in the task folder does not settle a card, including one whose
      # text is accepted or closed. A progress line that merely contains those words
      # does not either. Accept and close settle the open cards themselves.
      return 0
      ;;
    steered)
      events_path_fresh "$task" || return 1
      [[ -f "${EVENTS_PATH:-}" ]] || return 1
      if ! grep -F -q ' steered: ' "$EVENTS_PATH"; then
        warn "ask hook: skipped a steer on $task; the log has no such line"
        return 0
      fi
      ask_supersede_on_steer "$task" || return 1
      ;;
  esac
  return 0
}

# Take whole lines from tasks/<id>/asks.hook. The offset is a byte count. A partial
# last line stays. A line whose card write fails stays too. Applied in a subshell so a
# die does not stop the read that is catching up.
ask_import_hook() { # <task>
  local task="$1" f offf off=0 size chunk line blen advanced=0
  f="$CR_HOME/tasks/$task/asks.hook"
  [[ -f "$f" ]] || return 0
  offf="$f.off"
  if [[ -f "$offf" ]]; then off="$(tr -cd '0-9' <"$offf" || true)"; fi
  [[ "$off" =~ ^[0-9]+$ ]] || off=0
  size="$(wc -c <"$f" | tr -d ' ' || true)"
  [[ "$size" =~ ^[0-9]+$ ]] || return 0
  if (( size <= off )); then return 0; fi
  chunk="$(tail -c +"$((off + 1))" "$f" 2>/dev/null || true; printf x)"
  chunk="${chunk%x}"
  [[ "$chunk" == *$'\n'* ]] || return 0
  if [[ "$chunk" != *$'\n' ]]; then chunk="${chunk%$'\n'*}"$'\n'; fi
  while IFS= read -r line; do
    if [[ -z "$line" ]]; then
      advanced=$((advanced + 1))
      continue
    fi
    blen="$(printf '%s\n' "$line" | wc -c | tr -d ' ' || true)"
    [[ "$blen" =~ ^[0-9]+$ ]] || blen=0
    if ! ( ask_hook_apply_line "$task" "$line" ); then break; fi
    advanced=$((advanced + blen))
  done < <(printf '%s' "$chunk")
  if (( advanced > 0 )); then printf '%s\n' "$((off + advanced))" >"$offf" || true; fi
  return 0
}

# Keep a normalized card and print its id. ask_post and the typed front end share this.
ask_commit() { # <json>
  local json="$1" d id card kind by="xo" task="" end=0 kept=0 rc=0
  jq -e . >/dev/null 2>&1 <<<"$json" || die "ask: the card is not JSON"
  d="$(ask_dir)"
  while true; do id="q-$(rand_hex4)"; [[ -e "$d/$id.json" || -n "$(store_doc_list card "$id")" ]] || break; done
  ask_from_worker && by=worker
  # The positional form already fences. The JSON form reaches here with no fence of its own.
  # Fence before normalize so a mixed card on another task, or an inbox card, still dies
  # with that reason. A card is typed when it has a type, any question has a type, or it
  # is an inbox card. An untyped card with no question types is not.
  if [[ "$by" == worker ]] && jq -e '.type != null or .inbox == true or any(.questions[]?; .type != null)' >/dev/null <<<"$json"; then
    ask_worker_fence "$(jq -r '.task // empty' <<<"$json")" "$(jq -r 'if .inbox == true then 1 else 0 end' <<<"$json")"
  fi
  card="$(ask_normalize "$id" "$(now)" "$by" <<<"$json")"
  if kind="$(relay_secret_kind "$card")"; then die "ask refused: the card looks like it holds $kind (nothing was posted)"; fi
  card="$(ask_stamp_for "$card")"
  # Where the events log ended when the card was posted. Bind compares this to ask-line
  # offsets. A missing log is 0, the offset of the first line. Inbox cards have no task.
  task="$(jq -r '.task // empty' <<<"$card")"
  if [[ -n "$task" ]] && events_path "$task" && [[ -n "${EVENTS_PATH:-}" ]]; then
    [[ -f "$EVENTS_PATH" ]] && end="$(ask_log_end "$EVENTS_PATH")"
    card="$(jq -c --argjson n "$end" '. + {log_off: $n}' <<<"$card")"
  fi
  # A failed write says so. An id that was just taken is the one case that must not
  # be spooled: posting again mints another id. Any other refusal, when this card has a
  # task folder the process can still write, waits there for the watch.
  if store_on; then
    ask_store_insert "$id" "$card" || rc=$?
    if (( rc == 0 )); then kept=1
    elif (( rc == 4 )); then die "ask: card id $id was taken just now; post it again"
    elif ! ask_spool "$task" "$card"; then die "ask: could not keep $id"
    fi
  elif ask_file_keep "$d" "$id" "$card"; then kept=1
  elif ! ask_spool "$task" "$card"; then die "ask: could not keep $id"
  fi
  stamp_changed
  # A dispatch line leaves the open cards in place. The next worker typed ask after one
  # retires the older worker cards that dispatch moved past. A card that only reached the
  # spool is not kept yet, so that wait runs when the watch takes it in. Outside cards stay.
  if [[ "$kept" -eq 1 && "$by" == worker ]]; then
    task="$(jq -r '.task // empty' <<<"$card")"
    if [[ -n "$task" ]] && ask_is_typed "$card"; then
      ask_supersede_after_dispatch "$task" "$id" || warn "could not retire an older typed ask on $task"
    fi
  fi
  printf '%s\n' "$id"
}

# The positional form: first word a task or --inbox, second a type. A path, a .json name, "-"
# or an existing file stays the card-file form.
ask_typed_form() {
  local a1="${1:-}" a2="${2:-}"
  [[ "$a2" =~ ^(do|choose|approve|read|open)$ ]] || return 1
  [[ "$a1" == --inbox || "$a1" != -* ]] || return 1
  [[ "$a1" == - || "$a1" == *.json || "$a1" == */* ]] && return 1
  [[ -e "$a1" ]] && return 1
  return 0
}

# A joined session's asks are that task's. join records the session; a later ask adopts the
# task when this process was not given CHARTROOM_TASK. A launched worker already has it.
ask_adopt_joined_task() {
  [[ -z "${CHARTROOM_TASK:-}" ]] || return 0
  declare -F session_registry >/dev/null || return 0
  local sid="${CLAUDE_CODE_SESSION_ID:-}" reg home tid rest
  [[ -n "$sid" ]] || return 0
  reg="$(session_registry)/$sid"
  [[ -f "$reg" ]] || return 0
  IFS=$'\t' read -r home tid rest <"$reg" || return 0
  [[ "$home" == "$CR_HOME" && -n "$tid" ]] || return 0
  task_exists "$tid" || return 0
  export CHARTROOM_TASK="$tid"
}

# 0 when this process is a worker (CHARTROOM_TASK, or a worker ancestor). lib/permit.sh.
ask_from_worker() {
  declare -F permit_from_worker >/dev/null || return 1
  permit_from_worker
}

# A worker posts a typed ask only on its own task. Clearing CHARTROOM_TASK does not make it
# the XO: an ancestor still marks a worker, and then the task cannot be shown to be its own.
ask_worker_fence() { # <task or empty> <1 when --inbox>
  ask_from_worker || return 0
  if [[ "$2" == 1 ]]; then die "ask: a worker may not post --inbox"; fi
  [[ -n "${CHARTROOM_TASK:-}" && -n "$1" && "$1" == "$CHARTROOM_TASK" ]] ||
    die "ask: a worker may post a typed ask only on its own task"
}

# A flag of the typed-ask form. A word that merely starts with a dash is the ask
# or an option label, not one of these.
ask_known_flag() {
  case "$1" in
    --option|--recommended|--note|--returns|--why|--attach) return 0 ;;
  esac
  return 1
}

# chartroom ask <task|--inbox> <type> "<the ask>" [flags]
ask_typed() {
  local target="$1" atype="$2" inbox=0 task="" text="" why="" returns="" by="xo" o
  shift 2
  local -a opt_json=() attach=()
  if [[ "$target" == --inbox ]]; then inbox=1
  else
    task="$(cmd_resolve "$target")" || exit 1
    task_exists "$task" || die "ask: $target is not a task"
  fi
  ask_worker_fence "$task" "$inbox"
  # The ask's words may start with a dash ("-12 on the gauge"). A real flag in that
  # position is still a missing ask.
  [[ $# -ge 1 && -n "$1" ]] || die "ask: a typed ask needs its text"$'\n'"$(ask_usage)"
  ask_known_flag "$1" && die "ask: a typed ask needs its text"$'\n'"$(ask_usage)"
  text="$1"; shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --option)
        # A label may start with a dash ("-2 days"). A flag there is still no label.
        [[ $# -ge 2 && -n "$2" ]] || die "ask: --option needs a label"
        ask_known_flag "$2" && die "ask: --option needs a label"
        opt_json+=("$(jq -nc --arg l "$2" '{label: $l, rec: false, note: false}')")
        shift 2 ;;
      --recommended)
        (( ${#opt_json[@]} > 0 )) || die "ask: --recommended follows an --option"
        for o in "${opt_json[@]}"; do
          [[ "$(jq -r .rec <<<"$o")" == true ]] && die "ask: only one option is --recommended"
        done
        opt_json[$((${#opt_json[@]} - 1))]="$(jq -c '.rec = true' <<<"${opt_json[$((${#opt_json[@]} - 1))]}")"
        shift ;;
      --note)
        (( ${#opt_json[@]} > 0 )) || die "ask: --note follows an --option"
        opt_json[$((${#opt_json[@]} - 1))]="$(jq -c '.note = true' <<<"${opt_json[$((${#opt_json[@]} - 1))]}")"
        shift ;;
      --returns)
        [[ $# -ge 2 && "$2" == output ]] || die "ask: --returns output is the only form"
        returns=output; shift 2 ;;
      --why)
        [[ $# -ge 2 && -n "$2" ]] || die "ask: --why needs its reason"
        why="$2"; shift 2 ;;
      --attach)
        [[ $# -ge 2 && "$2" =~ ^[^[:space:]/]+/[^[:space:]/]+$ ]] || die "ask: --attach takes an artifact ref (owner/slug)"
        artifact_resolve "$2" >/dev/null
        attach+=("$2"); shift 2 ;;
      -*) die "ask: unknown flag $1"$'\n'"$(ask_usage)" ;;
      *) die "ask: unexpected argument $1"$'\n'"$(ask_usage)" ;;
    esac
  done
  if [[ "$atype" == choose ]]; then
    (( ${#opt_json[@]} >= 2 )) || die "ask: choose needs at least two options"
  elif (( ${#opt_json[@]} > 0 )); then
    die "ask: --option is for choose"
  fi
  if [[ "$atype" == open && -z "$why" ]]; then die "ask: open needs --why"; fi
  ask_from_worker && by=worker
  local opts_json='[]' attach_json='[]' rec="" json
  if (( ${#opt_json[@]} > 0 )); then
    opts_json="$(printf '%s\n' "${opt_json[@]}" | jq -s -c .)"
    rec="$(jq -r '[to_entries[] | select(.value.rec) | .key] | first // empty' <<<"$opts_json")"
  fi
  if (( ${#attach[@]} > 0 )); then
    attach_json="$(printf '%s\n' "${attach[@]}" | jq -R . | jq -s -c .)"
  fi
  json="$(jq -n -c --arg t "$text" --arg type "$atype" --arg why "$why" --arg returns "$returns" \
    --arg task "$task" --arg by "$by" --arg rec "$rec" --argjson inbox "$inbox" \
    --argjson opts "$opts_json" --argjson attach "$attach_json" \
    '{title: $t, type: $type, asked_by: $by,
      returns: (if $returns == "output" then "output" else null end),
      inbox: (if $inbox == 1 then true else null end),
      task: (if $task == "" then null else $task end),
      attach: (if ($attach | length) == 0 then null else $attach end),
      questions: [{text: $t, type: $type, why: (if $why == "" then null else $why end),
        options: $opts, recommended: (if $rec == "" then null else ($rec | tonumber) end)}]}')"
  ask_commit "$json"
}

ask_post() { # <file|-> | quick flags
  local title="" context="" project="" task="" rec="" opts=() src=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --title) [[ $# -ge 2 ]] || die "$(ask_usage)"; title="$2"; shift 2 ;;
      --context) [[ $# -ge 2 ]] || die "$(ask_usage)"; context="$2"; shift 2 ;;
      --option) [[ $# -ge 2 ]] || die "$(ask_usage)"; opts+=("$2"); shift 2 ;;
      --recommend) [[ $# -ge 2 ]] || die "$(ask_usage)"; rec="$2"; shift 2 ;;
      --project) [[ $# -ge 2 ]] || die "$(ask_usage)"; project="$(inbox_project "$2")" || exit 1; shift 2 ;;
      --task) [[ $# -ge 2 ]] || die "$(ask_usage)"; task="$(cmd_resolve "$2")" || exit 1
        task_exists "$task" || die "ask: --task $2 is not a task"; shift 2 ;;
      -) src=-; shift ;;
      -*) die "ask: unknown flag $1"$'\n'"$(ask_usage)" ;;
      *) [[ -z "$src" ]] || die "$(ask_usage)"; src="$1"; shift ;;
    esac
  done
  local json
  if [[ -n "$src" ]]; then
    [[ -z "$title$context${opts[*]-}$rec" ]] || die "ask: give a card file or the --title form, not both"
    if [[ "$src" == - ]]; then json="$(head -c $((CR_ASK_MAX + 1)))"; else [[ -f "$src" ]] || die "ask: no file $src"; json="$(head -c $((CR_ASK_MAX + 1)) "$src")"; fi
    (( ${#json} <= CR_ASK_MAX )) || die "ask: the card is over $CR_ASK_MAX bytes"
    [[ -z "$project" ]] || json="$(jq -c --arg p "$project" '.project = $p' <<<"$json" 2>/dev/null)" || die "ask: the card is not JSON"
    [[ -z "$task" ]] || json="$(jq -c --arg t "$task" '.task = $t' <<<"$json" 2>/dev/null)" || die "ask: the card is not JSON"
  else
    [[ -n "$title" ]] || die "$(ask_usage)"
    [[ -z "$rec" || "$rec" =~ ^[1-9]$ ]] || die "ask: --recommend takes an option's number (1-9)"
    json="$(jq -n -c --arg t "$title" --arg c "$context" --arg p "$project" --arg task "$task" --arg r "$rec" \
      --args '{questions: [{text: $t, context: (if $c == "" then null else $c end), options: $ARGS.positional,
               recommended: (if $r == "" then null else ($r | tonumber) - 1 end)}],
               project: (if $p == "" then null else $p end), task: (if $task == "" then null else $task end)}' "${opts[@]+"${opts[@]}"}")"
  fi
  ask_commit "$json"
}

# The card behind an id, as JSON: a posted card as stored; a worker's ask as {id, kind: "event",
# task, event_kind, line, text}; an inbox item as {id, kind: "inbox", text}. Fails when unknown.
ask_card_json() { # <id>
  local id="$1"
  case "$(ask_kind "$id")" in
    q) ask_posted_card "$id" ;;
    ev)
      [[ "$id" =~ ^ev-(.+)-([0-9]+)$ ]] || return 1
      local task="${BASH_REMATCH[1]}" off="${BASH_REMATCH[2]}" got
      [[ "$task" =~ ^[a-z0-9][a-z0-9-]*$ && -d "$(tdir "$task")" ]] || return 1
      got="$(ask_event_at "$task" "$off")" || return 1
      jq -n -c --arg id "$id" --arg task "$task" --arg k "${got%%$'\t'*}" --arg line "${got#*$'\t'}" \
        '{id: $id, kind: "event", task: $task, event_kind: $k, line: $line,
          text: ($line | sub("^[^ ]+ [a-z-]+: ?"; "")
            | if test("^\\[breaking\\] \\[(class|needs|on|phase):[a-z0-9-]+\\] ")
              then sub("\\[(class|needs|on|phase):[a-z0-9-]+\\] "; "")
              else sub("^\\[(class|needs|on|phase):[a-z0-9-]+\\] "; "") end),
          at: ($line[0:20])}' ;;
    inbox)
      local row; row="$(inbox_items_json | jq -c --arg id "$id" '.waiting[] | select(.short_id == $id)' | head -n 1)"
      [[ -n "$row" ]] || return 1
      jq -c --arg id "$id" '{id: $id, kind: "inbox", text, date, project}' <<<"$row" ;;
    *) return 1 ;;
  esac
}

ask_answer_file() { printf '%s/%s.answer.json' "$(ask_dir)" "$1"; }

# An inbox item born in the store (lib/store.sh renders them into .inbox.json).
inbox_in_store() { # <i-id>
  store_load || return 1
  [[ -s "$STORE_D/.inbox.json" ]] && jq -e --arg id "$1" 'any(.[]; .id == $id)' "$STORE_D/.inbox.json" >/dev/null
}

# Where a card and its answer live: db (store docs) or file (questions/).
ask_place() { # <id>
  case "$(ask_kind "$1")" in
    q) if [[ -f "$(ask_dir)/$1.json" ]]; then echo file
       elif [[ -n "$(store_doc_list card "$1")" ]]; then echo db
       else echo file; fi ;;
    ev) [[ "$1" =~ ^ev-(.+)-([0-9]+)$ ]] && is_store_task "${BASH_REMATCH[1]}" && { echo db; return 0; }; echo file ;;
    inbox) if inbox_in_store "$1"; then echo db; else echo file; fi ;;
    *) echo file ;;
  esac
}

# A posted card (q-), from wherever it lives; fails when there is none.
ask_posted_card() { # <q-id>
  local f; f="$(ask_dir)/$1.json"
  if [[ -f "$f" ]]; then cat "$f"; return 0; fi
  local c; c="$(store_doc_list card "$1")"
  [[ -n "$c" ]] && printf '%s\n' "$c"
}
# 0 when $1 is a posted card. 1 when no card has this id and a task does (a title "Q"
# slugifies to q-). 2 otherwise.
ask_id_kind() { # <id>
  [[ "$1" =~ ^q-[0-9a-f]{4,}$ ]] || return 2
  [[ -n "$(ask_posted_card "$1" 2>/dev/null || true)" ]] && return 0
  task_exists "$1" && return 1
  return 2
}

# The card's answer (its JSON), or nothing while it is open.
ask_answer_get() { # <id>
  if [[ "$(ask_place "$1")" == db ]]; then store_doc_list answer "$1"
  else local f; f="$(ask_answer_file "$1")"; [[ ! -f "$f" ]] || cat "$f"; fi
}

# The first answer, kept only if there is none yet: fails when one is there already.
ask_answer_put() { # <id> <record>
  if [[ "$(ask_place "$1")" == db ]]; then store_doc_put answer "$1" "$2" insert || return 1; return 0; fi
  mkdir -p "$(ask_dir)"
  ( set -o noclobber; printf '%s\n' "$2" >"$(ask_answer_file "$1")" ) 2>/dev/null
}

# The answer kept, updated after it won (who was told).
ask_answer_set() { # <id> <record>
  if [[ "$(ask_place "$1")" == db ]]; then store_doc_put answer "$1" "$2"; return; fi
  local f; f="$(ask_answer_file "$1")"
  printf '%s\n' "$2" >"$f.tmp" && mv "$f.tmp" "$f"
}

# Drop the recorded answer so the card is open again. A device re-push that moves the
# link uses this for a withdraw recorded via ask. It writes no event.
ask_answer_clear() { # <id>
  if [[ "$(ask_place "$1")" == db ]]; then store_doc_delete answer "$1" || return 1
  else rm -f "$(ask_answer_file "$1")"; fi
  stamp_changed
}

# Every answer kept, {card id: answer}: the files and the store's.
answers_json() {
  local d afiles=() st; d="$(ask_dir)"
  if [[ -d "$d" ]]; then shopt -s nullglob; afiles=("$d"/*.answer.json); shopt -u nullglob; fi
  st="$(store_doc_list answer | jq -s -c .)" || exit 1
  { [[ ${#afiles[@]} -eq 0 ]] || cat "${afiles[@]}"; } | jq -s -c --argjson st "$st" '
    (. + $st) | map(select(type == "object" and (.id | type) == "string") | {key: .id, value: .}) | from_entries' 2>/dev/null || echo '{}'
}

# The commander's words for an answer: what the XO reads in its wake.
ask_words() { # <card-json> <answer-json>
  jq -n -r --argjson c "$1" --argjson a "$2" '
    def line: gsub("[[:cntrl:]]+"; " ");
    def say($x): ($x.choice // null) as $ch | ($x.note // "" | line) as $n
      | (if $ch then $ch | line else "" end) + (if $ch and $n != "" then ". Note: " else "" end) + $n;
    if $c.kind == "event" then
      ($c.text | line | if length > 140 then .[0:139] + "…" else . end) as $ask
      | if $a.action == "approve" then "Approved \($c.task)'"'"'s plan" + (if ($a.note // "") != "" then ". Note: " + ($a.note | line) else "" end) + " (re: \($ask))"
        elif $a.action == "changes" then "Requested changes to \($c.task)'"'"'s plan: " + ($a.note // "" | line) + " (re: \($ask))"
        elif ($a.answers | length) > 1 then
          # a round asked by a worker: each answer names the question it answers
          "Answers to \($c.task)'"'"'s \($c.event_kind) (\($ask)):"
          + ([$a.answers[] | "\n\(.q). " + (if (.question | type) == "string" then (.question | line) + " → " else "" end) + say(.)] | join(""))
        else "Answer to \($c.task)'"'"'s \($c.event_kind) (\($ask)): " + say($a.answers[0] // {note: $a.note}) end
    elif $c.kind == "inbox" then "Answer to inbox item \($c.id) (\($c.text | line)): " + say($a.answers[0] // {note: $a.note})
    elif $a.action == "approve" or $a.action == "changes" then
      (if $a.action == "approve" then "Approved"
       else "Requested changes: " + ($a.note // "" | line) end)
      + " " + (($c.questions[0].text // $c.title // "") | line)
    else
      "Answers to \($c.id) (\($c.title | line)):"
      + ([$a.answers[]? as $x | ($c.questions[] | select(.id == $x.q)) as $q
          | "\n\($q.id). \($q.text | line) → " + say($x)] | join(""))
      + (if ($a.note // "") != "" then "\nNote: " + ($a.note | line) else "" end) end'
}

ask_answer() {
  # A worker session can post a card. It cannot settle one. Withdraw is separate.
  ask_from_worker && die "ask: a worker may not answer a card"
  local id="" via=terminal pick="" note="" src="" a
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --via) [[ $# -ge 2 ]] || die "$(ask_usage)"; via="$2"; shift 2 ;;
      --pick) [[ $# -ge 2 ]] || die "$(ask_usage)"; pick="$2"; shift 2 ;;
      --note) [[ $# -ge 2 ]] || die "$(ask_usage)"; note="$2"; shift 2 ;;
      -) src=-; shift ;;
      -*) die "ask answer: unknown flag $1"$'\n'"$(ask_usage)" ;;
      *) if [[ -z "$id" ]]; then id="$1"; elif [[ -z "$src" ]]; then src="$1"; else die "$(ask_usage)"; fi; shift ;;
    esac
  done
  [[ -n "$id" ]] || die "$(ask_usage)"
  [[ "$via" =~ ^(app|terminal)$ ]] || die "ask answer: --via is app or terminal"
  local card; card="$(ask_card_json "$id")" || die "ask answer: no open card $id (chartroom ask list)"
  local had; had="$(ask_answer_get "$id")"
  if [[ -n "$had" ]]; then
    die "ask answer: $id was already answered ($(jq -r '"by \(.via) at \(.at)" + (if .withdrawn then ", withdrawn" else "" end)' <<<"$had" 2>/dev/null || echo "earlier"))"
  fi
  # An event card is answerable only while that offset is still the open question. A posted
  # q- card is not refused: a late answer is delivered as a steer, and the worker can ignore it.
  if [[ "$(jq -r .kind <<<"$card")" == event ]]; then
    ask_refuse_moved "$(jq -r .task <<<"$card")" "${id##*-}"
  fi
  local ans
  if [[ -n "$src" ]]; then
    [[ -z "$pick$note" ]] || die "ask answer: give an answer file or --pick/--note, not both"
    if [[ "$src" == - ]]; then ans="$(head -c $((CR_ASK_MAX + 1)))"; else [[ -f "$src" ]] || die "ask answer: no file $src"; ans="$(head -c $((CR_ASK_MAX + 1)) "$src")"; fi
    (( ${#ans} <= CR_ASK_MAX )) || die "ask answer: the answer is over $CR_ASK_MAX bytes"
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$ans" || die "ask answer: the answer is not a JSON object"
  else
    [[ -n "$pick$note" ]] || die "ask answer: --pick N, --note T or an answer file"
    [[ -z "$pick" || "$pick" =~ ^[1-9]$ ]] || die "ask answer: --pick takes an option's number (1-9)"
    [[ -z "$pick" ]] || jq -e '.kind != "event" and .kind != "inbox" and (.questions | length) == 1' >/dev/null <<<"$card" ||
      die "ask answer: --pick is for a card with one question; answer this one with --note or an answer file"
    # Posted options first. A do, approve or read has none: --pick numbers that type's controls.
    local couldnt="Couldn't do it"
    ans="$(jq -n -c --argjson c "$card" --arg p "$pick" --arg n "$note" --arg couldnt "$couldnt" '
      def buttons($t):
        if $t == "do" then ["Done it", $couldnt]
        elif $t == "approve" then ["Yes", "No"]
        elif $t == "read" then ["Got it"]
        else [] end;
      ($c.questions[0]) as $q
      | (if (($q.options // []) | length) > 0 then [$q.options[].label] else buttons($q.type // $c.type) end) as $choices
      | {answers: [{q: 1,
          choice: (if $p == "" then null else ($choices[($p | tonumber) - 1] // error("--pick \($p): no such option")) end),
          note: (if $n == "" then null else $n end)}]}' 2>&1)" || die "ask answer: ${ans#jq: error*: }"
  fi
  # Check it against the card: every question of a posted card answered, choices among its
  # options or, when it has none, that type's own controls.
  local err couldnt="Couldn't do it"
  err="$(jq -n -r --argjson c "$card" --argjson a "$ans" --arg couldnt "$couldnt" '
    def has: ((.choice // "") | tostring | length) > 0 or ((.note // "") | tostring | gsub("\\s"; "") | length) > 0;
    def buttons($t):
      if $t == "do" then ["Done it", $couldnt]
      elif $t == "approve" then ["Yes", "No"]
      elif $t == "read" then ["Got it"]
      else [] end;
    def choice_ok($q; $choice):
      ([$q.options[]? | select(.label == $choice)] | length) > 0
      or ((buttons($q.type // $c.type) | index($choice)) != null);
    if ($a.action // null) != null and ($a.action | tostring | test("^(approve|changes)$") | not) then "action is approve or changes"
    elif $a.action == "changes" and (($a.note // "") | gsub("\\s"; "") | length) == 0 then "requesting changes needs a note saying what to change"
    elif $a.action != null then empty
    elif ($a.answers | type) != "array" or ($a.answers | length) == 0 then "no answers"
    elif $c.kind == "event" or $c.kind == "inbox" then (if ($a.answers | all(has)) then empty else "every question needs a choice or a note" end)
    else
      ([$c.questions[] | .id as $q | select([$a.answers[] | select(.q == $q and has)] | length == 0) | $q]) as $missing
      | ([$a.answers[] | select(.choice != null) | . as $x | select([$c.questions[] | select(.id == $x.q and choice_ok(.; $x.choice))] | length == 0) | .q]) as $bad
      | if ($missing | length) > 0 then "question(s) \($missing | map(tostring) | join(", ")) not answered (a choice or a note each)"
        elif ($bad | length) > 0 then "question(s) \($bad | map(tostring) | join(", ")): the choice is not one of its options"
        else empty end end' 2>&1)"
  [[ -z "$err" ]] || die "ask answer: $err"
  local words told="" rec
  words="$(ask_words "$card" "$ans")"
  rec="$(jq -n -c --arg id "$id" --arg at "$(now)" --arg via "$via" --argjson a "$ans" --arg w "$words" \
    '{schema: 1, id: $id, at: $at, via: $via, action: ($a.action // null), answers: ($a.answers // []), note: ($a.note // null), words: $w, told: null}')"
  # What would stop the XO from being told stops the answer too, before it is recorded: an answer
  # kept with nobody told would show as sent and never arrive.
  if [[ "$via" == app ]]; then
    local kind bytes
    if kind="$(relay_secret_kind "$words")"; then die "ask answer refused: it looks like it holds $kind. Say where it is kept instead (nothing was sent)"; fi
    bytes="$(printf '%s' "$words" | wc -c | tr -d ' ')"
    (( bytes <= CR_TELL_MAX )) || die "ask answer: the answer is $bytes bytes as words for the XO; at most $CR_TELL_MAX"
  fi
  # The first answer wins: it is kept only if there is none yet (a noclobber file, or a store insert).
  if ! ask_answer_put "$id" "$rec"; then
    die "ask answer: $id was already answered ($(ask_answer_get "$id" | jq -r '"by \(.via) at \(.at)"' 2>/dev/null || echo "just now"))"
  fi
  # From the app, the answer is told after it is kept. A live task's folded card is also
  # steered to its worker. A finished task (in review, or already accepted or closed) is
  # not steered, and the answer does not take it out of review. A steer that cannot be
  # delivered is still told, and the answer stands either way.
  local steered=false
  if [[ "$via" == app ]]; then
    local re project linked steer_kind="" finished=""
    linked="$(jq -r '.for // empty' <<<"$card")"
    if [[ "$(jq -r .kind <<<"$card")" == event ]]; then
      re="$(jq -r .task <<<"$card")"
      steer_kind="$(jq -r .event_kind <<<"$card")"
    elif [[ "$linked" == ev-* && -n "$(jq -r '.task // empty' <<<"$card")" ]]; then
      # A folded typed card is the q- id. It belongs to the ask in .for, so the answer
      # reaches that worker and the tell names the task, the same as answering the ev- id.
      re="$(jq -r .task <<<"$card")"
      steer_kind="ask"
    else
      re="$(jq -r .id <<<"$card")"
    fi
    if [[ -n "$steer_kind" ]]; then
      finished="$(state_of "$re" 2>/dev/null || true)"
      case "$finished" in
        review|done|closed) steer_kind="" ;;
      esac
    fi
    project="$(jq -r '.project // empty' <<<"$card")"
    [[ -n "$project" ]] || { [[ "$re" == "$id" ]] || project="$(project_label "$re" 2>/dev/null || true)"; }
    local say="$words"
    if [[ -n "$steer_kind" ]]; then
      # (bounded: the app runs this verb under a time limit, and a steer can wait on a park or a
      # resume. One still going after CR_ASK_STEER_WAIT seconds carries on by itself; the XO is
      # told it is under way, so the XO is told in any case.)
      local sp i rc=0 wait_s="${CR_ASK_STEER_WAIT:-40}"
      # --answers names this card. The answer is already kept above, so the steer does not
      # write a second one, and it does not settle any other card.
      local -a steer_cmd=("$CR_BIN" steer "$re")
      [[ "$id" =~ ^q- ]] && steer_cmd+=(--answers "$id")
      # An answer whose ask is no longer the open one says so. A card still on the open
      # ask, including a cold review whose ask is current, is steered in the usual words.
      local prefix="" coff cur=""
      if [[ "$id" =~ ^q- && "$linked" == ev-* ]]; then
        if IFS=$'\t' read -r coff _ < <(ask_open_ask "$re"); then
          cur="ev-${re}-${coff}"
        fi
        [[ "$cur" == "$linked" ]] || prefix="this may be late; the task has moved on. "
      fi
      "${steer_cmd[@]}" "${prefix}The commander answered your $steer_kind from the app. $words" </dev/null >/dev/null 2>&1 &
      sp=$!
      for ((i = 0; i < wait_s * 4; i++)); do kill -0 "$sp" 2>/dev/null || break; sleep 0.25; done
      if kill -0 "$sp" 2>/dev/null; then
        steered='"pending"'
        say="Answered $re from the app; a steer of it to the worker is still being delivered, so check $re's events before relaying it. $words"
      else
        wait "$sp" || rc=$?
        if (( rc == 0 )); then
          steered=true
          say="Answered $re directly from the app: the worker has it already (steered), so there is nothing to relay. $words"
        fi
      fi
    fi
    told="$(tell_send --via app --re "$re" ${project:+--project "$project"} -- "$say")" ||
      warn "answered $id, but could not tell the XO; the answer is kept (chartroom ask show $id)"
    if [[ -n "$told" || "$steered" != false ]]; then
      rec="$(jq -c --arg t "$told" --argjson s "$steered" '.told = (if $t == "" then null else $t end) | .steered = $s' <<<"$rec")"
      ask_answer_set "$id" "$rec"
    fi
  fi
  # an answered card of an initiative is one of its decisions, numbered, linked to the card
  local init; init="$(jq -r '.initiative // empty' <<<"$card")"
  if [[ "$init" =~ $CR_INIT_ID_RE && -f "$(init_file "$init")" ]]; then
    initiative_decide "$init" --card "$id" -- "$words" >/dev/null || warn "answered $id, but could not record it as a decision of $init"
  fi
  stamp_changed
  echo "answered $id$(case "$steered" in true) echo " (steered to the worker)" ;; '"pending"') echo " (a steer to the worker is under way)" ;; esac)${told:+ (told the XO: $told)}"
}

ask_withdraw() {
  local id="${1:-}" via="xo" rec card task
  shift || true
  # Supersede passes --via done, steer, ask, or dispatch. A named `ask withdraw` stays xo.
  # Accept and close pass accept or close.
  if [[ "${1:-}" == "--via" ]]; then
    via="${2:-}"
    [[ "$via" =~ ^[a-z][a-z0-9-]*$ ]] || die "ask withdraw: --via needs a short word"
    shift 2 || true
  fi
  [[ "$id" =~ $CR_ASK_ID_RE ]] || die "ask withdraw: no card $id (a q-xxxx the XO posted)"
  card="$(ask_posted_card "$id")" || die "ask withdraw: no card $id (a q-xxxx the XO posted)"
  # A worker withdraws only a card on its own task, whatever --via it passes. The watch
  # is not a worker, so a supersede still withdraws. Inbox has no task.
  if ask_from_worker; then
    task="$(jq -r '.task // empty' <<<"$card")"
    if [[ -z "${CHARTROOM_TASK:-}" || -z "$task" || "$task" != "$CHARTROOM_TASK" ]] || jq -e '.inbox == true' >/dev/null <<<"$card"; then
      die "ask: a worker may withdraw a card only on its own task"
    fi
  fi
  rec="$(jq -n -c --arg id "$id" --arg at "$(now)" --arg via "$via" --arg r "$*" '{schema: 1, id: $id, at: $at, via: $via, withdrawn: true, note: (if $r == "" then null else $r end), answers: []}')"
  if ! ask_answer_put "$id" "$rec"; then
    if [[ -n "$(ask_answer_get "$id" 2>/dev/null || true)" ]]; then
      die "ask withdraw: $id was already answered"
    fi
    die "ask withdraw: could not write $id"
  fi
  stamp_changed
  echo "withdrew $id"
}

# The commander's decisions on tasks: every answered card that belongs to one, newest first. Two
# sources, wherever the answer came from (the app, the terminal, or the XO recording it with
# `ask answer`):
#   - a card the XO posted (`chartroom ask`, a choice or a grilling round) whose task is one of these;
#   - a task's own ask (a worker's decision or plan, ev-<task>-<offset>) answered in the app.
# A withdrawn card decided nothing. Each question in its own words, with the answer and the note:
#   [{card, kind: choice|round|decision|approval, task, title, asked_at, at, via, note,
#     questions: [{text, choice, note}]}]
decisions_json() { # <task id>...
  [[ $# -gt 0 ]] || { echo '[]'; return; }
  local tasks answers cards evs
  tasks="$(jq -n -c '$ARGS.positional' --args "$@")"
  answers="$(answers_json)"
  cards="$(asks_json --all | jq -c --argjson t "$tasks" '[.[] | select(.task != null and (.task as $x | $t | index($x)) and .answer != null and (.answer.withdrawn | not))]')"
  # a task's own asks with an answer: each one's question, from its event line
  evs="$(jq -r --argjson t "$tasks" 'keys[] | select(test("^ev-.+-[0-9]+$")) | select(capture("^ev-(?<t>.+)-[0-9]+$").t as $x | $t | index($x))' <<<"$answers" \
    | while IFS= read -r k; do [[ -z "$k" ]] || ask_card_json "$k" 2>/dev/null || true; done | jq -s -c .)"
  jq -n -c --argjson cards "$cards" --argjson evs "${evs:-[]}" --argjson ans "$answers" '
    def headline: if length > 140 then (.[0:140] | sub("[\\s,;:(]+[^\\s]*$"; "")) + "…" else . end;
    ([$cards[] | . as $c | $c.answer as $a
      | {card: $c.id, kind: (if ($c.questions | length) > 1 then "round" else "choice" end), task: $c.task, initiative: ($c.initiative // null),
         title: $c.title, asked_at: $c.asked_at, at: $a.at, via: $a.via, note: ($a.note // null),
         questions: (if (($a.answers // []) | length) > 0 then
           [$a.answers[]? as $x | ($c.questions[] | select(.id == $x.q)) as $q
             | {text: $q.text, choice: ($x.choice // null), note: ($x.note // null)}]
           elif (($a.words // "") | length) > 0 then
           [{text: (($c.questions[0].text // $c.title) // ""), choice: $a.words, note: ($a.note // null)}]
           else [] end)}]
     + [$evs[] | . as $c | $ans[$c.id] as $a | select($a != null and ($a.withdrawn | not))
      | ($c.text | sub("\\s+--detail\\s.*$"; "") | sub("\\s*\\bDetails?:.*$"; "")) as $ask
      | {card: $c.id, kind: (if $a.action then "approval" else "decision" end), task: $c.task, initiative: null,
         title: ($ask | headline), asked_at: $c.at, at: $a.at, via: $a.via, note: ($a.note // null),
         questions: (if $a.action == "approve" then [{text: $ask, choice: "Approved", note: ($a.note // null)}]
                     elif $a.action == "changes" then [{text: $ask, choice: "Changes requested", note: ($a.note // null)}]
                     else [$a.answers[]? | {text: ((.question // null) // $ask), choice: (.choice // null), note: (.note // null)}] end)}])
    | sort_by(.at // "") | reverse'
}

# Every posted card with its answer (null while open), newest first: [{card..., answer}].
asks_json() { # [--all]
  ask_import_spools
  local d; d="$(ask_dir)"
  local all=false; [[ "${1:-}" == --all ]] && all=true
  shopt -s nullglob
  local files=("$d"/q-*.json)
  shopt -u nullglob
  store_uid_of
  # No card files and this home is not in the store: the jq below would only print [].
  if [[ ${#files[@]} -eq 0 && -z "$STORE_UID" ]]; then echo '[]'; return 0; fi
  local st
  if [[ -z "$STORE_UID" ]]; then st='[]'
  else st="$({ store_doc_list card; store_doc_list answer; } | jq -s -c .)" || exit 1
  fi
  { [[ ${#files[@]} -eq 0 ]] || cat "${files[@]}"; } | jq -s -c --argjson all "$all" --argjson st "$st" '
    (. + $st) as $docs
    | ($docs | map(select(.answers != null or .withdrawn == true)) | map({key: .id, value: .}) | from_entries) as $ans
    | [$docs[] | select(.questions != null) | . + {answer: $ans[.id]}] | map(select($all or .answer == null))
    | sort_by(.asked_at) | reverse' 
}

ask_list() {
  local json=0 all="" a rows
  for a in "$@"; do
    case "$a" in --json) json=1 ;; --all) all=--all ;; *) die "ask list: unknown arg $a (usage: chartroom ask list [--all] [--json])" ;; esac
  done
  rows="$(asks_json ${all:+"$all"})"
  if [[ $json -eq 1 ]]; then jq . <<<"$rows"; return; fi
  jq -r 'if length == 0 then "cards: nothing open"
    else .[] | "- [\(.id)] \(.asked_at[0:16] | sub("T"; " "))Z — "
      + (if .project then "[\(.project)] " else "" end) + .title
      + " (\(.questions | length) question" + (if (.questions | length) == 1 then "" else "s" end) + ")"
      + (if .answer == null then "" elif .answer.withdrawn then "  (withdrawn)" else "  (answered via \(.answer.via))" end) end' <<<"$rows"
}

ask_show() {
  local id="" json=0 a
  for a in "$@"; do case "$a" in --json) json=1 ;; *) id="$a" ;; esac; done
  [[ -n "$id" ]] || die "usage: chartroom ask show <id> [--json]"
  local card ans="null" f; card="$(ask_card_json "$id")" || die "ask show: no card $id"
  f="$(ask_answer_get "$id")"; [[ -z "$f" ]] || ans="$f"
  if [[ $json -eq 1 ]]; then jq --argjson a "$ans" '. + {answer: $a}' <<<"$card"; return; fi
  jq -r --argjson a "$ans" '
    if .kind == "event" then "\(.id): \(.task)'"'"'s \(.event_kind)\n  \(.text)"
    elif .kind == "inbox" then "\(.id): \(.text)"
    else "\(.id): \(.title)" + (if .type then " [\(.type)]" else "" end) + (if .context then "\n  " + .context else "" end)
      + ([.questions[] | "\n\(.id). \(.text)" + (if .type then " [\(.type)]" else "" end) + ([.options | to_entries[] | "\n   (\(.key + 1)) \(.value.label)" + (if .value.rec then "  RECOMMENDED" else "" end) + (if .value.note then "  (note)" else "" end)] | join(""))] | join("")) end
    + (if $a == null then "\nopen" else "\nanswered via \($a.via) at \($a.at)" + (if $a.words then ":\n" + $a.words else "" end) end)' <<<"$card"
}

# Open typed cards on a task (answer still null), newest stored fields included.
ask_open_typed() { # <task>
  asks_json --all | jq -c --arg t "$1" '[.[] | select(.task == $t and (.type != null or any(.questions[]?; .type != null)) and .answer == null)]'
}

# Rewrite a posted card in place. Never logs an event. 0 when the rewrite is kept,
# 1 when it is not. Callers check with ||, which turns set -e off, so a failed write
# has to return on its own. The store put exits on failure; this one returns, so a
# caller can say the card was not kept.
ask_card_write() { # <id> <json>
  local id="$1" card="$2" rc=0 err
  if [[ "$(ask_place "$id")" == db ]]; then
    store_home_ensure || return 1
    err="$(store_py doc-put "${STORE_HOME_ARGS[@]}" --kind card --id "$id" --json "$card" --mode upsert 2>&1 >/dev/null)" || rc=$?
    if (( rc != 0 )); then
      [[ -z "$err" ]] || printf '%s\n' "$err" >&2
      return 1
    fi
    store_stamp || true
  else
    ask_file_keep "$(ask_dir)" "$id" "$card" || return 1
  fi
  stamp_changed
}

# The newest decision, blocked, failed or done that is still open: after the last steer and the
# last "note: dispatched ...", and with no progress or waiting reported after it. Prints
# "<offset>\t<line>", or nothing when the task has moved on.
ask_open_ask() { # <task>
  local f
  events_path "$1" || return 0
  f="$EVENTS_PATH"
  [[ -f "$f" ]] || return 0
  LC_ALL=C awk '
    BEGIN { boundary = -1; aoff = -1; moved = 0 }
    {
      if ($2 == "steered:" || ($2 == "note:" && $3 == "dispatched")) { boundary = pos; moved = 0 }
      if ($2 ~ /^(decision|blocked|failed|done):$/) { aoff = pos; aline = $0; moved = 0 }
      if (aoff > boundary && ($2 == "progress:" || $2 == "waiting:")) moved = 1
      pos += length($0) + 1
    }
    END { if (aoff > boundary && moved == 0) print aoff "\t" aline }
  ' "$f"
}

# Byte offset where the next event line would start, counted the same way as ask offsets
# (one plus the length of each line). An empty or missing file is 0.
ask_log_end() { # <file>
  [[ -f "$1" ]] || { echo 0; return 0; }
  LC_ALL=C awk '{ pos += length($0) + 1 } END { print pos + 0 }' "$1"
}

# Byte offset of the ask line before this event, or empty when this is the first.
# 0 is a real offset: the first line. A line chartroom wrote did not take a card, so
# it is not the previous ask: the next line can still bind a card posted before it.
ask_prev_ask_off() { # <task> <ev-id>
  local f off="${2##*-}" prev kind text
  events_path "$1" || return 0
  f="$EVENTS_PATH"
  [[ -f "$f" && "$off" =~ ^[0-9]+$ ]] || return 0
  prev="$(LC_ALL=C awk -v target="$off" '
    {
      if ($2 ~ /^(decision|blocked|failed|done):$/ && pos + 0 < target + 0) { prev = pos; seen = 1 }
      pos += length($0) + 1
    }
    END { if (seen) print prev + 0 }
  ' "$f")"
  [[ -n "$prev" ]] || return 0
  kind="$(ask_hook_log_kind "$1" "$prev" 2>/dev/null || true)"
  text="$(ask_hook_log_text "$1" "$prev" "$kind" 2>/dev/null || true)"
  if [[ -n "$text" ]] && ask_line_is_chartroom "$text"; then
    ask_prev_ask_off "$1" "ev-${1}-${prev}"
    return
  fi
  printf '%s\n' "$prev"
}

# The row's current ask: the newest decision, blocked, failed or done after the last steer
# and the last "note: dispatched". A progress or waiting line does not move past it. Once a
# steer or a dispatch has moved past it, this prints nothing. Prints "<offset>\t<line>".
ask_row_ask() { # <task>
  local f
  events_path "$1" || return 0
  f="$EVENTS_PATH"
  [[ -f "$f" ]] || return 0
  LC_ALL=C awk '
    BEGIN { boundary = -1; aoff = -1 }
    {
      if ($2 == "steered:" || ($2 == "note:" && $3 == "dispatched")) boundary = pos
      if ($2 ~ /^(decision|blocked|failed|done):$/) { aoff = pos; aline = $0 }
      pos += length($0) + 1
    }
    END { if (aoff > boundary) print aoff "\t" aline }
  ' "$f"
}

# A typed card posted while an ask is already open belongs to that ask, whoever posted it.
# A worker's card uses ask_open_ask. A card posted from outside the worker uses the row's
# current ask, so a later progress line does not leave it unlinked. An untyped card, or a
# card posted while no ask is open, stays unlinked. Never from input.
ask_stamp_for() { # <json>
  local card="$1" task off by
  task="$(jq -r '.task // empty' <<<"$card")"
  if [[ -z "$task" ]] || ! ask_is_typed "$card"; then
    printf '%s\n' "$card"
    return 0
  fi
  events_path_fresh "$task" || { printf '%s\n' "$card"; return 0; }
  by="$(jq -r '.asked_by // empty' <<<"$card")"
  if [[ "$by" == worker ]]; then
    IFS=$'\t' read -r off _ < <(ask_open_ask "$task") || true
  else
    IFS=$'\t' read -r off _ < <(ask_row_ask "$task") || true
  fi
  if [[ -n "${off:-}" ]]; then
    jq -c --arg f "ev-${task}-${off}" '. + {for: $f}' <<<"$card"
  else
    printf '%s\n' "$card"
  fi
}

# The ask was just logged. An open worker card with no link belongs to this event when
# it was posted after the previous ask and before this line was appended. Place is the
# events-log offset recorded on the card, not the clock. A progress or waiting line
# between the card and this ask does not drop it. log_off equal to this offset means
# the log ended where this line starts. A card posted after this line, a card with no
# log_off (an older record, or one ingested from a device), and a card posted from
# outside the worker are not bound here. A worker card that already has a link stays
# on that ask.
ask_bind_open() { # <task> <ev-id>
  local task="$1" evid="$2" cards card id linked loff prev thisoff by
  prev="$(ask_prev_ask_off "$task" "$evid" || true)"
  thisoff="${evid##*-}"
  [[ "$thisoff" =~ ^[0-9]+$ ]] || return 0
  cards="$(ask_open_typed "$task")" || return 1
  while IFS= read -r card; do
    [[ -n "$card" ]] || continue
    id="$(jq -r .id <<<"$card")"
    by="$(jq -r '.asked_by // empty' <<<"$card")"
    [[ "$by" == worker ]] || continue
    linked="$(jq -r '.for // empty' <<<"$card")"
    [[ -z "$linked" ]] || continue
    loff="$(jq -r '.log_off // empty' <<<"$card")"
    [[ "$loff" =~ ^[0-9]+$ ]] || continue
    # Posted after this line: a later ask can take it. Do not use the clock.
    (( loff <= thisoff )) || continue
    # Posted at or before the previous ask: that ask already had its chance.
    if [[ -n "$prev" ]]; then
      (( loff > prev )) || continue
    fi
    card="$(jq -c --arg evid "$evid" 'del(.answer) + {for: $evid}' <<<"$card")"
    ask_card_write "$id" "$card" || return 1
  done < <(jq -c '.[]' <<<"$cards")
}

# Accept and close withdraw every open typed card still on the task, and the record
# names that command. Call accept's only after ask_settle_done_reads, so a read linked
# to the done is already answered and is not withdrawn. A note, a steer, a dispatch by
# itself, a nudge, a comment and a progress line do not withdraw every card. Only an
# answer settles a card, and it settles only that card.
ask_release_open() { # <task> <reason> --via <word>
  local task="$1" reason="$2" via="" cards id
  shift 2 || return 1
  [[ "${1:-}" == "--via" && "${2:-}" =~ ^[a-z][a-z0-9-]*$ ]] || return 1
  via="$2"
  cards="$(ask_open_typed "$task")" || return 1
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    ask_withdraw "$id" --via "$via" "$reason" >/dev/null || return 1
  done < <(jq -r '.[].id' <<<"$cards")
}

# Cards the accept guard should see. Done-linked reads are hidden only when they are
# the only open cards on the task, so the guard does not refuse the accept that is
# about to record Got it. Any other open card stays in the list, and so do the reads,
# so the refusal names the card it already named.
accept_guard_cards() { # <task> [cards_json]
  local task="$1" cards="${2:-}" f off evid sid
  [[ -n "$cards" ]] || cards="$(asks_json)"
  events_path "$task" || { printf '%s\n' "$cards"; return 0; }
  f="$EVENTS_PATH"
  [[ -f "$f" ]] || { printf '%s\n' "$cards"; return 0; }
  off="$(LC_ALL=C awk '
    { if ($2 == "done:") at = pos; pos += length($0) + 1 }
    END { if (at != "") print at }
  ' "$f")"
  [[ "$off" =~ ^[0-9]+$ ]] || { printf '%s\n' "$cards"; return 0; }
  evid="ev-${task}-${off}"
  sid="$(jq -r --arg id "$task" '.[$id] // $id' <<<"$(short_ids_json)")"
  jq -c --arg id "$task" --arg sid "$sid" --arg evid "$evid" '
    def mine: (.task // "") == $id or ($sid != "" and (.task // "") == $sid);
    ([.[] | select(mine)]) as $own
    | if ($own | length) > 0 and ($own | all(.type == "read" and ((.for // "") == $evid)))
      then map(select((mine and .type == "read" and ((.for // "") == $evid)) | not))
      else . end' <<<"$cards"
}

# Accept records Got it on every open read linked to the latest done, and only when no
# other open card would still block. The record is an answer via accept, not a
# withdraw, and it does not steer. A do, choose, approve, open, or a read linked
# somewhere else leaves those reads open so Accept can refuse. Call this only after
# every accept guard has passed.
ask_settle_done_reads() { # <task>
  local task="$1" f off evid cards blocking card id ans words rec settled=0
  events_path "$task" || return 0
  f="$EVENTS_PATH"
  [[ -f "$f" ]] || return 0
  off="$(LC_ALL=C awk '
    { if ($2 == "done:") at = pos; pos += length($0) + 1 }
    END { if (at != "") print at }
  ' "$f")"
  [[ "$off" =~ ^[0-9]+$ ]] || return 0
  evid="ev-${task}-${off}"
  cards="$(ask_open_typed "$task")" || return 1
  blocking="$(jq -r --arg evid "$evid" \
    '[.[] | select((.type != "read") or ((.for // "") != $evid))] | length' <<<"$cards")"
  [[ "${blocking:-1}" == 0 ]] || return 0
  while IFS= read -r card; do
    [[ -n "$card" ]] || continue
    id="$(jq -r .id <<<"$card")"
    ans="$(jq -n -c --argjson c "$card" \
      '{answers: [($c.questions // [])[] | {q: .id, choice: "Got it", note: null}]}')" || return 1
    words="$(ask_words "$card" "$ans")" || return 1
    rec="$(jq -n -c --arg id "$id" --arg at "$(now)" --arg w "$words" --argjson a "$ans" \
      '{schema: 1, id: $id, at: $at, via: "accept", answers: $a.answers, note: null, words: $w, told: null}')" || return 1
    ask_answer_put "$id" "$rec" || return 1
    settled=1
  done < <(jq -c --arg evid "$evid" '.[] | select(.type == "read" and ((.for // "") == $evid))' <<<"$cards")
  [[ "$settled" -eq 0 ]] || stamp_changed
}

# The accept refusal, in the accept path only. A cold-review reason stays as the guard
# wrote it. A reason that names a posted card says the card, its type, and the question.
# Anything else stays as the guard wrote it.
accept_open_words() { # <reason>
  local reason="$1" qid card ty text
  [[ "$reason" == "cold review "* ]] && { printf '%s\n' "$reason"; return 0; }
  if [[ "$reason" =~ \((q-[0-9a-f]+)\) ]]; then
    qid="${BASH_REMATCH[1]}"
    card="$(ask_posted_card "$qid" 2>/dev/null || true)"
    if [[ -n "$card" ]]; then
      ty="$(jq -r '.type // "open"' <<<"$card")"
      text="$(jq -r '.questions[0].text // .title // empty' <<<"$card")"
      if [[ -n "$text" ]]; then
        printf '%s (%s) still needs an answer: %s\n' "$qid" "$ty" "$text"
        return 0
      fi
    fi
  fi
  printf '%s\n' "$reason"
}

# An event card is answerable only while that offset is still the open question and the task
# is still on it (decision, blocked, failed, or awaiting-input). A posted q- card is not
# refused here.
ask_refuse_moved() { # <task> <offset>
  local task="$1" off="$2" last st
  IFS=$'\t' read -r last _ < <(app_last_ask "$task") || true
  st="$(status_rows --id "$task" | jq -r '.state // empty')"
  [[ "$last" == "$off" && "$st" =~ ^(decision|blocked|failed|awaiting-input)$ ]] ||
    die "ask answer: $task has moved on since that question (it is ${st:-unknown} now$([[ "$last" != "$off" ]] && echo ", with a newer ask")); nothing was sent"
}

# steer --answers names one posted card of this task. A bad id dies before the steer is sent.
ask_steer_answer_ready() { # <task> <q-id>
  local task="$1" qid="$2" card t
  [[ "$qid" =~ $CR_ASK_ID_RE ]] || die "steer: --answers needs a posted card (q-xxxx)"
  card="$(ask_posted_card "$qid")" || die "steer: no card $qid"
  [[ -n "$card" ]] || die "steer: no card $qid"
  t="$(jq -r '.task // empty' <<<"$card")"
  [[ "$t" == "$task" ]] || die "steer: $qid is not a card of $task"
}

# The steer landed. Record that one card answered via the sender, unless it already has an
# answer (the app records the commander's answer before it steers). The first answer wins.
ask_record_steer_answer() { # <q-id> <via> <words>
  local id="$1" via="$2" words="$3" rec
  [[ "$via" =~ ^(xo|commander|second-mate)$ ]] || return 1
  [[ -n "$(ask_answer_get "$id")" ]] && return 0
  rec="$(jq -n -c --arg id "$id" --arg at "$(now)" --arg via "$via" --arg w "$words" \
    '{schema: 1, id: $id, at: $at, via: $via, answers: [], note: null, words: $w}')"
  ask_answer_put "$id" "$rec" || return 0
  stamp_changed
}

# A steer withdraws a worker's typed card linked to a strictly earlier ask. It does not
# withdraw a sibling that shares the answered card's ask. The record names this steer and
# when. It is not an answer. ASK_STEER_KEEP names the card `steer --answers` will record
# after this, so that card and every sibling on its ask stay open. A plain steer, with no
# card kept, withdraws worker cards linked to an ask earlier than the steer. A card with
# no link, and a card posted from outside the worker, stay open. A dispatch does not come
# through here.
ask_supersede_on_steer() { # <task>
  local task="$1" cards card id by linked foroff soff f evid keepfor="" keepoff="" keepcard=""
  events_path "$task" || return 0
  f="$EVENTS_PATH"
  [[ -f "$f" ]] || return 0
  soff="$(LC_ALL=C awk '
    { if ($2 == "steered:") at = pos; pos += length($0) + 1 }
    END { if (at != "") print at }
  ' "$f")"
  [[ "$soff" =~ ^[0-9]+$ ]] || return 0
  evid="ev-${task}-${soff}"
  cards="$(ask_open_typed "$task")" || return 1
  # The app records the answer before it steers, so the kept card is no longer open.
  if [[ -n "${ASK_STEER_KEEP:-}" ]]; then
    keepcard="$(ask_posted_card "$ASK_STEER_KEEP" || true)"
    if [[ -n "$keepcard" ]]; then
      keepfor="$(jq -r '.for // empty' <<<"$keepcard")"
    fi
    if [[ "$keepfor" == ev-${task}-* ]]; then
      keepoff="${keepfor##*-}"
      [[ "$keepoff" =~ ^[0-9]+$ ]] || keepoff=""
    fi
  fi
  while IFS= read -r card; do
    [[ -n "$card" ]] || continue
    id="$(jq -r .id <<<"$card")"
    [[ -n "${ASK_STEER_KEEP:-}" && "$id" == "$ASK_STEER_KEEP" ]] && continue
    by="$(jq -r '.asked_by // empty' <<<"$card")"
    [[ "$by" == worker ]] || continue
    linked="$(jq -r '.for // empty' <<<"$card")"
    [[ "$linked" == ev-${task}-* ]] || continue
    foroff="${linked##*-}"
    [[ "$foroff" =~ ^[0-9]+$ ]] || continue
    if [[ -n "$keepoff" ]]; then
      [[ "$linked" == "$keepfor" ]] && continue
      (( foroff < keepoff )) || continue
    else
      (( foroff < soff )) || continue
    fi
    ask_withdraw "$id" --via steer "superseded by the steer $evid" >/dev/null || return 1
  done < <(jq -c '.[]' <<<"$cards")
}

# A done re-links a worker card posted after the ask it is on (its log_off is past that
# ask's offset) onto this done. It does not withdraw that card, and it does not warn.
# A worker card linked to an earlier ask that was posted at or before that ask, or that
# has no log_off, is withdrawn. So is a worker card with no link. The worker is warned,
# and the record is via done. It is not an answer. Bind runs first, so an unlinked card
# that this done takes stays. A card posted from outside the worker stays. A progress
# line does not come through here. The review row does not fold a card linked to the done.
ask_supersede_on_done() { # <task> <ev-id>
  local task="$1" evid="$2" cards card id by linked foroff thisoff loff
  [[ "$evid" == ev-${task}-* ]] || return 0
  thisoff="${evid##*-}"
  [[ "$thisoff" =~ ^[0-9]+$ ]] || return 0
  cards="$(ask_open_typed "$task")" || return 1
  while IFS= read -r card; do
    [[ -n "$card" ]] || continue
    id="$(jq -r .id <<<"$card")"
    by="$(jq -r '.asked_by // empty' <<<"$card")"
    [[ "$by" == worker ]] || continue
    linked="$(jq -r '.for // empty' <<<"$card")"
    [[ "$linked" == "$evid" ]] && continue
    if [[ "$linked" == ev-${task}-* ]]; then
      foroff="${linked##*-}"
      if [[ "$foroff" =~ ^[0-9]+$ ]] && (( foroff < thisoff )); then
        loff="$(jq -r '.log_off // empty' <<<"$card")"
        if [[ "$loff" =~ ^[0-9]+$ ]] && (( loff > foroff )); then
          card="$(jq -c --arg evid "$evid" '.for = $evid' <<<"$card")"
          ask_card_write "$id" "$card" || return 1
          continue
        fi
      fi
    fi
    warn "$id was superseded by the done $evid"
    ask_withdraw "$id" --via "done" "superseded by the done $evid" >/dev/null || return 1
  done < <(jq -c '.[]' <<<"$cards")
}

# A newer ask re-links a worker card posted after the ask it is on (its log_off is past
# that ask's offset) onto this ask. It does not withdraw that card, and it does not warn.
# A worker card linked to an earlier ask that was posted at or before that ask, or that
# has no log_off, is withdrawn when mode is full: this task's own worker wrote the line,
# or its device forwarded it. mode relink moves the later card and leaves the earlier one
# open. The worker is warned, and the record is via ask. It is not an answer. Bind runs
# first, so a card this ask takes stays. A card with no link stays unlinked. A card posted
# from outside the worker stays. A progress line does not come through here. A line
# chartroom writes itself does not come through here. Done uses ask_supersede_on_done.
ask_supersede_on_ask() { # <task> <ev-id> [full|relink]
  local task="$1" evid="$2" mode="${3:-full}" cards card id by linked foroff thisoff loff
  [[ "$evid" == ev-${task}-* ]] || return 0
  thisoff="${evid##*-}"
  [[ "$thisoff" =~ ^[0-9]+$ ]] || return 0
  cards="$(ask_open_typed "$task")" || return 1
  while IFS= read -r card; do
    [[ -n "$card" ]] || continue
    id="$(jq -r .id <<<"$card")"
    by="$(jq -r '.asked_by // empty' <<<"$card")"
    [[ "$by" == worker ]] || continue
    linked="$(jq -r '.for // empty' <<<"$card")"
    [[ "$linked" == ev-${task}-* ]] || continue
    foroff="${linked##*-}"
    [[ "$foroff" =~ ^[0-9]+$ ]] || continue
    (( foroff < thisoff )) || continue
    loff="$(jq -r '.log_off // empty' <<<"$card")"
    if [[ "$loff" =~ ^[0-9]+$ ]] && (( loff > foroff )); then
      card="$(jq -c --arg evid "$evid" '.for = $evid' <<<"$card")"
      ask_card_write "$id" "$card" || return 1
      continue
    fi
    # A line this task's worker did not write does not withdraw the card.
    [[ "$mode" == full ]] || continue
    warn "$id was superseded by the ask $evid"
    ask_withdraw "$id" --via "ask" "superseded by the ask $evid" >/dev/null || return 1
  done < <(jq -c '.[]' <<<"$cards")
}

# A new worker typed ask, posted after a dispatch, retires the worker's older open cards
# whose ask that dispatch moved past. The record names the new card. It is not an answer.
# A card on an ask the dispatch has not moved past stays, including two cards posted on
# the ask that is still open. A card with no link, and a card posted from outside the
# worker, stay open. The dispatch line itself does not come through here.
ask_supersede_after_dispatch() { # <task> <new-id>
  local task="$1" newid="$2" cards card id by linked foroff doff f
  events_path "$task" || return 0
  f="$EVENTS_PATH"
  [[ -f "$f" ]] || return 0
  doff="$(LC_ALL=C awk '
    { if ($2 == "note:" && $3 == "dispatched") at = pos; pos += length($0) + 1 }
    END { if (at != "") print at }
  ' "$f")"
  [[ "$doff" =~ ^[0-9]+$ ]] || return 0
  cards="$(ask_open_typed "$task")" || return 1
  while IFS= read -r card; do
    [[ -n "$card" ]] || continue
    id="$(jq -r .id <<<"$card")"
    [[ "$id" == "$newid" ]] && continue
    by="$(jq -r '.asked_by // empty' <<<"$card")"
    [[ "$by" == worker ]] || continue
    linked="$(jq -r '.for // empty' <<<"$card")"
    [[ "$linked" == ev-${task}-* ]] || continue
    foroff="${linked##*-}"
    [[ "$foroff" =~ ^[0-9]+$ ]] || continue
    (( foroff < doff )) || continue
    ask_withdraw "$id" --via dispatch "superseded by the ask $newid" >/dev/null || return 1
  done < <(jq -c '.[]' <<<"$cards")
}

# 0 when this line is one chartroom writes itself. Those never supersede a worker's card,
# including when the permit check runs inside the worker. The words are the line as logged.
ask_line_is_chartroom() { # <text>
  local t="${1:-}"
  [[ "$t" == "[breaking] second-mate failed to deliver "* ]] && return 0
  [[ "$t" == "[breaking] a worker tried to "* ]] && return 0
  [[ "$t" == "the dispatch on "*" did not start a worker: "* ]] && return 0
  [[ "$t" == "not started: "*" (dispatch it again)" ]] && return 0
  [[ "$t" == *"did not take it: "* && "$t" == *"(dispatch it again)" ]] && return 0
  return 1
}

# 0 when the function that logged this line is chartroom's own writer: the permit check,
# the second mate, or a device dispatch. log_event calls this before the hook subshell,
# so the caller's file is still on the stack.
ask_event_from_chartroom() {
  local src
  for src in "${BASH_SOURCE[@]}"; do
    case "$src" in
      */lib/permit.sh|*/lib/second-mate.sh|*/lib/backends/node.sh) return 0 ;;
    esac
  done
  return 1
}

# Called from log_event after the line is kept, and from a forwarded line (log_event_line).
# An ask (including done) binds an open card that was posted for it, by log position.
# A newer ask the task's own worker wrote, or that its device forwarded, re-links a
# worker card posted after the earlier ask, and withdraws one posted at or before it.
# Any other decision, blocked or failed line may re-link and does not withdraw. A line
# chartroom writes itself does not bind an open card and does not withdraw. Done still
# binds. A done re-links the same way onto that done, and
# withdraws the rest (posted at or before the ask, no recorded place, or no link) with a
# warning, recorded via done. A note does not settle a card: accept and close do, and the
# record names that command. A steer withdraws a worker's typed card linked to a strictly
# earlier ask, not a sibling on the answered card's ask, and that withdraw is not an
# answer. A dispatch by itself, a nudge, a comment and a progress line do not settle
# one. The hook writes no event.
ask_on_event() { # <task> <kind> <text>
  local id="$1" kind="$2" text="$3" off="" line="" mode=relink
  case "$kind" in
    decision|blocked|failed|done)
      events_path_fresh "$id" || return 0
      IFS=$'\t' read -r off line < <(app_last_ask "$id") || return 0
      [[ -n "$off" ]] || return 0
      # A line chartroom writes does not link a card. Done still does, then retires the rest.
      if [[ "$kind" != "done" ]] && { ask_line_is_chartroom "$text" || [[ "${ASK_EVENT_FROM:-}" == chartroom ]]; }; then
        return 0
      fi
      ask_bind_open "$id" "ev-${id}-${off}" || return 1
      if [[ "$kind" == "done" ]]; then
        ask_supersede_on_done "$id" "ev-${id}-${off}"
      else
        if [[ "${ASK_EVENT_FROM:-}" == device ]] || { ask_from_worker && [[ "${CHARTROOM_TASK:-}" == "$id" ]]; }; then
          mode=full
        fi
        ask_supersede_on_ask "$id" "ev-${id}-${off}" "$mode"
      fi
      ;;
    note) ;;
    steered) ask_supersede_on_steer "$id" ;;
  esac
}

# Byte offset of a forwarded event line in the task's log, or empty. A store home restamps
# the time, so a line that matches after the timestamp counts too. The last match wins.
ask_line_off() { # <task> <line>
  local f line="$2"
  events_path "$1" || return 0
  f="$EVENTS_PATH"
  [[ -f "$f" && -n "$line" ]] || return 0
  LC_ALL=C awk -v exact="$line" -v suffix="${line:20}" '
    {
      if ($0 == exact || (length(suffix) > 0 && substr($0, 21) == suffix)) at = pos
      pos += length($0) + 1
    }
    END { if (at != "") print at }
  ' "$f"
}

cmd_ask() {
  ask_adopt_joined_task
  case "${1:-}" in
    "") die "$(ask_usage)" ;;
    -h|--help) ask_usage ;;
    answer) shift; ask_answer "$@" ;;
    withdraw) shift; ask_withdraw "$@" ;;
    list) shift; ask_list "$@" ;;
    show) shift; ask_show "$@" ;;
    *) if ask_typed_form "$@"; then ask_typed "$@"; else ask_post "$@"; fi ;;
  esac
}
