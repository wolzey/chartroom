# shellcheck shell=bash
# todo.sh - `chartroom todo`: the commander's own list of next steps, made from the records the
# crew already keeps, so nothing is typed in twice: open inbox items under "Waiting on the
# commander" (the XO's questions, and the commander's own items from `todo add`), open artifacts
# to send or run, tasks waiting on the commander's word (a decision, a blocker, finished work
# to land), and a permission card the router has put on the desk.
#
# lib/todo.jq computes the list from the board, and board_json carries it as .todo, so the
# terminal, the crew views (one `board --json` poll) and the app's Needs me read the same items.
# Ticking an item off changes the record it came from: `todo done` removes an inbox line or marks
# an artifact done. A task's decision is never ticked here; it clears when the XO relays the
# answer.

# The board on stdin, plus .todo. <artifacts> is artifacts_json --open. Drops, snoozes
# and answers are the objects board_json just read (one read for the lane and the list).
# Keeps, and when each task's open ask was written, are read here.
todo_attach() { # <artifacts json> <drops json> <snoozes json> <answers json>
  local b answers="${4:-}"
  b="$(cat)"
  [[ "$answers" == '{'* ]] || answers='{}'
  jq -L "$CR_ROOT/lib" --argjson artifacts "$1" --argjson kept "$(keeps_json)" --argjson drops "$2" \
    --argjson snoozes "$3" --argjson answers "$answers" \
    --argjson asked "$(todo_asked_json "$b")" -f "$CR_ROOT/lib/todo.jq" <<<"$b"
}

# {task id: the time of its open ask's line}, for each task of the board waiting on a decision, a
# blocker or a failure: the line lib/app.sh app_last_ask finds, as the app's snapshot dates the
# same item (a later progress line moves the task's last event, never its ask, until a
# later awaiting-input line takes the row).
todo_asked_json() { # <board json>
  local id off line out='{}'
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    IFS=$'\t' read -r off line < <(app_last_ask "$id") || continue
    out="$(jq -c --arg id "$id" --arg at "${line:0:20}" '.[$id] = $at' <<<"$out")"
  done < <(jq -r '(.lanes.needs_you[]?, .dropped_tasks[]?) | select(.type == "task" and (.state | IN("decision", "blocked", "failed", "awaiting-input"))) | .id' <<<"$1")
  printf '%s\n' "$out"
}

