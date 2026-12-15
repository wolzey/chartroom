# shellcheck shell=bash
# queue.sh - the tasks that wait for a machine (docs/multi-machine.md, "The queue"). A dispatch that
# finds every machine it could run on at a limit, or away, does not fail: the task is queued, and
# starts by itself when one can take it. A task no machine could run as things are is never queued
# (lib/place.sh, PLACE_VERDICT).
#
#   CHARTROOM_QUEUE=on|off             off: a dispatch with no room is refused, as it was
#   CHARTROOM_QUEUE_STALE_MINUTES=30   how long a task waits before the XO is told, once
#
# A queued task is its record: `queued` (when it joined the line; kept until it starts or is taken
# out), `queued_why` (the kind of wait, in words that do not change with every heartbeat) and no
# `dispatched`, so it is still work not started: a pin can move it, close treats it as a draft, no
# worktree exists. Its state is `queued` (state_of, lib/store.py).
#
# fleet/queued/<home>.<id>.json = {home, home_path, id, at} is the line itself, for every home on
# this machine, oldest first: what tells a pass that something waits without opening a home. It is
# made from the record, and a pass drops an entry whose task no longer waits.
#
# A pass (`chartroom queue drain`) is the ordinary dispatch of each waiting task in turn, one pass
# at a time under a lock. A placement leaves its hold (lib/place.sh), so the next task in the same
# pass sees the machine that much fuller: two tasks never go to a machine with room for one. What
# runs a pass: the app server when a device reports and once a minute while anything waits
# (lib/app/server.py), the watch, and the verbs that free a machine or change where a task may go.
# A pass with a full fleet reads the machines' use once and tries nothing.

