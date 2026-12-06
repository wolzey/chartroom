# shellcheck shell=bash
# snooze.sh - `chartroom snooze`: the commander's "not now" on an item of Needs me (a task, an
# inbox item, a card or an artifact). The item leaves Needs me until the time comes, then returns
# by itself; nothing about the item changes, and the XO is not told.
#
# snoozes.ndjson in the home, append-only, the newest record per ref winning:
#   {"schema":1,"ref":"<id>","until":"<UTC>"|null,"at":"<UTC>"}     (until null: snooze off)
# With the store on (CHARTROOM_STORE=sqlite), a new record is a store doc instead (kind snooze,
# one per ref, the same JSON). Both are read: per ref, the newest by "at" wins, the store's on a
# tie, so a snooze off in the store ends a snooze from the file.
#
# `snooze keep <ref>` is the commander's "still want it" on an item gone cold (lib/route.jq,
# cold_at): its age starts again, so it is back on the desk for another two weeks. Its own records,
# apart from snoozes (a later snooze or snooze off never undoes a keep), in keeps.ndjson, append-only:
#   {"schema":1,"ref":"<id>","at":"<UTC>"}     (at: when it was kept)
# or with the store on a store doc (kind keep, one per ref). Read as snoozes are: the newest per ref.

CR_SNOOZE_REF_RE='^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$'

snooze_file() { printf '%s/snoozes.ndjson' "$CR_HOME"; }
keep_file() { printf '%s/keeps.ndjson' "$CR_HOME"; }
snooze_usage() { echo "usage: chartroom snooze <ref> (--for 30m|4h|2d | --until <UTC ISO time>)  |  snooze off <ref>  |  snooze keep <ref>  |  snooze list [--all] [--json]"; }

