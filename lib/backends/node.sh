# shellcheck shell=bash
# node runner: a task pinned to an enrolled device (docs/multi-machine.md §13) runs there, in a
# guest home of the device's own chartroom (lib/guest.sh), on that device's hc. The brain reaches
# it only through commands the device takes by long-poll (lib/fleet.sh); what the worker writes
# comes back the same way: its event lines, report.md and plan.md, its permission cards,
# its typed ask cards, and at
# close its branch, as a git bundle. The brain never opens a connection to the device.
#
# A task gets here pinned by the commander, or placed by dispatch itself (lib/place.sh; then
# meta.node_placed is 1 and node_source is the backend_source it had).
#   chartroom new ... --node <name|id|here>   pins at birth; chartroom set <id> node=<name|id>|here|any
#   meta.node          the device's id (names are display only); meta.node_name its name then
#   meta.node_backend  what it runs there: hc:claude, hc:codex, hc:agy or hc:grok (meta.backend reads node:<agent>)
#   meta.node_attempt  which attempt the device is on; meta.node_off the lines of its log taken
#   fleet/tasks/<home>/<id>.json   the pin the server checks each push against (device, attempt)
#
# Close goes in this order, and stops at the first step that does not hold, deleting nothing:
# the device bundles the branch -> the brain fetches it (fast-forward only, into the task's own
# branch) -> the brain's tip is the device's tip -> the device closes its guest task and deletes
# its copy of the branch -> the brain closes the record (its branch then kept or deleted by the
# landed rule, as for any task).

# What may run on a device (CHARTROOM_NODE_BACKENDS; the tests add command).
# (hc:agy needs the device's chartroom to know agy: an older one reports no agy in its probe, so
# placement never picks it, and a task pinned to it fails there; chartroom node update brings it.
# hc:grok the same: placement sends hc:grok only to a node that reports grok signed in.)
node_backends() { cfg NODE_BACKENDS '' 'hc:claude|hc:codex|hc:agy|hc:grok'; }

node_probe() { return 0; } # (whether the device can take it is decided at launch: away, it waits)
node_steer_mode() { echo live; }
node_handle_set() { [[ -n "$(meta "$1" node)" ]]; }
node_name_of() { # <id>: the device's name now, else the one it had when pinned
  local n; n="$(fleet_device_json "$(meta "$1" node)" 2>/dev/null | jq -r '.name // empty' 2>/dev/null || true)"
  printf '%s' "${n:-$(meta "$1" node_name)}"
}
node_home() { # this home's registered name (the device and the server know a task by it)
  local n; n="$(home_name_of "$CR_HOME")"
  [[ -n "$n" ]] || die "this home is not registered (chartroom homes add <name> $CR_HOME): a pinned task is known to its device by its home's name"
  printf '%s' "$n"
}
node_map() { printf '%s/tasks/%s/%s.json' "$(fleet_dir)" "$1" "$2"; } # <home> <id>

# Pins a task to a device, or to this machine (here), or takes its pin away (any|none: dispatch
# places it). Only before its dispatch.
node_pin() { # <id> <name|id|here|any|none>
  local id="$1" want="$2" b did row name
  [[ -z "$(meta "$id" dispatched)" || -n "$(meta "$id" closed)" ]] || die "set: $id is dispatched already; a pin moves only work not started"
  # (this machine's own name is here: it is no device)
  [[ "$want" != "$(radar_machine_name)" ]] || want=here
  if [[ "$want" =~ ^(here|any|none)$ ]]; then
    if [[ -n "$(meta "$id" node)" ]]; then
      meta_set "$id" backend "$(meta "$id" node_backend)"; meta_set "$id" node ""; meta_set "$id" node_name ""; meta_set "$id" node_placed ""
      log_event "$id" note "pin removed"
    fi
    if [[ "$want" == here ]]; then
      meta_set "$id" node_here 1; log_event "$id" note "pinned here: it runs on this machine"; echo "$id runs on this machine"
    else
      meta_set "$id" node_here ""; echo "$id is not pinned: dispatch places it"
    fi
    return 0
  fi
  is_joined "$id" && die "set: $id joined from a running session; it cannot move"
  did="$(fleet_resolve "$want")" || exit 1; row="$(fleet_device_json "$did")"; name="$(jq -r .name <<<"$row")"
  [[ "$(jq -r .status <<<"$row")" != revoked ]] || die "set: $name is revoked"
  jq -e '.caps | index("dispatch")' <<<"$row" >/dev/null ||
    die "set: $name's agent cannot take work yet (chartroom node update $name brings it to this brain's chartroom)"
  node_home >/dev/null
  b="$(meta "$id" node_backend)"; [[ -n "$b" ]] || b="$(canon_backend "$(meta "$id" backend)")"
  case "$b" in ""|auto) b=hc:claude ;; node:*) b="hc:${b#*:}" ;; esac
  local nb; nb="$(node_backends)"
  [[ "$b" =~ ^($nb)$ ]] || die "set: only ${nb//|/ and } run on another machine for now (this task is $b)"
  meta_set "$id" node "$did"; meta_set "$id" node_name "$name"; meta_set "$id" node_backend "$b"; meta_set "$id" node_here ""
  meta_set "$id" backend "node:${b#*:}"
  # A machine pin does not override automatic agent selection.
  log_event "$id" note "pinned to $name ($did): it runs there, as $b"
  echo "$id is pinned to $name: it runs there as $b ($(jq -r .status <<<"$row") now)"
}

