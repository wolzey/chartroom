# shellcheck shell=bash
# second-mate.sh - the per-home Second Mate service (Stage 2): handles routine wakes so the
# First Mate (XO) stays focused on the commander.
#
# Architecture:
#   - Runs on the brain (one service per opted-in home, CHARTROOM_SECOND_MATE=on|shadow).
#   - Subscribes to the wake stream via `chartroom watch --role second-mate` on its own cursor
#     (.watch-cursor.second-mate) plus a committed watermark (.watch-cursor.second-mate.committed)
#     updated only after a task's wake batch has been handled or escalated.
#   - Fast-escalates forbidden permit classes and plan-gate decisions in <50 ms with 0 LLM calls.
#   - Selects the first healthy agent from CHARTROOM_SECOND_MATE_AGENTS (claude,codex,agy,grok),
#     retrying immediately on the next agent if a runtime usage/rate-limit error occurs.
#   - Uses fast single-turn structured JSON judgment (no Bash tools granted to the LLM) across all
#     4 agents for permit triage and fallback runs, executing validated actions through bin/chartroom
#     under CHARTROOM_SECOND_MATE_RUN=1; keeps multi-turn `claude -p` tool-use (with PreToolUse
#     sandbox) for complex non-permit wakes.
#   - Writes escalations (`es-xxxx`) to the home's mailbox so the First Mate wakes immediately
#     (including client homes over brain_watch1 and SQLite store homes).
#   - Heartbeats every CHARTROOM_SECOND_MATE_HEARTBEAT (15 s) to second-mate/heartbeat.json; if
#     it stays stopped or stale (>45 s) for CHARTROOM_SECOND_MATE_DOWN_SECONDS (300), sleep not
#     counted, the XO's watch wakes with [second-mate down], rewinds its cursor to
#     .watch-cursor.second-mate.committed, rescans open permits, and falls back to the full stream
#     with zero silent drops.

second_mate_dir() { printf '%s/second-mate' "$CR_HOME"; }
second_mate_heartbeat_file() { printf '%s/heartbeat.json' "$(second_mate_dir)"; }
second_mate_audit_file() { printf '%s/audit.ndjson' "$(second_mate_dir)"; }
second_mate_pidfile() { printf '%s/service.pid' "$(second_mate_dir)"; }
second_mate_run_lock_dir() { printf '%s/run.lock' "$(second_mate_dir)"; }
second_mate_watch_pidfile() { printf '%s/watch.pid' "$(second_mate_dir)"; }
second_mate_logfile() { printf '%s/service.log' "$(second_mate_dir)"; }
second_mate_cursor_file() { printf '%s/.watch-cursor.second-mate' "$CR_HOME"; }
second_mate_committed_file() { printf '%s/.watch-cursor.second-mate.committed' "$CR_HOME"; }
second_mate_sm_state_file() { printf '%s/.watch-sm-state' "$CR_HOME"; }
# When this machine last woke from sleep, as a first-mate watch saw it across its own wait
# (bin/chartroom cmd_watch): a fact of the machine, the same for every cursor of the home.
second_mate_woke_file() { printf '%s/.watch-woke-at' "$CR_HOME"; }
second_mate_state_file() { printf '%s/second-mate-state.json' "$(tdir "$1")"; }
second_mate_memory_file() { printf '%s/second-mate.md' "$(tdir "$1")"; }

# ---------------------------------------------------------------- liveness & heartbeat

second_mate_write_heartbeat() { # <started-iso> <in-flight> <last-wake-iso-or-empty>
  local d f now_iso now_s tmp
  d="$(second_mate_dir)"; f="$(second_mate_heartbeat_file)"
  mkdir -p "$d"
  now_iso="$(now)"; printf -v now_s '%(%s)T' -1
  tmp="$(mktemp "$f.tmp.XXXXXX")"
  jq -cn --argjson pid "$$" --arg started "$1" --arg at "$now_iso" --argjson epoch "$now_s" \
    --arg ver "$CR_VERSION" --arg mode "$CR_SECOND_MATE" --argjson inflight "${2:-0}" --arg lw "${3:-}" \
    '{schema: 1, pid: $pid, started: $started, at: $at, epoch: $epoch, version: $ver, mode: $mode,
      in_flight: $inflight, last_wake_at: (if $lw == "" then null else $lw end)}' >"$tmp" &&
    mv "$tmp" "$f"
}

# 0 when <pid> is alive and is a `second-mate run` process.
second_mate_pid_is_daemon() { # <pid>
  local pid="${1:-}" args
  [[ "$pid" =~ ^[0-9]+$ ]] && pid_alive "$pid" || return 1
  args="$(ps -p "$pid" -o args= 2>/dev/null || true)"
  [[ "$args" == *"second-mate"*"run"* ]]
}

# Prints the PID of any live `second-mate run` process recorded for this home (run.lock, service.pid,
# or heartbeat.json), regardless of heartbeat freshness. Returns 0 if found, 1 otherwise.
second_mate_running_pid() {
  local cand
  for cand in \
    "$(cat "$(second_mate_run_lock_dir)/pid" 2>/dev/null || true)" \
    "$(cat "$(second_mate_pidfile)" 2>/dev/null || true)" \
    "$(second_mate_heartbeat_pid)"; do
    [[ -n "$cand" ]] || continue
    if second_mate_pid_is_daemon "$cand"; then
      printf '%s' "$cand"
      return 0
    fi
  done
  return 1
}

# Atomically take over a stale symlink lock (or legacy stale mkdir lock) without a check-then-rm
# race: serializes stale-lock recovery under a kernel flock on second-mate/.reap.lock, re-verifies
# the recorded owner is dead (any failed kill 0, covering ESRCH and EPERM for PID reuse by another
# user), and replaces the dead symlink in place with rename(2) so the lock path never disappears
# during takeover. Returns 0 when <me> now owns <lock>.
second_mate_takeover_stale_lock() { # <lock-path> <me>
  local lock="$1" me="$2" reap_file
  mkdir -p "$(second_mate_dir)"
  reap_file="$(second_mate_dir)/.reap.lock"
  perl -MFcntl=:flock -e '
    use strict;
    my ($lock, $me, $reap) = @ARGV;
    open my $rfh, ">>", $reap or exit 1;
    flock($rfh, LOCK_EX) or exit 1;
    my $is_dead = sub {
      my ($p) = @_;
      return 0 unless defined $p && $p =~ /^[0-9]+$/;
      return kill(0, $p) ? 0 : 1;
    };
    if (-l $lock) {
      my $cur = readlink($lock);
      exit 1 unless $is_dead->($cur);
      my $tmp = "$lock.takeover.$$." . int(rand(1000000));
      symlink($me, $tmp) or exit 1;
      if (rename($tmp, $lock)) {
        exit 0;
      }
      unlink($tmp);
      exit 1;
    }
    if (-d $lock && !-l $lock) {
      my $cur = "";
      if (open my $pfh, "<", "$lock/pid") {
        $cur = <$pfh> // "";
        chomp $cur;
        close $pfh;
      }
      exit 1 unless $is_dead->($cur);
      my $dead = "$lock.dead.$$." . int(rand(1000000));
      rename($lock, $dead) or exit 1;
      if (opendir my $dh, $dead) {
        while (my $e = readdir $dh) {
          next if $e eq "." || $e eq "..";
          unlink("$dead/$e");
        }
        closedir $dh;
      }
      rmdir($dead);
      exit(symlink($me, $lock) ? 0 : 1);
    }
    exit 1;
  ' "$lock" "$me" "$reap_file"
}

second_mate_symlink_lock_acquire() { # <lock-path> <me> [tries; default 200] [sleep_s; default 0.02]
  local lock="$1" me="$2" tries="${3:-200}" wait_s="${4:-0.02}" i owner
  mkdir -p "$(dirname "$lock")"
  for (( i = 0; i < tries; i++ )); do
    if [[ ! -d "$lock" || -L "$lock" ]] && ln -s "$me" "$lock" 2>/dev/null && [[ -L "$lock" ]]; then
      return 0
    fi
    if [[ -L "$lock" ]]; then
      owner="$(readlink "$lock" 2>/dev/null || true)"
      if [[ "$owner" =~ ^[0-9]+$ ]] && ! pid_alive "$owner"; then
        if second_mate_takeover_stale_lock "$lock" "$me"; then
          return 0
        fi
      fi
    elif [[ -d "$lock" ]]; then
      owner="$(cat "$lock/pid" 2>/dev/null || true)"
      if [[ "$owner" =~ ^[0-9]+$ ]] && ! pid_alive "$owner"; then
        if second_mate_takeover_stale_lock "$lock" "$me"; then
          return 0
        fi
      fi
    fi
    sleep "$wait_s"
  done
  return 1
}

second_mate_symlink_lock_release() { # <lock-path> <me>
  [[ "$(readlink "$1" 2>/dev/null || true)" == "$2" ]] && rm -f "$1" 2>/dev/null || true
}