# {ref: until} for every snooze still in force (until in the future); --all: the newest per ref.
snoozes_json() { # [--all]
  local f all=false st; f="$(snooze_file)"
  [[ "${1:-}" == --all ]] && all=true
  # No store and no file is an empty object. Skip the two jq starts a board read would otherwise pay.
  store_uid_of
  if [[ -z "$STORE_UID" && ! -s "$f" ]]; then echo '{}'; return 0; fi
  st="$(store_doc_list snooze | jq -s -c .)" || exit 1
  { [[ -f "$f" ]] && cat "$f"; true; } | jq -R -s -c --argjson all "$all" --argjson store "$st" '
    [split("\n")[] | fromjson? | select(type == "object" and (.ref | type) == "string")]
    | (. + [$store[] | select(type == "object" and (.ref | type) == "string")])
    | (to_entries | sort_by(.value.at // "", .key) | map(.value))
    | reduce .[] as $r ({}; .[$r.ref] = $r.until)
    | with_entries(select($all or (.value != null and ((.value | fromdateiso8601? // 0) > now))))'
}

# {ref: kept_at}: when the commander last kept each item (snooze keep), the newest per ref.
keeps_json() {
  local f st; f="$(keep_file)"
  store_uid_of
  if [[ -z "$STORE_UID" && ! -s "$f" ]]; then echo '{}'; return 0; fi
  st="$(store_doc_list keep | jq -s -c .)" || exit 1
  { [[ -f "$f" ]] && cat "$f"; true; } | jq -R -s -c --argjson store "$st" '
    [split("\n")[] | fromjson? | select(type == "object" and (.ref | type) == "string" and (.at | type) == "string")]
    | (. + [$store[] | select(type == "object" and (.ref | type) == "string" and (.at | type) == "string")])
    | reduce .[] as $r ({}; .[$r.ref] = ([.[$r.ref], $r.at] | map(select(. != null)) | max))'
}

# The ref a keep is recorded under, once it names an item there is: a task by its full id (its
# short id and its asks find it, as lib/route.jq kept_at_of reads them), a task's ask, a posted card,
# an open inbox item, an open artifact or an initiative's stories. A ref that names nothing is
# refused: kept, a typo would say "kept" and the real item would stay cold. Ids are lower case, so
# one typed in upper case is the same item (an artifact's owner keeps its case).
keep_ref() { # <ref>
  local q="$1" t
  [[ "$q" == */* ]] || q="$(tr '[:upper:]' '[:lower:]' <<<"$q")"
  if task_exists "$q"; then printf '%s' "$q"; return; fi
  t="$(jq -r --arg q "$q" '[to_entries[] | select(.value == $q) | .key] | if length == 1 then .[0] else empty end' <<<"$(short_ids_json)")"
  if [[ -n "$t" ]]; then printf '%s' "$t"; return; fi
  case "$q" in
    # (an artifact first: a draft of an inbox item or a task, i-xxxx/<slug> or <task>/<slug>, is no inbox id or ask)
    */*) artifacts_json --open | jq -e --arg r "$q" 'any(.[]; .ref == $r)' >/dev/null && { printf '%s' "$q"; return; } ;;
    ev-*) [[ "$q" =~ ^ev-(.+)-[0-9]+$ ]] && task_exists "${BASH_REMATCH[1]}" && { printf '%s' "$q"; return; } ;;
    q-*) ask_posted_card "$q" >/dev/null 2>&1 && { printf '%s' "$q"; return; } ;;
    i-*) inbox_items_json | jq -e --arg q "$q" 'any(.waiting[]?; .short_id == $q)' >/dev/null && { printf '%s' "$q"; return; } ;;
    stories-*) [[ -f "$(init_file "${q#stories-}")" ]] && { printf '%s' "$q"; return; } ;;
  esac
  die "snooze keep: no item '$1' to keep (a task, its ask ev-<task>-<n>, a card q-xxxx, an open inbox item i-xxxx or an open artifact <id>/<slug>); nothing was kept"
}

keep_write() { # <ref>: prints the time it was kept
  local rec at; at="$(now)"
  rec="$(jq -n -c --arg r "$1" --arg at "$at" '{schema: 1, ref: $r, at: $at}')"
  if store_on; then store_doc_put keep "$1" "$rec"; else printf '%s\n' "$rec" >>"$(keep_file)"; fi
  stamp_changed
  printf '%s' "$at"
}

snooze_write() { # <ref> <until|"">
  local rec; rec="$(jq -n -c --arg r "$1" --arg u "$2" --arg at "$(now)" '{schema: 1, ref: $r, until: (if $u == "" then null else $u end), at: $at}')"
  if store_on; then store_doc_put snooze "$1" "$rec"; else printf '%s\n' "$rec" >>"$(snooze_file)"; fi
  stamp_changed
}

cmd_snooze() {
  case "${1:-}" in
    ""|-h|--help) snooze_usage; [[ -n "${1:-}" ]] ;;
    list)
      shift; local json=0 all="" a
      for a in "$@"; do case "$a" in --json) json=1 ;; --all) all=--all ;; *) die "$(snooze_usage)" ;; esac; done
      if [[ $json -eq 1 ]]; then snoozes_json ${all:+"$all"} | jq .; return; fi
      snoozes_json ${all:+"$all"} | jq -r 'if length == 0 then "snoozed: nothing" else to_entries[] | "- \(.key) until \(.value // "(off)")" end' ;;
    off)
      [[ $# -eq 2 && "$2" =~ $CR_SNOOZE_REF_RE ]] || die "$(snooze_usage)"
      snooze_write "$2" ""; echo "snooze off: $2" ;;
    keep)
      [[ $# -eq 2 && "$2" =~ $CR_SNOOZE_REF_RE ]] || die "$(snooze_usage)"
      local kref at; kref="$(keep_ref "$2")" || exit 1
      at="$(keep_write "$kref")"; echo "kept $kref at $at: its age starts again" ;;
    *)
      local ref="$1" until="" dur=""; shift
      [[ "$ref" =~ $CR_SNOOZE_REF_RE ]] || die "snooze: '$ref' is not an item's id"
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --for) [[ $# -ge 2 ]] || die "$(snooze_usage)"; dur="$2"; shift 2 ;;
          --until) [[ $# -ge 2 ]] || die "$(snooze_usage)"; until="$2"; shift 2 ;;
          *) die "$(snooze_usage)" ;;
        esac
      done
      [[ -n "$dur" || -n "$until" ]] && [[ -z "$dur" || -z "$until" ]] || die "$(snooze_usage)"
      if [[ -n "$dur" ]]; then
        [[ "$dur" =~ ^([0-9]{1,4})([mhd])$ ]] || die "snooze: --for takes 30m, 4h or 2d, not '$dur'"
        local secs=$((10#${BASH_REMATCH[1]}))
        case "${BASH_REMATCH[2]}" in m) secs=$((secs * 60)) ;; h) secs=$((secs * 3600)) ;; d) secs=$((secs * 86400)) ;; esac
        (( secs > 0 )) || die "snooze: --for takes a duration above zero"
        until="$(jq -n -r --argjson s "$secs" 'now + $s | floor | todate')"
      else
        jq -e -n --arg u "$until" '$u | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$") and (fromdateiso8601 > now)' >/dev/null 2>&1 ||
          die "snooze: --until takes a future UTC time like 2026-01-02T09:00:00Z"
      fi
      snooze_write "$ref" "$until"; echo "snoozed $ref until $until" ;;
  esac
}