# Remove an open "Waiting" line by its tag; prints its text. When it was the last one, the
# section reads "- (none)" again, as the template has it.
inbox_remove() { # <i-xxxx>
  local tag="$1" out
  out="$(mktemp)"
  inbox_rewrite '
    { line[NR] = $0 }
    END {
      for (i = 1; i <= NR; i++) {
        if (line[i] ~ /^## /) { w = (line[i] ~ /^## Waiting/); n = 0; sec = i; continue }
        if (!w || line[i] !~ /^- / || line[i] ~ /^- \(none\)/) continue
        if (!hit && index(line[i], "- [" tag "] ") == 1) { hit = i; hitsec = sec; continue }
        left[sec]++
      }
      if (hit) print substr(line[hit], length("- [" tag "] ") + 1) > out
      for (i = 1; i <= NR; i++) {
        if (i == hit) { if (!left[hitsec]) print "- (none)"; continue }
        print line[i]
      }
    }' -v tag="$tag" -v out="$out"
  if [[ -s "$out" ]]; then cat "$out"; rm -f "$out"; else rm -f "$out"; die "no open inbox item $tag"; fi
}

# `todo done <ref>`: an artifact (<owner>/<slug>) is marked done, an inbox item's line removed. A
# task is never ticked: its decision clears when the XO relays the answer, finished work when the
# commander accepts or closes it. A permission card clears when it is answered.
todo_done() { # <ref>
  [[ $# -eq 1 ]] || die "usage: chartroom todo done <ref> (the ref chartroom todo prints: i-7f3a, 21ba/reply-to-review)"
  if [[ "$1" == */* ]]; then artifact_done "$1"; return; fi
  local pk=0
  permit_answer_not_close "$1" || pk=$?
  if (( pk == 0 )); then
    die "a permission card clears when it is answered with chartroom permit answer $1 once|always|deny, not from the list"
  fi
  if (( pk == 2 )); then need_task "$1"; fi
  if [[ "$1" =~ ^q-[0-9a-f]{4,}$ ]]; then
    local qk=0
    ask_id_kind "$1" || qk=$?
    if (( qk == 0 )); then
      die "a posted card is answered with chartroom ask show $1 and chartroom ask answer $1, not ticked from the list"
    fi
    if (( qk == 2 )); then
      die "unknown id '$1' (not a task or an open inbox item)"
    fi
  fi
  if [[ "$1" =~ ^stories-in-[0-9a-f]{4,}$ ]]; then
    local init="${1#stories-}"
    [[ -f "$(init_file "$init")" ]] || die "unknown id '$1' (not a task or an open inbox item)"
    die "proposed stories are approved with chartroom initiative show $init, not ticked from the list"
  fi
  local item type id text st sid
  item="$(cmd_resolve "$1" --json --desk)" || exit 1
  IFS=$'\t' read -r type id st sid < <(jq -r '[.type, .id, (.state // ""), (.short_id // .id)] | @tsv' <<<"$item")
  if [[ "$type" == inbox ]]; then
    # A home with a store marks it done there (lib/marks.sh): inbox.md is never edited.
    if marks_in_store; then
      text="$(jq -r .text <<<"$item")"
      marks_apply "done" "$id" >/dev/null || exit 1
      echo "done $id: $text"
      return
    fi
    text="$(inbox_remove "$id")" || exit 1
    echo "done $id: ${text#* — }"
    return
  fi
  case "$st" in
    decision) die "$sid waits on your decision: it clears when the XO relays your answer (/continue $sid), not from the list" ;;
    blocked) die "$sid is blocked on you: it clears when the XO relays your answer (/continue $sid), not from the list" ;;
    failed) die "$sid failed and waits on you: it clears when the XO relays your answer (/continue $sid), not from the list" ;;
    review) die "$sid is finished work awaiting your review: it clears when you accept or close it (chartroom accept $sid, /continue $sid)" ;;
    *) die "$sid is a task in $st, not something on your list (open artifacts are ticked as <id>/<slug>: chartroom todo)" ;;
  esac
}

# The commander's drops of a task, a task's ask or a card (todo drop: the XO is told, and nothing
# is ticked or closed here), in drops.ndjson in the home, append-only:
#   {"schema":1,"ref":"<id>","at":"<UTC>","via":"app|terminal","told":"cm-xxxx","words":"..."}
# or with the store on a store doc (kind drop, one per ref). Read as keeps are, the newest per ref:
# {ref: record}. lib/route.jq drop_of finds an item's: the app shows it as sent, and todo leaves it
# out, until the XO withdraws or closes it (or the task asks something newer).
drop_file() { printf '%s/drops.ndjson' "$CR_HOME"; }
drops_json() {
  local f st; f="$(drop_file)"
  store_uid_of
  if [[ -z "$STORE_UID" && ! -s "$f" ]]; then echo '{}'; return 0; fi
  st="$(store_doc_list drop | jq -s -c .)" || exit 1
  { [[ -f "$f" ]] && cat "$f"; true; } | jq -R -s -c --argjson store "$st" '
    [split("\n")[] | fromjson? | select(type == "object" and (.ref | type) == "string" and (.at | type) == "string")]
    | (. + [$store[] | select(type == "object" and (.ref | type) == "string" and (.at | type) == "string")])
    | reduce .[] as $r ({}; if (.[$r.ref].at // "") <= $r.at then .[$r.ref] = $r else . end)'
}
drop_write() { # <ref> <via> <told> <words>
  local rec; rec="$(jq -n -c --arg r "$1" --arg at "$(now)" --arg via "$2" --arg t "$3" --arg w "$4" \
    '{schema: 1, ref: $r, at: $at, via: $via, told: $t, words: $w}')"
  if store_on; then store_doc_put drop "$1" "$rec" || return 1; else printf '%s\n' "$rec" >>"$(drop_file)" || return 1; fi
  stamp_changed
}

# `todo drop <ref>`: the commander no longer wants an item (Drop, on one gone cold in the app, or
# here). Then the XO is told, as the commander's words, that it was dropped.
#   - An inbox item, or an artifact, is ticked off first as `todo done` ticks it: an inbox item
#     with the message and runbook drafts folded inside it (they go with it, or each would reach
#     the desk on its own).
#   - A task, a task's ask (ev-<task>-<offset>, its open one only) or a posted card (q-) is only
#     told about: nothing is ticked, closed or withdrawn here. The XO withdraws the card, or closes
#     or parks the task, and asks before it discards work that has not landed. The drop is recorded
#     (drops.ndjson), after the tell, so the app shows the item as sent until the XO acts, and the
#     same item is not dropped twice.
# What tell would refuse (the ref, words that read like a secret) is settled before anything is
# ticked (as ask answer does): an item gone with nobody told would leave the XO waiting on an
# answer that never comes. Should writing the tell still fail after an item was ticked, the drop
# says so, and how to tell the XO.
todo_drop() { # <ref> [--via app|terminal]
  local ref="" via=terminal
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --via) [[ $# -ge 2 ]] || die "usage: chartroom todo drop <ref> [--via app|terminal]"; via="$2"; shift 2 ;;
      -*) die "todo drop: unknown flag $1" ;;
      *) [[ -z "$ref" ]] || die "usage: chartroom todo drop <ref> [--via app|terminal]"; ref="$1"; shift ;;
    esac
  done
  [[ -n "$ref" ]] || die "usage: chartroom todo drop <ref> [--via app|terminal] (an inbox item i-xxxx, an artifact <id>/<slug>, a task, a task's ask ev-<task>-<n>, or a card q-xxxx)"
  [[ "$via" =~ ^(app|terminal)$ ]] || die "todo drop: --via is app or terminal, not '$via'"
  # tick: 1 when the item itself is ticked off (inbox, artifact); 0 when the XO is only told.
  # dref, dtask, dat: the drop's record (its ref, its task, the item's own time; lib/route.jq drop_of)
  local what re project="" text drafts=() item type id sid d st tick=1 dref="" dtask="" dat="" act="" t="" off="" last="" line=""
  if [[ "$ref" == */* ]]; then
    artifact_resolve "$ref"
    local arow; arow="$(artifacts_json --owner "$AR_TYPE" "$AR_OWNER" | jq -c --arg s "$AR_SLUG" 'first(.[] | select(.slug == $s)) // empty')"
    [[ -z "$(jq -r '.done // empty' <<<"$arow")" ]] || die "$AR_REF is already done: nothing to drop"
    re="$AR_REF"; text="$AR_TITLE"; what="the draft $AR_REF"
    # (its project, for the XO's wake: its own, else its owner's)
    project="$(jq -r '.project // empty' <<<"$arow")"
    if [[ -z "$project" && "$AR_TYPE" == task ]]; then project="$(project_label "$AR_OWNER" 2>/dev/null || true)"
    elif [[ -z "$project" && "$AR_TYPE" == inbox ]]; then
      project="$(inbox_items_json | jq -r --arg q "$AR_OWNER" 'first(.waiting[] | select(.short_id == $q) | .project // empty) // empty')"
    fi
  elif [[ "$ref" =~ ^q-[0-9a-f]{4,}$ ]]; then
    local card; card="$(ask_posted_card "$ref")" || die "todo drop: no card $ref (chartroom ask list)"
    [[ -z "$(ask_answer_get "$ref")" ]] || die "$ref was answered or withdrawn already: nothing to drop"
    tick=0; re="$ref"; dref="$ref"; dat="$(jq -r '.asked_at // empty' <<<"$card")"
    text="$(jq -r '.title // ""' <<<"$card")"; project="$(jq -r '.project // empty' <<<"$card")"
    [[ -n "$project" ]] || { t="$(jq -r '.task // empty' <<<"$card")"; [[ -z "$t" ]] || project="$(project_label "$t" 2>/dev/null || true)"; }
    what="question card $ref"; act="Withdraw the card (chartroom ask withdraw $ref)"
  else
    if [[ "$ref" =~ ^ev-(.+)-([0-9]+)$ ]]; then
      t="${BASH_REMATCH[1]}"; off="${BASH_REMATCH[2]}"
      task_exists "$t" || die "todo drop: no task $t"
      item="$(status_rows --id "$t" | jq -c '{type: "task"} + .')"
    else
      item="$(cmd_resolve "$ref" --json)" || exit 1
    fi
    IFS=$'\t' read -r type id sid st < <(jq -r '[.type, .id, (.short_id // .id), (.state // "")] | @tsv' <<<"$item")
    if [[ "$type" == inbox ]]; then
      re="$id"; text="$(jq -r '.text // ""' <<<"$item")"; what="inbox item $id"
      project="$(jq -r '.project // empty' <<<"$item")"
      while IFS= read -r d; do [[ -z "$d" ]] || drafts+=("$d"); done < <(artifacts_json --open --owner inbox "$id" |
        jq -r '.[] | select(.kind == "message" or .kind == "runbook") | .ref')
    else
      # a task: only while it waits on the commander, and an ask only while it is the task's open one
      [[ "$st" =~ ^(decision|blocked|failed|awaiting-input|review)$ ]] ||
        die "$sid is ${st:-gone}: it is not waiting on you, so there is nothing to drop"
      [[ "$st" == review ]] || IFS=$'\t' read -r last line < <(app_last_ask "$id") || true
      if [[ -n "$off" && ( "$st" == review || "$last" != "$off" ) ]]; then
        die "todo drop: $sid has moved on since that question (it is $st now$([[ -n "$last" && "$last" != "$off" ]] && echo ", with a newer ask")); nothing was dropped"
      fi
      tick=0; re="$id"; dtask="$id"; dref="${off:+$ref}"; dref="${dref:-$id}"
      project="$(project_label "$id" 2>/dev/null || true)"
      if [[ -n "$line" ]]; then
        # (dated from the ask's own line, as the app dates the item)
        dat="${line:0:20}"; text="$(sed -E 's/^[^ ]+ [a-z-]+: ?//' <<<"$line")"; what="$sid's $st"
      else
        dat="$(jq -r '.last_at // empty' <<<"$item")"; text="$(jq -r '.title // ""' <<<"$item")"; what="task $sid"
      fi
      act="Close or park $sid, or tell its worker; ask the commander before discarding any work that has not landed"
    fi
  fi
  [[ "$re" =~ $CR_TELL_RE_RE ]] || die "todo drop: '$re' is too long to tell the XO about; nothing was dropped"
  if (( ! tick )); then
    local had
    had="$(jq -n -c -L "$CR_ROOT/lib" --argjson d "$(drops_json)" --arg r "$dref" --arg t "$dtask" --arg at "$dat" \
      'include "route"; drop_of($d; [$r]; (if $t == "" then null else $t end); (if $at == "" then null else $at end)) // empty')"
    [[ -z "$had" ]] ||
      die "$ref was dropped already ($(jq -r '"at \(.at); the XO was told, \(.told)"' <<<"$had")): it stays sent until the XO withdraws or closes it"
  fi
  text="$(jq -rn --arg t "$text" '$t | gsub("[[:space:][:cntrl:]]+"; " ") | ltrimstr(" ") | rtrimstr(" ") | if length > 300 then .[0:299] + "…" else . end')"
  local n=${#drafts[@]} went="" words next
  if (( n == 1 )); then went="; its draft went with it"; elif (( n > 1 )); then went="; its $n drafts went with it"; fi
  if (( tick )); then next="Withdraw or close whatever it belonged to; nothing more is needed from them."
  else next="$act. Nothing was closed from the desk, and nothing more is needed from them."; fi
  words="The commander dropped $what from the desk: they no longer want it${text:+ (\"$text\")}$went. $next"
  # the item's own words are only a reminder: when they read like a secret, the ref alone says it
  if relay_secret_kind "$words" >/dev/null; then
    words="The commander dropped $what from the desk: they no longer want it. $next"
  fi
  local told
  if (( ! tick )); then
    # told first, then recorded: a drop recorded with nobody told would show as sent and never arrive
    told="$(tell_send --via "$via" --re "$re" ${project:+--project "$project"} -- "$words")" ||
      die "todo drop: could not tell the XO, so nothing was dropped"
    drop_write "$dref" "$via" "$told" "$words" ||
      die "told the XO that you dropped $ref ($told), but could not record it, so it stays on your desk: do not drop it again"
    echo "dropped $ref${text:+: $text} (told the XO: $told; nothing is closed here, the XO withdraws or closes it)"
    return
  fi
  if [[ "$ref" == */* ]]; then artifact_done "$re" >/dev/null || exit 1
  else
    todo_done "$re" >/dev/null || exit 1
    # (each in a subshell: a draft that cannot be marked says so, and the drop goes on)
    for d in "${drafts[@]+"${drafts[@]}"}"; do (artifact_done "$d") >/dev/null || warn "dropped $re, but could not mark its draft $d done"; done
  fi
  told="$(tell_send --via "$via" --re "$re" ${project:+--project "$project"} -- "$words")" ||
    die "dropped $re, but could not tell the XO that it was: tell it yourself (chartroom tell --re $re ...)"
  echo "dropped $re${text:+: $text} (told the XO: $told)"
}

# The list in the terminal: the focus line while focus mode is on, then one line per item, the
# held ones only with --all, and what has gone cold last, under its own line (as the app folds it).
# Color only when stdout is a terminal (and NO_COLOR is unset).
todo_print() { # <todo json> <all 0|1> <color 0|1>
  jq -r -L "$CR_ROOT/lib" --argjson all "$2" --argjson color "$3" 'include "route";
    def c($code): if $color == 1 then "\u001b[" + $code + "m" + . + "\u001b[0m" else . end;
    def pad($n): . + (" " * ([$n - length, 0] | max));
    def ago: (now - (try fromdateiso8601 catch now)) as $s
      | if $s < 3600 then "\($s / 60 | floor)m" elif $s < 86400 then "\($s / 3600 | floor)h" else "\($s / 86400 | floor)d" end;
    def due: if test("T00:00:00Z$") then .[0:10] else .[0:10] + " " + .[11:16] + "Z" end;
    . as $t
    | [.items[] | select($all == 1 or (.held | not))] as $shown
    | ([$shown[] | (.ref // "-") | length] | max // 4) as $w
    | (if $t.focus then
        "🎯 focus: \($t.focus.projects | join(", "))\(if (($t.focus.scope // []) | length) > 0 then " (\($t.focus.scope | join(", ")))" else "" end) · \($t.held) held\(if $all == 1 or $t.held == 0 then "" else " (chartroom todo --all)" end)" | c("1;33")
       else empty end),
      (if ($shown | length) == 0 then "nothing waiting on you" | c("2")
       else ([$shown[] | select(.cold | not)] + [$shown[] | select(.cold)]) as $rows
         | ([$rows[] | select(.cold)] | length) as $cold
         | $rows | to_entries[]
         | (if .value.cold and (.key == 0 or ($rows[.key - 1].cold | not)) then
              "gone cold, asked \(cold_days)+ days ago (\($cold)): chartroom todo keep <ref> to keep one, todo drop <ref> to drop it" | c("2;33")
            else empty end),
           (.value
         | ("☐ " + ((.ref // "-") | pad($w) | c("1")) + "  "
            + (if .project then ("[" + .project + "]" | c("1")) + " " else "" end) + .label
            + (if .breaking then "  " + ("breaking" | c("1;31")) else "" end)
            + (if .due then "  " + ("due " + (.due | due) | c("33")) else "" end)
            + (if .held then "  " + ("held" | c("2")) else "" end)
            + (if .since then "  " + (.since | ago | c("2")) else "" end)),
           ((.artifacts // [])[]
            | "  " + ("↳" | c("2")) + " " + (.ref | c("1")) + "  "
              + (if .kind == "message" then "send: " elif .kind == "runbook" then "run: " else "" end) + .title)) end),
      (($t.dropped // []) | if length > 0 then
        "dropped, the XO told and not yet acted on (\(length)): \(map(.ref) | join(", "))" | c("2") else empty end),
      (($t.fyi // []) as $fyi
       | if ($fyi | length) == 0 then empty
         else
           "",
           ("FYI · Shipped (\($fyi | length))" | c("1;32")),
           ($fyi[]
            | ("✓ " + ((.ref // "-") | pad($w) | c("1")) + "  "
               + (if .project then ("[" + .project + "]" | c("1")) + " " else "" end) + .title
               + (if .since then "  " + (.since | ago | c("2")) else "" end)))
         end)' <<<"$1"
}

cmd_todo() {
  case "${1:-}" in
    done) shift; todo_done "$@"; return ;;
    drop) shift; todo_drop "$@"; return ;;
    keep) shift; [[ $# -eq 1 ]] || die "usage: chartroom todo keep <ref>"; cmd_snooze keep "$1"; return ;;
    add) shift; cmd_inbox add "$@"; return ;; # an inbox item like any other: it prints the id
  esac
  local json=0 all=0 color=0 a todo
  [[ -t 1 && -z "${NO_COLOR:-}" ]] && color=1
  for a in "$@"; do
    case "$a" in
      --json) json=1 ;;
      --all) all=1 ;;
      --color) color=1 ;;
      --no-color) color=0 ;;
      *) die "todo: unknown arg $a (usage: chartroom todo [--all] [--json] | done <ref> | add [--project P] <text>)" ;;
    esac
  done
  # --json pretty-prints in that same jq. A second jq over the compact form only repeats it.
  if [[ $json -eq 1 ]]; then board_json | jq '.todo'; return; fi
  todo="$(board_json | jq -c '.todo')"
  todo_print "$todo" "$all" "$color"
}
