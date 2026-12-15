# shellcheck shell=bash
# sweep.sh - `chartroom sweep`: what the crew left running, and (with --apply) freeing the
# part of it that is safe to free. Nothing here is a daemon: the XO runs it now and then, and so,
# every CHARTROOM_AUTO_SWEEP_HOURS, do the app server for the homes on its machine (lib/app/server.py)
# and a device's agent for its guest homes (lib/guest.sh), each with a plain `sweep --apply`.
#
# It looks at this user's processes (ps, plus each one's working directory) against the
# home's task records, and sorts what it finds into four classes:
#   session  the agent chartroom started for a task (it, its launcher or wrapper passes the
#            agent the task's directory; or it is the agent in the task's worktree), the pane
#            shell it runs in, and everything under it
#   close    a done task (accepted by the commander; one still in review never closes here):
#            closeable when its worktree is clean and nothing on it is unlanded
#   orphan   a chartroom loop left behind: `watch`/`listen` whose session is gone (its nearest
#            real parent is init), a listener of a closed task, the retired web dashboard's server
#   daemon   anything else running from a task's worktree (dev servers, watchers, daemons:
#            found by working directory and argv, whatever the program), or from a chartroom
#            worktree path that no longer exists
# Apart from processes, it lists the leftovers of closed tasks: a task's branch still here whose
# work has landed since it closed (merged, on origin at that commit, or a merged PR at it: lib/core.sh
# task_branch_judge), with its worktree when that is still here and clean. --apply deletes them;
# a branch that has not landed is never touched.
# And it reads hc (lib/backends/hc.sh), whose terminals outlive what ran in them: a finished worker
# that cannot park is released (lib/park.sh: its session ends, its work stays), and a terminal no
# worker runs in any more (a closed task's, or the shell hc's keep left in place of an agent that
# ended) is ended with `hc kill` and `hc rm`, its screen kept in the task's pane.log. Only this
# home's tasks' terminals on this machine: never one without chartroom's labels, never another
# machine's (sweep_hc_strays_json).
#
# Each item's action is `apply` (the safe set --apply acts on), `human` (the reason says why
# not) or `keep` (in-flight work, or too fresh to judge; counted, never listed). The rules
# are in lib/sweep.jq. --apply closes through `chartroom close` (which refuses a dirty
# worktree), stops sessions of closed tasks, kills the rest of the safe set (TERM, then KILL
# after 5s), and logs every act to $CHARTROOM_HOME/sweep.log and the task's events.log.

CR_SWEEP_FINISHED='review|done|failed|stopped-silent|closed'

sweep_log() { printf '%s %s\n' "$(now)" "${*//$'\n'/ }" >>"$CR_HOME/sweep.log"; }

# A directory as given and physically (symlinks resolved), one per line, unique.
sweep_forms() { # <path>
  local p="${1%/}" q
  [[ -n "$p" ]] || return 0
  printf '%s\n' "$p"
  q="$(cd "$p" 2>/dev/null && pwd -P)" && [[ -n "$q" && "$q" != "$p" ]] && printf '%s\n' "$q"
  return 0
}

# This user's live processes, one TSV line each: pid ppid age_s cpu_s pcpu rss_kb tty args
# (tty "-" when it has none: bash's read would merge empty tab-separated fields).
# Only POSIX ps columns (macOS and procps agree on them); etime and time are
# [[dd-]hh:]mm:ss, and macOS writes time as mm:ss.cc. Zombies are left out.
sweep_ps() {
  ps -ww -A -o pid=,ppid=,uid=,etime=,time=,pcpu=,rss=,tty=,stat=,args= 2>/dev/null | awk -v me="$(id -u)" '
    function secs(t,   d, n, a) {
      d = 0
      if (index(t, "-")) { d = substr(t, 1, index(t, "-") - 1); t = substr(t, index(t, "-") + 1) }
      n = split(t, a, ":")
      if (n == 3) return int(d * 86400 + a[1] * 3600 + a[2] * 60 + a[3])
      if (n == 2) return int(d * 86400 + a[1] * 60 + a[2])
      return int(d * 86400 + a[1])
    }
    $3 == me && $9 !~ /^Z/ {
      s = $0
      for (i = 1; i <= 9; i++) sub(/^[ \t]*[^ \t]+/, "", s)
      sub(/^[ \t]+/, "", s); gsub(/\t/, " ", s)
      tty = ($8 ~ /^(\?+|-)$/) ? "-" : $8
      printf "%s\t%s\t%d\t%d\t%s\t%s\t%s\t%s\n", $1, $2, secs($4), secs($5), $6, $7, tty, s
    }'
}

# Working directories: "pid<TAB>cwd" for this user's processes. /proc where there is one
# (Linux, WSL; a deleted directory reads "<path> (deleted)"), else one lsof call (macOS
# keeps the old path of a deleted directory). Prints nothing when neither works.
sweep_cwds() {
  local l
  if [[ -e /proc/self/cwd ]]; then
    # shellcheck disable=SC2012 # ls -l is the one portable way to read many links in one call
    ls -l /proc/[0-9]*/cwd 2>/dev/null | sed -nE 's#^.* /proc/([0-9]+)/cwd -> (.*)$#\1\t\2#p'
    return 0
  fi
  l="$(bin_of lsof)"; [[ -z "$l" && -x /usr/sbin/lsof ]] && l=/usr/sbin/lsof
  [[ -n "$l" ]] || return 0
  "$l" -a -d cwd -u "$(id -u)" -Fpn 2>/dev/null | awk '/^p/ { p = substr($0, 2) } /^n/ { print p "\t" substr($0, 2) }'
  return 0
}