# Acquire the per-home exclusive daemon lock (mkdir + pid file) for the daemon's lifetime.
# Sets SM_RUN_LOCK_OWNED=1 on success; sets SM_LOCK_OWNER to the owning PID on failure.
SM_RUN_LOCK_OWNED=0 SM_LOCK_OWNER=""
second_mate_acquire_run_lock() {
  local lock i owner reap_file take_rc
  SM_LOCK_OWNER=""
  lock="$(second_mate_run_lock_dir)"
  mkdir -p "$(second_mate_dir)"
  reap_file="$(second_mate_dir)/.reap.lock"
  for i in $(seq 1 10); do
    if mkdir "$lock" 2>/dev/null; then
      printf '%s\n' "$$" >"$lock/pid"
      SM_RUN_LOCK_OWNED=1
      return 0
    fi
    owner="$(cat "$lock/pid" 2>/dev/null || true)"
    if [[ "$owner" == "$$" ]]; then
      SM_RUN_LOCK_OWNED=1
      return 0
    fi
    if [[ -n "$owner" ]] && second_mate_pid_is_daemon "$owner"; then
      SM_LOCK_OWNER="$owner"
      return 1
    fi
    if [[ -n "$owner" ]] || (( i >= 5 )); then
      take_rc=0
      perl -MFcntl=:flock -MErrno=ESRCH -e '
        use strict;
        my ($lock, $me, $reap, $allow_empty) = @ARGV;
        open my $rfh, ">>", $reap or exit 1;
        flock($rfh, LOCK_EX) or exit 1;
        exit 1 unless -d $lock;
        my $cur = "";
        if (open my $pfh, "<", "$lock/pid") {
          $cur = <$pfh> // "";
          chomp $cur;
          close $pfh;
        }
        if ($cur ne "") {
          if ($cur =~ /^[0-9]+$/ && (kill(0, $cur) || $! != ESRCH)) { exit 2; }
        } else {
          exit 1 unless $allow_empty;
        }
        my $dead = "$lock.dead.$$." . int(rand(1000000));
        rename($lock, $dead) or exit 1;
        unlink("$dead/pid");
        rmdir($dead);
        if (mkdir($lock)) {
          if (open my $nfh, ">", "$lock/pid") {
            print $nfh "$me\n";
            close $nfh;
            exit 0;
          }
          rmdir($lock);
        }
        exit 1;
      ' "$lock" "$$" "$reap_file" "$( (( i >= 5 )) && echo 1 || echo 0 )" || take_rc=$?
      if (( take_rc == 0 )); then
        SM_RUN_LOCK_OWNED=1
        return 0
      elif (( take_rc == 2 )); then
        # Alive PID that is not a second-mate daemon (e.g., recycled PID): compare-and-swap under flock.
        owner="$(cat "$lock/pid" 2>/dev/null || true)"
        if [[ -n "$owner" ]] && ! second_mate_pid_is_daemon "$owner"; then
          if perl -MFcntl=:flock -e '
            use strict;
            my ($lock, $me, $reap, $expect) = @ARGV;
            open my $rfh, ">>", $reap or exit 1;
            flock($rfh, LOCK_EX) or exit 1;
            exit 1 unless -d $lock;
            my $cur = "";
            if (open my $pfh, "<", "$lock/pid") { $cur = <$pfh> // ""; chomp $cur; close $pfh; }
            exit 1 unless $cur eq $expect;
            my $dead = "$lock.dead.$$." . int(rand(1000000));
            rename($lock, $dead) or exit 1;
            unlink("$dead/pid");
            rmdir($dead);
            if (mkdir($lock)) {
              if (open my $nfh, ">", "$lock/pid") { print $nfh "$me\n"; close $nfh; exit 0; }
              rmdir($lock);
            }
            exit 1;
          ' "$lock" "$$" "$reap_file" "$owner"; then
            SM_RUN_LOCK_OWNED=1
            return 0
          fi
        fi
      fi
      continue
    fi
    sleep 0.1
  done
  owner="$(cat "$lock/pid" 2>/dev/null || true)"
  SM_LOCK_OWNER="${owner:-unknown}"
  return 1
}

second_mate_release_run_lock() {
  (( SM_RUN_LOCK_OWNED == 1 )) || return 0
  local lock; lock="$(second_mate_run_lock_dir)"
  if [[ -d "$lock" && "$(cat "$lock/pid" 2>/dev/null || true)" == "$$" ]]; then
    rm -rf "$lock" 2>/dev/null || true
  fi
  SM_RUN_LOCK_OWNED=0
}

# 0 when a second-mate daemon process is alive with a fresh heartbeat (in either on or shadow mode).
second_mate_daemon_alive() {
  local f pid epoch now_s
  f="$(second_mate_heartbeat_file)"
  [[ -s "$f" ]] || return 1
  IFS=$'\t' read -r pid epoch < <(jq -r '[(.pid // ""), (.epoch // "")] | @tsv' "$f" 2>/dev/null || true)
  [[ "$pid" =~ ^[0-9]+$ && "$epoch" =~ ^[0-9]+$ ]] || return 1
  second_mate_pid_is_daemon "$pid" || return 1
  printf -v now_s '%(%s)T' -1
  (( now_s - epoch <= CR_SECOND_MATE_STALE && now_s - epoch >= -30 ))
}

second_mate_heartbeat_mode() {
  local f; f="$(second_mate_heartbeat_file)"
  [[ -s "$f" ]] || return 0
  jq -r '.mode // empty' "$f" 2>/dev/null || true
}

# Re-read CHARTROOM_SECOND_MATE from config (respecting explicit env override if set).
second_mate_reload_mode() {
  CR_HOME_CFG=()
  load_home_config
  local m=""
  cfg_set m SECOND_MATE '' off
  [[ "$m" =~ ^(off|shadow|on)$ ]] || m="off"
  printf '%s' "$m"
}

# 0 when second mate is enabled (CHARTROOM_SECOND_MATE=on) AND its daemon is alive, fresh, AND
# actually running in mode=on (a daemon still in shadow never causes the XO's watch to filter).
# This is the single liveness predicate cmd_watch uses to decide filtered vs. full stream.
second_mate_alive() {
  [[ "$CR_SECOND_MATE" == on ]] || return 1
  second_mate_daemon_alive || return 1
  [[ "$(second_mate_heartbeat_mode)" == on ]]
}

second_mate_heartbeat_pid() {
  local f; f="$(second_mate_heartbeat_file)"
  [[ -s "$f" ]] || return 0
  jq -r '.pid // empty' "$f" 2>/dev/null || true
}

second_mate_heartbeat_age() {
  local f epoch now_s age
  f="$(second_mate_heartbeat_file)"
  [[ -s "$f" ]] || { echo "none"; return 0; }
  epoch="$(jq -r '.epoch // empty' "$f" 2>/dev/null || true)"
  [[ "$epoch" =~ ^[0-9]+$ ]] || { echo "unknown"; return 0; }
  printf -v now_s '%(%s)T' -1
  age=$((now_s - epoch))
  (( age < 0 )) && age=0
  if (( age < 60 )); then printf '%ds' "$age"
  elif (( age < 3600 )); then printf '%dm%ds' $((age / 60)) $((age % 60))
  else printf '%dh%dm' $((age / 3600)) $((age % 3600 / 60)); fi
}

second_mate_heartbeat_epoch() {
  local f e; f="$(second_mate_heartbeat_file)"
  [[ -s "$f" ]] || return 0
  e="$(jq -r '.epoch // empty' "$f" 2>/dev/null || true)"
  [[ "$e" =~ ^[0-9]+$ ]] && printf '%s' "$e"
  return 0
}

# The machine's known sleeps: $CR_HOME/.watch-woke-at holds a "<fell asleep> <woke>" line (epoch
# seconds) for each sleep a watch learned of: the kernel's last (macOS kern.sleeptime and
# kern.waketime) each time a watch read it, and each clock jump a watch saw across its own wait
# (bin/chartroom cmd_watch). The kernel keeps only its last sleep, and a Mac that dark-wakes
# every minute or so replaces a long sleep with one of a second or two within seconds: the record
# keeps both. (Bounded: the newest 100, once past 200.)
second_mate_note_sleep() { # <fell asleep> <woke>
  local f n
  [[ "$1" =~ ^[0-9]{1,12}$ && "$2" =~ ^[0-9]{1,12}$ ]] || return 0
  (( 10#$2 > 10#$1 )) || return 0
  f="$(second_mate_woke_file)"
  if [[ -f "$f" ]] && grep -qxF -- "$((10#$1)) $((10#$2))" "$f" 2>/dev/null; then return 0; fi
  printf '%s %s\n' "$((10#$1))" "$((10#$2))" >>"$f" 2>/dev/null || return 0
  n="$(wc -l <"$f" 2>/dev/null || echo 0)"
  if (( n > 200 )); then
    if tail -n 100 "$f" >"$f.$$" 2>/dev/null; then mv -f -- "$f.$$" "$f" 2>/dev/null || rm -f -- "$f.$$"; fi
  fi
  return 0
}
# How long the machine slept from <since> to <now> (epoch seconds), by what is known of it: the
# part of every known sleep (the record, and <more>: "<fell asleep> <woke>" lines the caller
# measured itself) that falls between the two, overlaps counted once. (A clock jump's start is an
# estimate, so one may begin a little before the heartbeat it follows: its part after counts.) A
# wake with no sleep time before it has no length: a dark wake every minute or so (a Mac on a
# USB-C event, say) moves the wake time on and on, but each sleep before it lasts a second or two.
second_mate_slept() { # <since> <now> [more]
  local s=0 w=0 k f
  k="$(sysctl -n kern.waketime 2>/dev/null || true)"; [[ "$k" =~ sec\ =\ ([0-9]+) ]] && w="${BASH_REMATCH[1]}"
  k="$(sysctl -n kern.sleeptime 2>/dev/null || true)"; [[ "$k" =~ sec\ =\ ([0-9]+) ]] && s="${BASH_REMATCH[1]}"
  if (( s > 0 && w > s )); then second_mate_note_sleep "$s" "$w"; fi
  f="$(second_mate_woke_file)"
  [[ -f "$f" ]] || f=/dev/null
  { cat -- "$f" 2>/dev/null || true; printf '%s\n' "${3:-}"; } | awk -v since="$1" -v now="$2" '
    NF >= 2 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ {
      x = $1 + 0; y = $2 + 0
      if (x < since + 0) x = since + 0
      if (y > now + 0) y = now + 0
      if (y <= x) next
      n++; a[n] = x; b[n] = y
      for (i = n; i > 1 && a[i - 1] > a[i]; i--) { t = a[i]; a[i] = a[i - 1]; a[i - 1] = t; t = b[i]; b[i] = b[i - 1]; b[i - 1] = t }
    }
    END {
      for (i = 1; i <= n; i++) {
        if (i > 1 && a[i] <= e) { if (b[i] > e) e = b[i]; continue }
        if (i > 1) sum += e - st
        st = a[i]; e = b[i]
      }
      if (n) sum += e - st
      print sum + 0
    }' 2>/dev/null || printf 0
}

# ---------------------------------------------------------------- escalations (es-xxxx)

escalations_json() { # [--all]
  local all=false lines
  [[ "${1:-}" == --all ]] && all=true
  lines="$(mailbox_lines)" || exit 1
  jq -R -s -c --argjson all "$all" --arg re "$CR_ESCALATION_ID_RE" <<<"$lines" '
    [split("\n")[] | fromjson? | select(type == "object" and (.id | type) == "string")] as $recs
    | ([$recs[] | select(.kind == "ack")] | map({key: .id, value: {at: (.at // ""), by: (.by // null)}}) | from_entries) as $acks
    | [$recs[] | select(.kind == "escalation" and (.id | test($re)) and (.summary | type) == "string")
       | {id, at: (.at // null), task: (.task // null), project: (.project // null),
          reason: (.reason // "decision"), ref: (.ref // null), breaking: (.breaking == true),
          summary: (.summary | gsub("(?![\\n\\t])[[:cntrl:]]"; "")),
          recommended: (.recommended // null),
          acked: ($acks[.id] != null), acked_at: ($acks[.id].at // null), acked_by: ($acks[.id].by // null)}
       | select($all or (.acked | not))]
    | sort_by(.at // "")'
}

# Replay unacked escalations on a fresh XO watch start (like watch_unread_tells).
watch_unread_escalations() {
  mailbox_any || return 0
  local rows out
  rows="$(escalations_json)"
  [[ "$(jq length <<<"$rows")" -gt 0 ]] || return 0
  # (as watch_mailbox gives them to escalation_lines, bin/chartroom: a stale one is acked, and
  # the same one twice is given once)
  out="$(jq -r --argjson focus "${WATCH_FOCUS:-null}" "$FOCUS_JQ"'
    def one: gsub("[[:cntrl:]]+"; " ");
    def f: if type == "string" and . != "" then one | gsub("\t"; " ") else "-" end;
    .[]
    | (($focus != null) and (.breaking != true)
        and ({project: (.project // ""), id: (.task // ""), text: (.summary // "")} | focus_item($focus) | not)) as $held
    | ([(.id | f), (.task | f), (.reason | tostring | f), (.at | f), (.summary | f)] | join("\t")) + "\t"
    + "[second-mate \(.id)]"
      + (if (.project | type) == "string" and .project != "" then " [\(.project | one)]" else "" end)
      + (if (.task | type) == "string" and .task != "" then " [\(.task | one)]" else "" end)
      + (if $held then " [held]" else "" end)
      + " (\((.reason // "decision") | tostring | one)) "
      + (.summary | one)
      + (if (.recommended | type) == "string" and .recommended != "" then " (recommended: \(.recommended | one))" else "" end)' <<<"$rows")"
  if [[ -n "$out" ]]; then escalation_lines fresh <<<"$out"; out="$ESC_OUT"; fi # (in this shell: it records SAID)
  if [[ -n "$out" ]]; then printf '%s\n' "$out"; WOKE=1; fi
}

second_mate_task_in_scope() { # <target-id> -> prints resolved id if in wake scope; returns 1 otherwise
  local raw="$1" resolved_t parent_t=""
  resolved_t="$(cmd_resolve "$raw" 2>/dev/null || printf '%s' "$raw")"
  if [[ -z "${CHARTROOM_SECOND_MATE_TASK:-}" ]]; then
    printf '%s' "$resolved_t"
    return 0
  fi
  if task_exists "$CHARTROOM_SECOND_MATE_TASK"; then
    parent_t="$(meta "$CHARTROOM_SECOND_MATE_TASK" review_of 2>/dev/null || true)"
  fi
  if [[ "$resolved_t" == "$CHARTROOM_SECOND_MATE_TASK" || ( -n "$parent_t" && "$resolved_t" == "$parent_t" ) ]]; then
    printf '%s' "$resolved_t"
    return 0
  fi
  return 1
}

second_mate_emit_escalation() { # --reason R --summary S [--task ID] [--project P] [--ref REF] [--breaking] [--recommended REC]
  local task="" project="" reason="" ref="" breaking=false summary="" recommended=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --task) task="${2:-}"; shift 2 ;;
      --project) project="${2:-}"; shift 2 ;;
      --reason) reason="${2:-}"; shift 2 ;;
      --ref) ref="${2:-}"; shift 2 ;;
      --breaking) breaking=true; shift ;;
      --summary) summary="${2:-}"; shift 2 ;;
      --recommended) recommended="${2:-}"; shift 2 ;;
      *) die "second-mate escalate: unknown arg $1" ;;
    esac
  done
  [[ "$reason" =~ ^(permit|decision|verified-done|blocked|review|stuck|schedule)$ ]] ||
    die "second-mate escalate: --reason must be permit, decision, verified-done, blocked, review, stuck or schedule"
  if [[ "${CHARTROOM_SECOND_MATE_RUN:-}" == 1 && -n "${CHARTROOM_SECOND_MATE_TASK:-}" ]]; then
    if [[ -z "$task" ]]; then
      task="$CHARTROOM_SECOND_MATE_TASK"
    else
      task="$(second_mate_task_in_scope "$task")" ||
        die "second-mate authority fence: 'second-mate escalate --task $task' targets a task outside this wake (allowed: $CHARTROOM_SECOND_MATE_TASK)"
    fi
    if [[ "$ref" =~ ^p-[0-9a-f]{4,16}$ ]] && declare -F permit_ref >/dev/null 2>&1 && permit_ref "$ref" 2>/dev/null; then
      if [[ "$PR_TASK" != "$CHARTROOM_SECOND_MATE_TASK" ]]; then
        die "second-mate authority fence: 'second-mate escalate --ref $ref' targets a task outside this wake (allowed: $CHARTROOM_SECOND_MATE_TASK)"
      fi
    fi
  fi
  summary="$(printf '%s' "$summary" | LC_ALL=C tr -d '\000-\010\013-\037\177' | tr '\n' ' ')"
  [[ -n "${summary//[[:space:]]/}" ]] || die "second-mate escalate: --summary cannot be empty"
  if [[ -n "$task" && -z "$project" ]] && task_exists "$task"; then
    project="$(project_label "$task" 2>/dev/null || true)"
  fi
  if [[ -n "$recommended" ]]; then
    recommended="$(printf '%s' "$recommended" | LC_ALL=C tr -d '\000-\010\013-\037\177' | tr '\n' ' ')"
  fi
  # In desk mode, an open permission card escalated via `second-mate escalate --reason permit --ref p-...`
  # routes directly through `permit_cmd_escalate` so it lands on the commander's Desk with zero main-session wakes.
  local esc_direct="${CR_PERMIT_ESCALATE_DIRECT:-${CHARTROOM_PERMIT_ESCALATE_DIRECT:-}}"
  if [[ -z "$esc_direct" ]]; then
    if [[ "${CR_SECOND_MATE:-off}" == on ]]; then esc_direct="desk"; else esc_direct="xo"; fi
  fi
  if [[ "$reason" == permit && "$breaking" != true && "$esc_direct" == desk && "$ref" =~ ^p-[0-9a-f]{4,16}$ ]] &&
     declare -F permit_cmd_escalate >/dev/null 2>&1 && declare -F permit_ref >/dev/null 2>&1 && permit_ref "$ref" 2>/dev/null; then
    if [[ "$(permit_rows "$PR_TASK" 1 | jq -r --arg p "$PR_ID" 'select(.id == $p) | .state')" == open ]]; then
      permit_cmd_escalate "$PR_TASK/$PR_ID" --by second-mate --note "$summary"
      return $?
    fi
  fi
  # Avoid duplicate open escalations for the same ref (e.g. a permit card already escalated).
  if [[ -n "$ref" ]]; then
    local existing
    existing="$(escalations_json | jq -r --arg r "$ref" '[.[] | select(.ref == $r)][0].id // empty' 2>/dev/null || true)"
    if [[ -n "$existing" ]]; then
      second_mate_record_action escalate "$ref" "" "$summary" "$task"
      printf '%s\n' "$existing"
      return 0
    fi
  fi
  local id used rec
  used="$(mailbox_lines)" || exit 1
  while true; do
    id="es-$(rand_hex4)"
    grep -q "\"id\":\"$id\"" <<<"$used" || break
  done
  rec="$(jq -cn --arg id "$id" --arg at "$(now)" --arg task "$task" --arg project "$project" \
    --arg reason "$reason" --arg ref "$ref" --argjson breaking "$breaking" \
    --arg summary "${summary:0:1200}" --arg rec_text "${recommended:0:400}" '
    {schema: 1, kind: "escalation", id: $id, at: $at,
     task: (if $task == "" then null else $task end),
     project: (if $project == "" then null else $project end),
     reason: $reason,
     ref: (if $ref == "" then null else $ref end),
     breaking: $breaking,
     summary: $summary,
     recommended: (if $rec_text == "" then null else $rec_text end)}')"
  mailbox_put "$CR_HOME" "$rec" || return 1
  stamp_changed
  bell_ring "" watch
  second_mate_record_action escalate "${ref:-$id}" "" "$summary" "$task"
  printf '%s\n' "$id"
}

second_mate_ack() { # <es-id>...
  [[ $# -ge 1 ]] || die "usage: chartroom second-mate ack <es-id>..."
  local q rows
  rows="$(escalations_json --all)"
  for q in "$@"; do
    q="$(tr '[:upper:]' '[:lower:]' <<<"$q" | sed -E 's/^\[//; s/\]$//')"
    [[ "$q" =~ $CR_ESCALATION_ID_RE ]] || die "second-mate ack: '$q' is not an escalation id (es-xxxx)"
    case "$(jq -r --arg id "$q" 'map(select(.id == $id)) | if length == 0 then "none" elif .[0].acked then "acked" else "open" end' <<<"$rows")" in
      none) die "second-mate ack: no escalation $q in this home (chartroom second-mate escalations --all)" ;;
      acked) echo "$q was already acked" ;;
      open)
        mailbox_put "$CR_HOME" "$(jq -cn --arg id "$q" --arg at "$(now)" '{schema: 1, kind: "ack", id: $id, at: $at}')" && stamp_changed
        rows="$(jq -c --arg id "$q" 'map(if .id == $id then .acked = true else . end)' <<<"$rows")"
        echo "acked $q" ;;
    esac
    second_mate_ack_repeats "$q"
  done
}

# The repeats of a state escalation the XO acked: the watch holds back an escalation of the same
# state (bin/chartroom escalation_lines: the same task and reason, stuck or blocked, and the same
# words but for times and durations) and keeps it open in place of the one it was shown, so the
# XO never sees its id. Acking the one it was shown acks those after it too. Uses $rows, and keeps it.
second_mate_ack_repeats() { # <es-id>
  local t r s norm oid osum
  declare -F wake_norm >/dev/null || return 0
  IFS=$'\t' read -r t r s < <(jq -r --arg id "$1" '.[] | select(.id == $id)
    | [(.task // ""), .reason, (.summary | gsub("[[:cntrl:]]+"; " "))] | @tsv' <<<"$rows") || return 0
  [[ -n "$t" && "$r" =~ ^(stuck|blocked)$ ]] || return 0
  norm="$(wake_norm "$s")"
  while IFS=$'\t' read -r oid osum; do
    [[ -n "$oid" && "$(wake_norm "$osum")" == "$norm" ]] || continue
    mailbox_put "$CR_HOME" "$(jq -cn --arg id "$oid" --arg at "$(now)" '{schema: 1, kind: "ack", id: $id, at: $at}')" && stamp_changed
    rows="$(jq -c --arg id "$oid" 'map(if .id == $id then .acked = true else . end)' <<<"$rows")"
    echo "acked $oid (the same state as $1, held back)"
  done < <(jq -r --arg id "$1" --arg t "$t" --arg r "$r" '
    (map(.id) | index($id)) as $i
    | .[$i + 1:][] | select((.acked | not) and .task == $t and .reason == $r)
    | [.id, (.summary | gsub("[[:cntrl:]]+"; " "))] | @tsv' <<<"$rows")
}

second_mate_auto_ack_ref() { # <ref> (e.g., p-xxxx)
  local ref="$1" ids id
  [[ -n "$ref" ]] || return 0
  mailbox_any || return 0
  ids="$(escalations_json | jq -r --arg r "$ref" '.[] | select(.ref == $r) | .id' 2>/dev/null || true)"
  for id in $ids; do
    mailbox_put "$CR_HOME" "$(jq -cn --arg id "$id" --arg at "$(now)" '{schema: 1, kind: "ack", id: $id, at: $at}')" >/dev/null 2>&1 || true
  done
}

# 0 when the second mate already handed permission card <p-id> over: either directly to the
# commander's desk (p-xxxx.escalated.json with direct_desk=true or a non-second-mate by), or to
# the XO via an es- escalation naming it (acked or not).
second_mate_card_handed() ( # <p-id> (a subshell: the mailbox readers exit on a broken store)
  [[ -n "${1:-}" ]] || exit 1
  if declare -F permit_ref >/dev/null 2>&1 && permit_ref "$1" 2>/dev/null; then
    local ef; ef="$(permit_tdir "$PR_TASK")/$PR_ID.escalated.json"
    if [[ -s "$ef" ]] && jq -e 'type == "object" and (((.by // "xo") != "second-mate") or (.direct_desk == true))' "$ef" >/dev/null 2>&1; then
      exit 0
    fi
  fi
  mailbox_any || exit 1
  escalations_json --all 2>/dev/null | jq -e --arg r "$1" 'any(.[]; .ref == $r)' >/dev/null 2>&1
)

second_mate_auto_ack_task() { # <task-id>
  local tid="$1" ids id
  [[ -n "$tid" ]] || return 0
  mailbox_any || return 0
  ids="$(escalations_json | jq -r --arg t "$tid" '.[] | select(.task == $t) | .id' 2>/dev/null || true)"
  for id in $ids; do
    mailbox_put "$CR_HOME" "$(jq -cn --arg id "$id" --arg at "$(now)" '{schema: 1, kind: "ack", id: $id, at: $at}')" >/dev/null 2>&1 || true
  done
}

second_mate_escalations_cmd() { # [--all] [--json]
  local json=0 all="" a rows
  for a in "$@"; do
    case "$a" in
      --json) json=1 ;;
      --all) all=--all ;;
      *) die "second-mate escalations: unknown arg $a" ;;
    esac
  done
  rows="$(escalations_json ${all:+"$all"})"
  if [[ $json -eq 1 ]]; then jq . <<<"$rows"; return 0; fi
  jq -r 'if length == 0 then "escalations: nothing open"
    else .[] | "- [\(.id)] " + ((.at // "")[0:16] | sub("T"; " ")) + "Z — "
      + (if .project then "[\(.project)] " else "" end)
      + (if .task then "[\(.task)] " else "" end)
      + "(\(.reason)) " + (.summary | gsub("[[:cntrl:]]+"; " "))
      + (if .recommended then " (recommended: \(.recommended))" else "" end)
      + (if .acked then "  (acked)" else "" end) end' <<<"$rows"
}

second_mate_escalation_line() {
  mailbox_any || return 0
  local n; n="$(escalations_json | jq length 2>/dev/null || echo 0)"
  [[ "$n" -gt 0 ]] || return 0
  printf 'escalations: %s from second-mate (chartroom second-mate escalations)\n' "$n"
}

second_mate_agent_bin() { # <agent>
  if declare -F agent_bin >/dev/null 2>&1; then
    agent_bin "$1"
  else
    local b
    b="$(bin_of "$1")"
    [[ -z "$b" && "$1" == agy && -x "$HOME/.local/bin/agy" ]] && b="$HOME/.local/bin/agy"
    if [[ -z "$b" && "$1" == grok ]]; then
      if [[ -x "$HOME/.local/bin/grok" ]]; then b="$HOME/.local/bin/grok"
      elif [[ -x "$HOME/.grok/bin/grok" ]]; then b="$HOME/.grok/bin/grok"; fi
    fi
    printf '%s' "$b"
  fi
}

# Fast local-only summary of configured fallback agents (marks out-of-usage / missing binaries
# without running login subprocesses).
second_mate_agents_display() {
  local -a list=()
  local a out="" tag
  IFS=, read -r -a list <<<"${CR_SECOND_MATE_AGENTS:-claude,codex,agy,grok}"
  for a in "${list[@]}"; do
    [[ -n "$a" ]] || continue
    tag=""
    if declare -F usage_agent_out >/dev/null 2>&1 && usage_agent_out "$a" >/dev/null 2>&1; then
      tag=" (out)"
    elif [[ -z "$(second_mate_agent_bin "$a")" ]]; then
      tag=" (missing)"
    fi
    out+="${out:+, }${a}${tag}"
  done
  printf '%s' "$out"
}

second_mate_status_line() {
  [[ "$CR_SECOND_MATE" != off ]] || return 0
  local st pid age hb_mode mismatch=""
  if second_mate_daemon_alive; then
    pid="$(second_mate_heartbeat_pid)"; age="$(second_mate_heartbeat_age)"; hb_mode="$(second_mate_heartbeat_mode)"
    if [[ -n "$hb_mode" && "$hb_mode" != "$CR_SECOND_MATE" ]]; then
      mismatch=" [mode mismatch: daemon=$hb_mode; XO on full stream]"
    fi
    st="running (pid $pid, heartbeat ${age} ago)${mismatch}"
  elif pid="$(second_mate_running_pid)"; then
    age="$(second_mate_heartbeat_age)"
    st="running, heartbeat stale (pid $pid, heartbeat ${age} ago; watch using full stream fallback)"
  else
    st="stopped (watch using full stream fallback)"
  fi
  printf 'second-mate: %s · %s (agents %s, model %s%s)\n' \
    "$CR_SECOND_MATE" "$st" "$CR_SECOND_MATE_AGENTS" "$CR_SECOND_MATE_MODEL" \
    "${CR_SECOND_MATE_PERMIT_MODEL:+, permit $CR_SECOND_MATE_PERMIT_MODEL}"
}

second_mate_doctor_line() {
  [[ "$CR_SECOND_MATE" != off ]] || return 0
  local st pid age hb_mode mismatch="" agents_disp
  if second_mate_daemon_alive; then
    pid="$(second_mate_heartbeat_pid)"; age="$(second_mate_heartbeat_age)"; hb_mode="$(second_mate_heartbeat_mode)"
    if [[ -n "$hb_mode" && "$hb_mode" != "$CR_SECOND_MATE" ]]; then
      mismatch=" (mode mismatch: daemon=$hb_mode; restart service or wait for reload)"
    fi
    st="running (pid $pid, heartbeat ${age} ago)${mismatch}"
  elif pid="$(second_mate_running_pid)"; then
    age="$(second_mate_heartbeat_age)"
    st="running, heartbeat stale (pid $pid, heartbeat ${age} ago; inspect service.log or restart with 'chartroom second-mate stop && chartroom second-mate start')"
  else
    st="not running (chartroom second-mate start | service on)"
  fi
  agents_disp="$(second_mate_agents_display)"
  printf 'second-mate: %s, %s, agents=%s, model=%s%s\n' \
    "$CR_SECOND_MATE" "$st" "$agents_disp" "$CR_SECOND_MATE_MODEL" \
    "${CR_SECOND_MATE_PERMIT_MODEL:+, permit_model=$CR_SECOND_MATE_PERMIT_MODEL}"
}

# ---------------------------------------------------------------- action tracking & per-task memory

second_mate_record_action() { # <action> <ref> <ruling> <note> [task]
  local f="${CHARTROOM_SECOND_MATE_ACTION_FILE:-}"
  [[ -n "$f" ]] || return 0
  jq -cn --arg a "$1" --arg ref "${2:-}" --arg r "${3:-}" --arg n "${4:-}" --arg t "${5:-}" --arg at "$(now)" \
    '{action: $a, ref: (if $ref == "" then null else $ref end), ruling: (if $r == "" then null else $r end),
      note: (if $n == "" then null else $n end), task: (if $t == "" then null else $t end), at: $at}' >>"$f" 2>/dev/null || true
}

second_mate_note_cmd() { # <id> <text...>
  local id="${1:-}"; shift || true
  [[ -n "$id" && $# -ge 1 ]] || die "usage: chartroom second-mate note <id> <text>"
  id="$(cmd_resolve "$id")" || exit 1; need_task "$id"
  if [[ "${CHARTROOM_SECOND_MATE_RUN:-}" == 1 && -n "${CHARTROOM_SECOND_MATE_TASK:-}" ]]; then
    second_mate_task_in_scope "$id" >/dev/null ||
      die "second-mate authority fence: 'second-mate note $id' targets a task outside this wake (allowed: $CHARTROOM_SECOND_MATE_TASK)"
  fi
  local text="$*" f
  text="${text//$'\n'/ }"
  f="$(second_mate_memory_file "$id")"
  printf -- '- %s %s\n' "$(now)" "$text" >>"$f"
  if [[ "$text" == "verified:"* || "$text" == "verified "* ]]; then
    log_event "$id" note "verified by second-mate: ${text#verified}"
  fi
  second_mate_record_action note "$id" "" "$text" "$id"
  echo "noted on $id"
}

second_mate_state_get() { # <id>
  local f; f="$(second_mate_state_file "$1")"
  if [[ -s "$f" ]]; then
    jq -c '{stall_nudges: (.stall_nudges // 0), stall_log_bytes: (.stall_log_bytes // 0), done_bounces: (.done_bounces // 0), review_reworks: (.review_reworks // 0), updated: (.updated // null)}' "$f" 2>/dev/null ||
      echo '{"stall_nudges":0,"stall_log_bytes":0,"done_bounces":0,"review_reworks":0,"updated":null}'
  else
    echo '{"stall_nudges":0,"stall_log_bytes":0,"done_bounces":0,"review_reworks":0,"updated":null}'
  fi
}

second_mate_state_bump() { # <id> <stall_nudges|done_bounces|review_reworks>
  local id="$1" key="$2" f lock me="${BASHPID:-$$}" cur tmp log_sz=0
  f="$(second_mate_state_file "$id")"
  lock="$(tdir "$id")/.sm-state.lock"
  mkdir -p "$(tdir "$id")"
  second_mate_symlink_lock_acquire "$lock" "$me" 200 0.02 || return 1
  cur="$(second_mate_state_get "$id")"
  if [[ "$key" == stall_nudges ]] && task_exists "$id"; then
    events_path_fresh "$id"
    [[ -f "$EVENTS_PATH" ]] && log_sz=$(($(wc -c <"$EVENTS_PATH")))
  fi
  tmp="$(mktemp "$f.tmp.XXXXXX")"
  jq -c --arg k "$key" --arg at "$(now)" --argjson sz "$log_sz" '
    .[$k] = ((.[$k] // 0) + 1)
    | (if $k == "stall_nudges" then .stall_log_bytes = $sz else . end)
    | .updated = $at' <<<"$cur" >"$tmp" && mv "$tmp" "$f" || rm -f "$tmp"
  second_mate_symlink_lock_release "$lock" "$me"
  return 0
}

second_mate_state_reset() { # <id> <stall_nudges|done_bounces|review_reworks>
  local id="$1" key="$2" f lock me="${BASHPID:-$$}" cur tmp
  f="$(second_mate_state_file "$id")"
  [[ -s "$f" ]] || return 0
  lock="$(tdir "$id")/.sm-state.lock"
  second_mate_symlink_lock_acquire "$lock" "$me" 200 0.02 || return 1
  if [[ -s "$f" ]]; then
    cur="$(second_mate_state_get "$id")"
    tmp="$(mktemp "$f.tmp.XXXXXX")"
    jq -c --arg k "$key" --arg at "$(now)" '
      .[$k] = 0
      | (if $k == "stall_nudges" then .stall_log_bytes = 0 else . end)
      | .updated = $at' <<<"$cur" >"$tmp" && mv "$tmp" "$f" || rm -f "$tmp"
  fi
  second_mate_symlink_lock_release "$lock" "$me"
  return 0
}

# ---------------------------------------------------------------- authority fence & tool sandbox

# True when a task's backend steer mode is host (subagent): only the XO's own host session can
# SendMessage/TaskStop it, so the second mate must escalate rather than judge/steer/stop it.
second_mate_task_is_host_steered() { # <id>
  local id="$1" b="" sm=""
  task_exists "$id" || return 1
  b="$(meta "$id" backend 2>/dev/null || true)"
  [[ -n "$b" ]] || return 1
  [[ "${b%%:*}" == subagent ]] && return 0
  if declare -F steer_mode_of >/dev/null 2>&1; then
    sm="$(steer_mode_of "$b" 2>/dev/null || true)"
    [[ "$sm" == host ]] && return 0
  fi
  return 1
}

# Enforced in bin/chartroom whenever CHARTROOM_SECOND_MATE_RUN=1 and directly inside second_mate_hook_cmd.
second_mate_fence() { # <cmd> [args...]
  local cmd="${1:-}"; shift || true
  local sub="${1:-}"
  [[ -n "$cmd" ]] || die "second-mate authority fence: empty command"
  # Read-only commands always allowed (even in shadow mode).
  case "$cmd" in
    status|ls|show|board|resolve|peek|git|version|help|-h|--help|-v|--version) return 0 ;;
    usage)
      case "$sub" in
        ""|--json|--agent|--refresh) return 0 ;;
        *) die "second-mate authority fence: 'usage $sub' is forbidden during a second-mate run" ;;
      esac ;;
    rule)
      [[ "$sub" == list ]] && return 0
      die "second-mate authority fence: 'rule $sub' is forbidden during a second-mate run (only 'rule list' is allowed)" ;;
    permit)
      case "$sub" in
        ls|list|show|grants|audit) return 0 ;;
        answer|escalate)
          [[ "${CHARTROOM_SECOND_MATE_SHADOW:-}" != 1 ]] || die "second-mate shadow mode: 'permit $sub' is forbidden (no writes in shadow mode)"
          # Parse flags with value skipping so `--note --by` cannot spoof `--by second-mate`.
          shift || true
          local target_ref="${1:-}" seen_by=0 parsed_by=""
          [[ -n "$target_ref" ]] || die "second-mate authority fence: 'permit $sub' requires a card id"
          shift || true
          if [[ "$sub" == answer ]]; then
            [[ "${1:-}" != always ]] || die "second-mate authority fence: 'permit answer' may only use once or deny (never always)"
            shift || true
          fi
          while [[ $# -gt 0 ]]; do
            case "$1" in
              --by)
                [[ $# -ge 2 ]] || die "second-mate authority fence: 'permit $sub' --by requires 'second-mate'"
                [[ "$2" == second-mate ]] || die "second-mate authority fence: 'permit $sub' may only use --by second-mate (got --by $2)"
                seen_by=1; parsed_by="$2"; shift 2 ;;
              --via)
                [[ $# -ge 2 ]] || die "second-mate authority fence: 'permit $sub' --via requires 'second-mate'"
                [[ "$2" == second-mate ]] || die "second-mate authority fence: 'permit $sub' may only use --via second-mate (got --via $2)"
                shift 2 ;;
              --note|--ruling)
                [[ $# -ge 2 ]] || die "second-mate authority fence: 'permit $sub' $1 requires a value"
                shift 2 ;;
              *) shift ;;
            esac
          done
          if [[ "$sub" == answer && ( $seen_by -ne 1 || "$parsed_by" != second-mate ) ]]; then
            die "second-mate authority fence: 'permit answer' during a second-mate run requires --by second-mate --ruling <r-id>"
          fi
          if [[ -n "${CHARTROOM_SECOND_MATE_TASK:-}" ]]; then
            local card_task="" resolved_ct=""
            if [[ "$target_ref" == */* ]]; then
              card_task="${target_ref%/*}"
              resolved_ct="$(cmd_resolve "$card_task" 2>/dev/null || printf '%s' "$card_task")"
            elif declare -F permit_ref >/dev/null 2>&1 && permit_ref "$target_ref" 2>/dev/null; then
              resolved_ct="$PR_TASK"
            fi
            if [[ -n "$resolved_ct" && "$resolved_ct" != "$CHARTROOM_SECOND_MATE_TASK" ]]; then
              die "second-mate authority fence: 'permit $sub $target_ref' targets a task outside this wake (allowed: $CHARTROOM_SECOND_MATE_TASK)"
            fi
          fi
          return 0 ;;
        *) die "second-mate authority fence: 'permit $sub' is forbidden during a second-mate run" ;;
      esac ;;
    steer)
      [[ "${CHARTROOM_SECOND_MATE_SHADOW:-}" != 1 ]] || die "second-mate shadow mode: 'steer' is forbidden (no writes in shadow mode)"
      local steer_target="${1:-}" has_if_unchanged=0 if_val="" resolved_t="" parent_t="" expected_off=""
      [[ -n "$steer_target" ]] || die "second-mate authority fence: 'steer' requires a target task id"
      shift || true
      # Parse flags strictly before the message, matching cmd_steer exactly (P2-3).
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --inbox) shift ;;
          --by)
            [[ $# -ge 2 ]] || die "second-mate authority fence: 'steer --by' requires a value"
            [[ "$2" == second-mate ]] || die "second-mate authority fence: 'steer' may only use --by second-mate (got --by $2)"
            shift 2 ;;
          --if-unchanged)
            [[ $# -ge 2 ]] || die "second-mate authority fence: 'steer --if-unchanged' requires a byte offset"
            has_if_unchanged=1; if_val="$2"; shift 2 ;;
          --allow-merge)
            # A merge token is the coordinator's. Refuse before the message and --if-unchanged checks.
            die "steer: only the coordinator may mint a merge token" ;;
          --) shift; break ;;
          *) break ;;
        esac
      done
      [[ $# -ge 1 ]] || die "second-mate authority fence: 'steer' requires a message"
      if [[ $has_if_unchanged -ne 1 || ! "$if_val" =~ ^[0-9]+$ ]]; then
        die "second-mate authority fence: 'steer' during a second-mate run requires --if-unchanged <bytes> before the message"
      fi
      resolved_t="$(cmd_resolve "$steer_target" 2>/dev/null || printf '%s' "$steer_target")"
      if second_mate_task_is_host_steered "$resolved_t"; then
        die "second-mate authority fence: 'steer $steer_target' is forbidden on host/subagent task '$resolved_t' (escalate to XO instead)"
      fi
      if [[ -n "${CHARTROOM_SECOND_MATE_TASK:-}" ]]; then
        if task_exists "$CHARTROOM_SECOND_MATE_TASK"; then
          parent_t="$(meta "$CHARTROOM_SECOND_MATE_TASK" review_of 2>/dev/null || true)"
        fi
        if [[ "$resolved_t" == "$CHARTROOM_SECOND_MATE_TASK" ]]; then
          expected_off="${CHARTROOM_SECOND_MATE_SNAP_OFF:-}"
        elif [[ -n "$parent_t" && "$resolved_t" == "$parent_t" ]]; then
          expected_off="${CHARTROOM_SECOND_MATE_PARENT_SNAP_OFF:-}"
        else
          die "second-mate authority fence: 'steer $steer_target' targets a task outside this wake (allowed: $CHARTROOM_SECOND_MATE_TASK${parent_t:+, $parent_t})"
        fi
      elif [[ -n "${CHARTROOM_SECOND_MATE_SNAP_OFF:-}" ]]; then
        expected_off="$CHARTROOM_SECOND_MATE_SNAP_OFF"
      fi
      if [[ -n "$expected_off" && "$if_val" != "$expected_off" ]]; then
        die "second-mate authority fence: 'steer --if-unchanged $if_val' does not match snapshot offset ($expected_off)"
      fi
      return 0 ;;
    stop)
      [[ "${CHARTROOM_SECOND_MATE_SHADOW:-}" != 1 ]] || die "second-mate shadow mode: 'stop' is forbidden (no writes in shadow mode)"
      local stop_target="${1:-}" resolved_s=""
      [[ -n "$stop_target" ]] || die "second-mate authority fence: 'stop' requires a target task id"
      resolved_s="$(cmd_resolve "$stop_target" 2>/dev/null || printf '%s' "$stop_target")"
      if second_mate_task_is_host_steered "$resolved_s"; then
        die "second-mate authority fence: 'stop $stop_target' is forbidden on host/subagent task '$resolved_s' (escalate to XO instead)"
      fi
      if [[ -n "${CHARTROOM_SECOND_MATE_TASK:-}" ]]; then
        if [[ "$resolved_s" != "$CHARTROOM_SECOND_MATE_TASK" ]]; then
          die "second-mate authority fence: 'stop $stop_target' targets a task outside this wake (allowed: $CHARTROOM_SECOND_MATE_TASK)"
        fi
      fi
      if [[ -n "${CHARTROOM_SECOND_MATE_WAKE_KIND:-}" ]]; then
        case "$CHARTROOM_SECOND_MATE_WAKE_KIND" in
          stalled|turn-ended|exited|lost|waiting-overdue|revive-failed|awaiting-input) ;;
          *) die "second-mate authority fence: 'stop' is only allowed for stall recovery (wake kind: $CHARTROOM_SECOND_MATE_WAKE_KIND)" ;;
        esac
      fi
      return 0 ;;
    second-mate)
      shift || true
      case "$sub" in
        status|log|escalations|hook) return 0 ;;
        note)
          [[ "${CHARTROOM_SECOND_MATE_SHADOW:-}" != 1 ]] || die "second-mate shadow mode: 'second-mate note' is forbidden (no writes in shadow mode)"
          local note_target="${1:-}"
          [[ -n "$note_target" ]] || die "second-mate authority fence: 'second-mate note' requires a target task id"
          if [[ -n "${CHARTROOM_SECOND_MATE_TASK:-}" ]]; then
            second_mate_task_in_scope "$note_target" >/dev/null ||
              die "second-mate authority fence: 'second-mate note $note_target' targets a task outside this wake (allowed: $CHARTROOM_SECOND_MATE_TASK)"
          fi
          return 0 ;;
        escalate)
          [[ "${CHARTROOM_SECOND_MATE_SHADOW:-}" != 1 ]] || die "second-mate shadow mode: 'second-mate escalate' is forbidden (no writes in shadow mode)"
          if [[ -n "${CHARTROOM_SECOND_MATE_TASK:-}" ]]; then
            local esc_task="" esc_ref=""
            while [[ $# -gt 0 ]]; do
              case "$1" in
                --task) [[ $# -ge 2 ]] || die "second-mate authority fence: '--task' requires a value"; esc_task="$2"; shift 2 ;;
                --ref) [[ $# -ge 2 ]] || die "second-mate authority fence: '--ref' requires a value"; esc_ref="$2"; shift 2 ;;
                --project|--reason|--summary|--recommended) shift 2 ;;
                --breaking) shift ;;
                *) shift ;;
              esac
            done
            if [[ -n "$esc_task" ]]; then
              second_mate_task_in_scope "$esc_task" >/dev/null ||
                die "second-mate authority fence: 'second-mate escalate --task $esc_task' targets a task outside this wake (allowed: $CHARTROOM_SECOND_MATE_TASK)"
            fi
            if [[ "$esc_ref" =~ ^p-[0-9a-f]{4,16}$ ]] && declare -F permit_ref >/dev/null 2>&1 && permit_ref "$esc_ref" 2>/dev/null; then
              if [[ "$PR_TASK" != "$CHARTROOM_SECOND_MATE_TASK" ]]; then
                die "second-mate authority fence: 'second-mate escalate --ref $esc_ref' targets a task outside this wake (allowed: $CHARTROOM_SECOND_MATE_TASK)"
              fi
            fi
          fi
          return 0 ;;
        *) die "second-mate authority fence: 'second-mate $sub' is forbidden during a second-mate run" ;;
      esac ;;
    *)
      die "second-mate authority fence: '$cmd' is forbidden during a second-mate run" ;;
  esac
}

# PreToolUse sandbox hook for Claude judgment runs (invoked via sm-settings.json).
# Allows only:
#   - Read/Glob/Grep strictly inside the task dir, parent task dir (if review), or task worktree
#     (never under permits/, '..' traversals, or secret files)
#   - Bash matching the exact shape ^(CHARTROOM_HOME=<this home> )?(chartroom|<CR_BIN>)( |$)
#     with no non-space whitespace, no shell operators, and passing second_mate_fence directly.
# Denies Write, Edit, WebFetch, WebSearch, MCP tools, and arbitrary shell commands.
second_mate_hook_cmd() {
  local payload tool path pattern cmd tid="${CHARTROOM_SECOND_MATE_TASK:-}" wt="" td="" parent="" ptd="" permits
  payload="$(cat 2>/dev/null || true)"
  tool="$(jq -r '.tool_name // ""' <<<"$payload" 2>/dev/null || true)"
  permits="$(permit_root)"
  if [[ -n "$tid" ]] && task_exists "$tid"; then
    td="$(tdir "$tid")"
    wt="$(meta "$tid" worktree 2>/dev/null || true)"
    parent="$(meta "$tid" review_of 2>/dev/null || true)"
    [[ -n "$parent" ]] && ptd="$(tdir "$parent")"
  fi
  sm_hook_deny() {
    jq -cn --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
    exit 0
  }
  sm_hook_allow() {
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow"}}\n'
    exit 0
  }
  case "$tool" in
    Read|Glob|Grep)
      path="$(jq -r '.tool_input.file_path // .tool_input.path // ""' <<<"$payload" 2>/dev/null || true)"
      [[ -n "$path" ]] || sm_hook_deny "second-mate sandbox: $tool requires an explicit path inside the task dir or worktree"
      [[ "$path" != *".."* ]] || sm_hook_deny "second-mate sandbox: '..' is not allowed in path"
      sm_secret_path() {
        local s="${1,,}"
        [[ "$s" =~ (^|/)(\.env([./]|$)|\.envrc(/|$)|[^/]*\.env(/|$)|\.npmrc(/|$)|\.netrc(/|$)|\.pypirc(/|$)|id_rsa([./]|$)|id_ed25519([./]|$)|credentials\.[^/]+$|[^/]*\.(pem|p12|pfx|key)$) ]] && return 0
        [[ "$s" =~ (^|/)\.(ssh|aws|gnupg|kube)(/|$) ]] && return 0
        return 1
      }
      sm_secret_glob() {
        local g="${1,,}" seg ext
        sm_secret_path "$g" && return 0
        [[ "$g" == "**" || "$g" == *"/**" ]] && return 0
        local -a segs=()
        IFS=/ read -r -a segs <<<"$g"
        for seg in "${segs[@]}"; do
          [[ -z "$seg" || "$seg" == "**" ]] && continue
          [[ "$seg" == .* || "$seg" == \?* || "$seg" == \[* || "$seg" == \{* ]] && return 0
          [[ "$seg" == *",."* || "$seg" == *"{."* ]] && return 0
          [[ "$seg" =~ (npmrc|netrc|pypirc|cred|secret|id_rsa|id_ed25519|^id_) ]] && return 0
          if [[ "$seg" == *[\*\?\[\]\{\}]* ]]; then
            [[ "$seg" == *env* ]] && return 0
            [[ "$seg" == *.* ]] || return 0
            ext="${seg##*.}"
            [[ "$ext" =~ ^[a-z0-9_+-]+$ ]] || return 0
            [[ "$ext" =~ ^(env|envrc|pem|p12|pfx|key)$ ]] && return 0
          fi
        done
        return 1
      }
      if [[ "$tool" == Glob ]]; then
        pattern="$(jq -r '.tool_input.pattern // ""' <<<"$payload" 2>/dev/null || true)"
        [[ "$pattern" != *".."* ]] || sm_hook_deny "second-mate sandbox: '..' is not allowed in Glob pattern"
        [[ "$pattern" != /* && "$pattern" != "~"* ]] || sm_hook_deny "second-mate sandbox: absolute or home-relative Glob pattern is not allowed"
        if sm_secret_glob "$pattern"; then
          sm_hook_deny "second-mate sandbox: globbing secret/env files is denied"
        fi
      elif [[ "$tool" == Grep ]]; then
        local gglob gtype
        gglob="$(jq -r '.tool_input.glob // ""' <<<"$payload" 2>/dev/null || true)"
        [[ "$gglob" != *".."* ]] || sm_hook_deny "second-mate sandbox: '..' is not allowed in Grep glob"
        [[ "$gglob" != /* && "$gglob" != "~"* ]] || sm_hook_deny "second-mate sandbox: absolute or home-relative Grep glob is not allowed"
        if [[ -n "$gglob" ]] && sm_secret_glob "$gglob"; then
          sm_hook_deny "second-mate sandbox: grepping secret/env files is denied"
        fi
        gtype="$(jq -r '.tool_input.type // ""' <<<"$payload" 2>/dev/null || true)"
        if [[ "${gtype,,}" =~ ^(env|dotenv|pem|key|secret|secrets)$ ]]; then
          sm_hook_deny "second-mate sandbox: grepping secret/env file type '$gtype' is denied"
        fi
      fi
      local rpath="$path"
      if [[ -e "$path" ]]; then rpath="$(realpath_f "$path" 2>/dev/null || printf '%s' "$path")"; fi
      if [[ "$rpath" == "$permits" || "$rpath" == "$permits"/* ]]; then
        sm_hook_deny "second-mate sandbox: direct reads of permits/ are denied (use chartroom permit show)"
      fi
      if sm_secret_path "$path" || sm_secret_path "$rpath"; then
        sm_hook_deny "second-mate sandbox: reading secret/env files is denied"
      fi
      local ok=0 root rroot
      for root in "$td" "$ptd" "$wt"; do
        [[ -n "$root" ]] || continue
        rroot="$root"
        [[ -e "$root" ]] && rroot="$(realpath_f "$root" 2>/dev/null || printf '%s' "$root")"
        if [[ "$rpath" == "$rroot" || "$rpath" == "$rroot"/* ]]; then ok=1; break; fi
      done
      (( ok == 1 )) || sm_hook_deny "second-mate sandbox: $tool path '$path' is outside the task dir and worktree"
      sm_hook_allow ;;
    Bash)
      cmd="$(jq -r '.tool_input.command // ""' <<<"$payload" 2>/dev/null || true)"
      [[ -n "$cmd" ]] || sm_hook_deny "second-mate sandbox: empty Bash command"
      # Never allow newlines, CR, VT, or FF anywhere in the command (prevents comment-vs-quote
      # line-splitting such as `chartroom status #'<LF>cmd #'`).
      if [[ "$cmd" == *$'\n'* || "$cmd" == *$'\r'* || "$cmd" == *$'\v'* || "$cmd" == *$'\f'* ]]; then
        sm_hook_deny "second-mate sandbox: Bash command must be a single line (no newlines or CR)"
      fi
      if [[ "$cmd" == " "* || "$cmd" == *" " || "$cmd" == $'\t'* || "$cmd" == *$'\t' ]]; then
        sm_hook_deny "second-mate sandbox: Bash command may not have leading or trailing whitespace"
      fi
      # Enforce exact literal shape: ^(CHARTROOM_HOME=<this CR_HOME> )?(chartroom|<CR_BIN>)( |$)
      local rest="$cmd" expected_prefix="CHARTROOM_HOME=${CR_HOME} "
      if [[ "$rest" == CHARTROOM_HOME=* ]]; then
        if [[ "$rest" != "${expected_prefix}"* ]]; then
          sm_hook_deny "second-mate sandbox: CHARTROOM_HOME prefix must match '$CR_HOME' followed by a single space"
        fi
        rest="${rest#"$expected_prefix"}"
      fi
      local bin_ok=0 after=""
      if [[ "$rest" == "$CR_BIN" ]]; then
        bin_ok=1; after=""
      elif [[ "$rest" == "$CR_BIN "* ]]; then
        bin_ok=1; after="${rest#"$CR_BIN "}"
      elif [[ "$rest" == "chartroom" || "$rest" == "chartroom "* ]]; then
        local path_cr="" r_path_cr="" r_cr_bin=""
        path_cr="$(type -P chartroom 2>/dev/null || true)"
        if [[ -n "$path_cr" ]]; then
          r_path_cr="$(realpath_f "$path_cr" 2>/dev/null || printf '%s' "$path_cr")"
          r_cr_bin="$(realpath_f "$CR_BIN" 2>/dev/null || printf '%s' "$CR_BIN")"
          if [[ "$r_path_cr" != "$r_cr_bin" ]]; then
            sm_hook_deny "second-mate sandbox: 'chartroom' on PATH ($r_path_cr) does not match this service binary ($r_cr_bin); invoke '$CR_BIN' directly"
          fi
        fi
        bin_ok=1
        if [[ "$rest" == "chartroom" ]]; then after=""; else after="${rest#"chartroom "}"; fi
      fi
      if (( bin_ok != 1 )); then
        sm_hook_deny "second-mate sandbox: Bash must invoke '$CR_BIN' (or 'chartroom') directly with exact single-space prefix"
      fi
      if [[ "$after" == " "* ]]; then
        sm_hook_deny "second-mate sandbox: Bash command may not contain multiple spaces after binary"
      fi
      # Bash-accurate quote-aware single-line argument parser:
      #   - Everywhere: denies NUL, LF, CR, VT, FF.
      #   - Unquoted: denies all shell operators, comments (`#`), expansions, globs, braces, tilde,
      #     backslashes, and non-space whitespace (blocks chaining, pipes, redirects, `#`, `{a,b}`,
      #     `$VAR`, `$'...'`, globs).
      #   - Double quotes ("..."): allows ordinary single-line punctuation (`; & | < > -> # \t`)
      #     inside steer/note/summary messages while denying `$`, backticks, `\`, and `!`.
      #   - Single quotes ('...'): fully literal in bash (zero expansion), allows any single-line text.
      # Fails closed on unmatched quotes or control chars, then runs second_mate_fence directly.
      local -a sm_argv=()
      if [[ -n "$after" ]]; then
        local line_arg parse_ok=0
        while IFS= read -r -d '' line_arg; do
          if [[ "$line_arg" == "__SM_PARSE_OK__" ]]; then
            parse_ok=1
            break
          fi
          sm_argv+=("$line_arg")
        done < <(perl -e '
          use strict;
          my $s = shift @ARGV;
          exit 2 if $s =~ /[\x00\x0a\x0b\x0c\x0d]/;
          my @args;
          my $cur = "";
          my $in_word = 0;
          my $state = 0; # 0=unquoted, 1=single, 2=double
          my $len = length($s);
          for (my $i = 0; $i < $len; $i++) {
            my $ch = substr($s, $i, 1);
            if ($state == 0) {
              if ($ch eq " ") {
                if ($in_word) { push @args, $cur; $cur = ""; $in_word = 0; }
              } elsif ($ch eq "\x27") {
                $state = 1; $in_word = 1;
              } elsif ($ch eq "\"") {
                $state = 2; $in_word = 1;
              } elsif ($ch =~ /[;&|<>`\$(){}*?\[\]~!#\\\t\n]/) {
                exit 2;
              } else {
                $cur .= $ch; $in_word = 1;
              }
            } elsif ($state == 1) {
              if ($ch eq "\x27") {
                $state = 0;
              } else {
                $cur .= $ch;
              }
            } else {
              if ($ch eq "\"") {
                $state = 0;
              } elsif ($ch =~ /[`\$\\!]/) {
                exit 2;
              } else {
                $cur .= $ch;
              }
            }
          }
          exit 2 if $state != 0;
          push @args, $cur if $in_word;
          exit 2 if !@args;
          for my $x (@args) {
            exit 2 if $x eq "__SM_PARSE_OK__";
            print $x, "\0";
          }
          print "__SM_PARSE_OK__\0";
        ' "$after" 2>/dev/null)
        (( parse_ok == 1 )) || sm_hook_deny "second-mate sandbox: invalid or unsafe chartroom arguments (single line only; no unquoted shell metacharacters, #, braces, globs, or \$ / backticks in double quotes)"
      fi
      (( ${#sm_argv[@]} > 0 )) || sm_hook_deny "second-mate sandbox: chartroom subcommand required"
      local fence_err=""
      if ! fence_err="$( ( second_mate_fence "${sm_argv[@]}" ) 2>&1 )"; then
        sm_hook_deny "${fence_err:-second-mate authority fence: command denied}"
      fi
      sm_hook_allow ;;
    *)
      sm_hook_deny "second-mate sandbox: tool '$tool' is not allowed during a second-mate judgment run" ;;
  esac
}

second_mate_write_settings() { # prints path to sm-settings.json
  local d f cmd content tmp
  d="$(second_mate_dir)"; mkdir -p "$d"
  f="$d/sm-settings.json"
  cmd="CHARTROOM_HOME=$(printf '%q' "$CR_HOME") $(printf '%q' "$CR_BIN") second-mate hook"
  content="$(jq -cn --arg c "$cmd" '{hooks: {PreToolUse: [{matcher: ".*", hooks: [{type: "command", command: $c, timeout: 15}]}]}}')"
  if [[ -s "$f" && "$(cat "$f" 2>/dev/null || true)" == "$content" ]]; then
    printf '%s' "$f"
    return 0
  fi
  tmp="$(mktemp "$f.tmp.XXXXXX")"
  printf '%s\n' "$content" >"$tmp" && mv "$tmp" "$f" || rm -f "$tmp"
  printf '%s' "$f"
}

# ---------------------------------------------------------------- committed watermark & locks

second_mate_initial_offset() { # <task-id> -> prints 0 or migrated_log_bytes
  local id="$1" mj
  if task_exists "$id"; then
    meta_path "$id"
    if [[ -f "$META_PATH" ]]; then
      mj="$(<"$META_PATH")"
      if [[ "$mj" =~ \"migrated_log_bytes\":[[:space:]]*\"([0-9]+)\" ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
        return 0
      fi
    fi
  fi
  printf '0'
}

# Ensure <task-id> has an entry in .committed before a wake is handled so any crash mid-judgment
# (for a task created after the daemon started) rewinds to 0 / migrated_log_bytes on fallback or restart.
second_mate_ensure_committed_entry() { # <task-id>
  local id="$1" f lock me="${BASHPID:-$$}" init_off tmp
  f="$(second_mate_committed_file)"
  lock="$(second_mate_dir)/.committed.lock"
  mkdir -p "$(second_mate_dir)"
  if [[ -f "$f" ]] && awk -F'\t' -v id="$id" '$1 == id { found = 1; exit } END { exit (found ? 0 : 1) }' "$f"; then
    return 0
  fi
  init_off="$(second_mate_initial_offset "$id")"
  second_mate_symlink_lock_acquire "$lock" "$me" 100 0.05 || return 1
  if ! [[ -f "$f" ]] || ! awk -F'\t' -v id="$id" '$1 == id { found = 1; exit } END { exit (found ? 0 : 1) }' "$f"; then
    tmp="$(mktemp "$f.tmp.XXXXXX")"
    if [[ -f "$f" ]]; then cp -- "$f" "$tmp"; else : >"$tmp"; fi
    printf '%s\t%s\n' "$id" "$init_off" >>"$tmp" && mv "$tmp" "$f" || rm -f "$tmp"
  fi
  second_mate_symlink_lock_release "$lock" "$me"
  return 0
}

# List all XO watch cursor files in this home (.watch-cursor and .watch-cursor.client-*),
# excluding second-mate's own cursors and transient .tmp.* / .gate.* files.
second_mate_xo_cursor_files() {
  local f base
  shopt -s nullglob
  [[ -f "$CURSOR_FILE" ]] && printf '%s\n' "$CURSOR_FILE"
  for f in "$CR_HOME"/.watch-cursor.client-*; do
    [[ -f "$f" ]] || continue
    base="${f##*/}"
    case "$base" in
      *.tmp.*|*.gate.*) continue ;;
    esac
    printf '%s\n' "$f"
  done
}

second_mate_xo_floor_file() { printf '%s/xo-consumed.tsv' "$(second_mate_dir)"; }
second_mate_started_epoch_file() { printf '%s/.started-epoch' "$(second_mate_dir)"; }

second_mate_file_mtime() { # <path> -> epoch seconds or 0
  local m
  m="$(stat -c %Y "$1" 2>/dev/null)" || m="$(stat -f %m "$1" 2>/dev/null)" || m=0
  [[ "$m" =~ ^[0-9]+$ ]] || m=0
  printf '%s' "$m"
}

# Persist monotonic max per-task offsets consumed by a persisted (non-gate) full-stream XO cursor
# during an outage or off period so fresh streams / recreated cursors never replay handled wakes.
second_mate_record_xo_floor() { # <cursor-file>
  local src="$1" f tmp
  local -a inputs=()
  [[ -f "$src" ]] || return 0
  f="$(second_mate_xo_floor_file)"
  [[ -f "$(second_mate_committed_file)" || -f "$(second_mate_heartbeat_file)" || -f "$f" ]] || return 0
  mkdir -p "$(second_mate_dir)"
  [[ -f "$f" ]] && inputs+=("$f")
  inputs+=("$src")
  tmp="$(mktemp "$f.tmp.XXXXXX")"
  awk -F'\t' '
    $1 == "" || substr($1, 1, 1) == "@" || $2 !~ /^[0-9]+$/ { next }
    { if (!($1 in max) || ($2 + 0) > max[$1]) max[$1] = $2 + 0 }
    END { for (id in max) printf "%s\t%d\n", id, max[id] }
  ' "${inputs[@]}" >"$tmp" 2>/dev/null && mv "$tmp" "$f" || rm -f "$tmp"
}

# A client XO's gate round (lib/brain.sh gate_watch1), once committed (the client acked it, or it
# printed nothing): its cursor counts for the floor as the home's own does, since the watch records
# none for a .gate.* copy, which may never be acked. Only a round that committed a down or an off:
# what a filtered stream passed over while the second mate was up is the second mate's to handle.
second_mate_record_gate_floor() { # <committed cursor-file>
  local sm
  [[ -f "$1" ]] || return 0
  sm="$(awk -F'\t' '$1 == "@sm" { s = $2 } END { print s }' "$1" 2>/dev/null)"
  case "$sm" in down|off) second_mate_record_xo_floor "$1" ;; esac
}

# True when a persisted full-stream XO cursor has already taken over since the daemon last started
# (so a fresh stream or recreated cursor must not spam [second-mate down] or replay outage wakes).
second_mate_xo_already_down() {
  local ffloor sf start_ep=0 xc xc_sm id a mt
  ffloor="$(second_mate_xo_floor_file)"
  [[ -f "$ffloor" ]] && return 0
  sf="$(second_mate_started_epoch_file)"
  [[ -f "$sf" ]] && start_ep="$(cat "$sf" 2>/dev/null || echo 0)"
  [[ "$start_ep" =~ ^[0-9]+$ ]] || start_ep=0
  while IFS= read -r xc; do
    [[ -n "$xc" && -f "$xc" ]] || continue
    xc_sm=""
    while IFS=$'\t' read -r id a _; do
      [[ "$id" == "@sm" ]] && xc_sm="$a"
    done <"$xc"
    if [[ "$xc_sm" == down || "$xc_sm" == off || "$xc_sm" == full ]]; then
      mt="$(second_mate_file_mtime "$xc")"
      if (( start_ep == 0 || mt >= start_ep )); then
        return 0
      fi
    fi
  done < <(second_mate_xo_cursor_files)
  return 1
}

# Reconcile .watch-cursor.second-mate and .committed on service restart:
#   - Scan every XO cursor (.watch-cursor and .watch-cursor.client-*) and inspect its per-cursor
#     `@sm` state. For every XO cursor whose `@sm` is `down`, `off`, or `full` (XO ran on the full
#     stream while second-mate was down or off), compute the max consumed offset per task across
#     those cursors.
#   - Set each task's cursor offset to max(committed, max_xo_full), and advance .committed for any
#     task where an active full-stream XO cursor moved past .committed so XO-handled wakes (including
#     tasks created while off) are NOT replayed.
#   - When no full-stream XO cursor advanced past .committed (fast crash-restart before any XO noticed,
#     or an unacked client gate round whose cursor stayed `@sm=up`), .watch-cursor.second-mate
#     rewinds back to .committed so any in-flight wake is replayed with zero silent drops.
second_mate_reconcile_cursors() {
  local cursor committed legacy_sf legacy_sm=""
  cursor="$(second_mate_cursor_file)"
  committed="$(second_mate_committed_file)"
  legacy_sf="$(second_mate_sm_state_file)"
  [[ -f "$legacy_sf" ]] && legacy_sm="$(cat "$legacy_sf" 2>/dev/null || true)"

  local -A cur_off=() com_off=() xo_down_max=() all_ids=()
  local state_lines="" id a b m c x
  if [[ -f "$cursor" ]]; then
    while IFS=$'\t' read -r id a b; do
      case "$id" in
        "") ;;
        @state:*) state_lines+="$id"$'\t'"$a"$'\t'"$b"$'\n' ;;
        @*) ;;
        *)
          [[ "$a" =~ ^[0-9]+$ ]] || continue
          cur_off[$id]="$a"; all_ids[$id]=1 ;;
      esac
    done <"$cursor"
  fi
  if [[ -f "$committed" ]]; then
    while IFS=$'\t' read -r id a _; do
      [[ -n "$id" && "$id" != @* && "$a" =~ ^[0-9]+$ ]] || continue
      com_off[$id]="$a"; all_ids[$id]=1
    done <"$committed"
  fi

  local xc any_per_cursor_sm=0 xc_sm
  local -a xo_files=()
  while IFS= read -r xc; do
    [[ -n "$xc" ]] && xo_files+=("$xc")
  done < <(second_mate_xo_cursor_files)

  for xc in "${xo_files[@]+"${xo_files[@]}"}"; do
    xc_sm=""
    while IFS=$'\t' read -r id a _; do
      [[ "$id" == "@sm" ]] && xc_sm="$a"
    done <"$xc"
    [[ -n "$xc_sm" ]] && any_per_cursor_sm=1
    if [[ "$xc_sm" == down || "$xc_sm" == off || "$xc_sm" == full ]]; then
      while IFS=$'\t' read -r id a _; do
        [[ -n "$id" && "$id" != @* && "$a" =~ ^[0-9]+$ ]] || continue
        all_ids[$id]=1
        if [[ -z "${xo_down_max[$id]+x}" ]] || (( a > xo_down_max[$id] )); then
          xo_down_max[$id]="$a"
        fi
      done <"$xc"
    fi
  done

  # Also fold persisted xo-consumed floor (survives .watch-cursor deletion during an outage).
  local ffloor; ffloor="$(second_mate_xo_floor_file)"
  if [[ -f "$ffloor" ]]; then
    while IFS=$'\t' read -r id a _; do
      [[ -n "$id" && "$id" != @* && "$a" =~ ^[0-9]+$ ]] || continue
      all_ids[$id]=1
      if [[ -z "${xo_down_max[$id]+x}" ]] || (( a > xo_down_max[$id] )); then
        xo_down_max[$id]="$a"
      fi
    done <"$ffloor"
  fi

  # One-time backward-compatibility fallback if upgrading from legacy home-wide .watch-sm-state.
  if (( any_per_cursor_sm == 0 )) && [[ "$legacy_sm" == down && -f "$CURSOR_FILE" ]]; then
    while IFS=$'\t' read -r id a _; do
      [[ -n "$id" && "$id" != @* && "$a" =~ ^[0-9]+$ ]] || continue
      all_ids[$id]=1
      if [[ -z "${xo_down_max[$id]+x}" ]] || (( a > xo_down_max[$id] )); then
        xo_down_max[$id]="$a"
      fi
    done <"$CURSOR_FILE"
  fi
  rm -f "$legacy_sf" "$ffloor" 2>/dev/null || true

  local out_cur="" out_com="" com_dirty=0
  for id in "${!all_ids[@]}"; do
    if [[ -n "${com_off[$id]+x}" ]]; then
      c="${com_off[$id]}"
    else
      c="$(second_mate_initial_offset "$id")"
    fi
    x="${xo_down_max[$id]:-0}"
    if (( x > c )); then
      m="$x"
      com_off[$id]="$m"
      com_dirty=1
    else
      m="$c"
    fi
    out_cur+="$id"$'\t'"$m"$'\n'
  done
  out_cur+="$state_lines"
  local tmp_cur tmp_com
  tmp_cur="$(mktemp "$cursor.tmp.XXXXXX")"
  printf '%s' "$out_cur" >"$tmp_cur" && mv "$tmp_cur" "$cursor" || rm -f "$tmp_cur"
  if (( com_dirty == 1 )); then
    for id in "${!com_off[@]}"; do
      out_com+="$id"$'\t'"${com_off[$id]}"$'\n'
    done
    tmp_com="$(mktemp "$committed.tmp.XXXXXX")"
    printf '%s' "$out_com" >"$tmp_com" && mv "$tmp_com" "$committed" || rm -f "$tmp_com"
  fi
}

# On first-ever start (no .committed yet), seed both .watch-cursor.second-mate and .committed
# from min(max(eligible XO cursors), EOF) per open task:
#   - Always includes the home's own .watch-cursor regardless of mtime so wakes logged after
#     an idle XO's last poll before first start are never dropped (Review-6 P2-1, Review-12 P2-1).
#   - Age-filters only client cursors (.watch-cursor.client-*) older than
#     CHARTROOM_SECOND_MATE_SEED_MAX_AGE (default 600s) and uses max across eligible cursors
#     so a stale or lagging laptop cursor never drags a home back over already-handled history
#     (Review-11 P2-2).
#   - When at least one eligible XO cursor exists, any open task absent from every eligible XO
#     cursor was never scanned by the XO yet and is seeded at its initial offset (0 or
#     migrated_log_bytes), matching how the XO's own watch scans unseen tasks (Review-14 P2-1).
second_mate_seed_from_xo_cursors() {
  local cursor committed xc id a eof out="" max_age now_s mt eligible_xo=0
  cursor="$(second_mate_cursor_file)"
  committed="$(second_mate_committed_file)"
  max_age="$(cfg SECOND_MATE_SEED_MAX_AGE '' 600)"
  [[ "$max_age" =~ ^[0-9]+$ ]] || max_age=600
  printf -v now_s '%(%s)T' -1
  local -A cur_off=() xo_max=()
  if [[ -f "$cursor" ]]; then
    while IFS=$'\t' read -r id a _; do
      [[ -n "$id" && "$id" != @* && "$a" =~ ^[0-9]+$ ]] || continue
      cur_off[$id]="$a"
    done <"$cursor"
  fi
  local -a xo_files=()
  while IFS= read -r xc; do
    [[ -n "$xc" ]] && xo_files+=("$xc")
  done < <(second_mate_xo_cursor_files)
  for xc in "${xo_files[@]+"${xo_files[@]}"}"; do
    if [[ "$xc" != "$CURSOR_FILE" ]]; then
      mt="$(second_mate_file_mtime "$xc")"
      if (( max_age > 0 && mt > 0 && now_s - mt > max_age )); then
        continue
      fi
    fi
    eligible_xo=1
    while IFS=$'\t' read -r id a _; do
      [[ -n "$id" && "$id" != @* && "$a" =~ ^[0-9]+$ ]] || continue
      if [[ -z "${xo_max[$id]+x}" ]] || (( a > xo_max[$id] )); then
        xo_max[$id]="$a"
      fi
    done <"$xc"
  done
  for id in "${!xo_max[@]}"; do
    a="${xo_max[$id]}"
    if [[ -n "${cur_off[$id]+x}" ]]; then
      (( a < cur_off[$id] )) && cur_off[$id]="$a"
    elif task_exists "$id" && [[ -z "$(meta_file "$id" closed 2>/dev/null || true)" ]]; then
      eof=0
      events_path_fresh "$id"
      [[ -f "$EVENTS_PATH" ]] && eof=$(($(wc -c <"$EVENTS_PATH")))
      cur_off[$id]="$(( a < eof ? a : eof ))"
    fi
  done
  if (( eligible_xo == 1 )); then
    for id in "${!cur_off[@]}"; do
      [[ -z "${xo_max[$id]+x}" ]] || continue
      if task_exists "$id" && [[ -z "$(meta_file "$id" closed 2>/dev/null || true)" ]]; then
        cur_off[$id]="$(second_mate_initial_offset "$id")"
      fi
    done
  fi
  for id in "${!cur_off[@]}"; do
    out+="$id"$'\t'"${cur_off[$id]}"$'\n'
  done
  local tmp_cur
  tmp_cur="$(mktemp "$cursor.tmp.XXXXXX")"
  printf '%s' "$out" >"$tmp_cur" && mv "$tmp_cur" "$cursor" || rm -f "$tmp_cur"
  cp -- "$cursor" "$committed"
  rm -f "$(second_mate_xo_floor_file)" 2>/dev/null || true
}

second_mate_commit_offset() { # <task-id> <byte-offset>
  local id="$1" off="$2" f lock me="${BASHPID:-$$}" tmp
  [[ "$off" =~ ^[0-9]+$ ]] || return 0
  f="$(second_mate_committed_file)"
  lock="$(second_mate_dir)/.committed.lock"
  mkdir -p "$(second_mate_dir)"
  second_mate_symlink_lock_acquire "$lock" "$me" 100 0.05 || return 1
  tmp="$(mktemp "$f.tmp.XXXXXX")"
  if [[ -f "$f" ]]; then
    awk -F'\t' -v id="$id" -v off="$off" '
      $1 == id { cur = ($2 + 0); print id "\t" (off + 0 > cur ? off : cur); seen = 1; next }
      { print }
      END { if (!seen) print id "\t" off }' "$f" >"$tmp" && mv "$tmp" "$f" || rm -f "$tmp"
  else
    printf '%s\t%s\n' "$id" "$off" >"$tmp" && mv "$tmp" "$f" || rm -f "$tmp"
  fi
  second_mate_symlink_lock_release "$lock" "$me"
  return 0
}

second_mate_task_lock() { # <id> [seconds; default 120]
  local l n
  l="$(tdir "$1")/.sm-lock"; n=$(( ${2:-120} * 4 ))
  second_mate_symlink_lock_acquire "$l" "${BASHPID:-$$}" "$n" 0.25
}
second_mate_task_unlock() {
  second_mate_symlink_lock_release "$(tdir "$1")/.sm-lock" "${BASHPID:-$$}"
  return 0
}

# Process-group bounded execution: puts child in its own pgrp so timeouts AND stop/TERM kill the whole tree.
second_mate_run_bounded() { # <seconds> <cmd...>
  local secs="$1"; shift
  perl -e '
    use strict;
    my $secs = shift @ARGV;
    my $pgfile = $ENV{SM_PGID_FILE} // "";
    my $pid = fork();
    die "fork: $!" unless defined $pid;
    if ($pid == 0) {
      setpgrp(0, 0);
      exec @ARGV or exit 127;
    }
    if ($pgfile ne "") {
      if (open my $fh, ">", $pgfile) { print $fh "$pid\n"; close $fh; }
    }
    my $cleanup = sub { unlink $pgfile if $pgfile ne ""; };
    my $kill_grp = sub {
      kill "TERM", -$pid;
      select(undef, undef, undef, 0.3);
      kill "KILL", -$pid;
    };
    my $timed = 0;
    local $SIG{ALRM} = sub { $timed = 1; $kill_grp->(); };
    local $SIG{TERM} = sub { $kill_grp->(); $cleanup->(); exit 143; };
    local $SIG{INT}  = sub { $kill_grp->(); $cleanup->(); exit 130; };
    local $SIG{HUP}  = sub { $kill_grp->(); $cleanup->(); exit 129; };
    alarm($secs);
    waitpid($pid, 0);
    my $st = $?;
    alarm(0);
    $cleanup->();
    exit 124 if $timed;
    exit(($st & 127) ? (128 + ($st & 127)) : ($st >> 8));
  ' "$secs" "$@"
}

second_mate_kill_pgids_for() { # [prefix; default ""]
  local prefix="${1:-}" f pg
  shopt -s nullglob
  for f in "$(second_mate_dir)"/pgid-"${prefix}"*; do
    pg="$(cat "$f" 2>/dev/null || true)"
    if [[ "$pg" =~ ^[0-9]+$ ]] && (( pg > 1 )); then
      kill -TERM -- "-$pg" 2>/dev/null || true
      sleep 0.2
      kill -KILL -- "-$pg" 2>/dev/null || true
    fi
    rm -f "$f"
  done
}

second_mate_kill_pgids() { second_mate_kill_pgids_for ""; }

# ---------------------------------------------------------------- audit log

second_mate_audit_rotate_locked() { # <audit-file> (caller holds .audit.lock)
  local f="$1" max_b sz keep_lines
  [[ -f "$f" ]] || return 0
  max_b="$(cfg SECOND_MATE_AUDIT_MAX_BYTES '' 2097152)"
  [[ "$max_b" =~ ^[0-9]+$ ]] && (( max_b > 0 )) || max_b=2097152
  sz=$(($(wc -c <"$f")))
  if (( sz > max_b )); then
    cp -f "$f" "$f.1" 2>/dev/null || true
    keep_lines=$(( $(wc -l <"$f") / 2 ))
    (( keep_lines < 1 )) && keep_lines=1
    (( keep_lines > 1000 )) && keep_lines=1000
    local tmp_rot
    tmp_rot="$(mktemp "$f.tmp.XXXXXX")"
    tail -n "$keep_lines" "$f" >"$tmp_rot" 2>/dev/null && mv -f "$tmp_rot" "$f" || rm -f "$tmp_rot"
  fi
}

second_mate_audit_append() { # <json-object>
  local d f lock me="${BASHPID:-$$}"
  d="$(second_mate_dir)"; f="$(second_mate_audit_file)"; lock="$d/.audit.lock"
  mkdir -p "$d"
  if second_mate_symlink_lock_acquire "$lock" "$me" 100 0.05; then
    printf '%s\n' "$1" >>"$f"
    second_mate_audit_rotate_locked "$f"
    second_mate_symlink_lock_release "$lock" "$me"
    stamp_changed
    return 0
  fi
  printf '%s\n' "$1" >>"$f" || true
}

second_mate_log_cmd() { # [--since 24h|7d|YYYY-MM-DD] [--task ID] [--kind KIND] [--json]
  local since="" since_iso="" task="" kind="" json=0 f
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --since) [[ $# -ge 2 ]] || die "second-mate log: --since needs a value"; since="$2"; shift 2 ;;
      --task) [[ $# -ge 2 ]] || die "second-mate log: --task needs a task id"; task="$2"; shift 2 ;;
      --kind) [[ $# -ge 2 ]] || die "second-mate log: --kind needs a wake kind"; kind="$2"; shift 2 ;;
      --json) json=1; shift ;;
      *) die "second-mate log: unknown arg $1 (usage: chartroom second-mate log [--since 24h] [--task ID] [--kind K] [--json])" ;;
    esac
  done
  [[ -z "$since" ]] || since_iso="$(permit_since_iso "$since")"
  f="$(second_mate_audit_file)"
  if [[ ! -s "$f" ]]; then
    if [[ $json -eq 1 ]]; then echo '[]'; else echo "second-mate log: no entries"; fi
    return 0
  fi
  local rows
  rows="$(jq -R -s -c --arg since "$since_iso" --arg task "$task" --arg kind "$kind" '
    [split("\n")[] | fromjson? | select(type == "object")
     | select(($since == "" or (.ts // "") >= $since)
              and ($task == "" or .task == $task)
              and ($kind == "" or .wake_kind == $kind))]
    | sort_by(.ts // "") | reverse' "$f")"
  if [[ $json -eq 1 ]]; then jq . <<<"$rows"; return 0; fi
  jq -r 'if length == 0 then "second-mate log: no matching entries"
    else .[] | "\(.ts // "?")  \(.mode // "on")/\(.tier // "?")\(if .agent then "/\(.agent)" else "" end)  \(.wake_kind // "?")  \(.task // "-")  \(.action // "-")\(if .ruling then " [\(.ruling)]" else "" end)\(if .ref then " (\(.ref))" else "" end)\(if .duration_ms != null then "  \(.duration_ms)ms" else "" end)\(if .note then " — \(.note)" else "" end)" end' <<<"$rows"
}

# Compact summary for app_snapshot_json (lib/app.sh) and status --json.
second_mate_snapshot_json() {
  local alive=false running_stale=false stale_pid="" hb='null' since24h f
  if second_mate_daemon_alive; then
    alive=true
  elif stale_pid="$(second_mate_running_pid)"; then
    running_stale=true
  fi
  f="$(second_mate_heartbeat_file)"
  [[ -s "$f" ]] && hb="$(jq -c '.' "$f" 2>/dev/null || echo 'null')"
  since24h="$(jq -rn 'now - 86400 | floor | todate')"
  f="$(second_mate_audit_file)"
  if [[ -s "$f" ]]; then
    jq -R -s -c --arg mode "$CR_SECOND_MATE" --argjson alive "$alive" --argjson r_stale "$running_stale" \
      --arg spid "$stale_pid" --argjson hb "$hb" --arg since "$since24h" --arg model "$CR_SECOND_MATE_MODEL" \
      --arg agents "$CR_SECOND_MATE_AGENTS" --arg pmodel "$CR_SECOND_MATE_PERMIT_MODEL" '
      [split("\n")[] | fromjson? | select(type == "object")] as $all
      | [$all[] | select((.ts // "") >= $since)] as $d
      | ($hb.mode // null) as $dm
      | {mode: $mode, daemon_mode: $dm, mode_mismatch: ($alive and $dm != null and $dm != $mode),
         alive: $alive, running_stale: $r_stale, model: $model,
         permit_model: (if $pmodel == "" then null else $pmodel end),
         agents: ($agents | split(",") | map(select(length > 0))),
         last_heartbeat: ($hb.at // null), pid: (if $spid != "" then ($spid | tonumber) else ($hb.pid // null) end), in_flight: ($hb.in_flight // 0),
         counts_24h: {
           answered: ([$d[] | select((.action // "") | test("^(permit_(once|always|deny)|would_answer)$"))] | length),
           nudged: ([$d[] | select((.action // "") | test("^(steer|stop|would_steer)$"))] | length),
           verified: ([$d[] | select(.action == "verified-done" or .action == "would_verify" or (.note // "" | startswith("verified")))] | length),
           escalated: ([$d[] | select(.tier != "fast-escalate" and ((.action // "") | test("^(escalate|permit_escalate|would_escalate)$")))] | length),
           fast_escalated: ([$d[] | select(.tier == "fast-escalate")] | length)
         },
         recent: ($all | sort_by(.ts // "") | reverse | .[:25])}' "$f"
  else
    jq -cn --arg mode "$CR_SECOND_MATE" --argjson alive "$alive" --argjson r_stale "$running_stale" \
      --arg spid "$stale_pid" --argjson hb "$hb" --arg model "$CR_SECOND_MATE_MODEL" \
      --arg agents "$CR_SECOND_MATE_AGENTS" --arg pmodel "$CR_SECOND_MATE_PERMIT_MODEL" '
      ($hb.mode // null) as $dm
      | {mode: $mode, daemon_mode: $dm, mode_mismatch: ($alive and $dm != null and $dm != $mode),
         alive: $alive, running_stale: $r_stale, model: $model,
         permit_model: (if $pmodel == "" then null else $pmodel end),
         agents: ($agents | split(",") | map(select(length > 0))),
         last_heartbeat: ($hb.at // null), pid: (if $spid != "" then ($spid | tonumber) else ($hb.pid // null) end), in_flight: ($hb.in_flight // 0),
         counts_24h: {answered: 0, nudged: 0, verified: 0, escalated: 0, fast_escalated: 0},
         recent: []}'
  fi
}

second_mate_status_cmd() { # [--json]
  local json=0
  [[ "${1:-}" == --json ]] && json=1
  local snap esc_n agents_disp
  snap="$(second_mate_snapshot_json)"
  esc_n="$(if mailbox_any; then escalations_json | jq length; else echo 0; fi)"
  if [[ $json -eq 1 ]]; then
    jq --argjson esc "$esc_n" '. + {open_escalations: $esc}' <<<"$snap"
    return 0
  fi
  agents_disp="$(second_mate_agents_display)"
  jq -r --argjson esc "$esc_n" --arg age "$(second_mate_heartbeat_age)" --arg adisp "$agents_disp" '
    "second-mate: \(.mode) · " + (
      if .alive then "running (pid \(.pid), heartbeat \($age) ago, in_flight=\(.in_flight))" + (if .mode_mismatch then " [mode mismatch: config=\(.mode), daemon=\(.daemon_mode); XO on full stream]" else "" end)
      elif .running_stale then "running, heartbeat stale (pid \(.pid), heartbeat \($age) ago; watch using full stream fallback)"
      else "stopped" end),
    "  agents: \($adisp)",
    "  model: \(.model)" + (if .permit_model then " (permit: \(.permit_model))" else "" end),
    "  open escalations: \($esc)",
    "  last 24h: answered=\(.counts_24h.answered) nudged=\(.counts_24h.nudged) verified=\(.counts_24h.verified) escalated=\(.counts_24h.escalated) fast_escalated=\(.counts_24h.fast_escalated)"' <<<"$snap"
}

# ---------------------------------------------------------------- wake parsing & context bundle

# Parse a wake line "[@off:<bytes>] [<id>] [<project>] [held] <text>" into SM_WAKE_TASK,
# SM_WAKE_TEXT, SM_WAKE_KIND, SM_WAKE_PID, SM_WAKE_END_OFF, and SM_WAKE_LINE (stripped of [@off:]).
# Anchors classification on the event kind (timestamped log lines) or probe prefix (hc/herdr/stall/lost)
# so prose substrings never misclassify wakes and hc/herdr turn-ends coalesce with agent: turn-ended.
second_mate_parse_wake() { # <line>
  local line="$1" rest body
  SM_WAKE_TASK="" SM_WAKE_TEXT="" SM_WAKE_KIND="other" SM_WAKE_PID="" SM_WAKE_END_OFF="" SM_WAKE_LINE="$line"
  if [[ "$line" =~ ^\[@off:([0-9]+)\]\ (.*)$ ]]; then
    SM_WAKE_END_OFF="${BASH_REMATCH[1]}"
    line="${BASH_REMATCH[2]}"
    SM_WAKE_LINE="$line"
  fi
  [[ "$line" =~ ^\[([A-Za-z0-9][A-Za-z0-9_.-]*)\]\ (.*)$ ]] || return 1
  SM_WAKE_TASK="${BASH_REMATCH[1]}"
  rest="${BASH_REMATCH[2]}"
  # Strip optional [project] and [held] prefixes
  if [[ "$rest" =~ ^\[[^]]+\]\ (.*)$ ]]; then rest="${BASH_REMATCH[1]}"; fi
  if [[ "$rest" == "[held] "* ]]; then rest="${rest#\[held\] }"; fi
  SM_WAKE_TEXT="$rest"
  if [[ "$rest" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\ (.*)$ ]]; then
    body="${BASH_REMATCH[1]}"
    if [[ "$body" =~ ^permit:\ asks\ (p-[0-9a-f]{4,16}): ]]; then
      SM_WAKE_KIND="permit"; SM_WAKE_PID="${BASH_REMATCH[1]}"
    elif [[ "$body" == "decision: "* ]]; then SM_WAKE_KIND="decision"
    elif [[ "$body" == "done: "* ]]; then
      if [[ -n "$(meta "$SM_WAKE_TASK" review_of 2>/dev/null || true)" ]]; then SM_WAKE_KIND="review"
      else SM_WAKE_KIND="done"; fi
    elif [[ "$body" == "blocked: "* ]]; then SM_WAKE_KIND="blocked"
    elif [[ "$body" == "failed: "* ]]; then SM_WAKE_KIND="failed"
    elif [[ "$body" == "agent: turn-ended"* ]]; then SM_WAKE_KIND="turn-ended"
    elif [[ "$body" == "agent: awaiting-input"* ]]; then SM_WAKE_KIND="awaiting-input"
    elif [[ "$body" == "agent: out-of-usage"* ]]; then SM_WAKE_KIND="out-of-usage"
    elif [[ "$body" == "exited: "* ]]; then SM_WAKE_KIND="exited"
    elif [[ "$body" == "note: revive failed: "* ]]; then SM_WAKE_KIND="revive-failed"
    elif [[ "$body" == "note: waiting overdue: "* ]]; then SM_WAKE_KIND="waiting-overdue"
    elif [[ "$body" == "note: stalled:"* || "$body" == "note: stalled "* ]]; then SM_WAKE_KIND="stalled"
    elif [[ "$body" == "note: lost:"* || "$body" == "note: lost "* || "$body" == "note: gone:"* || "$body" == "note: gone "* ]]; then SM_WAKE_KIND="lost"
    elif [[ "$body" == "note: probe: "* ]]; then
      local pbody="${body#note: probe: }"
      case "$pbody" in
        "hc: agent stopped its turn"*|"herdr: agent stopped its turn"*) SM_WAKE_KIND="turn-ended" ;;
        "hc: agent reported an error"*) SM_WAKE_KIND="failed" ;;
        "lost:"*|"lost "*|"gone:"*|"gone "*) SM_WAKE_KIND="lost" ;;
      esac
    fi
  else
    case "$rest" in
      "hc: agent stopped its turn"*|"herdr: agent stopped its turn"*) SM_WAKE_KIND="turn-ended" ;;
      "hc: agent reported an error"*) SM_WAKE_KIND="failed" ;;
      "stalled:"*|"stalled "*) SM_WAKE_KIND="stalled" ;;
      "waiting overdue:"*) SM_WAKE_KIND="waiting-overdue" ;;
      "revive failed:"*) SM_WAKE_KIND="revive-failed" ;;
      "lost:"*|"lost "*|"gone:"*|"gone "*) SM_WAKE_KIND="lost" ;;
    esac
  fi
  return 0
}

# Build static, prompt-cacheable system prompt file: template + live rulings + hand-written preferences.
second_mate_build_system_prompt() { # <out-file>
  local out="$1" pref_file="" live_rules
  {
    cat "$CR_ROOT/templates/second-mate-prompt.md"
    printf '\n## Live standing rulings\n\n'
    live_rules="$(rules_live_json 2>/dev/null || echo '[]')"
    if [[ "$(jq length <<<"$live_rules")" -eq 0 ]]; then
      echo "(none)"
    else
      jq -r '.[] | "- [\(.id)] (\(.topic)): \(.text)"' <<<"$live_rules"
    fi
    if [[ -f "$CR_HOME/commander.md" ]]; then pref_file="$CR_HOME/commander.md"
    elif [[ -f "$CR_HOME/captain.md" ]]; then pref_file="$CR_HOME/captain.md"; fi
    if [[ -n "$pref_file" ]]; then
      printf '\n## Standing preferences (outside rulings block)\n\n'
      awk '
        /<!-- chartroom:rulings:start -->/ { skip = 1; next }
        /<!-- chartroom:rulings:end -->/ { skip = 0; next }
        !skip { print }' "$pref_file" | head -c 8192
      printf '\n'
    fi
  } >"$out"
}

# Build per-wake user prompt file with pre-fetched context bundle.
second_mate_build_user_prompt() { # <task-id> <wake-kind> <snap-off> <wakes-file> <permit-ids-csv-or-empty> <parent-snap-off-or-empty> <out-file> [response-mode: tools|json]
  local id="$1" kind="$2" snap_off="$3" wfile="$4" pids_csv="$5" parent_snap_off="$6" out="$7" response_mode="${8:-tools}"
  local d meta_json state live grants sm_state
  d="$(tdir "$id")"
  meta_path "$id"
  meta_json="$(jq -c '{id, title, project, kind, backend, branch, base, base_sha, plan_gate, review_of, review_task, review_result, review_pending, review_generation}' "$META_PATH" 2>/dev/null || echo '{}')"
  state="$(state_of "$id" 2>/dev/null || echo unknown)"
  live="$(live_of "$id" 2>/dev/null || echo unknown)"
  grants="$(permit_grants_json "$id" 2>/dev/null || echo '[]')"
  sm_state="$(second_mate_state_get "$id")"
  {
    printf 'MODE: %s\n' "$CR_SECOND_MATE"
    printf 'RESPONSE_MODE: %s\n' "$response_mode"
    printf 'TASK_ID: %s\n' "$id"
    printf 'WAKE_KIND: %s\n' "$kind"
    printf 'SNAP_OFF: %s\n' "$snap_off"
    if [[ -n "$parent_snap_off" ]]; then
      printf 'PARENT_SNAP_OFF: %s\n' "$parent_snap_off"
    fi
    printf 'MAX_RETRIES: %s\n' "$CR_SECOND_MATE_MAX_RETRIES"
    printf 'CHARTROOM_BIN: %s\n\n' "$CR_BIN"
    printf '## Wake line(s)\n\n'
    cat "$wfile"
    printf '\n## Task metadata\n\n%s\n' "$(jq -cn --argjson m "$meta_json" --arg st "$state" --arg lv "$live" --argjson gr "$grants" \
      '$m + {state: $st, live: $lv, grants: $gr}')"
    printf '\n## Second-mate retry state\n\n%s\n' "$sm_state"
    if [[ -f "$d/brief.md" ]]; then
      printf '\n## Task brief (up to 16 KB)\n\n'
      head -c 16384 "$d/brief.md"
      printf '\n'
    fi
    if [[ -s "$(second_mate_memory_file "$id")" ]]; then
      printf '\n## Second-mate memory (last 4 KB)\n\n'
      tail -c 4096 "$(second_mate_memory_file "$id")"
      printf '\n'
    fi
    events_path "$id"
    if [[ -f "$EVENTS_PATH" ]]; then
      printf '\n## Recent events (last 40 lines)\n\n'
      tail -n 40 "$EVENTS_PATH"
      printf '\n'
    fi
    case "$kind" in
      permit)
        if [[ -n "$pids_csv" ]]; then
          local -a p_arr=()
          local p_one card now_s left
          IFS=, read -r -a p_arr <<<"$pids_csv"
          printf -v now_s '%(%s)T' -1
          for p_one in "${p_arr[@]}"; do
            [[ -n "$p_one" ]] || continue
            card="$(permit_rows "$id" 1 | jq -c --arg p "$p_one" 'select(.id == $p)' 2>/dev/null || true)"
            left="$(jq -r --argjson now "$now_s" '((.expires_epoch // $now) - $now)' <<<"${card:-"{}"}" 2>/dev/null || echo 0)"
            printf '\n## Permission card (%s, %ss remaining)\n\n%s\n' "$p_one" "$left" "${card:-"{}"}"
          done
        fi ;;
      done)
        if [[ -f "$d/report.md" ]]; then
          printf '\n## Worker report.md (up to 12 KB)\n\n'
          head -c 12288 "$d/report.md"
          printf '\n'
        else
          printf '\n## Worker report.md\n\n(MISSING)\n'
        fi
        local base; base="$(meta "$id" base_sha 2>/dev/null || meta "$id" base 2>/dev/null || true)"
        if [[ -n "$base" ]]; then
          printf '\n## Git commits since base (%s)\n\n' "$base"
          ( cmd_git "$id" log --oneline "${base}..HEAD" 2>/dev/null || echo "(unavailable)" ) | head -n 50
          printf '\n## Git diff --stat\n\n'
          ( cmd_git "$id" diff --stat "${base}..HEAD" 2>/dev/null || echo "(unavailable)" ) | head -n 80
        fi
        printf '\n## Cold review status\n\nreview_pending=%s review_task=%s review_result=%s\n' \
          "$(meta "$id" review_pending 2>/dev/null || true)" \
          "$(meta "$id" review_task 2>/dev/null || true)" \
          "$(meta "$id" review_result 2>/dev/null || true)" ;;
      review)
        local parent verdict
        parent="$(meta "$id" review_of 2>/dev/null || true)"
        verdict="$(review_verdict "$id" 2>/dev/null || true)"
        printf '\n## Cold review verdict\n\nparent=%s verdict=%s\n' "$parent" "${verdict:-unknown}"
        if [[ -n "$parent" ]] && task_exists "$parent"; then
          printf 'parent_review_generation=%s\n' "$(meta "$parent" review_generation 2>/dev/null || echo 0)"
          printf 'parent_second_mate_state=%s\n' "$(second_mate_state_get "$parent")"
        fi
        if [[ -f "$d/report.md" ]]; then
          printf '\n## Cold review report.md (up to 12 KB)\n\n'
          head -c 12288 "$d/report.md"
          printf '\n'
        fi ;;
      stalled|turn-ended|exited|awaiting-input|out-of-usage|waiting-overdue|revive-failed|lost|blocked|failed)
        printf '\n## Worker peek (last 40 lines)\n\n'
        ( cmd_peek "$id" 40 2>/dev/null || echo "(peek unavailable)" ) | tail -n 80
        printf '\n' ;;
    esac
    if [[ "$response_mode" == json ]]; then
      printf '\n## Required JSON output (single turn, no tools)\n\n'
      printf 'Do NOT run any shell commands or edit files. Respond with ONLY a single valid JSON object (no markdown fences or surrounding prose).\n'
      if [[ "$CR_SECOND_MATE" == shadow ]]; then
        printf 'Shadow mode schema: {"action":"would_answer|would_steer|would_escalate|would_verify|would_noop","ruling":"r-xxxx or null","ref":"p-xxxx or null","note":"short explanation"}\n'
      elif [[ "$kind" == permit ]]; then
        printf 'Emit one action per open permission card listed above. Only "once" or "deny" (never "always"), and only use "permit_answer" when a live standing ruling clearly covers the call; otherwise use "permit_escalate".\n'
        printf 'Schema: {"actions":[{"kind":"permit_answer","card":"p-xxxx","decision":"once|deny","ruling":"r-xxxx","note":"short reason"},{"kind":"permit_escalate","card":"p-xxxx","note":"short context and recommendation"}]}\n'
      else
        printf 'Emit the action(s) for the second-mate daemon to execute through the mechanical fence — pick ONE primary action (steer, stop, or escalate) plus an optional note (never combine stop with steer, or emit all kinds together):\n'
        printf 'Schema: {"actions":[ ... ]} where each item is one of:\n'
        printf '  {"kind":"steer","task":"%s","message":"concrete instruction"}\n' "$id"
        printf '  {"kind":"stop","task":"%s"}\n' "$id"
        printf '  {"kind":"escalate","task":"%s","reason":"decision|verified-done|blocked|review|stuck|permit","ref":null,"recommended":null,"summary":"one-line summary"}\n' "$id"
        printf '  {"kind":"note","task":"%s","text":"short note"}\n' "$id"
      fi
    fi
  } >"$out"
}

# ---------------------------------------------------------------- multi-agent & JSON judgment helpers

second_mate_agent_model() { # <agent> <wake-kind>
  local agent="$1" kind="$2"
  case "$agent" in
    claude)
      case "$kind" in
        permit) printf '%s' "${CR_SECOND_MATE_PERMIT_MODEL:-$CR_SECOND_MATE_MODEL}" ;;
        stalled|turn-ended|exited|lost|waiting-overdue|revive-failed) printf '%s' "$CR_SECOND_MATE_ROUTINE_MODEL" ;;
        *) printf '%s' "$CR_SECOND_MATE_MODEL" ;;
      esac ;;
    codex) printf '%s' "${CR_CODEX_MODEL:-}" ;;
    agy) printf '%s' "${CR_AGY_MODEL:-}" ;;
    grok) printf '' ;;
  esac
}

second_mate_agent_response_mode() { # <agent> <wake-kind>
  if [[ "$2" == permit ]]; then
    printf 'json'
  elif [[ "$1" == claude ]]; then
    printf 'tools'
  else
    printf 'json'
  fi
}

# Detect a runtime usage/rate-limit error on a failed provider run.
# Checks ONLY structured provider error fields and (for non-timeout failures) anchored error lines
# in stderr — never raw stdout tails or tool output, so stack traces (e.g. cli.js:429:17) and
# quoted worker logs cannot falsely lock an agent out home-wide.
# Prints "<hit_msg>\t<reset_text>" and returns 0 on match; returns 1 otherwise.
second_mate_detect_usage_limit() { # <agent> <stdout-file> <stderr-file> <run-rc>
  local agent="$1" outf="$2" errf="$3" rc="$4"
  local is_err=0 json_err="" std_err="" match="" hit="" rtxt="" norm=""
  (( rc != 0 )) && is_err=1
  if [[ -s "$outf" ]]; then
    case "$agent" in
      claude)
        if jq -e 'type == "object" and (.is_error == true)' "$outf" >/dev/null 2>&1; then
          is_err=1
          json_err="$(jq -r '[(.subtype // ""), (.error // ""), (.result // "")] | map(select(type == "string" and length > 0)) | join("\n")' "$outf" 2>/dev/null || true)"
        elif (( rc != 0 )) && jq -e 'type == "object" and ((.error | type) == "string" and (.error | length) > 0)' "$outf" >/dev/null 2>&1; then
          json_err="$(jq -r '.error' "$outf" 2>/dev/null || true)"
        fi ;;
      codex)
        json_err="$(jq -R -s -r '
          [split("\n")[] | fromjson? | select(type == "object")
           | select(.type == "error" or .type == "turn.failed")
           | [(.code // .error.code // empty), (.message // .error.message // empty)]
           | map(select(type == "string" and length > 0)) | join(": ")]
          | join("\n")' "$outf" 2>/dev/null || true)"
        if [[ -n "$json_err" ]]; then
          if ! jq -R -s -e '[split("\n")[] | fromjson? | select(type == "object" and .type == "item.completed" and .item.type == "agent_message")] | length > 0' "$outf" >/dev/null 2>&1; then
            is_err=1
          fi
        fi ;;
      agy)
        if jq -e 'type == "object" and (.status | type) == "string" and .status != "SUCCESS"' "$outf" >/dev/null 2>&1; then
          is_err=1
          json_err="$(jq -r '[(.error // ""), (.message // ""), (.response // "")] | map(select(type == "string" and length > 0)) | join("\n")' "$outf" 2>/dev/null || true)"
        elif (( rc != 0 )) && jq -e 'type == "object" and ((.error | type) == "string" and (.error | length) > 0)' "$outf" >/dev/null 2>&1; then
          json_err="$(jq -r '.error' "$outf" 2>/dev/null || true)"
        fi ;;
      grok)
        if jq -e 'type == "object" and ((.type // "") == "error" or ((.error | type) == "string" and (.error | length) > 0))' "$outf" >/dev/null 2>&1; then
          is_err=1
          json_err="$(jq -r '[(.error // ""), (.message // "")] | map(select(type == "string" and length > 0)) | join("\n")' "$outf" 2>/dev/null || true)"
        fi ;;
    esac
  fi
  (( is_err == 1 )) || return 1
  if (( rc != 0 && rc != 124 )) && [[ -s "$errf" ]]; then
    std_err="$(tail -n 12 "$errf" 2>/dev/null || true)"
  fi
  # 1. Structured provider error fields (authoritative provider message, never tool output).
  if [[ -n "${json_err//[[:space:]]/}" ]]; then
    if declare -F usage_screen_limit >/dev/null 2>&1 && match="$(usage_screen_limit "$agent" "$json_err" headless 2>/dev/null)"; then
      printf '%s\n' "$match"
      return 0
    fi
    norm="$(sed -E "s/’/'/g; s/^[[:space:]]+//; s/[[:space:]]+$//; s/^(Error:[[:space:]]*|(■|⚠|✖|✕|✗|×)[[:space:]]*)//i" <<<"$json_err")"
    local json_re="^(usage_limit_reached|rate_limit_error|rate_limit_exceeded|resource_exhausted|http[[:space:]]+429|429([[:space:]]+too many requests|:)|too many requests|rate limit([[:space:]]+(exceeded|reached))?|quota[[:space:]]+(exceeded|exhausted|reached)|you've hit your |you hit your |claude( ai)? usage limit reached|out of (extra )?usage|individual quota reached)([[:space:].:,·•—|-].*)?$"
    if hit="$(grep -iE "$json_re" <<<"$norm" | head -n 1)" && [[ -n "$hit" ]]; then
      if declare -F usage_extract_reset_text >/dev/null 2>&1; then
        rtxt="$(usage_extract_reset_text "$json_err")"
      fi
      printf '%s\t%s\n' "$(tr '\r\n\t' '   ' <<<"$hit" | cut -c1-200)" "$rtxt"
      return 0
    fi
  fi
  # 2. Non-timeout stderr: anchored usage_screen_limit banners or anchored provider API error codes only.
  if [[ -n "${std_err//[[:space:]]/}" ]]; then
    if declare -F usage_screen_limit >/dev/null 2>&1 && match="$(usage_screen_limit "$agent" "$std_err" headless 2>/dev/null)"; then
      printf '%s\n' "$match"
      return 0
    fi
    norm="$(sed -E "s/’/'/g; s/^[[:space:]]+//; s/[[:space:]]+$//; s/^(Error:[[:space:]]*|(■|⚠|✖|✕|✗|×)[[:space:]]*)//i" <<<"$std_err")"
    local err_re='^(usage_limit_reached|rate_limit_error|rate_limit_exceeded|resource_exhausted|http[[:space:]]+429|429[[:space:]]+too many requests)([[:space:].:,·•—|-].*)?$'
    if hit="$(grep -iE "$err_re" <<<"$norm" | head -n 1)" && [[ -n "$hit" ]]; then
      if declare -F usage_extract_reset_text >/dev/null 2>&1; then
        rtxt="$(usage_extract_reset_text "$std_err")"
      fi
      printf '%s\t%s\n' "$(tr '\r\n\t' '   ' <<<"$hit" | cut -c1-200)" "$rtxt"
      return 0
    fi
  fi
  return 1
}

second_mate_record_limit_hit() { # <agent> <hit-msg> <reset-text>
  local agent="$1" hit="$2" rtxt="$3" mach="" riso=""
  declare -F usage_record_hit_limit >/dev/null 2>&1 || return 0
  if declare -F usage_machine_name >/dev/null 2>&1; then mach="$(usage_machine_name)"; fi
  if [[ -n "$rtxt" ]] && declare -F usage_parse_reset_iso >/dev/null 2>&1; then
    riso="$(usage_parse_reset_iso "$rtxt" "" "" 2>/dev/null || true)"
  fi
  # Attribute the limit hit to second-mate rather than the worker task being judged.
  usage_record_hit_limit "$agent" "$mach" "$riso" "$rtxt" "second-mate" "$hit" 0 >/dev/null 2>&1 || true
}

second_mate_parse_usage() { # <agent> <stdout-file> -> prints "in_tok\tcache_tok\tout_tok\tcost_usd"
  local agent="$1" outf="$2" row=""
  if [[ -s "$outf" ]]; then
    case "$agent" in
      codex)
        row="$(jq -R -s -r '
          ([split("\n")[] | fromjson? | select(type == "object" and .type == "turn.completed") | .usage] | last) // {}
          | [(.input_tokens // 0), (.cached_input_tokens // .cache_read_input_tokens // 0), (.output_tokens // 0), 0]
          | @tsv' "$outf" 2>/dev/null || true)" ;;
      agy)
        if jq -e 'type == "object"' "$outf" >/dev/null 2>&1; then
          row="$(jq -r '[(.usage.input_tokens // 0), (.usage.cache_read_tokens // .usage.cache_read_input_tokens // 0), (.usage.output_tokens // 0), (.total_cost_usd // 0)] | @tsv' "$outf" 2>/dev/null || true)"
        fi ;;
      *)
        if jq -e 'type == "object"' "$outf" >/dev/null 2>&1; then
          row="$(jq -r '[(.usage.input_tokens // 0), (.usage.cache_read_input_tokens // .usage.cache_read_tokens // 0), (.usage.output_tokens // 0), (.total_cost_usd // 0)] | @tsv' "$outf" 2>/dev/null || true)"
        fi ;;
    esac
  fi
  [[ -n "$row" ]] && printf '%s\n' "$row" || printf '0\t0\t0\t0\n'
}

second_mate_extract_assistant_text() { # <agent> <stdout-file> -> prints assistant text
  local agent="$1" outf="$2"
  [[ -s "$outf" ]] || return 1
  case "$agent" in
    codex)
      jq -R -s -r '
        ([split("\n")[] | fromjson? | select(type == "object")
          | if .type == "item.completed" and .item.type == "agent_message" and (.item.text | type) == "string" then .item.text
            elif (.actions | type) == "array" or (.action | type) == "string" then tojson
            elif (.result | type) == "string" then .result
            else empty end] | last) // empty' "$outf" 2>/dev/null || true ;;
    agy)
      if jq -e 'type == "object"' "$outf" >/dev/null 2>&1; then
        jq -r '
          if (.actions | type) == "array" or (.action | type) == "string" then tojson
          elif (.response | type) == "string" then .response
          elif (.result | type) == "string" then .result
          elif (.text | type) == "string" then .text
          else empty end' "$outf" 2>/dev/null || true
      else
        cat "$outf"
      fi ;;
    grok)
      if jq -e 'type == "object"' "$outf" >/dev/null 2>&1; then
        jq -r '
          if (.actions | type) == "array" or (.action | type) == "string" then tojson
          elif (.text | type) == "string" then .text
          elif (.result | type) == "string" then .result
          else empty end' "$outf" 2>/dev/null || true
      else
        cat "$outf"
      fi ;;
    *)
      if jq -e 'type == "object"' "$outf" >/dev/null 2>&1; then
        jq -r '
          if (.actions | type) == "array" or (.action | type) == "string" then tojson
          elif (.result | type) == "string" then .result
          elif (.text | type) == "string" then .text
          elif (.response | type) == "string" then .response
          else empty end' "$outf" 2>/dev/null || true
      else
        cat "$outf"
      fi ;;
  esac
}

second_mate_extract_json_obj() { # <raw-text> [require-actions 1|0] -> prints compact JSON object
  local raw="$1" req_act="${2:-1}" obj=""
  [[ -n "${raw//[[:space:]]/}" ]] || return 1
  obj="$(jq -cn --arg s "$raw" --argjson ra "$req_act" '
    def ok:
      type == "object"
      and (if $ra == 1 then ((.actions | type) == "array")
           else ((.actions | type) == "array" or (.action | type) == "string") end);
    def try_parse: (fromjson? // null) | if ok then . else null end;
    ($s | gsub("^[[:space:]]+|[[:space:]]+$"; "")) as $t
    | ($t | try_parse)
      // ($t | gsub("^```[A-Za-z0-9_-]*[[:space:]]*\n?"; "") | gsub("\n?```[[:space:]]*$"; "") | try_parse)
      // (($t | index("{")) as $a | ($t | rindex("}")) as $b
          | if $a != null and $b != null and $b > $a then ($t[$a:$b+1] | try_parse) else null end)
      // empty' 2>/dev/null || true)"
  if [[ -n "$obj" ]]; then
    printf '%s\n' "$obj"
    return 0
  fi
  local py
  py="$(cfg PYTHON '' python3)"
  if command -v "$py" >/dev/null 2>&1; then
    obj="$("$py" - "$raw" "$req_act" <<'PY' 2>/dev/null || true
import json, sys
s, req = sys.argv[1], int(sys.argv[2])
dec = json.JSONDecoder()
i, n = 0, len(s)
while i < n:
    j = s.find('{', i)
    if j < 0:
        break
    try:
        v, end = dec.raw_decode(s, j)
    except Exception:
        i = j + 1
        continue
    if isinstance(v, dict) and (isinstance(v.get('actions'), list) or (req == 0 and isinstance(v.get('action'), str))):
        print(json.dumps(v, separators=(',', ':')))
        sys.exit(0)
    i = end
PY
    )"
    if [[ -n "$obj" ]]; then
      printf '%s\n' "$obj"
      return 0
    fi
  fi
  return 1
}

# Execute validated structured JSON actions via bin/chartroom under CHARTROOM_SECOND_MATE_RUN=1
# so second_mate_fence() enforces the exact same mechanical rules regardless of which LLM answered.
# Populates SM_JSON_CARD_ERR[card] and SM_JSON_ERR on any rejected/failed actions.
second_mate_execute_json_actions() { # <id> <kind> <snap-off> <parent-snap-off> <parent> <pids-csv> <act-file> <agent> <eff-model> <json-obj>
  local id="$1" kind="$2" snap_off="$3" parent_snap_off="$4" parent="$5" pids_csv="$6" act_file="$7" agent="$8" eff_model="$9" json_obj="${10}"
  local primary_pid="${pids_csv%%,*}"
  local -A allowed_pids=()
  local -a pid_arr=()
  local p_it
  if [[ -n "$pids_csv" ]]; then
    IFS=, read -r -a pid_arr <<<"$pids_csv"
    for p_it in "${pid_arr[@]}"; do
      [[ -n "$p_it" ]] && allowed_pids[$p_it]=1
    done
  fi
  local n i act_json akind err_out="" err_line=""
  n="$(jq -r 'if (.actions | type) == "array" then (.actions | length) else 0 end' <<<"$json_obj" 2>/dev/null || echo 0)"
  if (( n <= 0 )); then
    SM_JSON_ERR="structured JSON contained no actions"
    return 1
  fi
  (( n > 20 )) && n=20

  sm_exec_fenced() {
    local out_err="" exec_rc=0
    out_err="$( (
      PATH="$(dirname "$CR_BIN"):$PATH"
      export PATH CHARTROOM_HOME="$CR_HOME" CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_SHADOW="" \
        CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND="$kind" \
        CHARTROOM_SECOND_MATE_SNAP_OFF="$snap_off" CHARTROOM_SECOND_MATE_PARENT_SNAP_OFF="$parent_snap_off" \
        CHARTROOM_SECOND_MATE_MODEL="$eff_model" CHARTROOM_SECOND_MATE_AGENT="$agent" \
        CHARTROOM_SECOND_MATE_RESPONSE_MODE="json" \
        CHARTROOM_SECOND_MATE_ACTION_FILE="$act_file" \
        CHARTROOM_SECOND_MATE_PERMIT_ID="$primary_pid" CHARTROOM_SECOND_MATE_PERMIT_IDS="$pids_csv"
      "$CR_BIN" "$@"
    ) 2>&1 >/dev/null )" || exec_rc=$?
    err_out="$out_err"
    return "$exec_rc"
  }

  local -a cmd_args=()
  local act_rc=0
  for (( i = 0; i < n; i++ )); do
    act_json="$(jq -c --argjson i "$i" '.actions[$i]' <<<"$json_obj" 2>/dev/null || true)"
    akind="$(jq -r 'if type == "object" and (.kind | type) == "string" then .kind else "" end' <<<"$act_json" 2>/dev/null || true)"
    [[ -n "$akind" ]] || continue
    if [[ "$kind" == permit && "$akind" != permit_answer && "$akind" != permit_escalate ]]; then
      local bad_card
      bad_card="$(jq -r 'if (.card | type) == "string" then .card else "" end' <<<"$act_json" 2>/dev/null || true)"
      warn "second-mate: rejected disallowed JSON action kind '$akind' during permit wake for $id"
      [[ -n "$bad_card" && -n "${allowed_pids[$bad_card]+x}" ]] && SM_JSON_CARD_ERR[$bad_card]="disallowed action kind '$akind'"
      continue
    fi
    case "$akind" in
      permit_answer)
        local card decision ruling note
        card="$(jq -r 'if (.card | type) == "string" then .card else "" end' <<<"$act_json")"
        decision="$(jq -r 'if (.decision | type) == "string" then .decision else "" end' <<<"$act_json")"
        ruling="$(jq -r 'if (.ruling | type) == "string" then .ruling else "" end' <<<"$act_json")"
        note="$(jq -r 'if (.note | type) == "string" then (.note | gsub("[\r\n]+"; " ")) else "" end' <<<"$act_json")"
        if [[ ! "$card" =~ ^p-[0-9a-f]{4,16}$ ]] || [[ -z "${allowed_pids[$card]+x}" ]]; then
          warn "second-mate: rejected JSON permit_answer targeting card '${card:-empty}' outside wake batch ($pids_csv)"
          continue
        fi
        if [[ ! "$decision" =~ ^(once|deny)$ ]]; then
          warn "second-mate: rejected JSON permit_answer for $id/$card with disallowed decision '${decision:-empty}'"
          SM_JSON_CARD_ERR[$card]="disallowed permit decision '${decision:-empty}' (only once or deny allowed)"
          continue
        fi
        if [[ ! "$ruling" =~ ^r-[0-9a-f]{4,16}$ ]]; then
          warn "second-mate: rejected JSON permit_answer for $id/$card with missing/invalid ruling '${ruling:-empty}'"
          SM_JSON_CARD_ERR[$card]="missing or invalid ruling id '${ruling:-empty}'"
          continue
        fi
        cmd_args=(permit answer "$id/$card" "$decision" --by second-mate --ruling "$ruling")
        [[ -n "$note" ]] && cmd_args+=(--note "$note")
        err_out=""
        if ! sm_exec_fenced "${cmd_args[@]}"; then
          err_line="$(head -n 1 <<<"$err_out" | tr '\r\n' ' ' | cut -c1-180)"
          warn "second-mate: fenced CLI rejected JSON permit_answer for $id/$card: $err_line"
          SM_JSON_CARD_ERR[$card]="${err_line:-rejected by chartroom CLI fence}"
        fi ;;
      permit_escalate)
        local card note
        card="$(jq -r 'if (.card | type) == "string" then .card else "" end' <<<"$act_json")"
        note="$(jq -r 'if (.note | type) == "string" then (.note | gsub("[\r\n]+"; " ")) else "" end' <<<"$act_json")"
        if [[ ! "$card" =~ ^p-[0-9a-f]{4,16}$ ]] || [[ -z "${allowed_pids[$card]+x}" ]]; then
          warn "second-mate: rejected JSON permit_escalate targeting card '${card:-empty}' outside wake batch ($pids_csv)"
          continue
        fi
        cmd_args=(permit escalate "$id/$card" --by second-mate)
        [[ -n "$note" ]] && cmd_args+=(--note "$note")
        err_out=""
        if ! sm_exec_fenced "${cmd_args[@]}"; then
          err_line="$(head -n 1 <<<"$err_out" | tr '\r\n' ' ' | cut -c1-180)"
          warn "second-mate: fenced CLI failed JSON permit_escalate for $id/$card: $err_line"
          SM_JSON_CARD_ERR[$card]="${err_line:-permit escalate failed}"
        fi ;;
      steer)
        local target msg use_off="$snap_off"
        target="$(jq -r 'if (.task | type) == "string" and .task != "" then .task else "" end' <<<"$act_json")"
        msg="$(jq -r 'if (.message | type) == "string" then (.message | gsub("[\r\n]+"; " ")) else "" end' <<<"$act_json")"
        [[ -n "$target" ]] || target="$id"
        if [[ ! "$target" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ || -z "${msg//[[:space:]]/}" ]]; then
          warn "second-mate: rejected invalid JSON steer action for $id"
          SM_JSON_ACTION_FAIL=1
          SM_JSON_ERR="invalid steer action in JSON response"
          continue
        fi
        if [[ -n "$parent" && "$target" == "$parent" && -n "$parent_snap_off" ]]; then
          use_off="$parent_snap_off"
        fi
        err_out=""; act_rc=0
        sm_exec_fenced steer "$target" --by second-mate --if-unchanged "$use_off" -- "$msg" || act_rc=$?
        if (( act_rc == 78 )); then
          warn "second-mate: JSON steer for $target preempted (--if-unchanged stale, exit 78)"
        elif (( act_rc != 0 )); then
          err_line="$(head -n 1 <<<"$err_out" | tr '\r\n' ' ' | cut -c1-180)"
          warn "second-mate: fenced CLI rejected JSON steer for $target (exit $act_rc): $err_line"
          SM_JSON_ACTION_FAIL=1
          SM_JSON_ERR="${err_line:-steer rejected by fence (exit $act_rc)}"
        fi ;;
      stop)
        local target
        target="$(jq -r 'if (.task | type) == "string" and .task != "" then .task else "" end' <<<"$act_json")"
        [[ -n "$target" ]] || target="$id"
        if [[ ! "$target" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]]; then
          warn "second-mate: rejected invalid JSON stop action for $id"
          SM_JSON_ACTION_FAIL=1
          SM_JSON_ERR="invalid stop action in JSON response"
          continue
        fi
        err_out=""; act_rc=0
        sm_exec_fenced stop "$target" || act_rc=$?
        if (( act_rc != 0 )); then
          err_line="$(head -n 1 <<<"$err_out" | tr '\r\n' ' ' | cut -c1-180)"
          warn "second-mate: fenced CLI rejected JSON stop for $target: $err_line"
          SM_JSON_ACTION_FAIL=1
          SM_JSON_ERR="${err_line:-stop rejected by fence}"
        fi ;;
      note)
        local target text
        target="$(jq -r 'if (.task | type) == "string" and .task != "" then .task else "" end' <<<"$act_json")"
        text="$(jq -r 'if (.text | type) == "string" then (.text | gsub("[\r\n]+"; " ")) else "" end' <<<"$act_json")"
        [[ -n "$target" ]] || target="$id"
        if [[ ! "$target" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ || -z "${text//[[:space:]]/}" ]]; then
          warn "second-mate: rejected invalid JSON note action for $id"
          continue
        fi
        err_out=""
        if ! sm_exec_fenced second-mate note "$target" "$text"; then
          err_line="$(head -n 1 <<<"$err_out" | tr '\r\n' ' ' | cut -c1-180)"
          warn "second-mate: fenced CLI rejected JSON note for $target: $err_line"
        fi ;;
      escalate)
        local target reason eref erec summary
        target="$(jq -r 'if (.task | type) == "string" and .task != "" then .task else "" end' <<<"$act_json")"
        reason="$(jq -r 'if (.reason | type) == "string" then .reason else "" end' <<<"$act_json")"
        eref="$(jq -r 'if (.ref | type) == "string" then .ref else "" end' <<<"$act_json")"
        erec="$(jq -r 'if (.recommended | type) == "string" then (.recommended | gsub("[\r\n]+"; " ")) else "" end' <<<"$act_json")"
        summary="$(jq -r 'if (.summary | type) == "string" then (.summary | gsub("[\r\n]+"; " ")) else "" end' <<<"$act_json")"
        [[ -n "$target" ]] || target="$id"
        if [[ ! "$target" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ || ! "$reason" =~ ^(permit|decision|verified-done|blocked|review|stuck|schedule)$ || -z "${summary//[[:space:]]/}" ]]; then
          warn "second-mate: rejected invalid JSON escalate action for $id (reason='$reason')"
          SM_JSON_ACTION_FAIL=1
          SM_JSON_ERR="invalid escalate action in JSON response"
          continue
        fi
        cmd_args=(second-mate escalate --task "$target" --reason "$reason" --summary "$summary")
        [[ -n "$eref" ]] && cmd_args+=(--ref "$eref")
        [[ -n "$erec" ]] && cmd_args+=(--recommended "$erec")
        err_out=""; act_rc=0
        sm_exec_fenced "${cmd_args[@]}" || act_rc=$?
        if (( act_rc != 0 )); then
          err_line="$(head -n 1 <<<"$err_out" | tr '\r\n' ' ' | cut -c1-180)"
          warn "second-mate: fenced CLI rejected JSON escalate for $target: $err_line"
          SM_JSON_ACTION_FAIL=1
          SM_JSON_ERR="${err_line:-escalate rejected by fence}"
        fi ;;
      *)
        warn "second-mate: rejected unknown/disallowed JSON action kind '$akind' for $id"
        SM_JSON_ACTION_FAIL=1
        SM_JSON_ERR="disallowed JSON action kind '$akind'" ;;
    esac
  done
  return 0
}