# The project's checkout on that device: the same path when its list has it, else its first
# checkout of the same remote, else (an agent with no list) the same path.
node_project_on() { # <device id> <brain project path>
  local project="$2" want probe got pre
  want="$(place_remote "$project")"; pre="$(git -C "$project" rev-parse --show-prefix 2>/dev/null || true)"; pre="${pre%/}"
  local top="$project"; [[ -z "$pre" ]] || top="${project%/"$pre"}"
  probe="$(fleet_device_json "$1" | jq -r '.probe // ""')"
  got="$(awk -F'\t' -v w="$want" -v t="$top" '$1 == "checkout" && $2 == w { if ($3 == t) { print $3; f = 1; exit } if (!first) first = $3 } END { if (!f && first) print first }' <<<"$probe")"
  printf '%s' "${got:-$top}${pre:+/$pre}"
}

# The repos a task needs on its device, its project first, as JSON: [{remote, path (here), tilde, there (that
# device's checkout, when its last heartbeat has one)}], and the project's subdirectory. Empty when the
# project has no remote: the path alone then says which it is.
node_repos_json() { # <id> -> {repos, prefix}
  local id="$1" project own top pre scan probe
  project="$(meta "$id" project)"; own="$(place_remote "$project")"
  [[ "$own" =~ $CR_NODE_REMOTE_RE ]] || { echo '{"repos":[],"prefix":""}'; return; }
  pre="$(git -C "$project" rev-parse --show-prefix 2>/dev/null || true)"; pre="${pre%/}"
  top="$project"; [[ -z "$pre" ]] || top="${project%/"$pre"}"
  scan="$(place_scan "$id")"; probe="$(fleet_device_json "$(meta "$id" node)" | jq -r '.probe // ""')"
  jq -cn --arg own "$own" --arg top "$top" --arg phys "$(phys_dir "$top")" --arg pre "$pre" --arg probe "$probe" --arg home "$HOME" --argjson scan "$scan" '
    ([$probe | split("\n")[] | split("\t") | select(.[0] == "checkout") | {remote: .[1], path: .[2]}]) as $there
    | ([{remote: $own, path: $top}] + (if $phys != $top then [{remote: $own, path: $phys}] else [] end) + ($scan.at // []))
    | unique_by([.remote, .path]) | sort_by(if .remote == $own then (if .path == $top then 0 else 1 end) else 2 end)
    | {prefix: $pre, repos: map(. as $r | . + {tilde: (if ($r.path | startswith($home + "/")) then "~" + ($r.path[($home | length):]) else "" end),
        there: ((([$there[] | select(.remote == $r.remote and .path == $r.path)] + [$there[] | select(.remote == $r.remote)]) | .[0].path) // "")})}'
}
# The repos among them that this device must clone first (it has no checkout, and it may), one per line.
node_to_clone() { # <id> <repos json>
  local row; row="$(fleet_device_json "$(meta "$1" node)")"
  jq -e '(.caps // []) | index("clone")' >/dev/null <<<"$row" || return 0
  grep -q $'^budget\tclone\ton$' <<<"$(jq -r '.probe // ""' <<<"$row")" || return 0
  jq -r '[.repos[] | select(.there == "") | .remote] | unique | .[]' <<<"$2"
}

node_payload() { # <id> <attempt> <over 0|1> <repos json>
  local id="$1" carry f permission
  permission="$(meta "$id" permission)"
  if [[ "$(meta "$id" node_backend)" == *:agy ]]; then permission="$(agy_permission "$id")" || return 1; fi
  f="$(mktemp)"; place_carry_json "$id" >"$f"
  carry="$(jq -r '.missing // empty' "$f")"
  [[ -z "$carry" ]] || log_event "$id" note "its brief on $(node_name_of "$id"): $carry" # (a pin goes all the same)
  jq -cn --arg home "$(node_home)" --arg id "$id" --arg title "$(meta "$id" title)" --arg kind "$(meta "$id" kind)" \
    --arg project "$(node_project_on "$(meta "$id" node)" "$(meta "$id" project)")" --arg base "$(meta "$id" base_sha)" --arg branch "$(meta "$id" branch)" \
    --arg backend "$(meta "$id" node_backend)" --arg plan_gate "$(meta "$id" plan_gate)" --arg permission "$permission" \
    --arg model "$(task_model "$id" "$(meta "$id" node_backend | cut -d: -f2)")" --rawfile brief "$(tdir "$id")/brief.md" --arg brain_home "$CR_HOME" --arg tilde "${CR_HOME/#"$HOME"/\~}" \
    --argjson grants "$(permit_grants_json "$id")" --argjson attempt "$2" --arg ws "$CR_WORKSPACE" --arg over "${3:-0}" \
    --arg tools "$(place_tools "$id")" --slurpfile c "$f" --argjson r "$4" --arg setup "$(place_setup "$id")" --arg pins "$(place_pins "$id")" --arg bin "$CR_BIN" \
    '{home: $home, id: $id, title: $title, kind: $kind, project: $project, base: $base, branch: $branch, backend: $backend,
      plan_gate: ($plan_gate == "1"), permission: $permission, model: $model, brief: $brief, brain_home: $brain_home,
      brain_home_tilde: (if $tilde == $brain_home then "" else $tilde end),
      grants: $grants, attempt: $attempt, workspace: $ws, over: ($over == "1"),
      needs: {agent: ($backend | split(":") | .[1] // ""), tools: ($tools | split("\n") | map(select(length > 0))), repos: [], pins: ($pins | split("\n") | map(select(length > 0)))},
      repos: $r.repos, prefix: $r.prefix, setup: $setup, brain_bin: $bin,
      carry: $c[0].carry, files: $c[0].files}'
  rm -f "$f"
}

# Sets NODE_REFUSED (the device's reason) when the device would not take it and made nothing of it
# (exit 5: its limits or what it lacks; 6: no checkout, or no such base; 7: it could not clone or set up the
# project): the caller places it again.
node_launch() { # <id> <wt (none here)> <agent> [over 0|1]
  local id="$1" did home attempt cid res name st rc repos clone wait=150
  NODE_REFUSED=""
  did="$(meta "$id" node)"; home="$(node_home)"; name="$(node_name_of "$id")"
  # Older launchers reject "bypass" but can lose that failure in process substitution. Do
  # not send any agy task until the running device advertises the broker, even in opt-out modes.
  if [[ "$3" == agy ]]; then agy_permission "$id" >/dev/null || return 1; fi
  if [[ "$3" == agy ]] && ! jq -e '(.caps // []) | index("agy-permit")' >/dev/null <<<"$(fleet_device_json "$did")"; then
    NODE_REFUSED="agy permission cards need an updated device agent (chartroom node update $name)"
    return 0
  fi
  attempt="$(meta "$id" node_attempt)"; attempt=$(( ${attempt:-0} + 1 ))
  fleet_write "$(node_map "$home" "$id")" "$(jq -cn --arg d "$did" --argjson a "$attempt" --arg h "$CR_HOME" --arg b "$(meta "$id" branch)" \
    --arg p "$(meta "$id" project)" '{device: $d, attempt: $a, home_path: $h, branch: $b, project: $p}')"
  meta_set "$id" node_attempt "$attempt"; meta_set "$id" node_off 0; meta_set "$id" node_name "$name"
  repos="$(node_repos_json "$id")"; clone="$(node_to_clone "$id" "$repos" | paste -sd' ' -)"
  if [[ -n "$clone" ]]; then
    log_event "$id" note "$name clones ${clone// / and } and sets it up first; the worker starts after that, or it goes to the next machine"
    place_hold "$id" "$did" 2700; wait="$(cfg NODE_PREP_WAIT '' 20)"; [[ "$wait" =~ ^[0-9]+$ ]] || wait=20
  fi
  # the project's env files, for a clone chartroom makes or made there (lib/env.sh), encrypted to that device's key
  local envf='[]'
  if [[ -n "$clone" ]] || jq -e --arg r "$(place_remote "$(meta "$id" project)")" '.probe // "" | split("\n") | map(split("\t")) | any(.[0] == "checkout" and .[1] == $r and ((.[4] // "") | startswith("cloned")))' >/dev/null <<<"$(fleet_device_json "$did")"; then
    envf="$(env_for_dispatch "$(place_remote "$(meta "$id" project)")" "$did" 2>/dev/null)" || { envf='[]'; log_event "$id" note "its env files could not be given to $name now"; }
  fi
  cid="$(fleet_enqueue "$did" dispatch "$(node_payload "$id" "$attempt" "${4:-0}" "$repos" | jq -c --argjson e "${envf:-[]}" '.env = $e')")"
  [[ "$envf" == '[]' || -z "$envf" ]] || env_gave "$(place_remote "$(meta "$id" project)")" "$did"
  meta_set "$id" node_cmd "$cid"
  st="$(fleet_device_json "$did" | jq -r '.status // "unknown"')"
  if [[ "$st" != online ]]; then
    log_event "$id" note "queued for $name: it is $st; the dispatch waits for it"
    echo "queued for $name ($st): it takes the dispatch when it is back"; return 0
  fi
  if res="$(fleet_wait "$cid" "$wait")"; then
    meta_set "$id" node_cmd ""
    rc="$(jq -r '.rc // 1' <<<"$res")"
    if node_refusal "$id" "$rc"; then
      NODE_REFUSED="$(jq -r '.err // .out // "no reason given"' <<<"$res" | grep -v '^[[:space:]]*$' | tail -1)"
      [[ "$rc" != 7 ]] || place_prep_failed "$did" "$(place_remote "$(meta "$id" project)")" "$NODE_REFUSED"
      return 0
    fi
    [[ -z "$clone" ]] || place_hold "$id" "$did"
    node_dispatch_outcome "$id" "$res" || die "the dispatch on $name failed: $(jq -r '.err // .out' <<<"$res" | tail -3)"
    jq -r '.out' <<<"$res" | tail -3
    echo "the worker runs on $name (attempt $attempt): steer, peek and close it from here"
  elif [[ -n "$clone" ]]; then
    echo "$name clones ${clone// / and } and sets it up first; the worker starts after that (its answer comes as an event)"
  else
    echo "$name took the dispatch but has not answered within 150s; its answer comes as an event"
  fi
}
# Is that answer a refusal, with nothing made there? (a pin to a machine without the checkout is a failure: 6)
node_refusal() { [[ "$2" == 5 || "$2" == 7 || ( "$2" == 6 && -n "$(meta "$1" node_placed)" ) ]]; } # <id> <rc>

# A dispatch's answer, once it comes: a note when it took, a failed when it did not.
node_dispatch_outcome() { # <id> <result json>
  local id="$1" rc; rc="$(jq -r '.rc // 1' <<<"$2")"
  if [[ "$rc" == 0 ]]; then return 0; fi
  # (refused before anything was made there, in an answer that came late, say after a clone: the next machine)
  if node_refusal "$id" "$rc"; then
    local why name; why="$(jq -r '.err // .out // ""' <<<"$2" | tr '\n' ' ' | cut -c1-300)"; name="$(node_name_of "$id")"
    [[ "$rc" != 7 ]] || place_prep_failed "$(meta "$id" node)" "$(place_remote "$(meta "$id" project)")" "$why"
    if [[ -n "$(meta "$id" node_placed)" ]]; then
      place_undo "$id"; log_event "$id" note "$name did not take it: $why; it is placed again"; node_again "$id"
    else
      meta_set "$id" dispatched ""; place_unhold "$id"
      log_event "$id" failed "$name did not take it: $why (dispatch it again)"
    fi
    return 1
  fi
  if [[ "$rc" == 8 ]]; then # (stopped, recalled or closed while the device prepared it: nothing was started)
    if [[ -z "$(meta "$id" closed)" && -n "$(meta "$id" dispatched)" ]]; then
      local name; name="$(node_name_of "$id")"; place_undo "$id"
      log_event "$id" note "stopped on $name before its worker started: not dispatched (dispatch it again)"
    fi
    return 1
  fi
  log_event "$1" failed "the dispatch on $(node_name_of "$id") did not start a worker: $(jq -r '(.err // "") + " " + (.out // "")' <<<"$2" | tr '\n' ' ' | cut -c1-300)"
  return 1
}

# Dispatches a task again by itself, beside the watch that calls it; a dispatch no machine takes is a failed event.
node_again() { # <id>
  (
    local out
    out="$(env -u CHARTROOM_TASK CHARTROOM_HOME="$CR_HOME" "$CR_BIN" dispatch "$1" 2>&1 </dev/null)" ||
      log_event "$1" failed "not started: $(grep -v '^[[:space:]]*$' <<<"$out" | tail -1 | sed 's/^chartroom: //' | cut -c1-400) (dispatch it again)"
  ) </dev/null >/dev/null 2>&1 3>&- &
}

declare -A NODE_LOOKED=()
# A working task whose device is lost (not heard from for CHARTROOM_NODE_LOST_MINUTES): one wake, and
# a note when it is back. Looked at twice a minute.
node_watch_lost() { # <id>
  (( SECONDS - ${NODE_LOOKED[$1]:--30} >= 30 )) || return 0
  NODE_LOOKED[$1]=$SECONDS
  local row st was; was="$(meta "$1" node_lost)"
  row="$(fleet_device_json "$(meta "$1" node)")"; st="$(jq -r '.status // "unknown"' <<<"$row")"
  if [[ "$st" == lost && -z "$was" && "$(state_of "$1")" == working ]]; then
    meta_set "$1" node_lost 1
    local msg; msg="stalled: $(node_name_of "$1") has not been heard from for $(jq -r '((.seen_age_s // 0) / 60 | floor)' <<<"$row") min; the worker and its work are there, and it carries on when that machine is back"
    watch_note_wake "$1" "$msg"
  elif [[ "$st" == online && -n "$was" ]]; then
    meta_set "$1" node_lost ""
    log_event "$1" note "$(node_name_of "$1") is heard from again"
  fi
}
node_watch() { # (each round of the brain's watch): a dispatch's answer that came after the dispatch
  node_watch_lost "$1"
  local cid f; cid="$(meta "$1" node_cmd)"; [[ -n "$cid" ]] || return 0
  f="$(fleet_dir)/results/$cid.json"; [[ -f "$f" ]] || return 0
  meta_set "$1" node_cmd ""
  local res; res="$(cat "$f")"; rm -f "$f"
  if node_dispatch_outcome "$1" "$res"; then place_hold "$1" "$(meta "$1" node)"; fi
}

# Its liveness, as the device said in its last heartbeat; unknown when the device is not heard.
node_live() {
  local row st w
  row="$(fleet_device_json "$(meta "$1" node)")"; st="$(jq -r '.status // "unknown"' <<<"$row")"
  if [[ "$st" != online && "$st" != stale ]]; then echo unknown; return; fi
  w="$(jq -r --arg k "$(node_home)/$1" '.tasks[$k] // empty' <<<"$row")"
  [[ "$w" =~ ^[a-z-]+$ ]] || w=not-started
  echo "$w"
}

node_need_online() { # <id> <what>
  local st; st="$(fleet_device_json "$(meta "$1" node)" | jq -r '.status // "unknown"')"
  [[ "$st" == online ]] || die "$2: $(node_name_of "$1") is $st, so it cannot be reached now (nothing was sent)"
}
node_cmd() { # <id> <type> <payload extras json> <seconds> -> the device's answer printed; its exit
  local id="$1" p rc=0 a; a="$(meta "$id" node_attempt)"
  p="$(jq -c --arg home "$(node_home)" --arg id "$id" --argjson a "${a:-0}" '. + {home: $home, id: $id, attempt: $a}' <<<"$3")"
  fleet_call "$(meta "$id" node)" "$2" "$p" "$4" || rc=$?
  (( rc != 124 )) || echo "not delivered: $(node_name_of "$id") did not take it within $4s; it was withdrawn" >&2
  return "$rc"
}

node_steer() { # <id> <msg>: with the files of this home its brief names, as they are now
  node_need_online "$1" "steer"
  local c; c="$(place_carry_json "$1" 2>/dev/null | jq -c '.files // []' 2>/dev/null)" || c='[]'
  node_cmd "$1" steer "$(jq -cn --arg t "$2" --argjson f "${c:-[]}" '{text: $t, files: $f}')" 60
}
node_stop() { node_need_online "$1" "stop"; node_cmd "$1" stop '{}' 30; }
# Takes a task back from its device and keeps the record: its worker stopped there, its branch home
# (as close brings it), its copy there closed; then it is not dispatched, and can be pinned and
# dispatched again (set <id> node=here). A dispatch still cloning or setting up is cancelled.
node_recall() { # <id>
  local id="$1" name; name="$(node_name_of "$id")"
  [[ -n "$(meta "$id" dispatched)" && -z "$(meta "$id" closed)" ]] || die "recall: $id is not dispatched"
  node_need_online "$id" "recall"
  node_cmd "$id" stop '{}' 30 >/dev/null 2>&1 || true
  # (a worker takes a moment to stop: its close is tried again while it says so; any other refusal is final)
  local i out rc
  for i in $(seq 1 15); do
    rc=0; out="$( ( node_close_task "$id" 0 ) 2>&1 )" || rc=$?
    (( rc != 0 )) && [[ "$out" == *"still running"* ]] && (( i < 15 )) || break
    sleep 2
  done
  printf '%s\n' "$out"
  (( rc == 0 )) || die "recall: $id is not taken back from $name (above); nothing here changed"
  place_undo "$id"
  log_event "$id" note "recalled from $name: not dispatched; pin it (chartroom set $id node=here) and dispatch it again"
  echo "recalled $id from $name: it is not dispatched now (chartroom set $id node=here, then chartroom dispatch $id)"
}
node_close() { node_stop "$1" >/dev/null 2>&1; } # (a session end, for remove: the record and worktree stay)
node_peek() { # <id> <n>
  local st; st="$(fleet_device_json "$(meta "$1" node)" | jq -r '"\(.status) (last heartbeat \(.seen_age_s // "?")s ago)"')"
  echo "== on $(node_name_of "$1"): $st"
  [[ "$st" == online* ]] || return 0
  node_cmd "$1" peek "$(jq -cn --argjson n "${2:-15}" '{n: $n}')" 30 | sed -nE '/^== (pane|screen|terminal)/,$p' || true
}
node_git() { # <id> <read-only git args...>: in the worker's worktree, there
  local id="$1"; shift; node_need_online "$id" "git"
  node_cmd "$id" git "$(jq -cn --args '{args: $ARGS.positional}' -- "$@")" 60
}
node_attach() {
  die "the worker of $1 runs on $(node_name_of "$1"): attach there (chartroom attach $1, with CHARTROOM_HOME set to its guest home: chartroom peek $1 prints it), or with your own hc link to it"
}
node_park() { return 1; }

# Takes back a dispatch the device has not answered.
node_withdraw() { # <id> <cmd id or "">
  [[ -n "$2" ]] || return 0
  fleet_withdraw "$(meta "$1" node)" "$2"; rm -f "$(fleet_dir)/results/$2.json"; meta_set "$1" node_cmd ""; place_unhold "$1"
}

# close, for a pinned task (cmd_close calls it first). Prints what happened; dies, deleting
# nothing, at the first step that does not hold.
node_close_task() { # <id> <discard 0|1>
  local id="$1" discard="$2" name kind branch project out sha have rc
  name="$(node_name_of "$id")"; kind="$(meta "$id" kind)"; branch="$(meta "$id" branch)"; project="$(meta "$id" project)"
  [[ -n "$(meta "$id" dispatched)" ]] || return 0
  # a revoked device is gone for good: the record closes here; what it held stays there
  if [[ "$(fleet_device_json "$(meta "$id" node)" | jq -r '.status // "unknown"')" == revoked ]]; then
    echo "$name is revoked: the record closes here, and anything of it on $name stays there"
    rm -f "$(node_map "$(node_home)" "$id")"; return 0
  fi
  node_need_online "$id" "close"
  # (a dispatch it has not answered, say one that clones first, is taken back: that answer no longer counts)
  local cid; cid="$(meta "$id" node_cmd)"
  sha=""
  if [[ "$kind" == ship && -n "$branch" ]]; then
    rc=0; out="$(node_cmd "$id" close "$(jq -cn --argjson d "$discard" '{phase: "bundle", discard: ($d == 1)}')" 300 2>&1)" || rc=$?
    # (3: the device never had it, say a dispatch it refused: nothing there to bring or close)
    if (( rc == 3 )); then echo "$name has nothing of $id"; rm -f "$(node_map "$(node_home)" "$id")"; node_withdraw "$id" "$cid"; return 0; fi
    (( rc == 0 )) || { printf 'chartroom: not closed: on %s: %s\n' "$name" "$out" >&2; exit 2; }
    sha="$(sed -n 's/^sha=\([0-9a-f]\{40\}\)$/\1/p' <<<"$out" | tail -1)"
    if [[ -n "$sha" ]]; then
      have="$(git -C "$project" rev-parse --verify --quiet "refs/heads/$branch" || true)"
      [[ "$have" == "$sha" ]] || die "not closed: the brain's $branch is ${have:-missing}, not $name's $sha (nothing deleted anywhere)"
      echo "branch $branch is on this machine at ${sha:0:12} (from $name)"
    else
      echo "$name: $branch has no commits of its own"
    fi
  fi
  rc=0; out="$(node_cmd "$id" close "$(jq -cn --argjson d "$discard" --arg s "$sha" '{phase: "close", discard: ($d == 1), sha: $s}')" 120 2>&1)" || rc=$?
  if (( rc == 3 )); then echo "$name has nothing of $id"; rm -f "$(node_map "$(node_home)" "$id")"; node_withdraw "$id" "$cid"; return 0; fi
  (( rc == 0 )) || { printf 'chartroom: not closed: on %s: %s\n' "$name" "$out" >&2; exit 2; }
  printf '%s\n' "$out" | sed "s/^/$name: /"
  log_event "$id" note "closed on $name"
  rm -f "$(node_map "$(node_home)" "$id")"
}

# ---------------------------------------------------------------- what a device pushes (the server's)

# chartroom fleet ingest events|files|permits|asks|bundle, in the task's home: one JSON document on
# stdin ({home, id, attempt, device, ...}), checked against the pin again here.
node_ingest_check() { # <json> -> sets NI_ID
  local in="$1" map
  NI_ID="$(jq -r '.id // ""' <<<"$in")"
  [[ "$NI_ID" =~ ^[a-z][a-z0-9_-]{0,31}$ ]] || fleet_fail 2 "the task id is malformed"
  task_exists "$NI_ID" || fleet_fail 3 "no task $NI_ID here"
  map="$(node_map "$(jq -r .home <<<"$in")" "$NI_ID")"
  [[ -f "$map" ]] || fleet_fail 3 "$NI_ID is not pinned to a device"
  jq -e --argjson x "$in" '.device == $x.device and .attempt == $x.attempt' "$map" >/dev/null ||
    fleet_fail 4 "$NI_ID is not this device's at that attempt (it was handed off or closed)"
}

# A line of a worker's log, as it wrote it: only the kinds a worker and its hooks write, and never
# what only the brain writes (an accept, a close).
CR_NODE_LINE_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z (progress|waiting|decision|blocked|done|failed|agent|note|steered|permit|exited): '

node_ingest() { # <events|files|permits|asks|bundle>
  local in; in="$(cat)"
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$in" || fleet_fail 2 "the body is not a JSON object"
  node_ingest_check "$in"
  local id="$NI_ID"
  case "$1" in
    events)
      local off got n i line kept=0
      off="$(meta "$id" node_off)"; off="${off:-0}"
      got="$(jq -r '.offset // -1' <<<"$in")"; n="$(jq -r '.lines | length' <<<"$in")"
      [[ "$got" =~ ^[0-9]+$ && "$n" =~ ^[0-9]+$ ]] || fleet_fail 2 "offset and lines[] are needed"
      if (( got > off )); then jq -cn --argjson o "$off" '{offset: $o, gap: true}'; return 0; fi
      for ((i = off - got; i < n; i++)); do
        line="$(jq -r --argjson i "$i" '.lines[$i] | tostring' <<<"$in")"
        if [[ "$line" =~ $CR_NODE_LINE_RE && "$line" != *$'\n'* && ! "$line" =~ \ note:\ (accepted|closed)$ && ! "$line" =~ \ note:\ closed\ \( ]]; then
          log_event_line "$id" "$line"; kept=$((kept + 1))
        fi
      done
      (( n > off - got )) && meta_set "$id" node_off "$((got + n))"
      jq -cn --argjson o "$(( got + n > off ? got + n : off ))" --argjson k "$kept" '{offset: $o, kept: $k}' ;;
    files)
      local name
      name="$(jq -r '.name // ""' <<<"$in")"
      [[ "$name" =~ ^(report\.md|plan\.md)$ ]] || fleet_fail 2 "only report.md and plan.md come from a device"
      jq -j '.content // ""' <<<"$in" >"$(tdir "$id")/.$name.incoming"
      (( $(wc -c <"$(tdir "$id")/.$name.incoming") <= 1048576 )) || { rm -f "$(tdir "$id")/.$name.incoming"; fleet_fail 2 "$name is over 1 MB"; }
      mv "$(tdir "$id")/.$name.incoming" "$(tdir "$id")/$name"
      stamp_changed; jq -cn '{ok: true}' ;;
    permits)
      local pid d; d="$(permit_tdir "$id")"; mkdir -p "$d"
      while IFS= read -r pid; do
        [[ "$pid" =~ ^p-[0-9a-f]{4,16}$ ]] || continue
        [[ -e "$d/$pid.json" ]] && continue
        if jq -c --arg p "$pid" '.cards[$p] | select(type == "object")' <<<"$in" >"$d/.$pid.incoming" 2>/dev/null && [[ -s "$d/.$pid.incoming" ]]; then
          mv "$d/.$pid.incoming" "$d/$pid.json"
        fi
        rm -f "$d/.$pid.incoming"
      done < <(jq -r '.cards // {} | keys[]' <<<"$in")
      stamp_changed; bell_ring "" watch; jq -cn '{ok: true}' ;;
    asks)
      # A typed card from the device's worker. The line is untrusted: it is rebuilt as this
      # task's worker before any write. Another task, the inbox, another poster, a card
      # normalize refuses, or a secret is not kept. `for` is this home's offset of the event
      # line the card was posted for, never the offset the device computed. A line that is
      # not here yet is refused so the device retries, even when the card is already here.
      # A later push of the same card updates that link. When that link moves, a withdraw
      # recorded via ask is cleared, and so is a withdraw recorded via done whose note names
      # this same event. An empty for_line does not clear a link or a withdraw. A new card
      # drops the device's log_off and is inserted once.
      local card qid line off for_id bytes posted have ans claim by at rebuilt msg kind
      card="$(jq -c 'if (.card | type) == "object" then .card else empty end' <<<"$in")"
      [[ -n "$card" ]] || fleet_fail 2 "a typed ask card is needed"
      bytes="$(printf '%s' "$card" | wc -c | tr -d ' ')"
      (( bytes <= CR_ASK_MAX )) || fleet_fail 2 "the card is over ${CR_ASK_MAX} bytes"
      qid="$(jq -r '.id // empty' <<<"$card")"
      [[ "$qid" =~ ^q-[0-9a-f]{4,}$ ]] || fleet_fail 2 "a typed ask card for this task is needed"
      line="$(jq -r '.for_line // empty' <<<"$in")"
      for_id=""
      if [[ -n "$line" ]]; then
        [[ "$line" =~ $CR_NODE_LINE_RE && "$line" != *$'\n'* ]] || fleet_fail 2 "for_line is one event line"
        off="$(ask_line_off "$id" "$line")"
        [[ -n "$off" ]] || fleet_fail 2 "the ask this card was posted for is not here yet"
        for_id="ev-${id}-${off}"
      fi
      claim="$(jq -r '.task // empty' <<<"$card")"
      if [[ -n "$claim" && "$claim" != "$id" ]]; then
        fleet_fail 2 "ask: a worker may post a typed ask only on its own task"
      fi
      if jq -e '.inbox == true' >/dev/null 2>&1 <<<"$card"; then
        fleet_fail 2 "ask: a worker may not post --inbox"
      fi
      by="$(jq -r '.asked_by // empty' <<<"$card")"
      if [[ -n "$by" && "$by" != worker ]]; then
        fleet_fail 2 "ask: it is not this task's worker"
      fi
      at="$(jq -r '.asked_at // empty' <<<"$card")"
      [[ -n "$at" ]] || at="$(now)"
      rebuilt="$(jq -c --arg task "$id" 'del(.inbox, .for, .asked_by, .log_off) | .task = $task' <<<"$card" 2>/dev/null)" ||
        fleet_fail 2 "a typed ask card is needed"
      # The brain's ingest is not a worker. The fence still runs as this task's worker,
      # and only for this command, so the rest of the ingest does not become one.
      if ! msg="$(CHARTROOM_TASK="$id" ask_worker_fence "$id" 0 2>&1)"; then
        fleet_fail 2 "${msg#chartroom: }"
      fi
      if ! card="$(ask_normalize "$qid" "$at" worker <<<"$rebuilt" 2>&1)"; then
        fleet_fail 2 "${card#chartroom: }"
      fi
      card="$(jq -c . <<<"$card" 2>/dev/null)" || fleet_fail 2 "a typed ask card is needed"
      if kind="$(relay_secret_kind "$card")"; then
        fleet_fail 2 "ask refused: the card looks like it holds $kind"
      fi
      jq -e '.type != null or any(.questions[]?; .type != null)' >/dev/null <<<"$card" ||
        fleet_fail 2 "a typed ask card for this task is needed"
      # ask_posted_card owns the file and the store. The comparison is the rebuilt card.
      # An id already held by a different card is a clash: nothing is written, and the
      # device mints a new id. An update sets .for only. It does not replace the card.
      posted="$(ask_posted_card "$qid" || true)"
      if [[ -n "$posted" ]] && ! ask_same_card "$posted" "$card"; then
        fleet_fail 4 "ask id $qid clashes with a different card"
      fi
      if [[ -n "$posted" ]]; then
        if [[ -n "$for_id" ]]; then
          have="$(jq -r '.for // empty' <<<"$posted")"
          if [[ "$have" != "$for_id" ]]; then
            posted="$(jq -c --arg f "$for_id" '.for = $f' <<<"$posted")"
            ask_card_write "$qid" "$posted" || fleet_fail 2 "the card could not be kept"
            ans="$(ask_answer_get "$qid" || true)"
            if [[ -n "$ans" ]] && jq -e --arg f "$for_id" '
              .withdrawn == true and (
                .via == "ask"
                or (.via == "done" and .note == ("superseded by the done " + $f))
              )' >/dev/null <<<"$ans"; then
              ask_answer_clear "$qid" || fleet_fail 2 "the card could not be kept"
            fi
          fi
        fi
        jq -cn '{ok: true, kept: false}'
        return 0
      fi
      card="$(jq -c --arg f "$for_id" 'if $f == "" then . else . + {for: $f} end' <<<"$card")"
      ask_card_write "$qid" "$card" || fleet_fail 2 "the card could not be kept"
      jq -cn '{ok: true, kept: true}' ;;
    bundle)
      local path branch sha project have
      path="$(jq -r '.path // ""' <<<"$in")"; branch="$(jq -r '.branch // ""' <<<"$in")"; sha="$(jq -r '.sha // ""' <<<"$in")"
      [[ "$branch" == "$(meta "$id" branch)" && -n "$branch" ]] || fleet_fail 4 "a bundle comes only for the task's own branch ($(meta "$id" branch))"
      [[ "$sha" =~ ^[0-9a-f]{40}$ && -f "$path" ]] || fleet_fail 2 "a bundle needs its file and its tip"
      project="$(meta "$id" project)"
      git -C "$project" bundle verify -q "$path" >/dev/null 2>&1 || fleet_fail 2 "the bundle does not verify against $project"
      # fast-forward only, into the task's own branch: never over work of the brain's
      git -C "$project" fetch -q "$path" "refs/heads/$branch:refs/heads/$branch" 2>/dev/null ||
        fleet_fail 4 "the brain's $branch cannot fast-forward to the device's (it has commits of its own)"
      have="$(git -C "$project" rev-parse --verify --quiet "refs/heads/$branch")"
      [[ "$have" == "$sha" ]] || fleet_fail 4 "after the fetch the brain's $branch is $have, not $sha"
      log_event "$id" note "branch $branch fetched from $(node_name_of "$id") at ${sha:0:12}"
      jq -cn --arg s "$sha" '{ok: true, sha: $s}' ;;
    *) fleet_fail 2 "fleet ingest: events, files, permits, asks or bundle" ;;
  esac
}

# An answer given here to a card a device's worker waits on goes to that device: the answer, the
# task's "always" patterns and its one-time pre-approvals (lib/permit.sh's files), written there
# only where nothing is yet (the first answer wins there too).
node_permit_sync() { # <id>
  local id="$1" files; files="$(permit_sync_files_json "$id")"
  [[ -n "$files" ]] || files='{}'
  node_cmd "$id" permit-sync "$(jq -cn --argjson f "$files" '{files: $f}')" 30 >/dev/null 2>&1 ||
    warn "the answer could not reach $(node_name_of "$id") now; it is sent again with the next answer"
}