# Directories under which a process with no task of its own is still chartroom's: the home's
# worktrees/<repo>/<name> and each task project's .worktrees/(chartroom|cap)_<name>.
# Prints "<prefix><TAB><layout>" (layout: home | project).
sweep_root_prefixes() {
  local f p
  while IFS= read -r f; do printf '%s/worktrees/\thome\n' "$f"; done < <(sweep_forms "$CR_HOME")
  task_meta_files
  local metas=("${TASK_METAS[@]+"${TASK_METAS[@]}"}")
  [[ ${#metas[@]} -gt 0 ]] || return 0
  while IFS= read -r p; do
    while IFS= read -r f; do printf '%s/.worktrees/\tproject\n' "$f"; done < <(sweep_forms "$p")
  done < <(jq -r 'select((.joined // "") != "1") | .project // empty' "${metas[@]}" | sort -u)
}

# The process snapshot, one record per process with fields separated by \x1f (a tab would
# merge empty fields in read): pid ppid age cpu pcpu rss tty cwd root root_gone args. root is
# the chartroom worktree directory the cwd lies in (empty when it is in none), root_gone
# whether that directory no longer exists. sweep_procs_to_json makes it JSON.
sweep_procs_json() {
  local tmp pid ppid age cpu pcpu rss tty args cwd pre lay rest root gone
  local -A cwd_of=()
  local prefixes=() layouts=()
  tmp="$(mktemp)"
  sweep_ps >"$tmp"
  while IFS=$'\t' read -r pid cwd; do [[ -n "$pid" ]] && cwd_of[$pid]="$cwd"; done < <(sweep_cwds)
  while IFS=$'\t' read -r pre lay; do prefixes+=("$pre"); layouts+=("$lay"); done < <(sweep_root_prefixes)
  local i n
  # (CHARTROOM_SWEEP_ONLY_UNDER, the tests' only: just the processes whose directory or command
  # line lies under it, so a process another test left on the machine is never one of theirs)
  local only="${CHARTROOM_SWEEP_ONLY_UNDER:-}" only_p=""
  [[ -z "$only" ]] || only_p="$(cd "$only" 2>/dev/null && pwd -P || printf '%s' "$only")"
  while IFS=$'\t' read -r pid ppid age cpu pcpu rss tty args; do
    cwd="${cwd_of[$pid]:-}"; root=""; gone=0
    if [[ "$cwd" == *" (deleted)" ]]; then cwd="${cwd% (deleted)}"; gone=1; fi
    if [[ -n "$only" && "$cwd" != "$only"* && "$cwd" != "$only_p"* && "$args" != *"$only"* && "$args" != *"$only_p"* ]]; then
      # A user systemd/launchd can adopt the test's orphans without living under its
      # temp directory. Keep that supervisor as context for orphaned in sweep.jq;
      # it is neither a chartroom loop nor a task worker and cannot be a target.
      case "${args%% *}" in systemd|*/systemd|init|*/init|launchd|*/launchd) ;; *) continue ;; esac
    fi
    for ((i = 0; i < ${#prefixes[@]}; i++)); do
      pre="${prefixes[$i]}"
      [[ "$cwd" == "$pre"* ]] || continue
      rest="${cwd#"$pre"}"
      if [[ "${layouts[$i]}" == home ]]; then
        n="${rest%%/*}"; rest="${rest#"$n"}"; rest="${rest#/}"
        [[ -n "$n" && -n "${rest%%/*}" ]] && root="$pre$n/${rest%%/*}"
      else
        n="${rest%%/*}"
        [[ "$n" == chartroom_?* || "$n" == cap_?* ]] && root="$pre$n"
      fi
      [[ -n "$root" ]] && break
    done
    [[ -n "$root" && $gone -eq 0 && ! -d "$root" ]] && gone=1
    printf '%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\n' "$pid" "$ppid" "$age" "$cpu" "$pcpu" "$rss" "${tty#-}" "$cwd" "$root" "$gone" "$args"
  done <"$tmp"
  rm -f "$tmp"
}

sweep_procs_to_json() {
  jq -R -s -c '[split("\n")[] | select(length > 0) | split("\u001f")
    | {pid: (.[0] | tonumber), ppid: (.[1] | tonumber), age: (.[2] | tonumber), cpu: (.[3] | tonumber),
       pcpu: (.[4] | tonumber? // 0), rss: (.[5] | tonumber? // 0), tty: .[6], cwd: .[7], root: .[8],
       root_gone: (.[9] == "1"), args: (.[10:] | join(" "))}]'
}

# Is everything on this done task landed and its worktree clean, so closing it loses nothing?
# Prints {ok, reason, later}: later = it would close but finished less than
# CHARTROOM_SWEEP_SETTLE_MINUTES ago, so the XO sees its report before it leaves `status`.
# Never fetches: "landed" is judged against the local copy of the task's base ref.
sweep_check_out() { jq -cn --argjson ok "$1" --arg r "$2" --argjson later "${3:-false}" '{ok: $ok, reason: $r, later: $later}'; }
sweep_close_check() { # <id> <live>
  local id="$1" live="$2" wt project branch base kind tips=() t n dirty done_at age
  wt="$(meta "$id" worktree)"; project="$(meta "$id" project)"; branch="$(meta "$id" branch)"
  base="$(meta "$id" base)"; kind="$(meta "$id" kind)"
  [[ -n "$project" && -d "$project" ]] || { sweep_check_out false "its project ${project:-(none)} is not on this machine"; return; }
  if [[ "$live" =~ ^(working|running|blocked|in-session)$ ]]; then sweep_check_out false "it reported done, but its agent is still $live"; return; fi
  if [[ -n "$wt" && -d "$wt" ]]; then
    if ! dirty="$(git -C "$wt" status --porcelain 2>/dev/null)"; then sweep_check_out false "its worktree $wt is not a readable git worktree"; return; fi
    if [[ -n "$dirty" ]]; then sweep_check_out false "uncommitted changes in its worktree ($(grep -c . <<<"$dirty") path(s))"; return; fi
    t="$(git -C "$wt" rev-parse --verify --quiet HEAD 2>/dev/null || true)"; [[ -n "$t" ]] && tips+=("$t")
  fi
  if [[ "$kind" == ship && -n "$branch" ]]; then
    t="$(git -C "$project" rev-parse --verify --quiet "refs/heads/$branch" 2>/dev/null || true)"; [[ -n "$t" ]] && tips+=("$t")
  fi
  if [[ ${#tips[@]} -gt 0 ]]; then
    if [[ -z "$base" ]] || ! git -C "$project" rev-parse --verify --quiet "$base^{commit}" >/dev/null 2>&1; then
      sweep_check_out false "its base ${base:-(none)} is not a ref in $project, so sweep cannot tell whether it landed"; return
    fi
    n="$(git -C "$project" rev-list --count "${tips[@]}" --not "$base" 2>/dev/null || echo "?")"
    if [[ "$n" != 0 ]]; then sweep_check_out false "$n commit(s) not in $base (unpushed or unmerged)"; return; fi
  fi
  events_path "$id"
  done_at="$(awk '$2 == "done:" { t = $1 } END { print t }' "$EVENTS_PATH")"
  age="$(jq -n --arg t "$done_at" '($t | fromdateiso8601? // 0) as $d | if $d == 0 then 0 else (now - $d | floor) end')"
  local settle; settle="$(cfg SWEEP_SETTLE_MINUTES '' 60)"
  if (( age < settle * 60 )); then sweep_check_out true "reported done $((age / 60))m ago; sweep waits ${settle}m so its report is seen first" true; return; fi
  sweep_check_out true "worktree clean, nothing outside ${base:-its base}"
}

# Every task, with what the rules need: state and liveness (status_rows), the task's
# directories, its worktree when sweep may attribute processes to it (never a joined
# session's own directory), how long it has been idle, herdr's view of its agent, and for a
# done task the close check.
sweep_tasks_json() {
  task_meta_files
  local metas=("${TASK_METAS[@]+"${TASK_METAS[@]}"}")
  [[ ${#metas[@]} -gt 0 ]] || { echo '[]'; return 0; }
  local rows base homes ids id st live runner extra='{}' herdr='null'
  # (removed tasks too: their processes are theirs, never orphans; lib/marks.sh)
  rows="$(CR_STATUS_REMOVED=1 status_rows --all | jq -s -c 'map({key: .id, value: {state, live, last_at}}) | from_entries')"
  homes="$(sweep_forms "$CR_HOME" | jq -R -s -c 'split("\n") | map(select(length > 0))')"
  base="$(jq -n -c --argjson rows "$rows" --argjson homes "$homes" '
    def canon: {"codex": "headless:codex", "herdr-claude": "herdr:claude", "herdr-codex": "herdr:codex"}[.] // .;
    [inputs | . as $m | ($rows[$m.id] // {}) as $r
     | (($m.backend // "") | canon) as $b
     | (($m.worktree // "") | rtrimstr("/")) as $w
     | {id: $m.id, title: ($m.title // ""), state: ($r.state // "unknown"), live: ($r.live // "-"),
        backend: (if $b == "" then "auto" else $b end), runner: ($b | split(":")[0]),
        project: (($m.project // "") | rtrimstr("/") | split("/") | last), kind: ($m.kind // ""),
        joined: (($m.joined // "") == "1"), pid: (($m.pid // "") | tonumber? // null),
        herdr_tab: ($m.herdr_tab // null),
        dirs: [$homes[] | . + "/tasks/" + $m.id],
        # Sweep attributes processes to a worktree chartroom made for this task (its name ends in
        # the id), never to a joined session own directory or the project checkout itself.
        wt: (if ($m.joined // "") == "1" or $w == "" or $w == (($m.project // "") | rtrimstr("/")) or ($w | split("/") | last | endswith($m.id) | not)
             then "" else $w end),
        idle: ((($r.last_at // $m.updated // $m.created // "") | fromdateiso8601? // null) as $t | if $t then (now - $t | floor) else 0 end)}]' "${metas[@]}")"
  # herdr: one `agent list` when it answers, else `agent get` per finished herdr task; nothing at
  # all while no herdr server runs (herdr_up).
  if [[ -n "$(bin_of herdr)" ]] && herdr_up; then
    herdr="$(herdr agent list 2>/dev/null | jq -c '[.result.agents[]? | select(.name != null) | {key: .name, value: {tab: .tab_id, status: .agent_status}}] | from_entries' 2>/dev/null || true)"
    [[ -n "$herdr" ]] || herdr='null'
  fi
  local herdr_get='{}' close='{}' r
  while IFS=$'\t' read -r id st live runner; do
    if [[ "$runner" == herdr && "$herdr" == null && -n "$(bin_of herdr)" ]] && herdr_up; then
      r="$(herdr agent get "$id" 2>/dev/null | jq -c '.result.agent | {tab: .tab_id, status: .agent_status}' 2>/dev/null || true)"
      [[ -n "$r" ]] && herdr_get="$(jq -c --arg id "$id" --argjson r "$r" '.[$id] = $r' <<<"$herdr_get")"
    fi
    if [[ "$st" == "done" ]]; then
      close="$(jq -c --arg id "$id" --argjson r "$(sweep_close_check "$id" "$live")" '.[$id] = $r' <<<"$close")"
    fi
  done < <(jq -r --arg fin "^($CR_SWEEP_FINISHED)$" '.[] | select((.state | test($fin)) and (.joined | not)) | [.id, .state, .live, .runner] | @tsv' <<<"$base")
  [[ "$herdr" == null ]] && herdr="$herdr_get"
  jq -c --argjson herdr "$herdr" --argjson close "$close" \
    'map(. + {herdr: (if .runner == "herdr" then ($herdr[.id] // null) else null end), close: ($close[.id] // null)})' <<<"$base"
}

# Every other registered home (lib/homes.sh): its directories (as given and physically), its
# task ids and the worktrees they record, as {homes, ids, wts}. Their work is theirs to sweep:
# this home's sweep neither acts on it nor asks about it.
sweep_others_json() {
  local here name p metas out='{"homes":[],"ids":[],"wts":[]}' tasks
  here="$(phys_dir "$CR_HOME")"
  shopt -s nullglob
  while IFS=$'\t' read -r name p; do
    [[ -d "$p" && "$(phys_dir "$p")" != "$here" ]] || continue
    mapfile -d '' -t metas < <(task_meta_files_of "$p"); tasks='[]'
    [[ ${#metas[@]} -gt 0 ]] && tasks="$(jq -s -c 'map({id, wt: ((.worktree // "") | rtrimstr("/"))})' "${metas[@]}")"
    out="$(jq -c --argjson forms "$(sweep_forms "$p" | jq -R -s -c 'split("\n") | map(select(length > 0))')" --argjson t "$tasks" \
      '.homes += $forms | .ids += [$t[].id] | .wts += [$t[].wt | select(. != "")]' <<<"$out")"
  done < <(homes_entries)
  printf '%s\n' "$out"
}

# herdr's panes as [{pane, tab, cwd, agent}] (one call; [] without herdr or on an older one).
sweep_herdr_panes() {
  local r=""
  [[ -n "$(bin_of herdr)" ]] && herdr_up && r="$(herdr pane list 2>/dev/null | jq -c '[.result.panes[]? | {pane: .pane_id, tab: .tab_id, cwd: ((.foreground_cwd // .cwd // "") | rtrimstr("/")), agent: (.agent // null)}]' 2>/dev/null || true)"
  printf '%s\n' "${r:-[]}"
}

# hc terminals of this home's tasks that no worker runs in any more, beyond the ones the release
# pass sees to (lib/park.sh: a task's recorded terminal, after the grace). These are what piles
# up in `hc ls`: [{task, terminal, kind, action, reason}], kind closed (its task is closed) or
# shell (the shell hc's keep left in place of an agent that ended, under a terminal the task no
# longer records), action apply or skip (a bare shell someone is using: on screen in Herdr, or
# with a command running in it). Only a live terminal on this machine (no "/" in its address)
# that carries this workspace's label and names a task of this home: a terminal with no
# chartroom labels (the commander's own) is never listed, and neither is another machine's.
# Nothing while no core answers: any hc command would start one.
sweep_hc_strays_json() {
  local a j state ws task pid tab ours kind action reason line rows=()
  { [[ -n "$(hc_bin)" ]] && sock_answers "$(hc_socket)"; } || { echo '[]'; return 0; }
  while IFS= read -r a; do
    [[ -n "$a" && "$a" != */* ]] || continue
    j="$(hcx get "$a" --json 2>/dev/null)" || continue
    IFS=$'\x1f' read -r state ws task pid tab ours < <(jq -r '(.labels // {}) as $l | ($l["chartroom.task"] // "") as $t
      | [(.state // ""), ($l["chartroom.workspace"] // ""), $t, (.pid // "" | tostring), ($l["herdr.tab"] // ""),
         (any((.argv // [])[]; tostring | endswith("/tasks/" + $t + "/launch.sh")) | tostring)] | join("\u001f")' <<<"$j" 2>/dev/null) || continue
    [[ "$state" == live && "$ws" == "$CR_WORKSPACE" && -n "$task" && "$task" != */* ]] || continue
    task_exists "$task" || continue
    is_joined "$task" && continue
    if [[ -n "$(meta "$task" closed)" ]]; then kind=closed reason="its task is closed"
    elif [[ "$a" == "$(meta "$task" hc_terminal)" || "$ours" == true ]]; then continue
    else kind=shell reason="a shell hc left in place of an agent that ended, in a terminal its task no longer uses"; fi
    action=apply
    if [[ "$ours" != true ]]; then
      line=""; [[ "$pid" =~ ^[0-9]+$ ]] && line="$(release_procs "$pid" shell | grep -m1 '^busy ' || true)"
      if [[ ! "$pid" =~ ^[0-9]+$ ]]; then action=skip reason="hc gives no process for it, so sweep cannot tell whether it is in use"
      elif [[ -n "$line" ]]; then line="${line#busy }"; action=skip reason="a command runs in it: $(park_tool_cmd "${line#* }") (pid ${line%% *})"
      elif hc_tab_on_screen "$tab"; then action=skip reason="it is on screen in Herdr"; fi
    fi
    rows+=("$(jq -cn --arg t "$task" --arg a "$a" --arg k "$kind" --arg ac "$action" --arg r "$reason" \
      '{task: $t, terminal: $a, kind: $k, action: $ac, reason: $r}')")
  done < <(hcx ls --json --label "chartroom.workspace=$CR_WORKSPACE" 2>/dev/null | jq -r '.terminals[]?.address // empty' 2>/dev/null || true)
  printf '%s\n' "${rows[@]+"${rows[@]}"}" | jq -s -c .
}

# --apply's part for them, listed again now: the screen to the task's pane.log, then hc kill and
# hc rm, so the terminal ends through hc and keep has nothing to put a shell in place of.
sweep_hc_strays_apply() { # -> [{task, terminal, kind, action, reason, result}]
  local id a kind action reason i st rows=() row
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    IFS=$'\x1f' read -r id a kind action reason < <(jq -r '[.task, .terminal, .kind, .action, .reason] | join("\u001f")' <<<"$row")
    if [[ "$action" != apply ]]; then rows+=("$row"); continue; fi
    hcx read "$a" --lines 2000 >>"$(tdir "$id")/pane.log" 2>/dev/null || true
    hcx kill "$a" >/dev/null 2>&1 || true
    st=live
    for i in $(seq 1 20); do
      st="$(hcx get "$a" --json 2>/dev/null | jq -r '.state // "gone"' 2>/dev/null || true)"; st="${st:-gone}"
      [[ "$st" == live ]] || break; sleep 0.25
    done
    if [[ "$st" == live ]]; then
      sweep_log "hc terminal did not end: $id $a ($kind)"
      rows+=("$(jq -c '.result = "failed: the terminal did not end"' <<<"$row")"); continue
    fi
    [[ "$st" != finished ]] || hcx rm "$a" >/dev/null 2>&1 || true
    log_event "$id" note "sweep: ended hc terminal $a ($reason); its screen is in pane.log"
    sweep_log "ended hc terminal: $id $a ($kind): $reason"
    rows+=("$(jq -c '.result = "ended"' <<<"$row")")
  done < <(sweep_hc_strays_json | jq -c '.[]')
  printf '%s\n' "${rows[@]+"${rows[@]}"}" | jq -s -c .
}

# The leftovers of closed tasks: [{task, branch, project, sha, worktree, action, reason}], action
# apply (landed: --apply deletes it, and first its clean worktree when that is still here) or
# keep (not landed, or its worktree has uncommitted changes).
sweep_leftovers_json() {
  task_meta_files
  local metas=("${TASK_METAS[@]+"${TASK_METAS[@]}"}") id wt action reason rows=()
  [[ ${#metas[@]} -gt 0 ]] || { echo '[]'; return 0; }
  while IFS= read -r id; do
    wt="$(meta "$id" worktree)"
    if [[ -n "$wt" && -d "$wt" ]] && [[ -n "$(git -C "$wt" status --porcelain 2>/dev/null || echo '?')" ]]; then
      task_branch_judge "$id"
      [[ "$JUDGE" != none ]] || continue
      action=keep reason="its worktree $wt is still here, with uncommitted changes"
    else
      [[ -n "$wt" && -d "$wt" ]] || wt=""
      task_branch_judge "$id" "$wt"
      [[ "$JUDGE" != none ]] || continue
      if [[ "$JUDGE" == landed ]]; then action=apply reason="landed: $LANDED_WHY"; else action=keep reason="${JUDGE_LINE#* kept (}"; reason="${reason%)}"; fi
    fi
    rows+=("$(jq -cn --arg t "$id" --arg b "$JUDGE_BRANCH" --arg p "$JUDGE_PROJECT" --arg s "$JUDGE_SHA" --arg w "$wt" --arg a "$action" --arg r "$reason" \
      '{task: $t, branch: $b, project: ($p | split("/") | last), sha: $s, worktree: (if $w == "" then null else $w end), action: $a, reason: $r}')")
  done < <(jq -r 'select((.closed // "") != "" and (.joined // "") != "1") | .id' "${metas[@]}")
  printf '%s\n' "${rows[@]+"${rows[@]}"}" | jq -s -c .
}

# --apply's part for them, each judged again now: the clean worktree removed, then the branch.
sweep_leftovers_apply() { # <plan-json> -> [{task, branch, result}]
  local id wt out rc project rows=()
  while IFS=$'\t' read -r id wt; do
    project="$(meta "$id" project)"
    if [[ -n "$wt" && -d "$wt" ]]; then
      if ! git -C "$project" worktree remove "$wt" >/dev/null 2>&1; then
        rows+=("$(jq -cn --arg t "$id" --arg r "skipped: its worktree $wt would not come off cleanly" '{task: $t, result: $r}')"); continue
      fi
      log_event "$id" note "sweep: removed its leftover worktree $wt (clean)"; sweep_log "removed worktree: $id $wt"
    fi
    rc=0; out="$(task_branch_prune "$id")" || rc=$?
    if (( rc == 0 )); then log_event "$id" note "sweep: $out"; sweep_log "deleted: $id $out"
      rows+=("$(jq -cn --arg t "$id" '{task: $t, result: "deleted"}')")
    else rows+=("$(jq -cn --arg t "$id" --arg r "skipped: ${out:-no branch}" '{task: $t, result: $r}')"); fi
  done < <(jq -r '.leftovers[]? | select(.action == "apply") | [.task, (.worktree // "")] | @tsv' <<<"$1")
  printf '%s\n' "${rows[@]+"${rows[@]}"}" | jq -s -c .
}

# Open cold-review tasks whose parent is already closed: [{task, parent, state, project, action,
# reason}], action apply (no open ask: --apply stops if running and closes it with its worktree)
# or skip (has an open ask on it: left alone).
sweep_orphan_reviews_json() {
  task_meta_files
  local metas=("${TASK_METAS[@]+"${TASK_METAS[@]}"}") id parent proj st action reason rows=()
  local inbox="" cards="" shorts="" candidates=() entry
  [[ ${#metas[@]} -gt 0 ]] || { echo '[]'; return 0; }
  while IFS=$'\t' read -r id parent proj; do
    [[ -n "$id" && -n "$parent" ]] || continue
    task_exists "$parent" || continue
    [[ -n "$(meta "$parent" closed)" ]] || continue
    candidates+=("$id"$'\t'"$parent"$'\t'"$proj")
  done < <(jq -r 'select((.closed // "") == "" and (.review_of // "") != "") | [.id, .review_of, ((.project // "") | rtrimstr("/") | split("/") | last)] | @tsv' "${metas[@]}" 2>/dev/null || true)
  (( ${#candidates[@]} > 0 )) || { echo '[]'; return 0; }
  inbox="$(inbox_items_json)"; cards="$(asks_json)"; shorts="$(short_ids_json)"
  for entry in "${candidates[@]}"; do
    IFS=$'\t' read -r id parent proj <<<"$entry"
    st="$(state_of "$id")"
    if task_open_ask_reason "$id" "$inbox" "$cards" "$shorts" review_close; then
      action=skip reason="$TASK_OPEN_ASK"
    elif task_open_ask_reason "$parent" "$inbox" "$cards" "$shorts" desk_only; then
      action=skip reason="parent $TASK_OPEN_ASK"
    else
      action=apply reason="parent $parent is already closed"
    fi
    rows+=("$(jq -cn --arg t "$id" --arg p "$parent" --arg s "$st" --arg pr "$proj" --arg a "$action" --arg r "$reason" \
      '{task: $t, parent: $p, state: $s, project: $pr, action: $a, reason: $r}')")
  done
  printf '%s\n' "${rows[@]+"${rows[@]}"}" | jq -s -c .
}

# --apply's part for orphan cold reviews: re-check open asks now (both on the review and on its
# closed parent), stop if running, close with its worktree, and record the result per task.
sweep_orphan_reviews_apply() { # <plan-json> -> [{task, result}]
  local plan="$1" id parent inbox cards shorts rc out rows=() targets=() entry
  while IFS=$'\t' read -r id parent; do
    [[ -n "$id" ]] && targets+=("$id"$'\t'"$parent")
  done < <(jq -r '.orphan_reviews[]? | select(.action == "apply") | [.task, .parent] | @tsv' <<<"$plan")
  (( ${#targets[@]} > 0 )) || { echo '[]'; return 0; }
  inbox="$(inbox_items_json)"; cards="$(asks_json)"; shorts="$(short_ids_json)"
  for entry in "${targets[@]}"; do
    IFS=$'\t' read -r id parent <<<"$entry"
    if task_open_ask_reason "$id" "$inbox" "$cards" "$shorts" review_close; then
      rows+=("$(jq -cn --arg t "$id" --arg r "skipped: $TASK_OPEN_ASK" '{task: $t, result: $r}')")
      continue
    fi
    if task_open_ask_reason "$parent" "$inbox" "$cards" "$shorts" desk_only; then
      rows+=("$(jq -cn --arg t "$id" --arg r "skipped: parent $TASK_OPEN_ASK" '{task: $t, result: $r}')")
      continue
    fi
    rc=0; out="$(stop_and_close_review "$id" "sweep: parent $parent is already closed" 2>&1)" || rc=$?
    if (( rc == 0 )); then
      sweep_log "closed orphan review: $id (parent $parent is already closed)"
      rows+=("$(jq -cn --arg t "$id" '{task: $t, result: "closed"}')")
    else
      sweep_log "close orphan review failed: $id (exit $rc): $out"
      rows+=("$(jq -cn --arg t "$id" --arg r "failed: $(tr '\n' ' ' <<<"$out" | cut -c1-200)" '{task: $t, result: $r}')")
    fi
  done
  printf '%s\n' "${rows[@]+"${rows[@]}"}" | jq -s -c .
}

# Refresh cached landed status (including origin fetch and merged PR lookup via gh) for open ship
# tasks in review. Kept off status_rows' read path so board/app/status stay fast; called by
# sweep --apply alongside sweep_leftovers_apply (sharing LANDED_SEEN per project).
sweep_refresh_landed_reviews() {
  task_meta_files
  local metas=("${TASK_METAS[@]+"${TASK_METAS[@]}"}") id f_proj f_branch f_base f_bsha
  [[ ${#metas[@]} -gt 0 ]] || return 0
  while IFS=$'\t' read -r id f_proj f_branch f_base f_bsha; do
    [[ -n "$id" ]] || continue
    [[ "$(state_of "$id")" == review ]] || continue
    task_landed_cached "$id" --refresh "${f_proj#:}" "${f_branch#:}" "${f_base#:}" "${f_bsha#:}"
  done < <(jq -r 'select((.closed // "") == "" and (.kind // "") == "ship" and ((.joined // "") | tostring) != "1" and (.review_of // "") == "")
    | [.id, (":" + (.project // "")), (":" + (.branch // "")), (":" + (.base // "")), (":" + (.base_sha // ""))] | @tsv' "${metas[@]}" 2>/dev/null || true)
}

# Idle worktree disk hygiene:
#   1. Stale worktree TTL (CHARTROOM_SWEEP_WORKTREE_TTL_DAYS, default 7; 0 disables):
#      non-working tasks idle >= TTL days with no live processes whose worktree is clean
#      (or is a cold review) have their worktree released while keeping branch + task records.
#   2. Idle dep stripping (CHARTROOM_SWEEP_PRUNE_DEPS_HOURS, default 48; 0 disables):
#      non-working tasks idle >= N hours with no live processes have regenerable dependency/build
#      directories (node_modules, .next, .nuxt, .turbo, dist, target) removed from their worktree.
CR_SWEEP_DEP_DIRS=(node_modules .next .nuxt .turbo dist target)
sweep_disk_hygiene_json() { # <tasks-json> <procs-json>
  local tasks="$1" procs="$2" dep_h ttl_d dep_s ttl_s rows=() id st live wt idle review_of proj
  dep_h="$(cfg SWEEP_PRUNE_DEPS_HOURS '' 48)"
  ttl_d="$(cfg SWEEP_WORKTREE_TTL_DAYS '' 7)"
  [[ "$dep_h" =~ ^[0-9]+$ ]] || dep_h=48
  [[ "$ttl_d" =~ ^[0-9]+$ ]] || ttl_d=7
  (( dep_h > 0 || ttl_d > 0 )) || { echo '[]'; return 0; }
  dep_s=$((dep_h * 3600))
  ttl_s=$((ttl_d * 86400))
  local busy_wts
  busy_wts="$(jq -r '[.[] | .root | select(. != null and . != "")] | unique[]' <<<"$procs" 2>/dev/null || true)"
  while IFS=$'\t' read -r id st live wt idle; do
    [[ -n "$id" && -n "$wt" && -d "$wt" ]] || continue
    [[ "$live" =~ ^(working|running|blocked|in-session)$ ]] && continue
    [[ -n "$busy_wts" ]] && grep -Fqx -- "$wt" <<<"$busy_wts" && continue
    review_of="$(meta "$id" review_of)"
    proj="$(meta "$id" project)"
    # 1. Stale worktree TTL: clean worktree (or read-only cold review) idle >= ttl_d days
    if (( ttl_d > 0 && idle >= ttl_s )); then
      if [[ -n "$review_of" ]] || [[ -z "$(git -C "$wt" status --porcelain 2>/dev/null || echo '?')" ]]; then
        rows+=("$(jq -cn --arg t "$id" --arg w "$wt" --arg p "${proj##*/}" --arg a "release_worktree" \
          --arg r "idle $((idle / 86400))d >= ${ttl_d}d TTL (${review_of:+cold review, }clean worktree)" \
          '{task: $t, worktree: $w, project: $p, action: $a, reason: $r}')")
        continue
      fi
    fi
    # 2. Idle dep stripping: regenerable dep/build dirs in worktrees idle >= dep_h hours
    if (( dep_h > 0 && idle >= dep_s )); then
      local found=() d
      for d in "${CR_SWEEP_DEP_DIRS[@]}"; do
        [[ -d "$wt/$d" ]] && found+=("$d")
      done
      if (( ${#found[@]} > 0 )); then
        local dirs_csv; dirs_csv="$(IFS=,; echo "${found[*]}")"
        rows+=("$(jq -cn --arg t "$id" --arg w "$wt" --arg p "${proj##*/}" --arg a "prune_deps" --arg d "$dirs_csv" \
          --arg r "idle $((idle / 3600))h >= ${dep_h}h ($dirs_csv)" \
          '{task: $t, worktree: $w, project: $p, action: $a, dirs: ($d | split(",")), reason: $r}')")
      fi
    fi
  done < <(jq -r \
    '.[] | select((.state | test("^(review|done|failed|stopped-silent|parked)$")) and (.joined | not) and .wt != "") | [.id, .state, .live, .wt, (.idle | tostring)] | @tsv' <<<"$tasks" 2>/dev/null || true)
  printf '%s\n' "${rows[@]+"${rows[@]}"}" | jq -s -c .
}

sweep_disk_hygiene_apply() { # <plan-json> -> [{task, action, result}]
  local plan="$1" id wt act dirs_csv proj rows=() d
  while IFS=$'\t' read -r id wt act dirs_csv; do
    [[ -n "$id" && -n "$wt" && -d "$wt" ]] || continue
    proj="$(meta "$id" project)"
    if [[ "$act" == release_worktree ]]; then
      if [[ -z "$(meta "$id" review_of)" && -n "$(git -C "$wt" status --porcelain 2>/dev/null || echo '?')" ]]; then
        rows+=("$(jq -cn --arg t "$id" --arg a "$act" '{task: $t, action: $a, result: "skipped: worktree is now dirty"}')")
        continue
      fi
      if [[ -n "$proj" && -d "$proj" ]]; then
        git -C "$proj" worktree remove --force "$wt" >/dev/null 2>&1 || { rm -rf "$wt" 2>/dev/null || true; git -C "$proj" worktree prune >/dev/null 2>&1 || true; }
      else
        rm -rf "$wt" 2>/dev/null || true
      fi
      if [[ ! -d "$wt" ]]; then
        meta_set "$id" worktree ""
        log_event "$id" note "sweep: released stale worktree $wt (branch and records kept)"
        sweep_log "released worktree: $id $wt"
        rows+=("$(jq -cn --arg t "$id" --arg a "$act" '{task: $t, action: $a, result: "released"}')")
      else
        rows+=("$(jq -cn --arg t "$id" --arg a "$act" '{task: $t, action: $a, result: "failed: could not remove worktree"}')")
      fi
    elif [[ "$act" == prune_deps ]]; then
      local removed=()
      IFS=, read -r -a dlist <<<"$dirs_csv"
      for d in "${dlist[@]+"${dlist[@]}"}"; do
        [[ -n "$d" && -d "$wt/$d" ]] || continue
        rm -rf "${wt:?}/$d" 2>/dev/null && removed+=("$d")
      done
      if (( ${#removed[@]} > 0 )); then
        local rcsv; rcsv="$(IFS=,; echo "${removed[*]}")"
        log_event "$id" note "sweep: pruned idle deps ($rcsv) in $wt"
        sweep_log "pruned deps: $id ($rcsv)"
        rows+=("$(jq -cn --arg t "$id" --arg a "$act" '{task: $t, action: $a, result: "pruned"}')")
      else
        rows+=("$(jq -cn --arg t "$id" --arg a "$act" '{task: $t, action: $a, result: "already gone"}')")
      fi
    fi
  done < <(jq -r '.disk_hygiene[]? | [.task, .worktree, .action, ((.dirs // []) | join(","))] | @tsv' <<<"$plan")
  printf '%s\n' "${rows[@]+"${rows[@]}"}" | jq -s -c .
}

# One plan: the snapshot classified (lib/sweep.jq). <close-failed> is a JSON array of task
# ids whose close failed in this run, so nothing of theirs counts as safe.
# .parkable: the workers at rest that --apply parks (lib/park.sh); their sessions are left to that.
# .releasable: the finished workers that cannot park, which --apply releases (lib/park.sh, release).
# .hc_strays: hc terminals no worker runs in any more (sweep_hc_strays_json).
sweep_plan() { # [close-failed-json]
  local procs tasks parkable releasable hygiene
  procs="$(sweep_procs_json | sweep_procs_to_json)"
  tasks="$(sweep_tasks_json)"
  parkable="$(park_due_json)"
  releasable="$(release_due_json)"
  hygiene="$(sweep_disk_hygiene_json "$tasks" "$procs")"
  jq -n -c --argjson procs "$procs" --argjson tasks "$tasks" --argjson panes "$(sweep_herdr_panes)" \
    --argjson homes "$(sweep_forms "$CR_HOME" | jq -R -s -c 'split("\n") | map(select(length > 0))')" \
    --argjson self "$$" --argjson idle "$((CR_SWEEP_IDLE_HOURS * 3600))" \
    --argjson failed "${1:-[]}" --argjson others "$(sweep_others_json)" --argjson parkable "$parkable" --argjson releasable "$releasable" \
    -f "$CR_ROOT/lib/sweep.jq" | jq -c --argjson p "$parkable" --argjson rl "$releasable" --argjson hs "$(sweep_hc_strays_json)" --argjson l "$(sweep_leftovers_json)" --argjson orph "$(sweep_orphan_reviews_json)" --argjson dh "$hygiene" '.parkable = $p | .releasable = $rl | .hc_strays = $hs | .leftovers = $l | .orphan_reviews = $orph | .disk_hygiene = $dh'
}

# Kill pids (TERM, then KILL whatever is still there after 5s), but only those whose argv is
# still what the plan saw: a pid reused since the snapshot is left alone. Prints
# "<pid><TAB><result>" per pid.
sweep_kill() { # <pid<TAB>args>... on stdin
  local pid args now_args i left=() p
  local -A want=() res=()
  while IFS=$'\t' read -r pid args; do [[ -n "$pid" ]] && want[$pid]="$args"; done
  [[ ${#want[@]} -gt 0 ]] || return 0
  for pid in "${!want[@]}"; do
    now_args="$(ps -ww -o args= -p "$pid" 2>/dev/null | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' || true)"
    if [[ -z "$now_args" ]]; then res[$pid]="already gone"
    elif [[ "$now_args" != "$(sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' <<<"${want[$pid]}")" ]]; then res[$pid]="skipped: pid now runs something else"
    elif kill -TERM "$pid" 2>/dev/null; then left+=("$pid")
    else res[$pid]="failed: kill refused"; fi
  done
  for i in $(seq 1 50); do
    p=(); for pid in "${left[@]+"${left[@]}"}"; do pid_alive "$pid" && p+=("$pid"); done
    left=("${p[@]+"${p[@]}"}"); [[ ${#left[@]} -eq 0 ]] && break
    sleep 0.1
  done
  for pid in "${left[@]+"${left[@]}"}"; do kill -KILL "$pid" 2>/dev/null || true; done
  [[ ${#left[@]} -gt 0 ]] && sleep 0.5
  for pid in "${!want[@]}"; do
    [[ -n "${res[$pid]:-}" ]] && { printf '%s\t%s\n' "$pid" "${res[$pid]}"; continue; }
    if [[ " ${left[*]-} " == *" $pid "* ]]; then
      if pid_alive "$pid"; then printf '%s\tfailed: still running after KILL\n' "$pid"; else printf '%s\tkilled (KILL after 5s)\n' "$pid"; fi
    else printf '%s\tkilled\n' "$pid"; fi
  done
}

# --apply: closes first (through `chartroom close`, which refuses a dirty worktree), then
# herdr tabs of closed tasks, then a fresh plan (the closes changed what is safe) whose
# process kills run at once. Prints the final plan with a `result` on every item acted on.
sweep_apply() { # <plan-json>
  local plan="$1" id out rc failed='[]' results='{}' tab st r line parked=() released=()
  # 0. park the workers at rest (lib/park.sh): they resume on steer or attach, so this is safe
  while IFS= read -r line; do
    [[ "$line" == parked\ * ]] || continue
    id="${line#parked }"; id="${id%% *}"; parked+=("$id"); sweep_log "parked: $id"
  done < <(park_due)
  # 0b. release the finished workers that cannot park (lib/park.sh): their work stays, and a
  #     dispatch starts a fresh worker
  while IFS= read -r line; do
    [[ "$line" == released\ * ]] || continue
    id="${line#released }"; id="${id%% *}"; released+=("$id"); sweep_log "released: $id"
  done < <(release_due)
  # 1. close done tasks that are clean and landed (re-checked now, not trusted from the plan)
  while IFS= read -r id; do
    r="$(sweep_close_check "$id" "$(status_rows --id "$id" | jq -r .live)")"
    if [[ "$(jq -r '.ok and (.later | not)' <<<"$r")" != true ]]; then
      failed="$(jq -c --arg id "$id" '. + [$id]' <<<"$failed")"
      results="$(jq -c --arg k "close:$id" --arg v "skipped: $(jq -r .reason <<<"$r")" '.[$k] = $v' <<<"$results")"; continue
    fi
    rc=0; out="$(CHARTROOM_HOME="$CR_HOME" "$CR_BIN" close "$id" 2>&1)" || rc=$?
    if [[ $rc -eq 0 ]]; then
      log_event "$id" note "sweep: closed (done, $(jq -r .reason <<<"$r"))"
      sweep_log "closed: $id ($(jq -r .reason <<<"$r"))"
      results="$(jq -c --arg k "close:$id" '.[$k] = "closed"' <<<"$results")"
    else
      failed="$(jq -c --arg id "$id" '. + [$id]' <<<"$failed")"
      sweep_log "close failed: $id (exit $rc): $out"
      results="$(jq -c --arg k "close:$id" --arg v "failed: $(tr '\n' ' ' <<<"$out" | cut -c1-200)" '.[$k] = $v' <<<"$results")"
    fi
  done < <(jq -r '.items[] | select(.class == "close" and .action == "apply") | .task' <<<"$plan")
  # 1b. closed tasks' landed leftovers: their clean worktrees, then their branches
  local leftover_results; leftover_results="$(sweep_leftovers_apply "$plan")"
  # 1c. orphan cold reviews whose parent is already closed (skips any with an open ask)
  local orphan_review_results; orphan_review_results="$(sweep_orphan_reviews_apply "$plan")"
  # 1c2. disk hygiene: release stale clean/review worktrees (>= TTL) and prune idle worktree deps
  local hygiene_results; hygiene_results="$(sweep_disk_hygiene_apply "$plan")"
  # 1d. refresh landed cache (origin fetch + merged PRs via gh) for open ship tasks in review
  sweep_refresh_landed_reviews
  # 2. herdr sessions of closed tasks: close the tab, but only the one herdr says the task's
  #    agent runs in (the plan carries it only when that matches the recorded tab)
  while IFS=$'\t' read -r id tab; do
    herdr_up || continue
    st="$(herdr agent get "$id" 2>/dev/null | jq -r '.result.agent.tab_id // empty' 2>/dev/null || true)"
    [[ -n "$tab" && "$st" == "$tab" ]] || continue
    if herdr tab close "$tab" >/dev/null 2>&1; then
      log_event "$id" note "sweep: closed its herdr tab $tab (task closed)"; sweep_log "stopped: $id herdr tab $tab"
      results="$(jq -c --arg k "tab:$id" '.[$k] = "herdr tab closed"' <<<"$results")"
    fi
  done < <(jq -r '.items[] | select(.class == "session" and .action == "apply" and .herdr_tab != null) | [.task, .herdr_tab] | @tsv' <<<"$plan")
  #    and leftover herdr panes in a closed task's worktree (re-read: still there, same cwd)
  local pane wt cwd
  while IFS=$'\t' read -r id pane wt; do
    herdr_up || continue
    cwd="$(herdr pane get "$pane" 2>/dev/null | jq -r '.result.pane | (.foreground_cwd // .cwd // "")' 2>/dev/null || true)"
    [[ -n "$wt" && ( "$cwd" == "$wt" || "$cwd" == "$wt"/* ) ]] || continue
    if herdr pane close "$pane" >/dev/null 2>&1; then
      log_event "$id" note "sweep: closed a leftover herdr pane $pane in its worktree (task closed)"; sweep_log "stopped: $id herdr pane $pane"
      results="$(jq -c --arg k "tab:$id" '.[$k] = "herdr pane closed"' <<<"$results")"
    fi
  done < <(jq -r '.items[] | select(.class == "session" and .action == "apply") | .task as $t | .worktree as $w | .herdr_panes[]? | [$t, ., $w] | @tsv' <<<"$plan")
  # 2b. hc terminals no worker runs in any more (listed again now: the closes above ended some).
  #     Before the kills below, so a terminal ends through hc and not by its processes dying,
  #     which is what hc's keep answers with a shell.
  local stray_results; stray_results="$(sweep_hc_strays_apply)"
  # 3. a fresh plan (the closes changed what is safe); kill its safe process set at once
  local final kills what reason res pids
  final="$(sweep_plan "$failed")"
  kills="$(jq -r '[.items[] | select(.action == "apply" and .class != "close") | .procs[]] | unique_by(.pid) | .[] | [.pid, .args] | @tsv' <<<"$final" | sweep_kill)"
  # Every result goes on its item. Closes come from the first plan, and so does a session that
  # its task's close or herdr tab close already ended (it is gone from the fresh plan).
  final="$(jq -c --argjson plan "$plan" --argjson results "$results" --arg kills "$kills" '
    ($kills | split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: .[1]}) | from_entries) as $k
    | def ok: startswith("killed") or . == "already gone";
    ([.items[] | select(.class == "session") | .task]) as $live
    | .applied = true
    | .items = ([$plan.items[] | select(.class == "close")]
        + [$plan.items[] | select(.class == "session" and .action == "apply") | . as $s | select(any($live[]; . == $s.task) | not)
             | if ($results["tab:" + .task] // null) then .result = "stopped (herdr tab closed)"
               elif ($results["close:" + .task] // "") == "closed" then .result = "stopped (its task was closed)"
               else empty end]
        + [.items[] | select(.class != "close")])
    | .items |= map(
        if .result then .
        elif .class == "close" and .action == "apply" then .result = ($results["close:" + .task] // "not run")
        elif .action == "apply" then
          ([.procs[] | $k[.pid | tostring] // "not run"]) as $r
          | .result = (if all($r[]; ok) then
                (if .class == "session" then (if ($results["tab:" + (.task // "")] // null) then "stopped (herdr tab closed)" else "stopped" end) else "killed" end)
              else ($r | map(select(ok | not)) | unique | join("; ")) end)
        else . end)
    | ([.items[] | select(.action == "apply" and (.result | test("^(closed|stopped|killed)")))]) as $done
    | .summary.apply = {sessions: ([$done[] | select(.class == "session")] | length), closes: ([$done[] | select(.class == "close")] | length),
        orphans: ([$done[] | select(.class == "orphan")] | length), daemons: ([$done[] | select(.class == "daemon")] | length),
        processes: ([$done[].pids[]] | unique | length), rss_kb: ([$done[].rss_kb] | add // 0),
        pcpu: ([$done[].pcpu] | add // 0 | . * 10 | round / 10), cpu_s: ([$done[].cpu_s] | add // 0)}
    | .summary.human = ([.items[] | select(.action == "human" or ((.result // "") | test("^(failed|skipped|not run)"))) | .task // "pid \(.pids[0])"] | unique | length)' <<<"$final")"
  final="$(printf '%s\n' "${parked[@]+"${parked[@]}"}" | jq -R -s -c --argjson f "$final" '$f + {parked: (split("\n") | map(select(length > 0)))}')"
  final="$(printf '%s\n' "${released[@]+"${released[@]}"}" | jq -R -s -c --argjson f "$final" --argjson hs "$stray_results" '$f + {released: (split("\n") | map(select(length > 0))), hc_strays: $hs}')"
  final="$(jq -c --argjson plan "$plan" --argjson lr "$leftover_results" --argjson orr "$orphan_review_results" --argjson dhr "$hygiene_results" '
    ($lr | map({key: .task, value: .result}) | from_entries) as $r
    | ($orr | map({key: .task, value: .result}) | from_entries) as $or_res
    | ($dhr | map({key: "\(.task):\(.action)", value: .result}) | from_entries) as $dh_res
    | .leftovers = [$plan.leftovers[]? | if .action == "apply" then .result = ($r[.task] // "not run") else . end]
    | .orphan_reviews = [$plan.orphan_reviews[]? | if .action == "apply" then .result = ($or_res[.task] // "not run") else . end]
    | .disk_hygiene = [$plan.disk_hygiene[]? | .result = ($dh_res["\(.task):\(.action)"] // "not run")]' <<<"$final")"
  while IFS=$'\t' read -r id what reason res pids; do
    sweep_log "$res: ${id:+$id }$what (pid $pids): $reason"
    [[ -n "$id" && "$res" =~ ^(stopped|killed) ]] && log_event "$id" note "sweep: $res $what (pid $pids): $reason"
  done < <(jq -r '.items[] | select(.action == "apply" and .class != "close") | [.task // "", .what, .reason, .result, (.pids | map(tostring) | join(","))] | @tsv' <<<"$final")
  printf '%s\n' "$final"
}

cmd_sweep() {
  local json=0 apply=0 verbose=0
  CR_SWEEP_IDLE_HOURS="$(cfg SWEEP_IDLE_HOURS '' 24)"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --json) json=1; shift ;;
      --apply) apply=1; shift ;;
      --verbose|-v) verbose=1; shift ;;
      --idle-hours) [[ $# -ge 2 ]] || die "--idle-hours needs a number"; CR_SWEEP_IDLE_HOURS="$2"; shift 2 ;;
      *) die "sweep: unknown arg $1 (usage: chartroom sweep [--apply] [--verbose|--json] [--idle-hours N] [--all-homes])" ;;
    esac
  done
  [[ "$CR_SWEEP_IDLE_HOURS" =~ ^[0-9]+$ ]] || die "--idle-hours (CHARTROOM_SWEEP_IDLE_HOURS) must be a whole number of hours"
  [[ "$(cfg SWEEP_SETTLE_MINUTES '' 60)" =~ ^[0-9]+$ ]] || die "CHARTROOM_SWEEP_SETTLE_MINUTES must be a whole number of minutes"
  [[ -d "$CR_HOME/tasks" ]] || die "no chartroom home at $CR_HOME ($CR_HOME_SOURCE); pass the right one as CHARTROOM_HOME=<path>"
  local plan
  plan="$(sweep_plan)"
  if [[ $apply -eq 1 ]]; then
    plan="$(sweep_apply "$plan")"
    store_upkeep
    sweep_log "sweep: $(jq -r '.summary | "freed \(.apply.processes) process(es), \(.apply.rss_kb) kB RSS; closed \(.apply.closes) task(s); needs a human: \(.human)"' <<<"$plan")"
  fi
  plan="$(jq -c --argjson load "$(sweep_load_json)" --arg home "$CR_HOME" --argjson idle "$CR_SWEEP_IDLE_HOURS" \
    '{home: $home, applied: (.applied // false), at: (now | todate), idle_hours: $idle, load: $load} + .' <<<"$plan")"
  if [[ $json -eq 1 ]]; then jq . <<<"$plan"; else sweep_print "$plan" "$verbose"; fi
}

# Machine load: the 1/5/15-minute averages and the CPU count.
sweep_load_json() {
  local l="" c
  if [[ -r /proc/loadavg ]]; then l="$(cut -d' ' -f1-3 /proc/loadavg)"
  else l="$(sysctl -n vm.loadavg 2>/dev/null | tr -d '{}' || true)"; fi
  [[ -n "${l// /}" ]] || l="$(uptime 2>/dev/null | sed -nE 's/.*load averages?: *//p' | tr -d ',' || true)"
  c="$(getconf _NPROCESSORS_ONLN 2>/dev/null || true)"
  jq -n -c --arg l "$l" --arg c "$c" '{avg: ($l | split(" ") | map(select(length > 0) | tonumber?) | if length == 3 then . else null end), cpus: ($c | tonumber? // null)}'
}

# The report, for a person (or an agent that should spend few tokens on it). By default:
# one summary line, then the items that need a human, one short line each (at most 10).
# --verbose first lists the safe set by class with each item's processes, age, CPU and RSS.
# shellcheck disable=SC2016 # jq, not shell
CR_SWEEP_FMT='
  def dur: (. // 0 | floor) as $s
    | if $s < 60 then "\($s)s" elif $s < 3600 then "\($s / 60 | floor)m"
      elif $s < 86400 then "\($s / 3600 | floor)h\($s % 3600 / 60 | floor)m"
      else "\($s / 86400 | floor)d\($s % 86400 / 3600 | floor)h" end;
  def mem: (. // 0) as $k | if $k < 1024 then "\($k)K" elif $k < 1048576 then "\($k / 1024 | floor)M" else "\($k / 1048576 * 10 | round / 10)G" end;
  def cut($n): if length > $n then .[0:$n - 1] + "…" else . end;
  def failed: (.result // "") | test("^(failed|skipped|not run)");'
sweep_print() { # <plan-json> <verbose: 0|1>
  local plan="$1" verbose="${2:-0}" cls title head
  if [[ "$verbose" == 1 ]]; then
    for cls in close session orphan daemon; do
      case "$cls" in
        close) title="Done tasks to close (clean, nothing unlanded)"; head="ACTION TASK PROJECT IDLE WHY" ;;
        session) title="Sessions of finished tasks"; head="ACTION TASK STATE BACKEND PROCS UP CPU %CPU RSS WHY" ;;
        orphan) title="Orphaned chartroom processes"; head="ACTION PID WHAT PROCS UP CPU %CPU RSS WHY" ;;
        daemon) title="Dev processes in finished or missing worktrees"; head="ACTION PID TASK WHAT PROCS UP CPU %CPU RSS WHY" ;;
      esac
      [[ "$(jq --arg c "$cls" '[.items[] | select(.class == $c and .action == "apply")] | length' <<<"$plan")" -gt 0 ]] || continue
      printf '%s\n' "$title"
      jq -r --arg c "$cls" --arg head "$head" "$CR_SWEEP_FMT"'
        ($head | split(" ") | @tsv),
        (.applied as $applied | .items[] | select(.class == $c and .action == "apply")
         | (if $applied then (.result // "not run") else {"close": "close", "session": "stop", "orphan": "kill", "daemon": "kill"}[.class] end) as $a
         | if $c == "close" then [$a, .task, .project, (.age_s | dur), .reason]
           elif $c == "session" then [$a, .task, .state, .backend, (.pids | length), (.age_s | dur), (.cpu_s | dur), .pcpu, (.rss_kb | mem), .reason]
           elif $c == "orphan" then [$a, .pids[0], .what, (.pids | length), (.age_s | dur), (.cpu_s | dur), .pcpu, (.rss_kb | mem), .reason]
           else [$a, .pids[0], (.task // "-"), .what, (.pids | length), (.age_s | dur), (.cpu_s | dur), .pcpu, (.rss_kb | mem), .reason] end
         | map(tostring) | @tsv)' <<<"$plan" | table | sed 's/^/  /'
      echo
    done
  fi
  if [[ "$verbose" == 1 && "$(jq '[.leftovers[]?] | length' <<<"$plan")" -gt 0 ]]; then
    echo "Branches of closed tasks (deleted only once landed)"
    jq -r '(["ACTION", "TASK", "PROJECT", "BRANCH", "WHY"] | @tsv),
      (.applied as $applied | .leftovers[] | [(if .action == "keep" then "keep" elif $applied then (.result // "not run") else "delete" end), .task, .project, .branch, .reason] | @tsv)' <<<"$plan" | table | sed 's/^/  /'
    echo
  fi
  if [[ "$verbose" == 1 && "$(jq '[.hc_strays[]?] | length' <<<"$plan")" -gt 0 ]]; then
    echo "hc terminals no worker runs in any more"
    jq -r '(["ACTION", "TASK", "TERMINAL", "WHY"] | @tsv),
      (.applied as $applied | .hc_strays[] | [(if .action == "skip" then "skip" elif $applied then (.result // "not run") else "end" end), .task, .terminal, .reason] | @tsv)' <<<"$plan" | table | sed 's/^/  /'
    echo
  fi
  jq -r --argjson verbose "$verbose" "$CR_SWEEP_FMT"'
    .summary as $s | $s.apply as $a
    | (.applied // false) as $applied | ((if $applied then .parked else .parkable end) // []) as $pk
    | ([.items[] | select(.action == "human" or failed) | .why = (if failed then .result else .reason end)]
       | group_by(.task // "pid \(.pids[0] // "?")")) as $h
    # 1. the summary line
    | "sweep (\(if .applied then "applied" else "dry run" end)): "
      + (if .applied then "freed " else "safe to free " end)
      + ([(if $a.closes > 0 then "\($a.closes) done task(s) \(if .applied then "closed" else "to close" end)" else empty end),
          (if $a.sessions > 0 then "\($a.sessions) session(s)" else empty end),
          (if $a.orphans > 0 then "\($a.orphans) orphaned loop(s)" else empty end),
          (if $a.daemons > 0 then "\($a.daemons) dev process tree(s)" else empty end),
          (if ($pk | length) > 0 then "\($pk | length) idle worker(s) \(if $applied then "parked" else "to park" end)" else empty end),
          (((if $applied then .released else .releasable end) // []) | length) as $rl
          | (if $rl > 0 then "\($rl) finished worker(s) \(if $applied then "released" else "to release" end)" else empty end),
          ([.hc_strays[]? | select(.action == "apply" and (if $applied then .result == "ended" else true end))] | length) as $hs
          | (if $hs > 0 then "\($hs) dead hc terminal(s) \(if $applied then "ended" else "to end" end)" else empty end),
          ([.leftovers[]? | select(.action == "apply" and (if $applied then .result == "deleted" else true end))] | length) as $lb
          | (if $lb > 0 then "\($lb) landed branch(es) of closed tasks \(if $applied then "deleted" else "to delete" end)" else empty end),
          ([.orphan_reviews[]? | select(.action == "apply" and (if $applied then .result == "closed" else true end))] | length) as $or_n
          | (if $or_n > 0 then "\($or_n) orphan review(s) \(if $applied then "closed" else "to close" end)" else empty end),
          ([.disk_hygiene[]? | select(.action == "release_worktree" and (if $applied then .result == "released" else true end))] | length) as $dh_wt
          | (if $dh_wt > 0 then "\($dh_wt) stale worktree(s) \(if $applied then "released" else "to release" end)" else empty end),
          ([.disk_hygiene[]? | select(.action == "prune_deps" and (if $applied then .result == "pruned" else true end))] | length) as $dh_dep
          | (if $dh_dep > 0 then "\($dh_dep) idle worktree(s) deps \(if $applied then "pruned" else "to prune" end)" else empty end)] | if length > 0 then join(", ") else "nothing" end)
      + (if $a.processes > 0 then " = \($a.processes) proc(s), \($a.rss_kb | mem) RSS, \($a.pcpu)% CPU" else "" end)
      + "; needs a human: \($h | length); left alone: \($s.kept) proc(s) of live work"
      + "; load \(if .load.avg then (.load.avg | map(tostring) | join(" ")) else "?" end)\(if .load.cpus then " on \(.load.cpus) CPUs" else "" end)",
    # 2. what needs a human, one short line each
    ($h | if length > 0 then
        ((if $verbose == 1 then .[] else .[0:10][] end)
         | (first(.[] | select(.class == "close")) // .[0]) as $head
         | ([.[] | .pids[]] | unique | length) as $n
         | ([.[] | .rss_kb] | add // 0) as $rss
         | "  [\($head.task // "pid \($head.pids[0] // "?")")] "
           + ((map(.why) | unique | join("; ")) + (if $n > 0 then " (holds \($n) proc(s), \($rss | mem))" else "" end)
              | if $verbose == 1 then . else cut(150) end)),
        (if $verbose != 1 and length > 10 then "  … \(length - 10) more: chartroom sweep --verbose" else empty end)
      else empty end),
    # 3. orphan cold reviews whose parent is already closed
    (if ((.orphan_reviews // []) | length) > 0 then
       "Orphan cold reviews (parent already closed):",
       (.orphan_reviews[]
        | (if .action == "skip" then "skipped"
           elif $applied then (.result // "not run")
           else "close" end) as $act
        | "  \($act)  \(.task)  (parent \(.parent): \(.reason))")
     else empty end)' <<<"$plan"
}

# ---------------------------------------------------------------- the automatic sweep
# How often `sweep --apply` runs by itself, in seconds (0: never): CHARTROOM_AUTO_SWEEP_HOURS,
# whole hours, 6 unless set. CHARTROOM_AUTO_SWEEP_SECONDS (the tests' only) says it in seconds
# instead. Fails, printing nothing, on a value that is no whole number.
auto_sweep_seconds() {
  local s h; s="$(cfg AUTO_SWEEP_SECONDS '' '')"
  if [[ -n "$s" ]]; then [[ "$s" =~ ^[0-9]+$ ]] || return 1; printf '%s' "$s"; return 0; fi
  h="$(cfg AUTO_SWEEP_HOURS '' 6)"
  [[ "$h" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "$((h * 3600))"
}

# What one home's `sweep --apply` printed, as the one line worth logging: nothing when it freed
# nothing, else its summary without the machine's load ("freed 1 stale worktree(s) released;
# needs a human: 0").
auto_sweep_line() { # <output>
  local l; l="$(sed -n '1p' <<<"$1")"
  [[ "$l" == "sweep (applied): freed "* && "$l" != "sweep (applied): freed nothing;"* ]] || return 0
  l="${l#sweep (applied): }"; printf '%s' "${l%%; left alone:*}"
}

# The last pass, as its runner left it in <file> (line 1: when it began, or when the timer first
# started, in epoch seconds; line 2: what it did, empty before the first pass). For doctor.
auto_sweep_doctor() { # <file> <who runs it> [why that runner is not running]
  local s at="" did="" every
  s="$(auto_sweep_seconds)" || { echo "sweep:    CHARTROOM_AUTO_SWEEP_HOURS is not a whole number of hours: the automatic sweep is off"; return 0; }
  if (( s == 0 )); then echo "sweep:    automatic sweep off (CHARTROOM_AUTO_SWEEP_HOURS=0); chartroom sweep --all-homes --apply does it by hand"; return 0; fi
  if (( s % 3600 == 0 )); then every="$((s / 3600))h"; else every="${s}s"; fi
  if [[ -n "${3:-}" ]]; then echo "sweep:    automatic every $every (CHARTROOM_AUTO_SWEEP_HOURS), but $2 runs it and $3"; return 0; fi
  [[ ! -f "$1" ]] || { at="$(sed -n '1p' "$1")"; did="$(sed -n '2p' "$1")"; }
  if [[ -n "$did" ]]; then did="last pass $did"
  elif [[ "$at" =~ ^[0-9]+$ ]]; then did="first pass due $(jq -rn --argjson t "$((at + s))" '$t | todate')"
  else did="no pass yet"; fi
  echo "sweep:    automatic every $every by $2 (CHARTROOM_AUTO_SWEEP_HOURS; 0 turns it off); $did"
}