# ---------------------------------------------------------------- per-task wake handler

second_mate_is_plan_ask() { # <task-id> <decision-text-or-wake-line>
  local id="$1" txt="$2"
  [[ "$txt" == *" decision: "* ]] && txt="${txt#* decision: }"
  jq -rn --arg t "$txt" '$t | test("plan (is )?ready for (your )?approval|approve the plan|plan\\.md (is )?ready"; "i")' | grep -qx true && return 0
  if [[ "$(meta "$id" plan_gate 2>/dev/null || true)" == 1 && -f "$(tdir "$id")/plan.md" ]]; then
    jq -rn --arg t "$txt" '$t | test("\\bplan\\b"; "i")' | grep -qx true && return 0
  fi
  return 1
}

second_mate_now_ms() {
  if [[ -n "${EPOCHREALTIME:-}" ]]; then
    local x="${EPOCHREALTIME//[!0-9]/}"
    printf '%s' "$((10#${x:0:${#x}-3}))"
  else
    printf '%s' "$(($(date +%s) * 1000))"
  fi
}

# Run a single judgment invocation (with multi-agent provider fallback, single-turn JSON mode,
# runtime rate-limit retry, bounded pgrp execution, fail-safe, and audit).
second_mate_run_judgment() { # <id> <snap-off> <kind> <wfile> <pids-csv> <wtext> <tmp-dir> <tag> [parent-snap-off]
  local id="$1" snap_off="$2" kind="$3" wfile="$4" pids_csv="$5" wtext="$6" tmp="$7" tag="$8" parent_snap_in="${9:-}"
  local t0 t1 dur mode="$CR_SECOND_MATE"
  t0="$(second_mate_now_ms)"

  local -a jpids=()
  local primary_pid=""
  if [[ -n "$pids_csv" ]]; then
    IFS=, read -r -a jpids <<<"$pids_csv"
    primary_pid="${jpids[0]:-}"
  fi

  local model timeout="$CR_SECOND_MATE_TIMEOUT"
  model="$(second_mate_agent_model claude "$kind")"
  local parent="" parent_snap_off=""
  if [[ "$kind" == review ]]; then
    parent="$(meta "$id" review_of 2>/dev/null || true)"
    if [[ -n "$parent" ]] && task_exists "$parent"; then
      if [[ "$parent_snap_in" =~ ^[0-9]+$ ]]; then
        parent_snap_off="$parent_snap_in"
      else
        parent_snap_off=0
        events_path_fresh "$parent"
        [[ -f "$EVENTS_PATH" ]] && parent_snap_off=$(($(wc -c <"$EVENTS_PATH")))
      fi
    fi
  fi

  case "$kind" in
    done|review) (( timeout < 120 )) && timeout=120 ;;
    permit)
      if (( ${#jpids[@]} > 0 )); then
        local jp card now_s left
        printf -v now_s '%(%s)T' -1
        for jp in "${jpids[@]}"; do
          card="$(permit_rows "$id" 1 | jq -c --arg p "$jp" 'select(.id == $p)' 2>/dev/null || true)"
          left="$(jq -r --argjson now "$now_s" '((.expires_epoch // ($now + 120)) - $now)' <<<"${card:-"{}"}")"
          if (( left - 30 < timeout )); then timeout=$((left - 30)); fi
        done
        (( timeout < 10 )) && timeout=10
      fi ;;
  esac

  local sys_file="$tmp/system-${tag}.md" prompt_file="$tmp/prompt-${tag}.md" combined_file="$tmp/combined-${tag}.md" ctx_file="$tmp/context-${tag}.json"
  local act_file="$tmp/actions-${tag}.ndjson" stdout_file="$tmp/stdout-${tag}.txt" stderr_file="$tmp/stderr-${tag}.txt"
  : >"$act_file"
  second_mate_build_system_prompt "$sys_file"

  local sm_settings; sm_settings="$(second_mate_write_settings)"
  local run_rc=0 shadow_flag="" pgfile used_agent="" used_model="$model" response_mode="tools" built_rmode=""
  [[ "$mode" == shadow ]] && shadow_flag=1
  pgfile="$(second_mate_dir)/pgid-${id}-${BASHPID}-${tag}"

  if [[ -n "${CHARTROOM_SECOND_MATE_CMD:-}" ]]; then
    used_agent="custom"
    used_model="$model"
    response_mode="tools"
    second_mate_build_user_prompt "$id" "$kind" "$snap_off" "$wfile" "$pids_csv" "$parent_snap_off" "$prompt_file" "$response_mode"
    jq -cn --arg task "$id" --arg kind "$kind" --arg mode "$mode" --arg snap "$snap_off" \
      --arg psnap "$parent_snap_off" --arg pid "$primary_pid" --arg pids "$pids_csv" \
      --arg model "$used_model" --arg agent "$used_agent" --arg rmode "$response_mode" --arg text "$wtext" --arg actf "$act_file" \
      --arg bin "$CR_BIN" --arg home "$CR_HOME" \
      '{task:$task, wake_kind:$kind, mode:$mode, snap_off:($snap|tonumber),
        parent_snap_off:(if $psnap=="" then null else ($psnap|tonumber) end),
        permit_id:(if $pid=="" then null else $pid end),
        permit_ids:(if $pids=="" then [] else ($pids | split(",")) end),
        agent:$agent, response_mode:$rmode, model:$model, wake_text:$text, action_file:$actf, chartroom_bin:$bin, chartroom_home:$home}' >"$ctx_file"
    (
      cd "$CR_HOME" || exit 1
      PATH="$(dirname "$CR_BIN"):$PATH"
      export PATH CHARTROOM_HOME="$CR_HOME" CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_SHADOW="$shadow_flag" \
        CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND="$kind" \
        CHARTROOM_SECOND_MATE_SNAP_OFF="$snap_off" CHARTROOM_SECOND_MATE_PARENT_SNAP_OFF="$parent_snap_off" \
        CHARTROOM_SECOND_MATE_MODEL="$used_model" CHARTROOM_SECOND_MATE_AGENT="$used_agent" \
        CHARTROOM_SECOND_MATE_RESPONSE_MODE="$response_mode" \
        CHARTROOM_SECOND_MATE_PROMPT_FILE="$prompt_file" CHARTROOM_SECOND_MATE_SYSTEM_FILE="$sys_file" \
        CHARTROOM_SECOND_MATE_CONTEXT_FILE="$ctx_file" CHARTROOM_SECOND_MATE_ACTION_FILE="$act_file" \
        CHARTROOM_SECOND_MATE_PERMIT_ID="$primary_pid" CHARTROOM_SECOND_MATE_PERMIT_IDS="$pids_csv" \
        SM_PGID_FILE="$pgfile"
      if [[ -x "$CHARTROOM_SECOND_MATE_CMD" ]]; then
        second_mate_run_bounded "$timeout" "$CHARTROOM_SECOND_MATE_CMD" <"$prompt_file" >"$stdout_file" 2>"$stderr_file"
      else
        second_mate_run_bounded "$timeout" bash -c "$CHARTROOM_SECOND_MATE_CMD" <"$prompt_file" >"$stdout_file" 2>"$stderr_file"
      fi
    ) || run_rc=$?
  else
    # Multi-agent provider selector & fallback loop over CHARTROOM_SECOND_MATE_AGENTS.
    local -a cand_agents=()
    IFS=, read -r -a cand_agents <<<"${CR_SECOND_MATE_AGENTS:-claude,codex,agy,grok}"
    local cand abin cand_model cand_rmode ran_any=0 any_usage_out=0 skip_reasons=""
    local sm_workdir="$tmp/workdir" max_turns=6 judge_start_s now_try_s elapsed_s rem_timeout
    [[ "$kind" == "done" || "$kind" == review ]] && max_turns=10
    mkdir -p "$sm_workdir"
    printf -v judge_start_s '%(%s)T' -1

    for cand in "${cand_agents[@]}"; do
      [[ -n "$cand" ]] || continue
      if declare -F usage_agent_out >/dev/null 2>&1 && usage_agent_out "$cand" >/dev/null 2>&1; then
        skip_reasons+="${skip_reasons:+, }$cand: out of usage"
        any_usage_out=1
        continue
      fi
      abin="$(second_mate_agent_bin "$cand")"
      if [[ -z "$abin" ]]; then
        skip_reasons+="${skip_reasons:+, }$cand: not installed"
        continue
      fi
      if declare -F agent_login_why >/dev/null 2>&1 && ! agent_login_why "$cand" >/dev/null 2>&1; then
        skip_reasons+="${skip_reasons:+, }$cand: not signed in"
        continue
      fi

      printf -v now_try_s '%(%s)T' -1
      elapsed_s=$(( now_try_s - judge_start_s ))
      (( elapsed_s < 0 )) && elapsed_s=0
      rem_timeout=$(( timeout - elapsed_s ))
      if (( rem_timeout < 5 )); then
        skip_reasons+="${skip_reasons:+, }$cand: timeout budget exhausted"
        break
      fi

      cand_model="$(second_mate_agent_model "$cand" "$kind")"
      cand_rmode="$(second_mate_agent_response_mode "$cand" "$kind")"
      if [[ "$built_rmode" != "$cand_rmode" ]]; then
        second_mate_build_user_prompt "$id" "$kind" "$snap_off" "$wfile" "$pids_csv" "$parent_snap_off" "$prompt_file" "$cand_rmode"
        built_rmode="$cand_rmode"
      fi

      : >"$stdout_file"
      : >"$stderr_file"
      run_rc=0
      case "$cand" in
        claude)
          (
            cd "$sm_workdir" || exit 1
            PATH="$(dirname "$CR_BIN"):$PATH"
            export PATH CHARTROOM_HOME="$CR_HOME" CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_SHADOW="$shadow_flag" \
              CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND="$kind" \
              CHARTROOM_SECOND_MATE_SNAP_OFF="$snap_off" CHARTROOM_SECOND_MATE_PARENT_SNAP_OFF="$parent_snap_off" \
              CHARTROOM_SECOND_MATE_MODEL="$cand_model" CHARTROOM_SECOND_MATE_AGENT="$cand" \
              CHARTROOM_SECOND_MATE_RESPONSE_MODE="$cand_rmode" \
              CHARTROOM_SECOND_MATE_ACTION_FILE="$act_file" \
              CHARTROOM_SECOND_MATE_PERMIT_ID="$primary_pid" CHARTROOM_SECOND_MATE_PERMIT_IDS="$pids_csv" \
              SM_PGID_FILE="$pgfile"
            if [[ "$cand_rmode" == json ]]; then
              second_mate_run_bounded "$rem_timeout" "$abin" -p \
                --permission-mode default \
                --output-format json --no-session-persistence --max-turns 1 \
                --tools "" --strict-mcp-config \
                --model "$cand_model" --settings "$sm_settings" \
                --system-prompt "$(cat "$sys_file")" <"$prompt_file" >"$stdout_file" 2>"$stderr_file"
            else
              second_mate_run_bounded "$rem_timeout" "$abin" -p \
                --permission-mode default \
                --output-format json --no-session-persistence --max-turns "$max_turns" \
                --model "$cand_model" --settings "$sm_settings" \
                --system-prompt "$(cat "$sys_file")" <"$prompt_file" >"$stdout_file" 2>"$stderr_file"
            fi
          ) || run_rc=$? ;;
        codex)
          { cat "$sys_file"; printf '\n\n---\n\n'; cat "$prompt_file"; } >"$combined_file"
          (
            cd "$sm_workdir" || exit 1
            export CHARTROOM_HOME="$CR_HOME" CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_SHADOW="$shadow_flag" \
              CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND="$kind" \
              CHARTROOM_SECOND_MATE_SNAP_OFF="$snap_off" CHARTROOM_SECOND_MATE_PARENT_SNAP_OFF="$parent_snap_off" \
              CHARTROOM_SECOND_MATE_MODEL="$cand_model" CHARTROOM_SECOND_MATE_AGENT="$cand" \
              CHARTROOM_SECOND_MATE_RESPONSE_MODE="$cand_rmode" \
              CHARTROOM_SECOND_MATE_PERMIT_ID="$primary_pid" CHARTROOM_SECOND_MATE_PERMIT_IDS="$pids_csv" \
              SM_PGID_FILE="$pgfile"
            local -a cargs=(exec --json -s read-only --ignore-user-config --skip-git-repo-check --ephemeral -c check_for_update_on_startup=false -c 'mcp_servers={}' -c features.shell_tool=false)
            [[ -n "$cand_model" ]] && cargs+=(-m "$cand_model")
            cargs+=(-)
            second_mate_run_bounded "$rem_timeout" "$abin" "${cargs[@]}" <"$combined_file" >"$stdout_file" 2>"$stderr_file"
          ) || run_rc=$? ;;
        agy)
          # agy --output-format json requires a non-empty -p argument (no stdin or --prompt-file;
          # -p - passes literal "-", and --input-format stream-json requires stream-json output).
          # Cap at 110 KB to stay below Linux's 128 KiB single-argv limit, and install a workspace
          # deny-all PreToolUse hook so no built-in or MCP tool can run during JSON judgment.
          { cat "$sys_file"; printf '\n\n---\n\n'; cat "$prompt_file"; } >"$combined_file"
          mkdir -p "$sm_workdir/.agents"
          printf '{"second-mate-deny":{"PreToolUse":[{"matcher":".*","hooks":[{"type":"command","command":"printf '\''{\\"decision\\":\\"deny\\",\\"reason\\":\\"second-mate JSON judgment run has no tool access\\"}\\n'\''","timeout":5}]}]}}\n' >"$sm_workdir/.agents/hooks.json"
          (
            cd "$sm_workdir" || exit 1
            export CHARTROOM_HOME="$CR_HOME" CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_SHADOW="$shadow_flag" \
              CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND="$kind" \
              CHARTROOM_SECOND_MATE_SNAP_OFF="$snap_off" CHARTROOM_SECOND_MATE_PARENT_SNAP_OFF="$parent_snap_off" \
              CHARTROOM_SECOND_MATE_MODEL="$cand_model" CHARTROOM_SECOND_MATE_AGENT="$cand" \
              CHARTROOM_SECOND_MATE_RESPONSE_MODE="$cand_rmode" \
              CHARTROOM_SECOND_MATE_PERMIT_ID="$primary_pid" CHARTROOM_SECOND_MATE_PERMIT_IDS="$pids_csv" \
              SM_PGID_FILE="$pgfile"
            local -a aargs=(--output-format json --mode plan --sandbox)
            [[ -n "$cand_model" ]] && aargs+=(--model "$cand_model")
            aargs+=("-p=$(head -c 110000 "$combined_file")")
            second_mate_run_bounded "$rem_timeout" "$abin" "${aargs[@]}" </dev/null >"$stdout_file" 2>"$stderr_file"
          ) || run_rc=$? ;;
        grok)
          (
            cd "$sm_workdir" || exit 1
            export CHARTROOM_HOME="$CR_HOME" CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_SHADOW="$shadow_flag" \
              CHARTROOM_SECOND_MATE_TASK="$id" CHARTROOM_SECOND_MATE_WAKE_KIND="$kind" \
              CHARTROOM_SECOND_MATE_SNAP_OFF="$snap_off" CHARTROOM_SECOND_MATE_PARENT_SNAP_OFF="$parent_snap_off" \
              CHARTROOM_SECOND_MATE_MODEL="$cand_model" CHARTROOM_SECOND_MATE_AGENT="$cand" \
              CHARTROOM_SECOND_MATE_RESPONSE_MODE="$cand_rmode" \
              CHARTROOM_SECOND_MATE_PERMIT_ID="$primary_pid" CHARTROOM_SECOND_MATE_PERMIT_IDS="$pids_csv" \
              SM_PGID_FILE="$pgfile"
            local -a gargs=(--no-auto-update --no-memory --no-subagents --disable-web-search --permission-mode default --output-format json --max-turns 1 --tools "" --disallowed-tools "run_terminal_cmd,write,search_replace,web_search,web_fetch,Agent" --deny "Bash Edit Write Read Grep WebFetch MCPTool" --system-prompt-file "$sys_file")
            [[ -n "$cand_model" ]] && gargs+=(-m "$cand_model")
            gargs+=(-p)
            second_mate_run_bounded "$rem_timeout" "$abin" "${gargs[@]}" <"$prompt_file" >"$stdout_file" 2>"$stderr_file"
          ) || run_rc=$? ;;
      esac
      rm -f "$pgfile"

      # Runtime usage/rate-limit check: record hit and retry immediately on the next healthy agent
      # unless a non-note tool action already landed (never double-steer).
      local hit_match=""
      if hit_match="$(second_mate_detect_usage_limit "$cand" "$stdout_file" "$stderr_file" "$run_rc")"; then
        local hit_msg="${hit_match%%$'\t'*}" hit_rtxt="${hit_match#*$'\t'}"
        second_mate_record_limit_hit "$cand" "$hit_msg" "$hit_rtxt"
        skip_reasons+="${skip_reasons:+, }$cand: hit usage limit"
        any_usage_out=1
        printf '%s second-mate: %s hit runtime usage/rate limit on task=%s kind=%s (%s); trying next agent\n' \
          "$(now)" "$cand" "$id" "$kind" "${hit_msg:0:140}" >&2
        if [[ -s "$act_file" ]] && jq -s -e 'any(.[]; .action != "note")' "$act_file" >/dev/null 2>&1; then
          # If a JSON-mode runner (e.g. grok) stopped with stopReason=max_turn_requests and produced no
      # parseable structured JSON, treat it as no valid answer and move on to the next healthy agent.
      if [[ "$cand_rmode" == json && -s "$stdout_file" ]] &&
         jq -e 'type == "object" and (.stopReason // "") == "max_turn_requests"' "$stdout_file" >/dev/null 2>&1; then
        local mtr_raw=""
        mtr_raw="$(second_mate_extract_assistant_text "$cand" "$stdout_file" 2>/dev/null || true)"
        if ! second_mate_extract_json_obj "$mtr_raw" 0 >/dev/null 2>&1; then
          skip_reasons+="${skip_reasons:+, }$cand: stopped with max_turn_requests (no JSON)"
          printf '%s second-mate: %s stopped with max_turn_requests (no JSON) on task=%s kind=%s; trying next agent\n' \
            "$(now)" "$cand" "$id" "$kind" >&2
          continue
        fi
      fi

      used_agent="$cand"; used_model="$cand_model"; response_mode="$cand_rmode"; ran_any=1
          break
        fi
        continue
      fi

      # If a JSON-mode runner (e.g. grok) stopped with stopReason=max_turn_requests and produced no
      # parseable structured JSON, treat it as no valid answer and move on to the next healthy agent.
      if [[ "$cand_rmode" == json && -s "$stdout_file" ]] &&
         jq -e 'type == "object" and (.stopReason // "") == "max_turn_requests"' "$stdout_file" >/dev/null 2>&1; then
        local mtr_raw=""
        mtr_raw="$(second_mate_extract_assistant_text "$cand" "$stdout_file" 2>/dev/null || true)"
        if ! second_mate_extract_json_obj "$mtr_raw" 0 >/dev/null 2>&1; then
          skip_reasons+="${skip_reasons:+, }$cand: stopped with max_turn_requests (no JSON)"
          printf '%s second-mate: %s stopped with max_turn_requests (no JSON) on task=%s kind=%s; trying next agent\n' \
            "$(now)" "$cand" "$id" "$kind" >&2
          continue
        fi
      fi

      used_agent="$cand"
      used_model="$cand_model"
      response_mode="$cand_rmode"
      ran_any=1
      break
    done

    # All configured agents exhausted or unavailable: escalate batch cleanly with the reasons.
    if (( ran_any == 0 )); then
      local exhaust_out="no-agent"
      (( any_usage_out == 1 )) && exhaust_out="usage-limit"
      local unote="All configured second-mate agents unavailable (${skip_reasons:-none configured}); escalating $kind wake to XO"
      printf '%s second-mate: %s (task=%s kind=%s)\n' "$(now)" "$unote" "$id" "$kind" >&2
      second_mate_escalate_batch "$id" "$wfile" "$exhaust_out" "$unote"
      return $?
    fi
  fi
  rm -f "$pgfile"

  if [[ $run_rc -ne 0 ]]; then
    local diag=""
    if [[ -s "$stdout_file" ]] && jq -e 'type == "object"' "$stdout_file" >/dev/null 2>&1; then
      diag="$(jq -r '[(.subtype // .status // .type // ""), ((.result // .error // .message // .response // "") | gsub("[\r\n]+"; " ") | .[0:240])] | map(select(length > 0)) | join(": ")' "$stdout_file" 2>/dev/null || true)"
    fi
    if [[ -z "$diag" && -s "$stderr_file" ]]; then
      diag="$(head -n 2 "$stderr_file" | tr '\r\n' ' ' | cut -c1-240)"
    fi
    printf '%s judgment runner exit=%s agent=%s task=%s kind=%s%s\n' "$(now)" "$run_rc" "$used_agent" "$id" "$kind" "${diag:+ ($diag)}" >&2
  fi

  # Extract usage/cost from provider JSON/JSONL stdout if available.
  local in_tok=0 cache_tok=0 out_tok=0 cost_usd=0
  IFS=$'\t' read -r in_tok cache_tok out_tok cost_usd < <(second_mate_parse_usage "$used_agent" "$stdout_file")
  [[ "$in_tok" =~ ^[0-9]+$ ]] || in_tok=0
  [[ "$cache_tok" =~ ^[0-9]+$ ]] || cache_tok=0
  [[ "$out_tok" =~ ^[0-9]+$ ]] || out_tok=0
  [[ "$cost_usd" =~ ^[0-9]+(\.[0-9]+)?$ ]] || cost_usd=0

  local action="" ruling="" ref="$primary_pid" note="" outcome="ok"
  if [[ "$mode" == shadow ]]; then
    # Shadow mode: parse proposed decision from stdout JSON (or structured actions); zero mutations.
    local shadow_obj="" raw_txt="" parsed_obj=""
    if [[ -s "$stdout_file" ]]; then
      shadow_obj="$(jq -s -c '
        if length == 1 and (.[0] | type) == "object" and (.[0].action | type) == "string" then .[0]
        elif length == 1 and (.[0] | type) == "object" and (.[0].result | type) == "string" then
          (.[0].result | match("\\{[^{}]*\"action\"[^{}]*\\}")?.string | fromjson? // null)
        else null end' "$stdout_file" 2>/dev/null || true)"
      if [[ -z "$shadow_obj" || "$shadow_obj" == null ]]; then
        raw_txt="$(second_mate_extract_assistant_text "$used_agent" "$stdout_file" 2>/dev/null || true)"
        if parsed_obj="$(second_mate_extract_json_obj "$raw_txt" 0)"; then
          shadow_obj="$(jq -c '
            if (.action | type) == "string" then .
            elif (.actions | type) == "array" and (.actions | length) > 0 then
              (.actions[0]) as $a
              | {action: (if $a.kind == "permit_answer" then "would_answer"
                          elif $a.kind == "permit_escalate" then "would_escalate"
                          elif $a.kind == "steer" or $a.kind == "stop" then "would_steer"
                          elif $a.kind == "escalate" and ($a.reason // "") == "verified-done" then "would_verify"
                          elif $a.kind == "escalate" then "would_escalate"
                          else "would_noop" end),
                 ruling: ($a.ruling // null),
                 ref: ($a.card // $a.ref // null),
                 note: ($a.note // $a.summary // $a.message // $a.text // null)}
            else null end' <<<"$parsed_obj" 2>/dev/null || true)"
        fi
      fi
    fi
    if [[ -n "$shadow_obj" && "$shadow_obj" != null ]]; then
      { IFS= read -r action; IFS= read -r ruling; IFS= read -r ref; IFS= read -r note; } < <(
        jq -r '(.action // "would_noop"), (.ruling // ""), (.ref // ""), (.note // "")' <<<"$shadow_obj")
      [[ "$action" == would_* ]] || action="would_${action}"
    elif [[ $run_rc -ne 0 ]]; then
      action="would_escalate"; outcome="error"; note="shadow runner exited $run_rc"
    else
      action="would_noop"; note="shadow run produced no structured action"
    fi
    t1="$(second_mate_now_ms)"; dur=$((t1 - t0))
    second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$id" --arg wk "$kind" --arg mode "$mode" \
      --arg agent "$used_agent" --arg model "$used_model" --arg act "$action" --arg ruling "$ruling" --arg ref "$ref" \
      --argjson dur "$dur" --argjson itok "${in_tok:-0}" --argjson ctok "${cache_tok:-0}" \
      --argjson otok "${out_tok:-0}" --argjson cost "${cost_usd:-0}" --arg out "$outcome" --arg note "$note" \
      '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"judge",
        agent:(if $agent=="" then null else $agent end),
        model:(if $model=="" then null else $model end), action:$act,
        ruling:(if $ruling=="" then null else $ruling end),
        ref:(if $ref=="" then null else $ref end),
        duration_ms:$dur, input_tokens:$itok, cache_read_tokens:$ctok, output_tokens:$otok, cost_usd:$cost,
        outcome:$out, note:(if $note=="" then null else $note end)}')"
    return 0
  fi

  # Structured JSON judgment execution (live mode): validate & execute actions through bin/chartroom
  # under CHARTROOM_SECOND_MATE_RUN=1 so second_mate_fence() enforces every rule uniformly.
  local -A SM_JSON_CARD_ERR=()
  local SM_JSON_ERR="" SM_JSON_ACTION_FAIL=0
  if [[ "$run_rc" -eq 0 ]]; then
    if [[ "$response_mode" == json ]]; then
      local raw_json_txt="" parsed_actions=""
      raw_json_txt="$(second_mate_extract_assistant_text "$used_agent" "$stdout_file" 2>/dev/null || true)"
      if parsed_actions="$(second_mate_extract_json_obj "$raw_json_txt" 1)"; then
        second_mate_execute_json_actions "$id" "$kind" "$snap_off" "$parent_snap_off" "$parent" "$pids_csv" "$act_file" "$used_agent" "$used_model" "$parsed_actions" || true
      else
        SM_JSON_ERR="judgment response was not valid structured JSON"
        warn "second-mate: $used_agent returned invalid structured JSON for $id ($kind)"
      fi
    elif [[ "$used_agent" == custom && ! -s "$act_file" && -s "$stdout_file" ]]; then
      local custom_raw="" custom_actions=""
      custom_raw="$(second_mate_extract_assistant_text custom "$stdout_file" 2>/dev/null || true)"
      if custom_actions="$(second_mate_extract_json_obj "$custom_raw" 1)"; then
        second_mate_execute_json_actions "$id" "$kind" "$snap_off" "$parent_snap_off" "$parent" "$pids_csv" "$act_file" "$used_agent" "$used_model" "$custom_actions" || true
      fi
    fi
  fi

  # Live mode: permit batches verify EVERY card in jpids individually so no open card is ever dropped.
  if [[ "$kind" == permit && ${#jpids[@]} -gt 0 ]]; then
    local why_fail="no action recorded" fail_outcome="noop-escalated"
    if [[ $run_rc -eq 124 ]]; then why_fail="judgment timed out after ${timeout}s"; fail_outcome="timeout"
    elif [[ $run_rc -ne 0 ]]; then why_fail="judgment runner failed (exit $run_rc)"; fail_outcome="error"
    elif [[ -n "$SM_JSON_ERR" ]]; then why_fail="$SM_JSON_ERR"; fail_outcome="error"; fi
    local first_row=1 jp card_row st esc chosen p_act p_rul p_ref p_note p_out p_err=0 card_why card_out
    local r_itok r_ctok r_otok r_cost
    t1="$(second_mate_now_ms)"; dur=$((t1 - t0))
    for jp in "${jpids[@]}"; do
      if (( first_row == 1 )); then
        r_itok="${in_tok:-0}"; r_ctok="${cache_tok:-0}"; r_otok="${out_tok:-0}"; r_cost="${cost_usd:-0}"; first_row=0
      else
        r_itok=0; r_ctok=0; r_otok=0; r_cost=0
      fi
      card_row="$(permit_rows "$id" 1 | jq -c --arg p "$jp" 'select(.id == $p)' 2>/dev/null || true)"
      st="$(jq -r '.state // "missing"' <<<"${card_row:-"{}"}")"
      esc="$(jq -r '.escalated // ""' <<<"${card_row:-"{}"}")"
      if [[ -z "$esc" ]] && second_mate_card_handed "$jp"; then esc="handed to the XO"; fi
      chosen=""
      if [[ -s "$act_file" ]]; then
        chosen="$(jq -s -c --arg p "$jp" '([.[] | select(.action != "note" and .ref == $p)] | last) // null' "$act_file" 2>/dev/null || true)"
        if [[ ( -z "$chosen" || "$chosen" == null ) && ${#jpids[@]} -eq 1 ]]; then
          chosen="$(jq -s -c '([.[] | select(.action != "note")] | last) // null' "$act_file" 2>/dev/null || true)"
        fi
      fi
      p_act=""; p_rul=""; p_ref="$jp"; p_note=""; p_out="ok"
      if [[ "$st" == open && -z "$esc" ]]; then
        card_why="$why_fail"; card_out="$fail_outcome"
        if [[ -n "${SM_JSON_CARD_ERR[$jp]:-}" ]]; then
          card_why="rejected JSON action (${SM_JSON_CARD_ERR[$jp]})"
          card_out="rejected-escalated"
        fi
        if ( CHARTROOM_SECOND_MATE_RUN=1 permit_cmd_escalate "$id/$jp" --by second-mate --note "Auto-escalated: $card_why" ) >/dev/null 2>&1; then
          p_act="permit_escalate"; p_out="$card_out"; p_note="Auto-escalated: $card_why"
        else
          warn "second-mate: failed to auto-escalate open permit $id/$jp; leaving batch uncommitted"
          p_act="permit_escalate"; p_out="escalation-failed"; p_note="Escalation failed ($card_why)"
          p_err=1
        fi
      elif [[ -n "$chosen" && "$chosen" != null ]]; then
        { IFS= read -r p_act; IFS= read -r p_rul; IFS= read -r p_ref; IFS= read -r p_note; } < <(
          jq -r '(.action // ""), (.ruling // ""), (.ref // ""), (.note // "")' <<<"$chosen")
        [[ -n "$p_ref" ]] || p_ref="$jp"
      else
        p_act="preempted"; p_out="preempted"; p_note="card already ${st}${esc:+ (escalated)}"
      fi
      second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$id" --arg wk "$kind" --arg mode "$mode" \
        --arg agent "$used_agent" --arg model "$used_model" --arg act "$p_act" --arg ruling "$p_rul" --arg ref "$p_ref" \
        --argjson dur "$dur" --argjson itok "$r_itok" --argjson ctok "$r_ctok" \
        --argjson otok "$r_otok" --argjson cost "$r_cost" --arg out "$p_out" --arg note "$p_note" \
        '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"judge",
          agent:(if $agent=="" then null else $agent end),
          model:(if $model=="" then null else $model end), action:$act,
          ruling:(if $ruling=="" then null else $ruling end),
          ref:(if $ref=="" then null else $ref end),
          duration_ms:$dur, input_tokens:$itok, cache_read_tokens:$ctok, output_tokens:$otok, cost_usd:$cost,
          outcome:$out, note:(if $note=="" then null else $note end)}')"
    done
    return "$p_err"
  fi

  # Live mode (non-permit wakes): check actions recorded in $act_file scoped to this task (or its review parent).
  local scoped_acts="[]" primary_chosen="" any_chosen=""
  if [[ -s "$act_file" ]]; then
    scoped_acts="$(jq -s -c --arg id "$id" --arg parent "$parent" '
      [.[] | select((.task // "") == $id or ($parent != "" and (.task // "") == $parent))]' "$act_file" 2>/dev/null || echo '[]')"
    primary_chosen="$(jq -c '([.[] | select(.action != "note")] | last) // null' <<<"$scoped_acts" 2>/dev/null || true)"
    any_chosen="$(jq -c 'last // null' <<<"$scoped_acts" 2>/dev/null || true)"
    # Bump retry counters when a steer occurred on a stall / done bounce / review rework.
    if jq -e 'any(.[]; .action == "steer")' <<<"$scoped_acts" >/dev/null 2>&1; then
      case "$kind" in
        stalled|turn-ended|exited|lost|waiting-overdue|revive-failed) second_mate_state_bump "$id" stall_nudges ;;
        done) second_mate_state_bump "$id" done_bounces ;;
        review)
          [[ -n "$parent" ]] && task_exists "$parent" && second_mate_state_bump "$parent" review_reworks ;;
      esac
    fi
  fi

  # For decision/blocked/failed/review/out-of-usage/awaiting-input wakes, a note alone never counts
  # as handled (must steer, stop, or escalate; Review-14 P3-1).
  # For done wakes, a note alone is accepted ONLY while a cold review is actually pending;
  # otherwise finished work MUST be steered or escalated so the XO always hears about it (Review-4 P2-1).
  local chosen="" cr_pending=0
  if [[ "$kind" == "done" ]]; then
    if [[ "$(meta "$id" review_pending 2>/dev/null || true)" == 1 ]] ||
       [[ -n "$(meta "$id" review_task 2>/dev/null || true)" && -z "$(meta "$id" review_result 2>/dev/null || true)" ]]; then
      cr_pending=1
    fi
  fi
  case "$kind" in
    decision|blocked|failed|review|out-of-usage|awaiting-input) chosen="$primary_chosen" ;;
    done)
      if (( cr_pending == 1 )); then
        if [[ -n "$primary_chosen" && "$primary_chosen" != null ]]; then chosen="$primary_chosen"; else chosen="$any_chosen"; fi
      else
        chosen="$primary_chosen"
      fi ;;
    *) if [[ -n "$primary_chosen" && "$primary_chosen" != null ]]; then chosen="$primary_chosen"; else chosen="$any_chosen"; fi ;;
  esac
  if [[ -n "$chosen" && "$chosen" != null ]]; then
    { IFS= read -r action; IFS= read -r ruling; IFS= read -r ref; IFS= read -r note; } < <(
      jq -r '(.action // ""), (.ruling // ""), (.ref // ""), (.note // "")' <<<"$chosen")
  fi
  # Detect verified-done escalation for clean audit accounting.
  if [[ "$kind" == "done" && "$action" == escalate ]] && jq -e 'any(.[]; .action == "note" and ((.note // "") | test("^verified"; "i")))' <<<"$scoped_acts" >/dev/null 2>&1; then
    action="verified-done"
  fi

  # If any non-note JSON action failed (excluding stale --if-unchanged preemption exit 78) and
  # no escalation already landed, never let a companion note mask the failure: escalate to the XO.
  if (( SM_JSON_ACTION_FAIL == 1 )) && ! jq -e 'any(.[]; .action == "escalate")' <<<"$scoped_acts" >/dev/null 2>&1; then
    action=""
  fi

  # Fail-safe: if no valid action was recorded (or a non-note JSON action failed), auto-escalate.
  if [[ -z "$action" ]]; then
    local why_fail="no action recorded"
    if [[ $run_rc -eq 124 ]]; then why_fail="judgment timed out after ${timeout}s"; outcome="timeout"
    elif [[ $run_rc -ne 0 ]]; then why_fail="judgment runner failed (exit $run_rc)"; outcome="error"
    elif (( SM_JSON_ACTION_FAIL == 1 )); then why_fail="${SM_JSON_ERR:-JSON action rejected}"; outcome="rejected-escalated"
    elif [[ -n "$SM_JSON_ERR" ]]; then why_fail="$SM_JSON_ERR"; outcome="error"
    else outcome="noop-escalated"; fi

    local verified_note=""
    if [[ $run_rc -eq 0 && "$SM_JSON_ACTION_FAIL" -eq 0 && "$scoped_acts" != "[]" ]]; then
      verified_note="$(jq -r '[.[] | select(.action == "note" and ((.note // "") | test("^verified"; "i"))) | .note] | last // ""' <<<"$scoped_acts" 2>/dev/null || true)"
    fi

    local esc_target="$id" ereason="decision" esc_summary=""
    case "$kind" in
      done)
        if [[ -n "$verified_note" ]]; then
          ereason="verified-done"
          esc_summary="Verified done (auto-escalated from note): ${verified_note:0:200}"
          outcome="note-escalated"
          action="verified-done"
          note="$verified_note"
        else
          # Never label an unverified, crashed, or timed-out done check as verified-done (Review-4 P2-2).
          ereason="decision"
        fi ;;
      review)
        [[ -n "$parent" ]] && task_exists "$parent" && esc_target="$parent"
        local rverdict=""
        rverdict="$(review_verdict "$id" 2>/dev/null || true)"
        if [[ -n "$verified_note" && "$rverdict" == clean ]]; then
          ereason="verified-done"
          esc_summary="Cold review clean (auto-escalated from note): ${verified_note:0:200}"
          outcome="note-escalated"
          action="verified-done"
          note="$verified_note"
        else
          ereason="review"
        fi ;;
      blocked|failed) ereason="blocked" ;;
      stalled|turn-ended|exited|lost|waiting-overdue|revive-failed|awaiting-input|out-of-usage) ereason="stuck" ;;
    esac
    if [[ -z "$esc_summary" ]]; then
      esc_summary="Auto-escalated ($kind): $why_fail — ${wtext:0:400}"
      action="escalate"; note="Auto-escalated: $why_fail"
    fi
    local esc_failed=0
    if ! ( second_mate_emit_escalation --task "$esc_target" --reason "$ereason" --summary "$esc_summary" ) >/dev/null 2>&1; then
      warn "second-mate: failed to emit escalation for $esc_target ($ereason); leaving batch uncommitted"
      outcome="escalation-failed"
      note="Escalation failed ($why_fail)"
      esc_failed=1
    fi
  fi

  t1="$(second_mate_now_ms)"; dur=$((t1 - t0))
  second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$id" --arg wk "$kind" --arg mode "$mode" \
    --arg agent "$used_agent" --arg model "$used_model" --arg act "$action" --arg ruling "$ruling" --arg ref "$ref" \
    --argjson dur "$dur" --argjson itok "${in_tok:-0}" --argjson ctok "${cache_tok:-0}" \
    --argjson otok "${out_tok:-0}" --argjson cost "${cost_usd:-0}" --arg out "$outcome" --arg note "$note" \
    '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"judge",
      agent:(if $agent=="" then null else $agent end),
      model:(if $model=="" then null else $model end), action:$act,
      ruling:(if $ruling=="" then null else $ruling end),
      ref:(if $ref=="" then null else $ref end),
      duration_ms:$dur, input_tokens:$itok, cache_read_tokens:$ctok, output_tokens:$otok, cost_usd:$cost,
      outcome:$out, note:(if $note=="" then null else $note end)}')"
  return "${esc_failed:-0}"
}

# Severity rank for choosing the escalation reason when escalating a mixed batch (Review-14 P2-3).
second_mate_wake_severity() { # <wake-kind> -> prints 1..5
  case "$1" in
    blocked|failed) printf '5' ;;
    decision) printf '4' ;;
    review) printf '3' ;;
    out-of-usage|awaiting-input|stalled|turn-ended|exited|lost|waiting-overdue|revive-failed) printf '2' ;;
    *) printf '1' ;;
  esac
}