queue_dir() { printf '%s/queued' "$(fleet_dir)"; }
queue_on() {
  local q; q="$(cfg QUEUE '' on)"
  [[ "$q" =~ ^(on|off)$ ]] || die "CHARTROOM_QUEUE is on or off (got '$q')"
  [[ "$q" == on ]]
}
queue_stale_s() {
  local m; m="$(cfg QUEUE_STALE_MINUTES '' 30)"
  [[ "$m" =~ ^[0-9]+$ ]] || die "CHARTROOM_QUEUE_STALE_MINUTES is whole minutes (got '$m')"
  printf '%s' "$((m * 60))"
}
# This home in the line's file names: its registered name, or a word made from its path.
queue_key() {
  local n; n="$(home_name_of "$CR_HOME")"
  [[ -n "$n" ]] || n="h$(printf '%s' "$(phys_dir "$CR_HOME")" | sha256_hex | cut -c1-8)"
  printf '%s' "$n"
}
queue_file() { printf '%s/%s.%s.json' "$(queue_dir)" "$(queue_key)" "$1"; } # <id>
queue_any() { compgen -G "$(queue_dir)/*.json" >/dev/null 2>&1; }
# The line, oldest first: [{home, home_path, id, at, file}]
queue_list_json() {
  queue_any || { echo '[]'; return 0; }
  jq -c '. + {file: input_filename}' "$(queue_dir)"/*.json 2>/dev/null | jq -s -c 'sort_by([.at, .home, .id])'
}
queue_position() { # <id> -> its place in the line, from 1 (nothing when it is not in it)
  queue_list_json | jq -r --arg h "$(queue_key)" --arg i "$1" 'map(.home == $h and .id == $i) | index(true) | if . == null then empty else . + 1 end'
}
queue_nth() { case "$1" in 1) printf first ;; 2) printf 2nd ;; 3) printf 3rd ;; *) printf '%sth' "$1" ;; esac; } # <n>
queue_waited_s() { jq -rn --arg t "$(meta "$1" queued)" '(now - ($t | fromdateiso8601? // now)) | floor'; } # <id>
queue_waited() { # <id> -> "6 min"
  local s; s="$(queue_waited_s "$1")"
  if (( s < 90 )); then printf '%s s' "$s"; elif (( s < 5400 )); then printf '%s min' "$((s / 60))"; else printf '%s h' "$((s / 3600))"; fi
}

# The task joins the line, or stays in it at its place. The record says so once, and again only when
# the kind of wait changes. Sets QUEUE_FIRST (1: it joined now).
queue_enter() { # <id> <the wait, in words> [each machine and why not]
  local id="$1" why="$2" words="${3:-}" at f
  QUEUE_FIRST=0
  at="$(meta "$id" queued)"
  if [[ -z "$at" ]]; then QUEUE_FIRST=1; at="$(now)"; fi
  f="$(queue_file "$id")"
  [[ -f "$f" ]] || fleet_write "$f" "$(jq -cn --arg h "$(queue_key)" --arg p "$CR_HOME" --arg i "$id" --arg at "$at" '{home: $h, home_path: $p, id: $i, at: $at}')"
  (( QUEUE_FIRST == 0 )) || meta_set "$id" queued "$at"
  if [[ "$(meta "$id" queued_why)" != "$why" ]]; then
    meta_set "$id" queued_why "$why"
    log_event "$id" note "queued: $why${words:+. $words}; it starts by itself when a machine can take it"
  fi
  # waiting past the notice: the record says so once, and the watch wakes the XO on that line
  if [[ -z "$(meta "$id" queue_stale)" ]] && (( $(queue_waited_s "$id") >= $(queue_stale_s) )); then
    meta_set "$id" queue_stale "$(now)"; : >"$f.told"
    log_event "$id" note "queue stalled: it has waited $(queue_waited "$id") for a machine: $why${words:+. $words}. It still starts by itself when one can take it (chartroom dispatch $id --over-limit sends it now, on the commander's word)"
  fi
}

# Out of the line: it started, was stopped, closed or removed, or cannot run anywhere.
queue_leave() { # <id> [a note for its record]
  rm -f "$(queue_file "$1")" "$(queue_file "$1").told"
  [[ -n "$(meta "$1" queued)" ]] || return 0
  meta_set "$1" queued ""; meta_set "$1" queued_why ""
  [[ -z "$(meta "$1" queue_stale)" ]] || meta_set "$1" queue_stale ""
  [[ -z "${2:-}" ]] || log_event "$1" note "$2"
}

# Does a device's refusal, in its own words, say room (or power) and nothing a person must change?
queue_refusal_waits() { [[ "$1" =~ ^(cpu|memory)\ [0-9]+%\ in\ use || "$1" == "it is on battery" ]]; } # <reason>

# Could any machine take one more worker now? (the machines' use read once: this one's light probe,
# each device's last heartbeat)
queue_room() {
  local devs rows n i now; devs="$(fleet_devices_json)"; nodes_settings; now="$(date +%s)"; n="$(jq length <<<"$devs")"
  rows="$({ node_row_local light; for ((i = 0; i < n; i++)); do nodes_device_row "$(jq -c --argjson i "$i" '.[$i]' <<<"$devs")" "$now"; done; } | jq -s -c .)"
  jq -e --argjson held "$(place_holds)" --argjson c "$NODE_C" --argjson mg "$NODE_MG" "$PLACE_JQ"'
    any(.[]; (.local or (.device.status == "online" and .contact == "ok")) and place_paused == null
      and place_limit(($held[(if .local then "here" else .device.id end)] // 0); $c; $mg; .local) == null)' <<<"$rows" >/dev/null
}

# One pass over the line. Nothing waits: nothing is read. Another pass is under way: that one does
# it. No machine has room: nothing is tried, but every 10 minutes (so that a task no machine can
# run any more is found and failed) and for a task due its stale notice.
QUEUE_LOCK="" QUEUE_IN_PASS=""
queue_drain() { # [force 0|1]
  local force="${1:-0}" d list hp id file at now full stale
  queue_any || return 0
  d="$(queue_dir)"
  # (the lock is a link to its holder's pid, made in one step, as a task's lock is: lib/park.sh)
  if ! ln -s "$$" "$d/.lock" 2>/dev/null; then
    pid_alive "$(readlink "$d/.lock" 2>/dev/null || true)" && return 0
    rm -f "$d/.lock"; ln -s "$$" "$d/.lock" 2>/dev/null || return 0
  fi
  QUEUE_LOCK="$d/.lock"; trap 'rm -f "$QUEUE_LOCK"' EXIT
  date +%s >"$d/.last"
  now="$(date +%s)"; full="$force"; stale="$(queue_stale_s)"
  if [[ "$full" != 1 ]] && (( now - $(cat "$d/.full" 2>/dev/null || echo 0) >= 600 )); then full=1; fi
  if [[ "$full" != 1 ]] && queue_room; then full=2; fi # (room somewhere: every task is tried)
  [[ "$full" != 1 ]] || echo "$now" >"$d/.full"
  list="$(queue_list_json)"
  while IFS=$'\t' read -r hp id file at; do
    [[ -n "$id" ]] || continue
    if [[ ! -d "$hp" ]]; then rm -f "$file" "$file.told"; continue; fi
    # (no room anywhere: only a task that has waited past the notice is looked at)
    if [[ "$full" == 0 ]] && ! { [[ ! -f "$file.told" ]] && (( now - at >= stale )); }; then continue; fi
    CHARTROOM_HOME="$hp" "$CR_BIN" queue attempt "$id" "$file" </dev/null >/dev/null 2>&1 || true
  done < <(jq -r '.[] | [.home_path, .id, .file, (.at | fromdateiso8601? // 0)] | @tsv' <<<"$list")
  rm -f "$QUEUE_LOCK"; QUEUE_LOCK=""; trap - EXIT
}

# One waiting task's turn, in its own home: the dispatch anyone could type.
queue_attempt() { # <id> [its entry in the line]
  local id="$1" file="${2:-}"
  QUEUE_IN_PASS=1
  [[ -n "$file" ]] || file="$(queue_file "$id")"
  if ! ( need_task "$id" ) >/dev/null 2>&1; then rm -f "$file" "$file.told"; return 0; fi
  # (its own lock, so that it is never dispatched twice; held by a steer or another turn: the next pass)
  task_lock "$id" 0 || return 0
  if [[ -n "$(meta "$id" closed)" || -n "$(meta "$id" dispatched)" || -z "$(meta "$id" queued)" ]]; then
    queue_leave "$id"; rm -f "$file" "$file.told"; task_unlock "$id"; return 0
  fi
  cmd_dispatch "$id"
  task_unlock "$id"
}

# A pass asked for and not waited on: after a verb that freed a machine or changed where a task may go.
queue_poke() {
  # (never from inside a pass; never from a second-mate run, whose fence would refuse the verb)
  [[ -z "${QUEUE_IN_PASS:-}" && "${CHARTROOM_SECOND_MATE_RUN:-}" != 1 ]] && queue_any || return 0
  # (one began in the last 10 s: that is this one, near enough)
  (( $(date +%s) - $(cat "$(queue_dir)/.last" 2>/dev/null || echo 0) >= 10 )) || return 0
  ( env -u CHARTROOM_TASK CHARTROOM_HOME="$CR_HOME" "$CR_BIN" queue drain ) </dev/null >/dev/null 2>&1 3>&- &
}

cmd_queue() {
  local usage="usage: chartroom queue [--json] | queue drain [--force]"
  case "${1:-}" in
    drain)
      [[ $# -le 2 && "${2:---force}" == --force ]] || die "$usage"
      queue_drain "$([[ "${2:-}" == --force ]] && echo 1 || echo 0)" ;;
    attempt) [[ $# -ge 2 && $# -le 3 ]] || die "$usage"; queue_attempt "$2" "${3:-}" ;; # (a pass's own)
    ""|--json)
      local list; list="$(queue_list_json | jq -c 'map(del(.file))')"
      if [[ "${1:-}" == --json ]]; then jq . <<<"$list"; return 0; fi
      if [[ "$list" == '[]' ]]; then echo "nothing is queued"; return 0; fi
      jq -r 'to_entries[] | [(.key + 1 | tostring), .value.home, .value.id, .value.at] | @tsv' <<<"$list" |
        { printf '#\tHOME\tID\tQUEUED\n'; cat; } | table
      echo "each starts by itself when a machine can take it (chartroom show <id> says why it waits; chartroom dispatch <id> --over-limit sends one now)" ;;
    *) die "$usage" ;;
  esac
}