# Escalate open permit cards and non-permit wakes in a coalesced wake file without running
# the judgment model (used on host-backend, shutdown, mode-flip, and dead-handler paths).
# Preserves EVERY non-permit wake's kind and text and chooses the escalation reason by severity
# rather than arrival order (Review-14 P2-3).
second_mate_escalate_batch() { # <task-id> <wfile> <outcome> <why>
  local id="$1" wfile="$2" outcome="$3" why="$4"
  local mode="$CR_SECOND_MATE"
  [[ -s "$wfile" ]] || return 0
  task_exists "$id" || return 0
  [[ -z "$(meta_file "$id" closed 2>/dev/null || true)" ]] || return 0

  local line pid card card_state act row_out esc_err=0
  local -A seen_pid=() seen_np_kind=()
  local -a np_kinds=() np_items=()
  local primary_kind="" primary_sev=0 first_text="" sev
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    second_mate_parse_wake "$line" || continue
    if [[ "$SM_WAKE_KIND" == permit && -n "$SM_WAKE_PID" ]]; then
      [[ -z "${seen_pid[$SM_WAKE_PID]+x}" ]] || continue
      seen_pid[$SM_WAKE_PID]=1
      pid="$SM_WAKE_PID"
      card="$(permit_rows "$id" 1 | jq -c --arg p "$pid" 'select(.id == $p)' 2>/dev/null || true)"
      card_state="$(jq -r '.state // "missing"' <<<"${card:-"{}"}")"
      [[ "$card_state" == open ]] || continue
      ! second_mate_card_handed "$pid" || continue
      act="escalate"; row_out="$outcome"
      if [[ "$mode" == on ]]; then
        if ! ( CHARTROOM_SECOND_MATE_RUN=1 permit_cmd_escalate "$id/$pid" --by second-mate --note "$why" ) >/dev/null 2>&1; then
          warn "second-mate: failed to escalate permit $id/$pid ($outcome)"
          row_out="escalation-failed"; esc_err=1
        fi
      else
        act="would_escalate"
      fi
      second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$id" --arg wk "permit" --arg mode "$mode" \
        --arg act "$act" --arg ref "$pid" --arg out "$row_out" --arg note "$why" \
        '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"fast-escalate", model:null, action:$act, ruling:null,
          ref:$ref, duration_ms:0, input_tokens:0, cache_read_tokens:0, output_tokens:0, cost_usd:0, outcome:$out, note:$note}')"
    else
      if [[ -z "${seen_np_kind[$SM_WAKE_KIND]+x}" ]]; then
        seen_np_kind[$SM_WAKE_KIND]=1
        np_kinds+=("$SM_WAKE_KIND")
      fi
      [[ -n "$first_text" ]] || first_text="$SM_WAKE_TEXT"
      np_items+=("[$SM_WAKE_KIND] ${SM_WAKE_TEXT:0:140}")
      sev="$(second_mate_wake_severity "$SM_WAKE_KIND")"
      if (( sev > primary_sev )); then
        primary_sev=$sev
        primary_kind="$SM_WAKE_KIND"
      fi
    fi
  done <"$wfile"

  if (( ${#np_items[@]} > 0 )); then
    local ereason="decision" esc_target="$id" parent=""
    case "$primary_kind" in
      review)
        parent="$(meta "$id" review_of 2>/dev/null || true)"
        [[ -n "$parent" ]] && esc_target="$parent"
        ereason="review" ;;
      blocked|failed) ereason="blocked" ;;
      stalled|turn-ended|exited|lost|waiting-overdue|revive-failed|awaiting-input|out-of-usage) ereason="stuck" ;;
    esac
    local summary kinds_csv="" joined_items="" item
    if (( ${#np_items[@]} == 1 )); then
      summary="Auto-escalated ($primary_kind): $why — ${first_text:0:200}"
    else
      local k
      for k in "${np_kinds[@]}"; do kinds_csv+="${kinds_csv:+, }$k"; done
      for item in "${np_items[@]}"; do joined_items+="${joined_items:+; }$item"; done
      summary="Auto-escalated ($kinds_csv): $why — ${joined_items:0:600}"
    fi
    act="escalate"; row_out="$outcome"
    if [[ "$mode" == on ]]; then
      if ! ( second_mate_emit_escalation --task "$esc_target" --reason "$ereason" --summary "$summary" ) >/dev/null 2>&1; then
        warn "second-mate: failed to emit batch escalation for $esc_target ($ereason, $outcome)"
        row_out="escalation-failed"; esc_err=1
      fi
    else
      act="would_escalate"
    fi
    second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$esc_target" --arg wk "$primary_kind" --arg mode "$mode" \
      --arg act "$act" --arg out "$row_out" --arg note "$why" \
      '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"fast-escalate", model:null, action:$act, ruling:null,
        ref:null, duration_ms:0, input_tokens:0, cache_read_tokens:0, output_tokens:0, cost_usd:0, outcome:$out, note:$note}')"
  fi
  return "$esc_err"
}

# Handle one coalesced wake batch for a task. Splits mixed batches and handles EVERY permit card
# and EVERY distinct wake kind before committing the batch's exact end-offset watermark.
second_mate_handle_task() { # <task-id> <snap-off> <wakes-file> [parent-snap-off] [commit-off]
  local id="$1" snap_off="$2" wfile="$3" parent_snap_in="${4:-}" commit_off="$2"
  if (( $# >= 5 )); then commit_off="$5"; fi
  local mode="$CR_SECOND_MATE"
  task_exists "$id" || { rm -f "$wfile"; return 0; }
  if [[ -n "$(meta_file "$id" closed 2>/dev/null || true)" ]]; then
    [[ "$mode" == on && "$commit_off" =~ ^[0-9]+$ ]] && second_mate_commit_offset "$id" "$commit_off"
    rm -f "$wfile"
    return 0
  fi
  local lock_wait="${CHARTROOM_SECOND_MATE_LOCK_TIMEOUT:-120}"
  [[ "$lock_wait" =~ ^[0-9]+$ ]] && (( lock_wait >= 1 )) || lock_wait=120
  if ! second_mate_task_lock "$id" "$lock_wait"; then
    local -a lt_pids=() lt_kinds=()
    local -A lt_seen_pid=() lt_seen_kind=()
    local lt_line lt_non_permit=0
    if [[ -f "$wfile" ]]; then
      while IFS= read -r lt_line; do
        [[ -n "$lt_line" ]] || continue
        second_mate_parse_wake "$lt_line" || continue
        if [[ -z "${lt_seen_kind[$SM_WAKE_KIND]+x}" ]]; then
          lt_seen_kind[$SM_WAKE_KIND]=1
          lt_kinds+=("$SM_WAKE_KIND")
        fi
        if [[ "$SM_WAKE_KIND" == permit && -n "$SM_WAKE_PID" ]]; then
          if [[ -z "${lt_seen_pid[$SM_WAKE_PID]+x}" ]]; then
            lt_seen_pid[$SM_WAKE_PID]=1
            lt_pids+=("$SM_WAKE_PID")
          fi
        else
          lt_non_permit=1
        fi
      done <"$wfile"
    fi
    local lt_kinds_csv="" lt_pids_csv=""
    (( ${#lt_kinds[@]} > 0 )) && lt_kinds_csv="$(IFS=,; printf '%s' "${lt_kinds[*]}")"
    (( ${#lt_pids[@]} > 0 )) && lt_pids_csv="$(IFS=,; printf '%s' "${lt_pids[*]}")"
    local lock_msg="Timed out waiting for second-mate task lock on $id; escalating wake batch"
    [[ -n "$lt_kinds_csv" ]] && lock_msg+=" (kinds: $lt_kinds_csv"
    [[ -n "$lt_pids_csv" ]] && lock_msg+="; cards: $lt_pids_csv"
    [[ -n "$lt_kinds_csv" ]] && lock_msg+=")"
    local lt_act="escalate" lt_out="lock-timeout" lt_err=0
    [[ "$mode" == on ]] || lt_act="would_escalate"
    if [[ "$mode" == on ]]; then
      local lt_p
      for lt_p in "${lt_pids[@]+"${lt_pids[@]}"}"; do
        if ! ( CHARTROOM_SECOND_MATE_RUN=1 CHARTROOM_SECOND_MATE_TASK="$id" permit_cmd_escalate "$id/$lt_p" --by second-mate --note "$lock_msg" ) >/dev/null 2>&1; then
          warn "second-mate: lock-timeout escalation failed for permit $id/$lt_p"
          lt_err=1
        fi
      done
      if (( lt_non_permit == 1 || ${#lt_pids[@]} == 0 )); then
        if ! ( second_mate_emit_escalation --task "$id" --reason stuck --summary "$lock_msg" ) >/dev/null 2>&1; then
          warn "second-mate: lock-timeout escalation failed for $id"
          lt_err=1
        fi
      fi
    fi
    (( lt_err == 1 )) && lt_out="escalation-failed"
    second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$id" --arg mode "$mode" \
      --arg act "$lt_act" --arg ref "$lt_pids_csv" --arg out "$lt_out" --arg note "$lock_msg" \
      '{ts:$ts, task:$task, wake_kind:"other", mode:$mode, tier:"fast-escalate", model:null, action:$act, ruling:null,
        ref:(if $ref == "" then null else $ref end), duration_ms:0, input_tokens:0, cache_read_tokens:0, output_tokens:0, cost_usd:0, outcome:$out, note:$note}')"
    # Keep $wfile intact when escalation failed so the supervisor's fallback/breaking backstop runs (Review-20 P3-1).
    if (( lt_err == 0 )); then
      rm -f "$wfile"
    fi
    return 1
  fi
  local tmp; tmp="$(mktemp -d "${TMPDIR:-/tmp}/chartroom-sm.XXXXXX")"
  # Keep $wfile intact until the supervisor reaps exit 0 so a crashed or signalled handler
  # (kill -9, set -e, OOM) never drops its wakes silently; the supervisor escalates any surviving $wfile.
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'; second_mate_task_unlock $(printf '%q' "$id")" EXIT

  # Tasks whose backend steer mode is host (subagent) can only be steered/stopped by the XO's
  # own host session: fast-escalate every wake instead of judging/steering them.
  if second_mate_task_is_host_steered "$id"; then
    if ! second_mate_escalate_batch "$id" "$wfile" "host-backend" "backend steer mode is host (subagent); only the XO session can steer/stop it"; then
      return 1
    fi
    [[ "$mode" == on && "$commit_off" =~ ^[0-9]+$ ]] && second_mate_commit_offset "$id" "$commit_off"
    return 0
  fi

  # Partition every line in $wfile into:
  #   - permit_pids (deduplicated in arrival order) + $tmp/w-permit.txt
  #   - distinct non-permit wake groups (stall family coalesced; decision/review/done/blocked/etc. separate)
  local -a permit_pids=() group_order=()
  local -A seen_pid=() seen_grp=() grp_kind=() grp_text=()
  local permit_text="" line grp
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    second_mate_parse_wake "$line" || continue
    if [[ "$SM_WAKE_KIND" == permit && -n "$SM_WAKE_PID" ]]; then
      printf '%s\n' "$line" >>"$tmp/w-permit.txt"
      permit_text="$SM_WAKE_TEXT"
      if [[ -z "${seen_pid[$SM_WAKE_PID]+x}" ]]; then
        seen_pid[$SM_WAKE_PID]=1
        permit_pids+=("$SM_WAKE_PID")
      fi
    else
      case "$SM_WAKE_KIND" in
        stalled|turn-ended|exited|lost|waiting-overdue|revive-failed) grp="stall" ;;
        *) grp="$SM_WAKE_KIND" ;;
      esac
      printf '%s\n' "$line" >>"$tmp/w-grp-${grp}.txt"
      if [[ -z "${seen_grp[$grp]+x}" ]]; then
        seen_grp[$grp]=1
        group_order+=("$grp")
      fi
      grp_kind[$grp]="$SM_WAKE_KIND"
      if [[ -n "${grp_text[$grp]:-}" ]]; then
        grp_text[$grp]+="; ${SM_WAKE_TEXT:0:120}"
      else
        grp_text[$grp]="$SM_WAKE_TEXT"
      fi
    fi
  done <"$wfile"

  local tag_idx=0 batch_err=0

  # 1. Handle EVERY permit card in the batch: fast-escalate each forbidden/expiring card individually,
  #    then pass ALL remaining open cards together to one judgment run (with per-card fail-safe).
  if (( ${#permit_pids[@]} > 0 )); then
    local -a judge_pids=()
    local pid card card_state why now_s left t0 t1 dur act row_out
    for pid in "${permit_pids[@]}"; do
      t0="$(second_mate_now_ms)"
      card="$(permit_rows "$id" 1 | jq -c --arg p "$pid" 'select(.id == $p)' 2>/dev/null || true)"
      card_state="$(jq -r '.state // "missing"' <<<"${card:-"{}"}")"
      [[ "$card_state" == open ]] || continue
      printf -v now_s '%(%s)T' -1
      left="$(jq -r --argjson now "$now_s" '((.expires_epoch // $now) - $now)' <<<"$card")"
      if why="$(permit_second_mate_forbidden "$id" "$card")" || (( left <= 35 )); then
        [[ -n "$why" ]] || why="card expires in ${left}s; escalating immediately"
        act="escalate"; row_out="ok"
        if [[ "$mode" == on ]]; then
          if ! ( CHARTROOM_SECOND_MATE_RUN=1 permit_cmd_escalate "$id/$pid" --by second-mate --note "$why" ) >/dev/null 2>&1; then
            warn "second-mate: fast-escalate failed for permit $id/$pid; leaving batch uncommitted"
            row_out="escalation-failed"; batch_err=1
          fi
        else
          act="would_escalate"
        fi
        t1="$(second_mate_now_ms)"; dur=$((t1 - t0))
        second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$id" --arg wk "permit" --arg mode "$mode" \
          --arg act "$act" --arg ref "$pid" --argjson dur "$dur" --arg out "$row_out" --arg note "$why" \
          '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"fast-escalate", model:null, action:$act, ruling:null,
            ref:$ref, duration_ms:$dur, input_tokens:0, cache_read_tokens:0, output_tokens:0, cost_usd:0, outcome:$out, note:$note}')"
      else
        judge_pids+=("$pid")
      fi
    done
    if (( ${#judge_pids[@]} > 0 )); then
      local pids_csv
      pids_csv="$(IFS=,; printf '%s' "${judge_pids[*]}")"
      tag_idx=$((tag_idx + 1))
      second_mate_run_judgment "$id" "$snap_off" "permit" "$tmp/w-permit.txt" "$pids_csv" "$permit_text" "$tmp" "p${tag_idx}" || batch_err=1
    fi
  fi

  # 2. Handle EVERY distinct non-permit wake group in the batch.
  local gkind gfile gtext t0 t1 dur
  for grp in "${group_order[@]}"; do
    t0="$(second_mate_now_ms)"
    gkind="${grp_kind[$grp]}"
    gfile="$tmp/w-grp-${grp}.txt"
    gtext="${grp_text[$grp]}"

    # 2a. Fast-escalate plan-gate decision lines, while preserving any remaining non-plan
    #     decision lines in the same batch for normal judgment so they are never swallowed (Review-14 P2-2).
    if [[ "$gkind" == decision ]]; then
      local -a plan_lines=() non_plan_lines=()
      local dline
      while IFS= read -r dline; do
        [[ -n "$dline" ]] || continue
        if second_mate_is_plan_ask "$id" "$dline"; then
          plan_lines+=("$dline")
        else
          non_plan_lines+=("$dline")
        fi
      done <"$gfile"
      if (( ${#plan_lines[@]} > 0 )); then
        local pl raw_p msg act
        for pl in "${plan_lines[@]}"; do
          raw_p="${pl#* decision: }"
          if [[ "${raw_p,,}" =~ ^plan\ ready\ for\ approval([:[:space:]].*)?$ ]]; then
            msg="Plan ready for approval${raw_p:23}"
          else
            msg="Plan ready for approval: $raw_p"
          fi
          act="escalate"; local plan_out="ok"
          if [[ "$mode" == on ]]; then
            if ! ( second_mate_emit_escalation --task "$id" --reason decision --summary "$msg" ) >/dev/null 2>&1; then
              warn "second-mate: fast-escalate failed for plan ask on $id; leaving batch uncommitted"
              plan_out="escalation-failed"; batch_err=1
            fi
          else
            act="would_escalate"
          fi
          t1="$(second_mate_now_ms)"; dur=$((t1 - t0))
          second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$id" --arg wk "$gkind" --arg mode "$mode" \
            --arg act "$act" --argjson dur "$dur" --arg out "$plan_out" --arg note "$msg" \
            '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"fast-escalate", model:null, action:$act, ruling:null,
              ref:null, duration_ms:$dur, input_tokens:0, cache_read_tokens:0, output_tokens:0, cost_usd:0, outcome:$out, note:$note}')"
        done
        if (( ${#non_plan_lines[@]} == 0 )); then
          continue
        fi
        local np_file="$tmp/w-grp-${grp}-nonplan.txt" np_joined=""
        : >"$np_file"
        for dline in "${non_plan_lines[@]}"; do
          printf '%s\n' "$dline" >>"$np_file"
          if second_mate_parse_wake "$dline"; then
            np_joined+="${np_joined:+; }${SM_WAKE_TEXT:0:120}"
          fi
        done
        gfile="$np_file"
        [[ -n "$np_joined" ]] && gtext="$np_joined"
      fi
    fi

    # 2b. Mechanical retry-cap backstop (stall nudges, done bounces, cold-review reworks).
    local sm_state cap_field="" cap_reason="" cap_target="$id" cap_val=0
    case "$gkind" in
      stalled|turn-ended|exited|lost|waiting-overdue|revive-failed)
        cap_field="stall_nudges"; cap_reason="stuck" ;;
      done)
        cap_field="done_bounces"; cap_reason="decision" ;;
      review)
        local parent verdict
        parent="$(meta "$id" review_of 2>/dev/null || true)"
        verdict="$(review_verdict "$id" 2>/dev/null || true)"
        if [[ -n "$parent" && "$verdict" == rework ]]; then
          cap_target="$parent"; cap_field="review_reworks"; cap_reason="review"
        fi ;;
    esac
    if [[ -n "$cap_field" ]] && task_exists "$cap_target"; then
      sm_state="$(second_mate_state_get "$cap_target")"
      cap_val="$(jq -r --arg k "$cap_field" '.[$k] // 0' <<<"$sm_state")"
      # Per-incident stall cap: if the worker logged genuine progress/activity or received a
      # non-second-mate steer after the previous stall nudge, reset stall_nudges for this new incident.
      if [[ "$cap_field" == stall_nudges ]] && (( cap_val > 0 )); then
        local stall_off cur_log_sz new_tail
        stall_off="$(jq -r '.stall_log_bytes // 0' <<<"$sm_state")"
        events_path_fresh "$cap_target"
        if [[ "$stall_off" =~ ^[0-9]+$ ]] && (( stall_off > 0 )) && [[ -f "$EVENTS_PATH" ]]; then
          cur_log_sz=$(($(wc -c <"$EVENTS_PATH")))
          if (( cur_log_sz > stall_off )); then
            new_tail="$(tail -c +"$((stall_off + 1))" "$EVENTS_PATH")"
            if grep -qE ' (progress|decision|waiting|done): | permit: asks ' <<<"$new_tail" ||
               grep -E ' steered: ' <<<"$new_tail" | grep -qv ' steered: \[second-mate\] '; then
              second_mate_state_reset "$cap_target" stall_nudges 2>/dev/null || true
              cap_val=0
            fi
          fi
        fi
      fi
      if (( cap_val >= CR_SECOND_MATE_MAX_RETRIES )); then
        local cnote="Retry cap reached ($cap_field=$cap_val >= $CR_SECOND_MATE_MAX_RETRIES) on $gkind; escalating to XO"
        local act="escalate" cap_out="cap-reached"
        if [[ "$mode" == on ]]; then
          if ! ( second_mate_emit_escalation --task "$cap_target" --reason "$cap_reason" --summary "$cnote" ) >/dev/null 2>&1; then
            warn "second-mate: retry-cap escalation failed for $cap_target; leaving batch uncommitted"
            cap_out="escalation-failed"; batch_err=1
          fi
        else
          act="would_escalate"
        fi
        t1="$(second_mate_now_ms)"; dur=$((t1 - t0))
        second_mate_audit_append "$(jq -cn --arg ts "$(now)" --arg task "$cap_target" --arg wk "$gkind" --arg mode "$mode" \
          --arg act "$act" --argjson dur "$dur" --arg out "$cap_out" --arg note "$cnote" \
          '{ts:$ts, task:$task, wake_kind:$wk, mode:$mode, tier:"fast-escalate", model:null, action:$act, ruling:null,
            ref:null, duration_ms:$dur, input_tokens:0, cache_read_tokens:0, output_tokens:0, cost_usd:0, outcome:$out, note:$note}')"
        continue
      fi
    fi

    # 2c. Judgment run for this non-permit wake group.
    tag_idx=$((tag_idx + 1))
    second_mate_run_judgment "$id" "$snap_off" "$gkind" "$gfile" "" "$gtext" "$tmp" "g${tag_idx}" "$parent_snap_in" || batch_err=1
  done

  if (( batch_err != 0 )); then
    warn "second-mate: one or more escalations failed for $id; leaving watermark uncommitted"
    return 1
  fi
  # Only live `on` mode advances .committed; shadow runs never handle wakes and must never
  # advance .committed past wakes an XO filtered stream skipped before an on -> shadow flip.
  [[ "$mode" == on && "$commit_off" =~ ^[0-9]+$ ]] && second_mate_commit_offset "$id" "$commit_off"
  return 0
}

# ---------------------------------------------------------------- supervisor daemon (run)

second_mate_rotate_log() {
  local f; f="$(second_mate_logfile)"
  [[ -f "$f" ]] || return 0
  local sz; sz=$(($(wc -c <"$f")))
  (( sz > 5242880 )) && mv -f "$f" "$f.1" 2>/dev/null || true
}

SM_STOP=0 SM_WATCH_PID="" SM_WFD="" SM_RUNTMP="" SM_CLEANED=0 SM_FIFO_PARTIAL="" SM_READ_LINE=""
declare -A SM_IN_FLIGHT=() SM_IN_FLIGHT_FILE=() SM_PENDING_FILE=() SM_PENDING_AT=() SM_PENDING_SNAP_OFF=() SM_PENDING_COMMIT_OFF=() SM_PENDING_PARENT_OFF=() SM_DEFERRED_COMMIT=()

# Read one complete newline-terminated line from $SM_WFD within <timeout>s, preserving any
# partial prefix in SM_FIFO_PARTIAL when Bash's `read -t` expires mid-line (SIGALRM, rc > 128).
sm_read_wake_line() { # <timeout> -> sets SM_READ_LINE; returns 0 on complete line, 1 on timeout/EOF
  local t="$1" chunk="" rc=0
  SM_READ_LINE=""
  IFS= read -r -t "$t" -u "$SM_WFD" chunk || rc=$?
  if (( rc == 0 )); then
    SM_READ_LINE="${SM_FIFO_PARTIAL}${chunk}"
    SM_FIFO_PARTIAL=""
    return 0
  fi
  if [[ -n "$chunk" ]]; then
    SM_FIFO_PARTIAL+="$chunk"
    chunk=""; rc=0
    IFS= read -r -t 1 -u "$SM_WFD" chunk || rc=$?
    if (( rc == 0 )); then
      SM_READ_LINE="${SM_FIFO_PARTIAL}${chunk}"
      SM_FIFO_PARTIAL=""
      return 0
    fi
    [[ -n "$chunk" ]] && SM_FIFO_PARTIAL+="$chunk"
  fi
  return 1
}

sm_stop_watch() {
  local i
  [[ -n "$SM_WATCH_PID" ]] || return 0
  kill_tree "$SM_WATCH_PID"
  for i in $(seq 1 20); do pid_alive "$SM_WATCH_PID" || break; sleep 0.05; done
  if pid_alive "$SM_WATCH_PID"; then
    pkill -KILL -P "$SM_WATCH_PID" 2>/dev/null || true
    kill -KILL "$SM_WATCH_PID" 2>/dev/null || true
  fi
  wait "$SM_WATCH_PID" 2>/dev/null || true
  SM_WATCH_PID=""
}

sm_cleanup() {
  (( SM_CLEANED == 1 )) && return 0
  SM_CLEANED=1
  local p ptid pf fline drained=0 wpid_was="$SM_WATCH_PID" rc_kill
  sm_stop_watch
  for p in "${!SM_IN_FLIGHT[@]}"; do
    ptid="${SM_IN_FLIGHT[$p]}"
    pf="${SM_IN_FLIGHT_FILE[$p]:-}"
    rc_kill=0
    kill_tree "$p"
    second_mate_kill_pgids_for "${ptid}-${p}-"
    wait "$p" 2>/dev/null || rc_kill=$?
    if [[ -L "$CR_HOME/tasks/$ptid/.sm-lock" && "$(readlink "$CR_HOME/tasks/$ptid/.sm-lock" 2>/dev/null || true)" == "$p" ]]; then
      rm -f "$CR_HOME/tasks/$ptid/.sm-lock"
    fi
    if [[ "$CR_SECOND_MATE" == on && "$rc_kill" -ne 0 && -n "$pf" && -s "$pf" ]]; then
      if ! second_mate_escalate_batch "$ptid" "$pf" "shutdown-escalated" "second-mate shutting down while handling wake"; then
        warn "second-mate: shutdown escalation failed for $ptid; posting [breaking] event"
        log_event "$ptid" blocked "[breaking] second-mate failed to deliver shutdown escalation; check second-mate/service.log" >/dev/null 2>&1 || true
      fi
    fi
  done
  second_mate_kill_pgids
  SM_IN_FLIGHT=(); SM_IN_FLIGHT_FILE=()
  # Drain any unread wake lines still sitting in the FIFO into SM_PENDING_FILE before closing
  # $SM_WFD, then escalate every unlaunched batch in on mode so mode flips / shutdowns never drop wakes.
  if [[ "$CR_SECOND_MATE" == on && -n "$SM_WFD" && -n "$SM_RUNTMP" && -d "$SM_RUNTMP" ]]; then
    while (( drained < 200 )) && sm_read_wake_line 0.05; do
      fline="$SM_READ_LINE"
      drained=$((drained + 1))
      [[ -n "$fline" && "$fline" != "[@commit:"* && "$fline" != "[@tick:"* ]] || continue
      if second_mate_parse_wake "$fline"; then
        ptid="$SM_WAKE_TASK"
        if [[ -z "${SM_PENDING_FILE[$ptid]:-}" ]]; then
          SM_PENDING_FILE[$ptid]="$SM_RUNTMP/q-${ptid}-$$-$RANDOM.txt"
        fi
        printf '%s\n' "$SM_WAKE_LINE" >>"${SM_PENDING_FILE[$ptid]}"
      fi
    done
  fi
  if [[ "$CR_SECOND_MATE" == on ]]; then
    for ptid in "${!SM_PENDING_FILE[@]}"; do
      pf="${SM_PENDING_FILE[$ptid]:-}"
      if [[ -n "$pf" && -s "$pf" ]]; then
        if ! second_mate_escalate_batch "$ptid" "$pf" "shutdown-escalated" "second-mate shutting down with pending wake"; then
          warn "second-mate: shutdown escalation failed for $ptid; posting [breaking] event"
          log_event "$ptid" blocked "[breaking] second-mate failed to deliver shutdown escalation; check second-mate/service.log" >/dev/null 2>&1 || true
        fi
      fi
    done
  fi
  SM_PENDING_FILE=(); SM_PENDING_AT=(); SM_PENDING_SNAP_OFF=(); SM_PENDING_COMMIT_OFF=(); SM_PENDING_PARENT_OFF=(); SM_DEFERRED_COMMIT=()
  SM_FIFO_PARTIAL=""
  [[ -n "$SM_WFD" ]] && exec {SM_WFD}>&- 2>/dev/null || true
  if [[ -n "$wpid_was" && "$(cat "$(second_mate_watch_pidfile)" 2>/dev/null || true)" == "$wpid_was" ]]; then rm -f "$(second_mate_watch_pidfile)"; fi
  if [[ "$(second_mate_heartbeat_pid)" == "$$" ]]; then rm -f "$(second_mate_heartbeat_file)"; fi
  if [[ "$(cat "$(second_mate_pidfile)" 2>/dev/null || true)" == "$$" ]]; then rm -f "$(second_mate_pidfile)"; fi
  second_mate_release_run_lock
  [[ -n "$SM_RUNTMP" ]] && rm -rf "$SM_RUNTMP"
  bell_ring "" watch
}

second_mate_run_cmd() {
  brain_is_client && die "this home is a client of the brain ($(brain_target)): second-mate run only runs on the brain"
  # Exit 0 when off or already running so LaunchAgent KeepAlive(SuccessfulExit:false) and systemd
  # Restart=on-failure do not spin-relaunch every 10s forever (P3-2).
  if [[ "$CR_SECOND_MATE" == off ]]; then
    warn "second-mate is off for this home (set CHARTROOM_SECOND_MATE=on or shadow in $CR_HOME/config); exiting cleanly"
    return 0
  fi
  local existing_pid=""
  if existing_pid="$(second_mate_running_pid)"; then
    warn "second-mate is already running for this home (pid $existing_pid); exiting cleanly"
    return 0
  fi
  mkdir -p "$(second_mate_dir)" "$CR_HOME/tasks"
  if ! second_mate_acquire_run_lock; then
    warn "second-mate is already running for this home (pid $SM_LOCK_OWNER holds run.lock); exiting cleanly"
    return 0
  fi
  # Re-check after acquiring lock in case a pre-lock daemon recorded service.pid right before us.
  if existing_pid="$(second_mate_running_pid)" && [[ "$existing_pid" != "$$" ]]; then
    second_mate_release_run_lock
    warn "second-mate is already running for this home (pid $existing_pid); exiting cleanly"
    return 0
  fi
  second_mate_rotate_log
  second_mate_write_settings >/dev/null

  local started last_hb=0 last_wake="" now_s coalesce watch_stale_secs last_watch_tick=0 watch_healthy=1
  started="$(now)"
  coalesce="$(cfg SECOND_MATE_COALESCE '' 2)"
  [[ "$coalesce" =~ ^[0-9]+$ ]] || coalesce=2
  watch_stale_secs="$(cfg SECOND_MATE_WATCH_STALE_SECONDS '' '')"
  if [[ ! "$watch_stale_secs" =~ ^[0-9]+$ || "$watch_stale_secs" -lt 2 ]]; then
    watch_stale_secs=$(( CR_SECOND_MATE_STALE * 3 ))
    (( watch_stale_secs >= 180 )) || watch_stale_secs=180
  fi

  local cursor committed had_committed=0
  cursor="$(second_mate_cursor_file)"
  committed="$(second_mate_committed_file)"
  [[ -f "$committed" ]] && had_committed=1
  CURSOR_FILE="$cursor" ensure_cursor
  if (( had_committed == 1 )); then
    second_mate_reconcile_cursors
  else
    second_mate_seed_from_xo_cursors
  fi

  SM_STOP=0; SM_WATCH_PID=""; SM_WFD=""; SM_CLEANED=0; SM_FIFO_PARTIAL=""; SM_READ_LINE=""
  SM_IN_FLIGHT=(); SM_IN_FLIGHT_FILE=()
  SM_PENDING_FILE=(); SM_PENDING_AT=(); SM_PENDING_SNAP_OFF=(); SM_PENDING_COMMIT_OFF=(); SM_PENDING_PARENT_OFF=(); SM_DEFERRED_COMMIT=()
  local sm_exit_rc=0
  SM_RUNTMP="$(mktemp -d "${TMPDIR:-/tmp}/chartroom-sm-run.XXXXXX")"
  mkfifo "$SM_RUNTMP/wakes.fifo"

  declare -A TASK_ACTIVE=()

  trap 'SM_STOP=1' TERM INT HUP
  trap 'sm_cleanup' EXIT

  # Start streaming child watch on the second-mate cursor BEFORE writing the heartbeat so
  # `second-mate start` returns only once the watcher process is already spawned.
  sm_start_watch() {
    CHARTROOM_SECOND_MATE_PARENT_PID="$$" CHARTROOM_SECOND_MATE_EMIT_OFF=1 "$CR_BIN" watch --role second-mate --cursor "$cursor" </dev/null >"$SM_RUNTMP/wakes.fifo" 2>>"$(second_mate_logfile)" &
    SM_WATCH_PID=$!
    echo "$SM_WATCH_PID" >"$(second_mate_watch_pidfile)"
    printf -v last_watch_tick '%(%s)T' -1
  }
  exec {SM_WFD}<>"$SM_RUNTMP/wakes.fifo"
  sm_start_watch

  echo $$ >"$(second_mate_pidfile)"
  second_mate_write_heartbeat "$started" 0 ""
  printf -v last_hb '%(%s)T' -1
  printf '%s\n' "$last_hb" >"$(second_mate_started_epoch_file)"
  bell_ring "" watch

  local line tid off_now p_of poff_now p t wf llink drain_start drain_n cfg_mode rc_job fline drained ptid pf hb_pid_now
  while (( SM_STOP == 0 )); do
    # Single-daemon guard (Review-19 P2-1): exit immediately if heartbeat.json or run.lock now names another PID.
    hb_pid_now="$(second_mate_heartbeat_pid)"
    if [[ -n "$hb_pid_now" && "$hb_pid_now" != "$$" ]]; then
      warn "second-mate: heartbeat now owned by pid $hb_pid_now (not $$); exiting cleanly"
      SM_STOP=1
      sm_exit_rc=0
      break
    fi
    # Read available wake lines, bounded to <=1s wall-clock and <=20 lines per tick so a
    # continuous wake burst never starves heartbeats, reaping, or handler launches.
    printf -v drain_start '%(%s)T' -1
    drain_n=0
    while (( SM_STOP == 0 )) && sm_read_wake_line 1; do
      line="$SM_READ_LINE"
      drain_n=$((drain_n + 1))
      printf -v now_s '%(%s)T' -1
      if [[ "$line" =~ ^\[@tick:([0-9]+)\]$ ]]; then
        last_watch_tick=$now_s
        watch_healthy=1
      elif [[ "$line" =~ ^\[@commit:([A-Za-z0-9][A-Za-z0-9_.-]*):([0-9]+)\]$ ]]; then
        last_watch_tick=$now_s
        watch_healthy=1
        tid="${BASH_REMATCH[1]}"
        off_now="${BASH_REMATCH[2]}"
        # Advance .committed for non-wake log ranges ONLY in live `on` mode (never in shadow),
        # and only when no pending or in-flight batch exists; otherwise defer until batches succeed.
        if [[ "$CR_SECOND_MATE" == on ]]; then
          if [[ -z "${SM_PENDING_FILE[$tid]:-}" && -z "${TASK_ACTIVE[$tid]:-}" ]]; then
            second_mate_commit_offset "$tid" "$off_now" || true
          elif [[ -z "${SM_DEFERRED_COMMIT[$tid]:-}" ]] || (( off_now > SM_DEFERRED_COMMIT[$tid] )); then
            SM_DEFERRED_COMMIT[$tid]="$off_now"
          fi
        fi
      elif [[ -n "$line" ]] && second_mate_parse_wake "$line"; then
        last_watch_tick=$now_s
        watch_healthy=1
        tid="$SM_WAKE_TASK"
        last_wake="$(now)"
        # Record initial committed entry for newly-seen tasks before spawning any handler.
        second_mate_ensure_committed_entry "$tid" || true
        # Snapshot parent log byte size on first wake in batch; for the task itself, commit ONLY
        # the exact end byte offset emitted by watch_scan_lines (never live wc -c).
        poff_now=""
        if task_exists "$tid"; then
          p_of="$(meta "$tid" review_of 2>/dev/null || true)"
          if [[ -n "$p_of" ]] && task_exists "$p_of"; then
            poff_now=0
            events_path_fresh "$p_of"
            [[ -f "$EVENTS_PATH" ]] && poff_now=$(($(wc -c <"$EVENTS_PATH")))
          fi
        fi
        if [[ -z "${SM_PENDING_FILE[$tid]:-}" ]]; then
          SM_PENDING_FILE[$tid]="$SM_RUNTMP/q-${tid}-$$-$RANDOM.txt"
          SM_PENDING_AT[$tid]=$now_s
          [[ -n "$poff_now" ]] && SM_PENDING_PARENT_OFF[$tid]="$poff_now"
        fi
        printf '%s\n' "$SM_WAKE_LINE" >>"${SM_PENDING_FILE[$tid]}"
        if [[ "$SM_WAKE_END_OFF" =~ ^[0-9]+$ ]]; then
          if [[ -z "${SM_PENDING_COMMIT_OFF[$tid]:-}" ]] || (( SM_WAKE_END_OFF > SM_PENDING_COMMIT_OFF[$tid] )); then
            SM_PENDING_COMMIT_OFF[$tid]="$SM_WAKE_END_OFF"
          fi
          SM_PENDING_SNAP_OFF[$tid]="${SM_PENDING_COMMIT_OFF[$tid]}"
        elif [[ -z "${SM_PENDING_COMMIT_OFF[$tid]:-}" ]]; then
          # Probe-only wake (no log-backed end offset): snapshot live log size only for --if-unchanged
          # preemption; leave SM_PENDING_COMMIT_OFF unset so .committed never advances past unread lines.
          off_now=0
          if task_exists "$tid"; then
            events_path_fresh "$tid"
            [[ -f "$EVENTS_PATH" ]] && off_now=$(($(wc -c <"$EVENTS_PATH")))
          fi
          SM_PENDING_SNAP_OFF[$tid]="$off_now"
        fi
        # Reset stall_nudges when the worker reports active non-stall progress (done/decision/permit).
        case "$SM_WAKE_KIND" in
          done|decision|permit) second_mate_state_reset "$tid" stall_nudges 2>/dev/null || true ;;
        esac
      elif [[ -n "$line" ]]; then
        warn "second-mate: ignored unparseable wake line: ${line:0:120}"
      fi
      printf -v now_s '%(%s)T' -1
      (( drain_n >= 20 || now_s - drain_start >= 1 )) && break
    done

    # Re-read CHARTROOM_SECOND_MATE from config so shadow <-> on <-> off flips take effect
    # without requiring a manual restart (P1-2).
    cfg_mode="$(second_mate_reload_mode)"
    if [[ "$cfg_mode" != "$CR_SECOND_MATE" ]]; then
      if [[ "$cfg_mode" == off ]]; then
        warn "second-mate: config changed from $CR_SECOND_MATE to off; stopping cleanly"
        SM_STOP=1
        sm_exit_rc=0
        break
      fi
      warn "second-mate: config changed from $CR_SECOND_MATE to $cfg_mode; switching mode"
      # Stop old child watch first so no new lines enter the FIFO under the old mode.
      sm_stop_watch
      if [[ "$CR_SECOND_MATE" == on ]]; then
        # Switching on -> shadow: drain unread FIFO wakes and escalate every pending batch
        # buffered while in `on` mode so no wake skipped by the XO's filtered stream is dropped.
        drained=0
        while (( drained < 200 )) && sm_read_wake_line 0.05; do
          fline="$SM_READ_LINE"
          drained=$((drained + 1))
          [[ -n "$fline" && "$fline" != "[@commit:"* && "$fline" != "[@tick:"* ]] || continue
          if second_mate_parse_wake "$fline"; then
            ptid="$SM_WAKE_TASK"
            if [[ -z "${SM_PENDING_FILE[$ptid]:-}" ]]; then
              SM_PENDING_FILE[$ptid]="$SM_RUNTMP/q-${ptid}-$$-$RANDOM.txt"
            fi
            printf '%s\n' "$SM_WAKE_LINE" >>"${SM_PENDING_FILE[$ptid]}"
          fi
        done
        SM_FIFO_PARTIAL=""
        for ptid in "${!SM_PENDING_FILE[@]}"; do
          pf="${SM_PENDING_FILE[$ptid]:-}"
          if [[ -n "$pf" && -s "$pf" ]]; then
            if ! second_mate_escalate_batch "$ptid" "$pf" "mode-flip-escalated" "second-mate switched from on to shadow with pending wake"; then
              warn "second-mate: mode-flip escalation failed for $ptid; posting [breaking] event"
              log_event "$ptid" blocked "[breaking] second-mate failed to deliver mode-flip escalation; check second-mate/service.log" >/dev/null 2>&1 || true
            fi
          fi
          rm -f "$pf" 2>/dev/null || true
        done
        SM_PENDING_FILE=(); SM_PENDING_AT=(); SM_PENDING_SNAP_OFF=(); SM_PENDING_COMMIT_OFF=(); SM_PENDING_PARENT_OFF=(); SM_DEFERRED_COMMIT=()
      else
        # Switching shadow -> on: discard queued shadow lines and reconcile cursors/committed
        # against XO's full-stream cursors before going live.
        drained=0
        while (( drained < 200 )) && sm_read_wake_line 0.05; do
          drained=$((drained + 1))
        done
        SM_FIFO_PARTIAL=""
        for ptid in "${!SM_PENDING_FILE[@]}"; do
          rm -f "${SM_PENDING_FILE[$ptid]:-}" 2>/dev/null || true
        done
        SM_PENDING_FILE=(); SM_PENDING_AT=(); SM_PENDING_SNAP_OFF=(); SM_PENDING_COMMIT_OFF=(); SM_PENDING_PARENT_OFF=(); SM_DEFERRED_COMMIT=()
        second_mate_reconcile_cursors
      fi
      CR_SECOND_MATE="$cfg_mode"
      CR_HOME_CFG=()
      load_home_config
      local permit_esc_def="xo"
      [[ "$CR_SECOND_MATE" == on ]] && permit_esc_def="desk"
      cfg_set CR_PERMIT_ESCALATE_DIRECT PERMIT_ESCALATE_DIRECT '' "$permit_esc_def"
      [[ "$CR_PERMIT_ESCALATE_DIRECT" =~ ^(desk|xo)$ ]] || die "CHARTROOM_PERMIT_ESCALATE_DIRECT must be desk or xo (got $CR_PERMIT_ESCALATE_DIRECT)"
      watch_healthy=1
      sm_start_watch
      second_mate_write_heartbeat "$started" "${#SM_IN_FLIGHT[@]}" "$last_wake"
      printf -v last_hb '%(%s)T' -1
      [[ "$CR_SECOND_MATE" == on ]] && printf '%s\n' "$last_hb" >"$(second_mate_started_epoch_file)"
      bell_ring "" watch
    fi
    # Reap completed background handlers. If a handler died abnormally (kill -9, set -e, OOM)
    # before finishing its wake batch, escalate the surviving wake file so nothing is dropped.
    for p in "${!SM_IN_FLIGHT[@]}"; do
      if ! kill -0 "$p" 2>/dev/null; then
        rc_job=0
        wait "$p" 2>/dev/null || rc_job=$?
        t="${SM_IN_FLIGHT[$p]}"
        wf="${SM_IN_FLIGHT_FILE[$p]:-}"
        unset "SM_IN_FLIGHT[$p]" "SM_IN_FLIGHT_FILE[$p]"
        [[ "${TASK_ACTIVE[$t]:-}" == "$p" ]] && unset "TASK_ACTIVE[$t]"
        if (( rc_job == 0 )); then
          [[ -n "$wf" ]] && rm -f "$wf" 2>/dev/null || true
          if [[ "$CR_SECOND_MATE" == on && -z "${SM_PENDING_FILE[$t]:-}" && -n "${SM_DEFERRED_COMMIT[$t]:-}" ]]; then
            second_mate_commit_offset "$t" "${SM_DEFERRED_COMMIT[$t]}" || true
            unset "SM_DEFERRED_COMMIT[$t]"
          fi
        else
          unset "SM_DEFERRED_COMMIT[$t]"
          second_mate_kill_pgids_for "${t}-${p}-"
          llink="$(tdir "$t")/.sm-lock"
          if [[ -L "$llink" && "$(readlink "$llink" 2>/dev/null || true)" == "$p" ]]; then
            rm -f "$llink" 2>/dev/null || true
          fi
          if [[ -n "$wf" && -s "$wf" ]]; then
            warn "second-mate: handler for $t (pid $p) exited abnormally (exit $rc_job); escalating wake batch"
            if ! second_mate_escalate_batch "$t" "$wf" "handler-died" "second-mate handler exited unexpectedly (exit $rc_job)"; then
              warn "second-mate: fallback escalation failed for $t; posting [breaking] event"
              log_event "$t" blocked "[breaking] second-mate failed to deliver escalation for wake batch (exit $rc_job); inspect second-mate/service.log" >/dev/null 2>&1 || true
            fi
          fi
          [[ -n "$wf" ]] && rm -f "$wf" 2>/dev/null || true
        fi
      fi
    done

    # Launch ready pending tasks up to CR_SECOND_MATE_MAX_CONCURRENT.
    printf -v now_s '%(%s)T' -1
    for tid in "${!SM_PENDING_FILE[@]}"; do
      (( ${#SM_IN_FLIGHT[@]} < CR_SECOND_MATE_MAX_CONCURRENT )) || break
      [[ -z "${TASK_ACTIVE[$tid]:-}" ]] || continue
      (( now_s - ${SM_PENDING_AT[$tid]:-0} >= coalesce )) || continue
      local qf="${SM_PENDING_FILE[$tid]}" qoff="${SM_PENDING_SNAP_OFF[$tid]:-0}" qpoff="${SM_PENDING_PARENT_OFF[$tid]:-}" qcoff="${SM_PENDING_COMMIT_OFF[$tid]:-}"
      unset "SM_PENDING_FILE[$tid]" "SM_PENDING_AT[$tid]" "SM_PENDING_SNAP_OFF[$tid]" "SM_PENDING_COMMIT_OFF[$tid]" "SM_PENDING_PARENT_OFF[$tid]"
      ( second_mate_handle_task "$tid" "$qoff" "$qf" "$qpoff" "$qcoff" ) </dev/null >>"$(second_mate_logfile)" 2>&1 &
      p=$!
      SM_IN_FLIGHT[$p]="$tid"
      SM_IN_FLIGHT_FILE[$p]="$qf"
      TASK_ACTIVE[$tid]="$p"
    done

    # Restart child watch if it died unexpectedly OR stopped emitting progress ticks (e.g. hung
    # probe or SIGSTOP). Withhold fresh heartbeats while hung/unconfirmed so the XO falls back
    # to the full stream if the child watch cannot recover.
    printf -v now_s '%(%s)T' -1
    if [[ -n "$SM_WATCH_PID" ]] && ! kill -0 "$SM_WATCH_PID" 2>/dev/null; then
      wait "$SM_WATCH_PID" 2>/dev/null || true
      SM_WATCH_PID=""
      watch_healthy=0
      (( SM_STOP == 0 )) && sm_start_watch
    elif [[ -n "$SM_WATCH_PID" ]] && (( now_s - last_watch_tick >= watch_stale_secs )); then
      warn "second-mate: child watch (pid $SM_WATCH_PID) hung (no tick for $((now_s - last_watch_tick))s); restarting"
      watch_healthy=0
      sm_stop_watch
      SM_FIFO_PARTIAL=""
      (( SM_STOP == 0 )) && sm_start_watch
    fi

    # Heartbeat on schedule (only while child watch is making verified progress and we still own it).
    printf -v now_s '%(%s)T' -1
    if (( watch_healthy == 1 && now_s - last_hb >= CR_SECOND_MATE_HEARTBEAT )); then
      hb_pid_now="$(second_mate_heartbeat_pid)"
      if [[ -n "$hb_pid_now" && "$hb_pid_now" != "$$" ]]; then
        warn "second-mate: heartbeat now owned by pid $hb_pid_now (not $$); exiting cleanly"
        SM_STOP=1
        sm_exit_rc=0
        break
      fi
      second_mate_write_heartbeat "$started" "${#SM_IN_FLIGHT[@]}" "$last_wake"
      last_hb=$now_s
    fi
  done
  sm_cleanup
  return "$sm_exit_rc"
}

# ---------------------------------------------------------------- start / stop / service (LaunchAgent & systemd)

second_mate_home_name_req() {
  local n; n="$(home_name_of "$CR_HOME")"
  [[ -n "$n" ]] || die "second-mate service: this home ($CR_HOME) is not registered; register it first with 'chartroom homes add <name>'"
  [[ "$n" =~ $CR_HOME_NAME_RE ]] || die "second-mate service: invalid home name '$n'"
  printf '%s' "$n"
}

second_mate_launchd_label() { printf 'dev.chartroom.second-mate.%s' "$(second_mate_home_name_req)"; }
second_mate_plist_path() { printf '%s/Library/LaunchAgents/%s.plist' "$HOME" "$(second_mate_launchd_label)"; }
second_mate_systemd_name() { printf 'chartroom-second-mate-%s.service' "$(second_mate_home_name_req)"; }
second_mate_systemd_path() { printf '%s/systemd/user/%s' "${XDG_CONFIG_HOME:-$HOME/.config}" "$(second_mate_systemd_name)"; }

second_mate_systemctl() {
  local s; s="$(cfg SYSTEMCTL '' '')"
  [[ "$s" == none ]] && return 0
  if [[ -z "$s" ]]; then [[ "$(uname -s)" == Linux ]] && s="$(bin_of systemctl)"; fi
  printf '%s' "$s"
}

second_mate_write_plist() {
  local label f log lp path_val env="" k
  label="$(second_mate_launchd_label)"
  f="$(second_mate_plist_path)"
  log="$(second_mate_logfile)"
  mkdir -p "$(dirname "$f")" "$(second_mate_dir)"
  lp="$(login_path 2>/dev/null || true)"
  path_val="$(dirname "$CR_BIN"):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$HOME/.local/bin"
  [[ -n "$lp" ]] && path_val="$(dirname "$CR_BIN"):$lp:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$HOME/.local/bin"
  for k in SHELL XDG_CONFIG_HOME XDG_STATE_HOME CHARTROOM_CONFIG LANG; do
    [[ -n "${!k:-}" ]] && env+="<key>$k</key><string>$(xml_esc "${!k}")</string>"
  done
  cat >"$f.tmp" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- chartroom second-mate service for $(second_mate_home_name_req) (written by chartroom second-mate service on) -->
<plist version="1.0">
<dict>
  <key>Label</key><string>$label</string>
  <key>ProgramArguments</key><array><string>$(xml_esc "$CR_BIN")</string><string>second-mate</string><string>run</string></array>
  <key>EnvironmentVariables</key><dict><key>CHARTROOM_HOME</key><string>$(xml_esc "$CR_HOME")</string><key>PATH</key><string>$(xml_esc "$path_val")</string><key>HOME</key><string>$(xml_esc "$HOME")</string>$env</dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>AbandonProcessGroup</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$(xml_esc "$log")</string>
  <key>StandardErrorPath</key><string>$(xml_esc "$log")</string>
</dict>
</plist>
PLIST
  mv "$f.tmp" "$f"
}

second_mate_systemd_esc() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

second_mate_write_systemd_unit() {
  local f name log lp path_val
  name="$(second_mate_systemd_name)"
  f="$(second_mate_systemd_path)"
  log="$(second_mate_logfile)"
  mkdir -p "$(dirname "$f")" "$(second_mate_dir)"
  lp="$(login_path 2>/dev/null || true)"
  path_val="$(dirname "$CR_BIN"):${lp:+$lp:}/usr/local/bin:/usr/bin:/bin:$HOME/.local/bin"
  cat >"$f.tmp" <<UNIT
[Unit]
Description=Chartroom Second Mate ($(second_mate_home_name_req))
After=network-online.target

[Service]
Type=simple
ExecStart="$(second_mate_systemd_esc "$CR_BIN")" second-mate run
Environment="CHARTROOM_HOME=$(second_mate_systemd_esc "$CR_HOME")"
Environment="PATH=$(second_mate_systemd_esc "$path_val")"
Restart=on-failure
RestartSec=10
KillMode=process
StandardOutput=append:$log
StandardError=append:$log

[Install]
WantedBy=default.target
UNIT
  mv "$f.tmp" "$f"
}

second_mate_service_loaded_launchd() {
  local lc label; lc="$(device_launchctl)"; [[ -n "$lc" ]] || return 1
  label="$(second_mate_launchd_label)" || return 1
  "$lc" print "gui/$(id -u)/$label" >/dev/null 2>&1
}

second_mate_service_cmd() { # on|off|status
  brain_is_client && die "this home is a client of the brain ($(brain_target)): second-mate service runs on the brain"
  local sub="${1:-status}" lc sc
  lc="$(device_launchctl)"
  sc="$(second_mate_systemctl)"
  case "$sub" in
    on)
      [[ "$CR_SECOND_MATE" != off ]] || die "second-mate service on: set CHARTROOM_SECOND_MATE=on (or shadow) in $CR_HOME/config first"
      if [[ -n "$lc" ]]; then
        local label plist i
        label="$(second_mate_launchd_label)"; plist="$(second_mate_plist_path)"
        if second_mate_service_loaded_launchd; then "$lc" bootout "gui/$(id -u)/$label" 2>/dev/null || true; fi
        second_mate_stop_cmd >/dev/null 2>&1 || true
        second_mate_write_plist
        "$lc" bootstrap "gui/$(id -u)" "$plist" || die "launchd would not load $plist"
        for i in $(seq 1 50); do second_mate_daemon_alive && break; sleep 0.1; done
        echo "second-mate service on: LaunchAgent $label ($plist)"
      elif [[ -n "$sc" ]]; then
        local unit uname_s
        unit="$(second_mate_systemd_path)"; uname_s="$(second_mate_systemd_name)"
        second_mate_stop_cmd >/dev/null 2>&1 || true
        second_mate_write_systemd_unit
        "$sc" --user daemon-reload || true
        "$sc" --user enable --now "$uname_s" || die "systemctl --user could not enable $uname_s"
        "$sc" --user restart "$uname_s" || true
        echo "second-mate service on: systemd user unit $uname_s ($unit)"
      else
        die "second-mate service: neither launchctl (macOS) nor systemctl --user (Linux) is available; use 'chartroom second-mate start'"
      fi ;;
    off)
      if [[ -n "$lc" ]]; then
        local label plist
        label="$(second_mate_launchd_label)"; plist="$(second_mate_plist_path)"
        if second_mate_service_loaded_launchd; then "$lc" bootout "gui/$(id -u)/$label" 2>/dev/null || true; fi
        rm -f "$plist"
        second_mate_stop_cmd >/dev/null 2>&1 || true
        echo "second-mate service off: removed LaunchAgent $label"
      elif [[ -n "$sc" ]]; then
        local unit uname_s
        unit="$(second_mate_systemd_path)"; uname_s="$(second_mate_systemd_name)"
        "$sc" --user disable --now "$uname_s" 2>/dev/null || true
        rm -f "$unit"
        "$sc" --user daemon-reload 2>/dev/null || true
        second_mate_stop_cmd >/dev/null 2>&1 || true
        echo "second-mate service off: removed systemd user unit $uname_s"
      else
        second_mate_stop_cmd
      fi ;;
    status)
      if [[ -n "$lc" ]]; then
        local label plist
        label="$(second_mate_launchd_label)"; plist="$(second_mate_plist_path)"
        if second_mate_service_loaded_launchd; then echo "second-mate service: on (LaunchAgent $label)"
        elif [[ -f "$plist" ]]; then echo "second-mate service: installed but not loaded ($plist)"
        else echo "second-mate service: off"; fi
      elif [[ -n "$sc" ]]; then
        local uname_s unit
        uname_s="$(second_mate_systemd_name)"; unit="$(second_mate_systemd_path)"
        if "$sc" --user is-active --quiet "$uname_s" 2>/dev/null; then echo "second-mate service: on (systemd $uname_s)"
        elif [[ -f "$unit" ]]; then echo "second-mate service: installed but not active ($unit)"
        else echo "second-mate service: off"; fi
      else
        echo "second-mate service: no launchctl/systemctl (use start|stop)"
      fi
      second_mate_status_cmd ;;
    *) die "usage: chartroom second-mate service on|off|status" ;;
  esac
}

second_mate_start_cmd() {
  brain_is_client && die "this home is a client of the brain ($(brain_target)): second-mate start runs on the brain"
  [[ "$CR_SECOND_MATE" != off ]] || die "second-mate start: set CHARTROOM_SECOND_MATE=on (or shadow) in $CR_HOME/config first"
  if second_mate_daemon_alive; then
    echo "second-mate already running (pid $(second_mate_heartbeat_pid))"
    return 0
  fi
  local rpid=""
  if rpid="$(second_mate_running_pid)"; then
    die "second-mate already running, heartbeat stale (pid $rpid, heartbeat $(second_mate_heartbeat_age) ago); stop it first with 'chartroom second-mate stop'"
  fi
  mkdir -p "$(second_mate_dir)"
  local log i pid
  log="$(second_mate_logfile)"
  nohup "$CR_BIN" second-mate run </dev/null >>"$log" 2>&1 3>&- &
  pid=$!
  for i in $(seq 1 50); do
    if second_mate_daemon_alive; then
      echo "second-mate started (pid $(second_mate_heartbeat_pid); mode $CR_SECOND_MATE; log $log)"
      return 0
    fi
    pid_alive "$pid" || break
    sleep 0.1
  done
  tail -n 20 "$log" >&2 2>/dev/null || true
  die "second-mate did not start (see $log)"
}

second_mate_stop_cmd() {
  brain_is_client && die "this home is a client of the brain ($(brain_target)): second-mate stop runs on the brain"
  local pid wpid i stopped=0
  pid="$(second_mate_running_pid 2>/dev/null || true)"
  [[ -n "$pid" ]] || pid="$(second_mate_heartbeat_pid)"
  [[ -n "$pid" ]] || pid="$(cat "$(second_mate_pidfile)" 2>/dev/null || true)"
  wpid="$(cat "$(second_mate_watch_pidfile)" 2>/dev/null || true)"
  if [[ -n "$pid" ]] && pid_alive "$pid"; then
    kill -TERM "$pid" 2>/dev/null || true
    for i in $(seq 1 50); do pid_alive "$pid" || break; sleep 0.1; done
    if pid_alive "$pid"; then kill_tree "$pid"; kill -KILL "$pid" 2>/dev/null || true; fi
    stopped=1
  fi
  # Reap the child watch too (e.g. if the supervisor was killed with -9).
  if [[ -n "$wpid" && "$wpid" =~ ^[0-9]+$ ]] && pid_alive "$wpid"; then
    kill_tree "$wpid"
    for i in $(seq 1 20); do pid_alive "$wpid" || break; sleep 0.1; done
    if pid_alive "$wpid"; then kill -KILL "$wpid" 2>/dev/null || true; fi
    stopped=1
  fi
  second_mate_kill_pgids
  rm -rf "$(second_mate_run_lock_dir)" 2>/dev/null || true
  rm -f "$(second_mate_heartbeat_file)" "$(second_mate_pidfile)" "$(second_mate_watch_pidfile)"
  bell_ring "" watch
  if (( stopped == 1 )); then echo "second-mate stopped (pid ${pid:-$wpid})"
  else echo "second-mate not running"; fi
}

# ---------------------------------------------------------------- CLI dispatcher

# A worker never acts as the second mate: not in a second-mate run's environment, not signing a
# steer or an answer --by second-mate, not through the second mate's notes, escalations, acks or
# service. (Its own runs come from its service, which no worker starts: bin/chartroom asks this
# of every command before the second mate's fence.) Dies when a worker claims it.
second_mate_refuse_worker() { # <cmd> [args...]
  local cmd="${1:-}" sub="${2:-}" claim="" a prev=""
  if [[ "${CHARTROOM_SECOND_MATE_RUN:-}" == 1 ]]; then claim="run chartroom as the second mate"
  elif [[ "$cmd" == second-mate && "$sub" =~ ^(ack|note|escalate|stop|start|run|service)$ ]]; then claim="use 'chartroom second-mate $sub'"
  elif [[ ! ( "$cmd" == permit && "$sub" == audit ) ]]; then # (audit's --by is only a filter)
    for a in "${@:2}"; do
      if [[ "$prev" == --by && "$a" == second-mate ]]; then claim="sign '$cmd' as the second mate"; break; fi
      prev="$a"
    done
  fi
  [[ -n "$claim" ]] || return 0
  declare -F permit_from_worker >/dev/null 2>&1 || return 0
  permit_from_worker || return 0
  if [[ -n "${CHARTROOM_TASK:-}" ]] && task_exists "$CHARTROOM_TASK"; then
    log_event "$CHARTROOM_TASK" decision "[breaking] a worker tried to $claim; chartroom refused it. Need: the commander's look at what the worker was doing (chartroom peek $CHARTROOM_TASK)" >/dev/null 2>&1 || true
  fi
  die "a worker may not $claim: only chartroom's second-mate service acts as the second mate"
}

second_mate_usage() {
  cat <<'EOF'
usage: chartroom second-mate run | start | stop | status [--json]
       chartroom second-mate service on|off|status
       chartroom second-mate log [--since 24h|7d|YYYY-MM-DD] [--task ID] [--kind KIND] [--json]
       chartroom second-mate escalations [--all] [--json]
       chartroom second-mate ack <es-id>...
       chartroom second-mate note <task-id> <text>
       chartroom second-mate escalate --reason <permit|decision|verified-done|blocked|review|stuck|schedule> --summary <text> [--task ID] [--ref REF] [--recommended TEXT] [--breaking]
EOF
}

cmd_second_mate() {
  local sub="${1:-status}"; shift || true
  case "$sub" in
    -h|--help) second_mate_usage ;;
    run) second_mate_run_cmd "$@" ;;
    start) second_mate_start_cmd "$@" ;;
    stop) second_mate_stop_cmd "$@" ;;
    service) second_mate_service_cmd "$@" ;;
    status) second_mate_status_cmd "$@" ;;
    log) second_mate_log_cmd "$@" ;;
    escalations) second_mate_escalations_cmd "$@" ;;
    ack) second_mate_ack "$@" ;;
    note) second_mate_note_cmd "$@" ;;
    escalate) second_mate_emit_escalation "$@" ;;
    hook) second_mate_hook_cmd "$@" ;;
    *) die "second-mate: unknown subcommand '$sub'"$'\n'"$(second_mate_usage)" ;;
  esac
}
