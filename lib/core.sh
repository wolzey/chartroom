# shellcheck shell=bash
# core.sh - config, state records, events and small portable helpers.
# Sourced by bin/chartroom; every other lib file builds on these functions.

CR_SCHEMA=1
WORKER_KINDS='progress|waiting|decision|blocked|done|failed'
# Core kinds: written by chartroom itself or by agent-native hooks, never by a worker by hand.
#   note     bookkeeping (created, dispatched, worktree, fallbacks)
#   steered  the XO sent the worker a message
#   exited   a headless/command process ended (exit N)
#   agent    an agent-native signal: "turn-ended", "awaiting-input: <why>", "prompt-cleared",
#            "prompt-received"
#   permit   the retired permission broker's record. chartroom no longer writes it; the kind
#            stays so the lines an older log holds are still read (and passed over)
CORE_KINDS='note|steered|exited|agent|permit'
EVENT_KINDS="$WORKER_KINDS|$CORE_KINDS"
TERMINAL_KINDS='decision|blocked|done|failed'

die() { printf 'chartroom: %s\n' "$*" >&2; exit 1; }
warn() { printf 'chartroom: %s\n' "$*" >&2; }
now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# 0 when this process runs under a chartroom worker: its environment says so, or an ancestor is a
# claude started with a task's claude-settings.json (every launched Claude worker is), in any home,
# while that file exists. Neither the environment nor the config decides it alone, since a worker
# sets both. The XO, the app and the commander's terminal have no such ancestor. A process that
# detaches itself from its worker (a double fork) escapes this check.
from_worker() {
  [[ -n "${CHARTROOM_TASK:-}" ]] && return 0
  local p="$$" args i
  for i in $(seq 1 40); do
    args="$(ps -o args= -p "$p" 2>/dev/null || true)"
    if [[ "$args" =~ ^[^[:space:]]*claude[^[:space:]/]*[[:space:]](.*[[:space:]])?--settings[[:space:]=]([^[:space:]]*/tasks/[^/[:space:]]+)/claude-settings\.json ]]; then
      [[ -f "${BASH_REMATCH[2]}/claude-settings.json" ]] && return 0
    fi
    p="$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ' || true)"
    [[ -n "$p" && "$p" -gt 1 ]] || break
  done
  return 1
}

# A GUI launcher's login shell often lacks Homebrew's bin dirs on macOS (their PATH line
# usually lives in an interactive rc file), so herdr, tmux, gh and jq go missing for chartroom
# and for every worker it spawns, which inherits this PATH. Append the dirs that exist and are
# missing, after the user's own entries so their order still wins. CHARTROOM_PATH_APPEND
# replaces the list (colon-separated); set it empty to turn this off.
path_hygiene() {
  local d def=""
  [[ "${OSTYPE:-}" == darwin* ]] && def="/opt/homebrew/bin:/usr/local/bin"
  CR_PATH_ADDED=()
  local IFS=:
  for d in ${CHARTROOM_PATH_APPEND-$def}; do
    [[ -n "$d" && -d "$d" ]] || continue
    [[ ":$PATH:" == *":$d:"* ]] && continue
    PATH="${PATH:+$PATH:}$d"; CR_PATH_ADDED+=("$d")
  done
  export PATH
}

# Portable `readlink -f` (macOS < 12.3 lacks -f).
realpath_f() {
  local p="$1" d
  if readlink -f / >/dev/null 2>&1; then readlink -f "$p"; return; fi
  while [[ -L "$p" ]]; do
    d="$(cd "$(dirname "$p")" && pwd)"; p="$(readlink "$p")"
    [[ "$p" == /* ]] || p="$d/$p"
  done
  printf '%s/%s\n' "$(cd "$(dirname "$p")" && pwd)" "$(basename "$p")"
}

rand_hex4() {
  if command -v openssl >/dev/null 2>&1; then openssl rand -hex 2
  else od -An -N2 -tx1 /dev/urandom | tr -d ' \n'; fi
}

new_uuid() {
  if command -v uuidgen >/dev/null 2>&1; then uuidgen | tr '[:upper:]' '[:lower:]'
  elif [[ -r /proc/sys/kernel/random/uuid ]]; then cat /proc/sys/kernel/random/uuid
  else
    local h; h="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
    printf '%s-%s-4%s-a%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:13:3}" "${h:17:3}" "${h:20:12}"
  fi
}

# Resolve an executable path without aliases or shell functions (agents often alias claude).
bin_of() { type -P "$1" 2>/dev/null || true; }

# ---------------------------------------------------------------- config
# Precedence: CHARTROOM_* env > legacy CAP_* env > the home's own config > config file > default.
# The config file is KEY=VALUE lines (no shell evaluation), at
# ${XDG_CONFIG_HOME:-~/.config}/chartroom/config or $CHARTROOM_CONFIG. A home may hold its
# own `config` in the same format (several homes on one machine: each its own workspace,
# project roots); it can set any key but CHARTROOM_HOME, which is read before
# the home is known.

CR_CONFIG_FILE="${CHARTROOM_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/chartroom/config}"
# The homes on this machine (lib/homes.sh): `name=path` lines, next to the config file.
CR_HOMES_FILE="${CR_CONFIG_FILE%/*}/homes"
CR_HOME_CONFIG=""
declare -A CR_HOME_CFG=() CR_FILE_CFG=()

# A trailing CR (a file saved with CRLF line endings) is not part of the value.
cfg_value_in() { # <file> <KEY>
  [[ -f "$1" ]] || return 0
  local cr=$'\r'
  sed -nE "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*//p" "$1" | tail -1 | sed -E "s/$cr\$//; "'s/^"(.*)"$/\1/; s/^'"'"'(.*)'"'"'$/\1/'
}

# A config file's settings as "<KEY><TAB><value>" lines, by cfg_value_in's rules (the last
# line for a key wins when read in order).
cfg_pairs() { # <file>
  local cr=$'\r'
  sed -nE $'s/^[[:space:]]*(CHARTROOM_[A-Z0-9_]+)[[:space:]]*=[[:space:]]*/\\1\t/p' "$1" |
    sed -E "s/$cr\$//; "$'s/\t"(.*)"$/\t\\1/; s/\t\'(.*)\'$/\t\\1/'
}

# The config file and the home's own config are each read once, into CR_FILE_CFG and
# CR_HOME_CFG, and load_config sets its twenty-odd settings with cfg_set: every run starts
# there (a lookup per setting through $(...) was some forty forks a run, more than a hundred
# processes with a config file).
load_file_config() {
  CR_FILE_CFG=()
  [[ -f "$CR_CONFIG_FILE" ]] || return 0
  local k v
  while IFS=$'\t' read -r k v; do CR_FILE_CFG[$k]="$v"; done < <(cfg_pairs "$CR_CONFIG_FILE")
}
cfg_file_value() { printf '%s' "${CR_FILE_CFG[$1]:-}"; } # <KEY>

load_home_config() {
  CR_HOME_CFG=(); CR_HOME_CONFIG="$CR_HOME/config"
  [[ -f "$CR_HOME_CONFIG" ]] || return 0
  local k v
  while IFS=$'\t' read -r k v; do
    [[ "$k" == CHARTROOM_HOME ]] && continue
    CR_HOME_CFG[$k]="$v"
  done < <(cfg_pairs "$CR_HOME_CONFIG")
}

# A setting into the variable <VAR>, without a fork.
cfg_set() { # <VAR> <SUFFIX> <legacy CAP_ name or ""> <default>
  local _n="CHARTROOM_$2" _v
  _v="${!_n:-}"
  [[ -z "$_v" && -n "$3" ]] && _v="${!3:-}"
  [[ -z "$_v" ]] && _v="${CR_HOME_CFG[$_n]:-}"
  [[ -z "$_v" ]] && _v="${CR_FILE_CFG[$_n]:-}"
  printf -v "$1" '%s' "${_v:-$4}"
}
cfg() { local value; cfg_set value "$@"; printf '%s' "$value"; } # <SUFFIX> <legacy CAP_ name or ""> <default>

# ---------------------------------------------------------------- the login PATH
# The PATH this user's interactive login shell sets ($SHELL -lic: what a person's terminal has,
# version managers such as mise and their shims included). A non-interactive shell (ssh, launchd,
# an hc core started at login) has a thinner one, and a tool found there may not be the one a
# person's terminal runs. Read at most every 10 minutes (bounded at 10 s) and kept in the state
# dir, where lib/nodeprobe.sh reads it too. The shell is CHARTROOM_LOGIN_SHELL (the older
# CHARTROOM_BRAIN_LOGIN_SHELL still counts), else $SHELL; "none" reads none. Prints nothing when
# there is none to read.
login_shell() {
  local sh; sh="$(cfg LOGIN_SHELL '' '')"
  [[ -n "$sh" ]] || sh="$(cfg BRAIN_LOGIN_SHELL '' "${SHELL:-}")"
  printf '%s' "${sh:-none}"
}
login_path() {
  local f="${XDG_STATE_HOME:-$HOME/.local/state}/chartroom/login-path" sh out p
  sh="$(login_shell)"
  [[ "$sh" != none && -x "$sh" ]] || return 0
  if [[ -f "$f" && -n "$(find "$f" -mmin -10 2>/dev/null)" ]]; then cat "$f"; return 0; fi
  out="$(perl -e 'alarm 10; exec @ARGV' "$sh" -lic 'printf "\036%s\036" "$PATH"' </dev/null 2>/dev/null || true)"
  p="${out#*$'\036'}"; [[ "$p" != "$out" ]] || return 0
  p="${p%%$'\036'*}"
  [[ "$p" == /* && "$p" != *$'\n'* ]] || return 0
  mkdir -p "${f%/*}" 2>/dev/null && printf '%s' "$p" >"$f.$$" && mv "$f.$$" "$f"
  printf '%s' "$p"
}

# The registered homes, one "<name><TAB><path>" line each (~ expanded, no trailing slash; the
# last line for a name wins). Prints nothing without a homes file.
homes_entries() {
  [[ -f "$CR_HOMES_FILE" ]] || return 0
  local cr=$'\r'
  sed -nE $'s/^[[:space:]]*([a-z][a-z0-9-]*)[[:space:]]*=[[:space:]]*(.*[^[:space:]])[[:space:]]*$/\\1\t\\2/p' "$CR_HOMES_FILE" |
    sed -E "s/$cr\$//; "$'s/\t"(.*)"$/\t\\1/; s/\t\'(.*)\'$/\t\\1/; s#/+$##' |
    awk -F'\t' -v home="$HOME" '{ p = $2; if (p == "~" || substr(p, 1, 2) == "~/") p = home substr(p, 2); n[$1] = p; if (!($1 in seen)) { seen[$1] = 1; o[++k] = $1 } }
      END { for (i = 1; i <= k; i++) print o[i] "\t" n[o[i]] }'
}

# The registered home that <dir> is, or lies inside (the nearest), as "<name><TAB><path>".
# Paths compare as given and physically (symlinks resolved).
home_of_dir() { # <dir>
  local dir="${1%/}" phys name p q best="" blen=0 c
  phys="$(cd "$dir" 2>/dev/null && pwd -P)" || phys="$dir"
  while IFS=$'\t' read -r name p; do
    [[ -n "$p" ]] || continue
    for q in "$p" "$(cd "$p" 2>/dev/null && pwd -P)"; do
      [[ -n "$q" ]] || continue
      for c in "$dir" "$phys"; do
        if [[ "$c" == "$q" || "$c" == "$q"/* ]] && (( ${#q} > blen )); then best="$name"$'\t'"$p"; blen=${#q}; fi
      done
    done
  done < <(homes_entries)
  [[ -n "$best" ]] && printf '%s\n' "$best"
}

# Home: explicit env wins; then legacy CAP_HOME; then the registered home this directory is (or
# lies inside); then the config file; then ~/.chartroom if it exists; then a pre-existing
# ~/.captain (legacy); else ~/.chartroom.
resolve_home() {
  CR_HOME_SOURCE="env"
  if [[ -n "${CHARTROOM_HOME:-}" ]]; then CR_HOME="$CHARTROOM_HOME"; return; fi
  if [[ -n "${CAP_HOME:-}" ]]; then CR_HOME="$CAP_HOME"; CR_HOME_SOURCE="legacy env CAP_HOME"; return; fi
  local f n
  if [[ -f "$CR_HOMES_FILE" ]] && f="$(home_of_dir "$PWD")" && [[ -n "$f" ]]; then
    n="${f%%$'\t'*}"; CR_HOME="${f#*$'\t'}"; CR_HOME_SOURCE="registered home $n, from the current directory"; return
  fi
  f="${CR_FILE_CFG[CHARTROOM_HOME]:-}"
  if [[ -n "$f" ]]; then CR_HOME="${f/#\~/$HOME}"; CR_HOME_SOURCE=config; return; fi
  if [[ -d "$HOME/.chartroom" || ! -d "$HOME/.captain" ]]; then CR_HOME="$HOME/.chartroom"; CR_HOME_SOURCE=default
  else CR_HOME="$HOME/.captain"; CR_HOME_SOURCE="legacy ~/.captain"; fi
}

load_config() {
  CR_HOME_CFG=(); CR_HOME_CONFIG=""
  load_file_config
  resolve_home
  load_home_config
  store_settings
  cfg_set CR_PROJECT_ROOTS PROJECT_ROOTS CAP_PROJECT_ROOTS ''
  CR_PROJECT_ROOTS="${CR_PROJECT_ROOTS//\~/$HOME}"
  cfg_set CR_WORKSPACE WORKSPACE CAP_CREW_WORKSPACE chartroom-crew
  cfg_set CR_WATCH_INTERVAL WATCH_INTERVAL CAP_WATCH_INTERVAL 3
  cfg_set CR_WATCH_HC_INTERVAL WATCH_HC_INTERVAL '' 60
  # Diagnostic order for explicit-backend alternatives. Automatic selection is full-session
  # balancing in lib/spread.sh; this order cannot enable a headless fallback.
  cfg_set CR_BACKEND_ORDER BACKEND_ORDER '' 'hc:claude hc:codex hc:agy hc:grok herdr:claude herdr:codex herdr:agy herdr:grok cmux:claude cmux:codex tmux:claude tmux:codex headless:codex headless:claude command'
  CR_BACKEND_ORDER="${CR_BACKEND_ORDER//,/ }"
  cfg_set CR_HARNESS HARNESS '' generic
  cfg_set CR_BRANCH_PREFIX BRANCH_PREFIX '' chartroom/
  cfg_set CR_CODEX_SHIP_SANDBOX CODEX_SHIP_SANDBOX '' danger-full-access
  cfg_set CR_CODEX_SCOUT_SANDBOX CODEX_SCOUT_SANDBOX '' workspace-write
  # The model a Codex or agy worker gets when its task names none (new --model wins); empty: the
  # agent's own default. Usually set in a home's config, for that home's crew.
  cfg_set CR_CODEX_MODEL CODEX_MODEL '' ''
  cfg_set CR_AGY_MODEL AGY_MODEL '' ''
  cfg_set CR_AGY_PERMISSION AGY_PERMISSION '' bypass
  cfg_set CR_CLAUDE_PERMISSION CLAUDE_PERMISSION '' ''
  cfg_set CR_CLAUDE_HEADLESS_PERMISSION CLAUDE_HEADLESS_PERMISSION '' acceptEdits
  cfg_set CR_CLAUDE_ALLOWED_TOOLS CLAUDE_ALLOWED_TOOLS '' 'Bash Read Edit Write Glob Grep WebFetch WebSearch'
  # Claude Code's per-Bash OS sandbox (Seatbelt or bubblewrap). auto: on when this machine's
  # sandbox probe is ok. on: refuse to launch when it is not. off: do not sandbox. Not Codex's
  # meta key "sandbox" (codex_sandbox_args).
  cfg_set CR_CLAUDE_SANDBOX CLAUDE_SANDBOX '' auto
  [[ "$CR_CLAUDE_SANDBOX" =~ ^(auto|on|off)$ ]] || die "CHARTROOM_CLAUDE_SANDBOX must be auto, on or off (got $CR_CLAUDE_SANDBOX)"
  # Extra allowWrite paths for that sandbox, colon- or whitespace-separated. A leading ~ is the home.
  cfg_set CR_SANDBOX_ALLOW_WRITE SANDBOX_ALLOW_WRITE '' ''
  # Extra allowedDomains for that sandbox, comma-separated hostnames. none omits the key.
  # Empty keeps the default registries. Omitting the key does not deny other hosts.
  cfg_set CR_SANDBOX_ALLOW_DOMAINS SANDBOX_ALLOW_DOMAINS '' ''
  cfg_set CR_COMMAND COMMAND '' ''
  cfg_set CR_DELIVER_WAIT DELIVER_WAIT '' 8
  cfg_set CR_JOIN_ACK_WAIT JOIN_ACK_WAIT '' 20
  cfg_set CR_STEER_INLINE_MAX STEER_INLINE_MAX '' 300
  cfg_set CR_WAITING_GRACE WAITING_GRACE_MINUTES '' 15
  # A `waiting` that names no end time is not a two-hour blind window: its worker is looked at again
  # after 10 minutes. A silent stop that was left alone is looked at again after the same (bin/chartroom
  # watch_silent_due).
  cfg_set CR_WAITING_MAX WAITING_MAX_MINUTES '' 10
  cfg_set CR_SILENT_RECHECK SILENT_RECHECK_MINUTES '' 10
  [[ "$CR_WAITING_GRACE$CR_WAITING_MAX$CR_SILENT_RECHECK" =~ ^[0-9]+$ ]] || die "CHARTROOM_WAITING_GRACE_MINUTES, CHARTROOM_WAITING_MAX_MINUTES and CHARTROOM_SILENT_RECHECK_MINUTES must be whole minutes"
  # Park a worker at rest this long (lib/park.sh); 0 turns automatic parking off.
  cfg_set CR_PARK_AFTER PARK_AFTER_MINUTES '' 60
  [[ "$CR_PARK_AFTER" =~ ^[0-9]+$ ]] || die "CHARTROOM_PARK_AFTER_MINUTES must be whole minutes (0: never park on its own)"
  # A worker must not sit stuck unnoticed (lib/stuck.sh): how often the watch looks at a task's
  # terminal, how long it may stay quiet (0: no stall wakes), how long a command still using CPU
  # holds that wake back, and what a Codex "Hooks need review" dialog gets (ask: wake the XO;
  # skip: Esc, in a worktree chartroom created; the hooks then do not run for that worker).
  cfg_set CR_LOOK_INTERVAL LOOK_INTERVAL '' 60
  cfg_set CR_STALL_MINUTES STALL_MINUTES '' 10
  cfg_set CR_STALL_BUSY_MAX STALL_BUSY_MAX_MINUTES '' 60
  [[ "$CR_STALL_MINUTES" =~ ^[0-9]+(\.[0-9]+)?$ && "$CR_STALL_BUSY_MAX" =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "CHARTROOM_STALL_MINUTES and CHARTROOM_STALL_BUSY_MAX_MINUTES must be minutes, such as 10 (CHARTROOM_STALL_MINUTES=0: no stall wakes)"
  cfg_set CR_CODEX_HOOKS_DIALOG CODEX_HOOKS_DIALOG '' ask
  # How long a negative (not-yet-landed) .landed.json cache entry is reused on `sweep --apply`
  # before asking origin/gh again (seconds; 0 disables the TTL). landed=true has no TTL.
  cfg_set CR_LANDED_CACHE_TTL LANDED_CACHE_TTL '' 120
  [[ "$CR_LANDED_CACHE_TTL" =~ ^[0-9]+$ ]] || CR_LANDED_CACHE_TTL=120
  [[ "$CR_CODEX_HOOKS_DIALOG" =~ ^(ask|skip)$ ]] || die "CHARTROOM_CODEX_HOOKS_DIALOG must be ask or skip (got $CR_CODEX_HOOKS_DIALOG)"
  # Subscription usage thresholds (lib/usage.sh): percent used at which an agent is considered out
  # or near its limit, how old a reading may be before it is marked stale, how often cached
  # readings refresh, and fallback cooldown when a usage-limit error carries no parseable reset.
  cfg_set CR_USAGE_LIMIT_PCT USAGE_LIMIT_PCT '' 95
  cfg_set CR_USAGE_WARN_PCT USAGE_WARN_PCT '' 80
  cfg_set CR_USAGE_STALE_MIN USAGE_STALE_MINUTES '' 30
  cfg_set CR_USAGE_REFRESH_MIN USAGE_REFRESH_MINUTES '' 5
  cfg_set CR_USAGE_COOLDOWN_MIN USAGE_COOLDOWN_MINUTES '' 60
  [[ "$CR_USAGE_LIMIT_PCT" =~ ^[0-9]+$ ]] && (( 10#$CR_USAGE_LIMIT_PCT >= 1 && 10#$CR_USAGE_LIMIT_PCT <= 100 )) || die "CHARTROOM_USAGE_LIMIT_PCT must be 1-100 (got $CR_USAGE_LIMIT_PCT)"
  [[ "$CR_USAGE_WARN_PCT" =~ ^[0-9]+$ ]] && (( 10#$CR_USAGE_WARN_PCT >= 1 && 10#$CR_USAGE_WARN_PCT <= 100 )) || die "CHARTROOM_USAGE_WARN_PCT must be 1-100 (got $CR_USAGE_WARN_PCT)"
  (( 10#$CR_USAGE_WARN_PCT <= 10#$CR_USAGE_LIMIT_PCT )) || die "CHARTROOM_USAGE_WARN_PCT ($CR_USAGE_WARN_PCT) must be <= CHARTROOM_USAGE_LIMIT_PCT ($CR_USAGE_LIMIT_PCT)"
  [[ "$CR_USAGE_STALE_MIN" =~ ^[0-9]+$ && "$CR_USAGE_REFRESH_MIN" =~ ^[0-9]+$ && "$CR_USAGE_COOLDOWN_MIN" =~ ^[0-9]+$ ]] || die "CHARTROOM_USAGE_STALE_MINUTES, CHARTROOM_USAGE_REFRESH_MINUTES and CHARTROOM_USAGE_COOLDOWN_MINUTES must be whole minutes"
  # Second mate service (lib/second-mate.sh): per-home daemon that handles routine wakes so the
  # First Mate (XO) stays focused on the commander. Opt-in via CHARTROOM_SECOND_MATE=on|shadow.
  cfg_set CR_SECOND_MATE SECOND_MATE '' off
  [[ "$CR_SECOND_MATE" =~ ^(off|shadow|on)$ ]] || die "CHARTROOM_SECOND_MATE must be off, shadow or on (got $CR_SECOND_MATE)"
  cfg_set CR_SECOND_MATE_AGENTS SECOND_MATE_AGENTS '' 'claude,codex,agy,grok'
  local _sma_raw="${CR_SECOND_MATE_AGENTS//,/ }" _sma_a _sma_norm="" _sma_seen=" "
  for _sma_a in $_sma_raw; do
    [[ "$_sma_a" =~ ^(claude|codex|agy|grok)$ ]] || die "CHARTROOM_SECOND_MATE_AGENTS contains unknown agent '$_sma_a' (known: claude, codex, agy, grok)"
    [[ "$_sma_seen" == *" $_sma_a "* ]] && continue
    _sma_seen+="$_sma_a "
    _sma_norm+="${_sma_norm:+,}$_sma_a"
  done
  [[ -n "$_sma_norm" ]] || die "CHARTROOM_SECOND_MATE_AGENTS must list at least one agent (claude, codex, agy, grok)"
  CR_SECOND_MATE_AGENTS="$_sma_norm"
  cfg_set CR_SECOND_MATE_MODEL SECOND_MATE_MODEL '' opus
  cfg_set CR_SECOND_MATE_ROUTINE_MODEL SECOND_MATE_ROUTINE_MODEL '' "$CR_SECOND_MATE_MODEL"
  cfg_set CR_SECOND_MATE_HEARTBEAT SECOND_MATE_HEARTBEAT '' 15
  cfg_set CR_SECOND_MATE_STALE SECOND_MATE_STALE_SECONDS '' 45
  # How long the second mate must stay down or stale, sleep not counted, before the XO's watch
  # falls back to the full stream and wakes with [second-mate down]. 0: at once.
  cfg_set CR_SECOND_MATE_DOWN SECOND_MATE_DOWN_SECONDS '' 300
  cfg_set CR_SECOND_MATE_TIMEOUT SECOND_MATE_TIMEOUT '' 90
  cfg_set CR_SECOND_MATE_MAX_CONCURRENT SECOND_MATE_MAX_CONCURRENT '' 3
  cfg_set CR_SECOND_MATE_MAX_RETRIES SECOND_MATE_MAX_RETRIES '' 2
  cfg_set CR_SECOND_MATE_DOWN_HOLD SECOND_MATE_DOWN_HOLD_SECONDS '' 120
  [[ "$CR_SECOND_MATE_HEARTBEAT" =~ ^[0-9]+$ && "$CR_SECOND_MATE_HEARTBEAT" -ge 1 ]] || die "CHARTROOM_SECOND_MATE_HEARTBEAT must be whole seconds >= 1"
  [[ "$CR_SECOND_MATE_STALE" =~ ^[0-9]+$ ]] && (( 10#$CR_SECOND_MATE_STALE >= 1 )) || die "CHARTROOM_SECOND_MATE_STALE_SECONDS must be whole seconds >= 1"
  [[ "$CR_SECOND_MATE_DOWN" =~ ^[0-9]+$ ]] || die "CHARTROOM_SECOND_MATE_DOWN_SECONDS must be whole seconds >= 0"
  # (in base 10 from here on: the watch uses them bare in arithmetic, where 0300 would be octal)
  CR_SECOND_MATE_STALE=$((10#$CR_SECOND_MATE_STALE)) CR_SECOND_MATE_DOWN=$((10#$CR_SECOND_MATE_DOWN))
  (( 10#$CR_SECOND_MATE_HEARTBEAT < 10#$CR_SECOND_MATE_STALE )) || die "CHARTROOM_SECOND_MATE_HEARTBEAT ($CR_SECOND_MATE_HEARTBEAT) must be less than CHARTROOM_SECOND_MATE_STALE_SECONDS ($CR_SECOND_MATE_STALE)"
  [[ "$CR_SECOND_MATE_TIMEOUT" =~ ^[0-9]+$ && "$CR_SECOND_MATE_TIMEOUT" -ge 5 ]] || die "CHARTROOM_SECOND_MATE_TIMEOUT must be whole seconds >= 5"
  [[ "$CR_SECOND_MATE_MAX_CONCURRENT" =~ ^[0-9]+$ && "$CR_SECOND_MATE_MAX_CONCURRENT" -ge 1 ]] || die "CHARTROOM_SECOND_MATE_MAX_CONCURRENT must be a whole number >= 1"
  [[ "$CR_SECOND_MATE_MAX_RETRIES" =~ ^[0-9]+$ ]] || die "CHARTROOM_SECOND_MATE_MAX_RETRIES must be a whole number >= 0"
  [[ "$CR_SECOND_MATE_DOWN_HOLD" =~ ^[0-9]+$ ]] || die "CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS must be whole seconds >= 0"
  CR_SECOND_MATE_DOWN_HOLD=$((10#$CR_SECOND_MATE_DOWN_HOLD)) # (base 10, as the grace above)
}

# Stop a process and its children.
kill_tree() { # <pid>
  pkill -TERM -P "$1" 2>/dev/null || true; kill -TERM "$1" 2>/dev/null || true
}

# Start <cmd...> in its own session/process group (setsid + double-fork) so neither kill_tree
# (pkill -P) nor process-group kills (kill -TERM -$pgid) on the caller can kill it.
# When <pidfile> is non-empty, writes the detached process's PID there before returning.
spawn_detached() { # <pidfile-or-empty> <cmd...>
  local pidfile="$1"; shift
  perl -MPOSIX=setsid -e '
    use strict;
    my $pf = shift @ARGV;
    my $p1 = fork();
    die "fork1: $!" unless defined $p1;
    if ($p1 > 0) {
      waitpid($p1, 0);
      exit(($? >> 8) || ($? & 127 ? 1 : 0));
    }
    setsid();
    $SIG{HUP} = "IGNORE";
    my $p2 = fork();
    die "fork2: $!" unless defined $p2;
    if ($p2 > 0) {
      if ($pf ne "") {
        open my $fh, ">", $pf or POSIX::_exit(1);
        print $fh "$p2\n";
        close $fh;
      }
      POSIX::_exit(0);
    }
    setpgrp(0, 0);
    open STDIN, "<", "/dev/null";
    exec { $ARGV[0] } @ARGV or POSIX::_exit(127);
  ' "$pidfile" "$@"
}

# ---------------------------------------------------------------- task records

tdir() { printf '%s/tasks/%s' "$CR_HOME" "$1"; }
# A task is a file task (tasks/<id>/meta.json) or a store task (lib/store.sh): every record read
# and write below goes through meta_path / events_path, never a path of its own.
need_task() { task_exists "$1" || die "no such task: $1"; }
# The watch's full round reads every task's meta.json with one jq (meta_cache_load) instead of
# several per task. While MC holds a task ("<id>/" is open; a closed one keeps only that mark,
# "closed"), meta answers from it; meta_set drops the task. MC is empty outside a round.
declare -A MC=()
meta() {
  if [[ "${MC["$1/"]:-}" == open ]]; then [[ -z "${MC["$1/$2"]+x}" ]] || printf '%s\n' "${MC["$1/$2"]}"; return 0; fi
  meta_path "$1"; jq -r --arg k "$2" '.[$k] // empty | tostring' "${META_PATH:-$CR_HOME/tasks/$1/meta.json}"
}
# Never cached: a store task's record is read from the store again (another process may have
# written it since this one read it).
meta_file() { meta_path_fresh "$1"; jq -r --arg k "$2" '.[$k] // empty | tostring' "${META_PATH:-$CR_HOME/tasks/$1/meta.json}"; }
meta_cache_load() { # [meta.json files: these tasks only; default every task]
  MC=()
  local metas=("$@") line id rest k v
  if (( $# == 0 )); then task_meta_files; metas=("${TASK_METAS[@]+"${TASK_METAS[@]}"}"); fi
  [[ -e "${metas[0]-}" ]] || return 0
  # (A malformed file ends jq there: the tasks after it are left out and read one by one.)
  while IFS= read -r line; do
    id="${line%%$'\t'*}"; rest="${line#*$'\t'}"; k="${rest%%$'\t'*}"; v="${rest#*$'\t'}"
    [[ "$v" == *\\* ]] && printf -v v '%b' "$v" # @tsv's \t \n \r \\
    MC["$id/$k"]="$v"
  done < <(jq -r '(input_filename | split("/") | .[-2]) as $id | select(type == "object")
    | if (.closed // "" | tostring) != "" then [$id, "", "closed"]
      else (to_entries[] | select(.value != null and .value != false) | [$id, .key, (.value | tostring)]), [$id, "", "open"] end
    | @tsv' "${metas[@]}" 2>/dev/null || true)
}
# The task's project as the commander knows it: the repo's directory name (status rows use
# the same rule), or empty when the task has none.
project_label() { local p; p="$(meta "$1" project 2>/dev/null || true)"; p="${p%/}"; printf '%s' "${p##*/}"; }
meta_set() { # meta_set <id> <key> <string-value>
  local f; f="$(tdir "$1")/meta.json"
  unset "MC[$1/]"
  if is_store_task "$1"; then store_meta_set "$@"; stamp_changed; return; fi
  jq --arg k "$2" --arg v "$3" '.[$k]=$v | .updated=(now|todate)' "$f" >"$f.tmp" && mv "$f.tmp" "$f" && stamp_changed
}
# One key set to a JSON value (a list, a number), or taken out with "": the app's properties.
meta_set_json() { # <id> <key> <json value | "">
  local f; f="$(tdir "$1")/meta.json"
  unset "MC[$1/]"
  if is_store_task "$1"; then store_meta_set_json "$@"; stamp_changed; return; fi
  if [[ -z "$3" ]]; then jq --arg k "$2" 'del(.[$k]) | .updated=(now|todate)' "$f" >"$f.tmp"
  else jq --arg k "$2" --argjson v "$3" '.[$k]=$v | .updated=(now|todate)' "$f" >"$f.tmp"; fi && mv "$f.tmp" "$f" && stamp_changed
}
# One line per event, always: newlines in the text become spaces. Rings the home's watches.
log_event() {
  if is_store_task "$1"; then store_event "$1" "$2" "${3//$'\n'/ }"
  else printf '%s %s: %s\n' "$(now)" "$2" "${3//$'\n'/ }" >>"$(tdir "$1")/events.log"; fi
  stamp_changed; bell_ring "" watch
  if [[ "$2" == "done" ]]; then review_mark "$1"; fi
}
# Steer attribution prefix (set to "[second-mate] " by cmd_steer --by second-mate).
STEER_LOG_PREFIX=""
log_steer_event() { log_event "$1" steered "${STEER_LOG_PREFIX}${2}"; }

# Strip second-mate judgment runtime env vars before spawning/resuming any worker process so
# workers never inherit the second-mate authority fence.
second_mate_clear_env() {
  unset CHARTROOM_SECOND_MATE_RUN CHARTROOM_SECOND_MATE_SHADOW \
    CHARTROOM_SECOND_MATE_TASK CHARTROOM_SECOND_MATE_WAKE_KIND \
    CHARTROOM_SECOND_MATE_SNAP_OFF CHARTROOM_SECOND_MATE_PARENT_SNAP_OFF \
    CHARTROOM_SECOND_MATE_MODEL CHARTROOM_SECOND_MATE_AGENT \
    CHARTROOM_SECOND_MATE_RESPONSE_MODE CHARTROOM_SECOND_MATE_PROMPT_FILE \
    CHARTROOM_SECOND_MATE_SYSTEM_FILE CHARTROOM_SECOND_MATE_CONTEXT_FILE \
    CHARTROOM_SECOND_MATE_ACTION_FILE CHARTROOM_SECOND_MATE_PARENT_PID \
    SM_PGID_FILE
}
# A line as another chartroom wrote it ("<ts> <kind>: <text>"), appended verbatim (a pinned
# task's device: lib/backends/node.sh). A store task takes its kind and text (the store stamps it).
log_event_line() { # <id> <line>
  if is_store_task "$1"; then local rest="${2:21}"; store_event "$1" "${rest%%: *}" "${rest#*: }"
  else printf '%s\n' "$2" >>"$(tdir "$1")/events.log"; fi
  stamp_changed; bell_ring "" watch
  # Remote pushes must return before the node can answer the review diff request.
  # The watch consumes this done event and creates the review outside the push handler.
}
pid_alive() { [[ -n "${1:-}" ]] && kill -0 "$1" 2>/dev/null; }

# ---------------------------------------------------------------- landed work
# chartroom never deletes unlanded work. A task's branch is deleted (at close, or by sweep for a
# task closed before its work landed) only once what it points at is somewhere safe:
#   merged     the tip is in the task's base (origin/main, after a fetch)
#   pushed     origin has a branch at exactly that commit (asked of origin itself, never read
#              from a remote-tracking ref that may be stale)
#   pr         GitHub reports a merged pull request whose head was that commit (a squash merge,
#              whose branch was deleted after), when gh answers; without gh it is kept
# Origin and GitHub are asked once per project in a run (landed_facts), every call bounded; a
# call that fails only ever keeps a branch.

# Runs <cmd...> for at most <seconds> (macOS has no `timeout`).
run_bounded() { # <seconds> <cmd...>
  local s="$1"; shift
  perl -e 'alarm shift; exec @ARGV or exit 127' "$s" "$@"
}

# gh as CHARTROOM_GH names it (as the app reads it), else the one on PATH; nothing when absent.
gh_bin() { bin_of "$(cfg GH '' gh)"; }

declare -gA LANDED_SEEN=() LANDED_HEADS=() LANDED_PRS=()
# A project's origin, fetched, with its branch heads ("<sha> <branch>" lines, or "?" when origin
# did not answer) and its merged PRs (JSON, [] without gh), once per run.
landed_facts() { # <project>
  local p="$1" out gh
  if [[ "${CR_LANDED_NO_NET:-}" == 1 ]]; then
    return 0
  fi
  [[ -z "${LANDED_SEEN[$p]+x}" ]] || return 0
  LANDED_SEEN[$p]=1; LANDED_HEADS[$p]="?"; LANDED_PRS[$p]="[]"
  git -C "$p" config --get remote.origin.url >/dev/null 2>&1 || return 0
  # (never a credential prompt: one that would need a person keeps the branch instead)
  GIT_TERMINAL_PROMPT=0 run_bounded 60 git -C "$p" fetch --quiet origin </dev/null >/dev/null 2>&1 || true
  unset 'LANDED_PROJ_LOADED[$p]' 'LANDED_TARGET_BASE[$p]' 'LANDED_TARGET_SHA[$p]'
  if out="$(GIT_TERMINAL_PROMPT=0 run_bounded 30 git -C "$p" ls-remote --heads origin </dev/null 2>/dev/null)"; then
    LANDED_HEADS[$p]="$(awk '{ sub("^refs/heads/", "", $2); print $1, $2 }' <<<"$out")"
  fi
  gh="$(gh_bin)"
  if [[ -n "$gh" ]] && out="$(cd "$p" && run_bounded 30 "$gh" pr list --state merged --limit 300 --json number,headRefName,headRefOid,baseRefName </dev/null 2>/dev/null)" &&
    jq -e 'type == "array"' <<<"$out" >/dev/null 2>&1; then
    LANDED_PRS[$p]="$out"
  fi
}

# Has <sha> landed? Returns 0 or 1, with LANDED_WHY saying why ("merged into origin/main", "on
# origin as <branch>", "PR #12 merged") or why not. When <pr base branch> is set, only a merged PR
# whose baseRefName matches it counts (used by task_landed_cached so PRs merged into a non-default
# branch do not mark work Shipped; close/sweep leave it empty so any merged PR counts as saved).
branch_landed() { # <project> <branch> <sha> <base ref> [pr base branch]
  local project="$1" branch="$2" sha="$3" base="$4" pr_base="${5:-}" n
  landed_facts "$project"
  if [[ -n "$base" ]] && git -C "$project" rev-parse --verify --quiet "$base^{commit}" >/dev/null 2>&1 &&
    git -C "$project" merge-base --is-ancestor "$sha" "$base" 2>/dev/null; then
    LANDED_WHY="merged into $base"; return 0
  fi
  if [[ "${CR_LANDED_NO_NET:-}" != 1 ]]; then
    n="$(jq -r --arg s "$sha" --arg b "$pr_base" \
      'first(.[] | select(.headRefOid == $s and ($b == "" or (.baseRefName // "") == $b)) | .number) // empty' \
      <<<"${LANDED_PRS[$project]:-[]}" 2>/dev/null || true)"
    if [[ "$n" =~ ^[0-9]+$ ]]; then LANDED_WHY="PR #$n merged"; return 0; fi
    if [[ "${LANDED_HEADS[$project]:-?}" != "?" ]] && grep -qxF "$sha $branch" <<<"${LANDED_HEADS[$project]}"; then
      LANDED_WHY="on origin as $branch"; return 0
    fi
  fi
  LANDED_WHY="not in ${base:-its base}, not on origin"
  if [[ -z "$(gh_bin)" ]]; then LANDED_WHY+="; gh is not here to ask about a squash merge"
  elif [[ -n "$pr_base" ]]; then LANDED_WHY+=", no merged PR into $pr_base at that commit"
  else LANDED_WHY+=", no merged PR at that commit"; fi
  return 1
}

# The worktree a branch is checked out in, if any (deleting it there would break that worktree).
branch_checked_out() { # <project> <branch>
  git -C "$1" worktree list --porcelain 2>/dev/null | awk -v b="branch refs/heads/$2" '
    /^worktree / { w = substr($0, 10) } $0 == b { print w; exit }'
}

# A task's branch judged: JUDGE (landed | kept | none: no branch of chartroom's to judge), with
# JUDGE_LINE saying so, JUDGE_SHA, JUDGE_BRANCH and JUDGE_PROJECT. Only a ship task's own branch,
# never a joined session's. A branch checked out in a worktree is kept, unless that worktree is
# the task's own one named here (sweep removes it first).
task_branch_judge() { # <id> [its own worktree, clean, that may go first] [pr base branch]
  local id="$1" own="${2:-}" pr_base="${3:-}" project branch base base_sha kind sha ahead at
  JUDGE=none JUDGE_LINE="" JUDGE_SHA="" JUDGE_BRANCH="" JUDGE_PROJECT="" LANDED_WHY=""
  project="$(meta "$id" project)"; branch="$(meta "$id" branch)"; base="$(meta "$id" base)"
  base_sha="$(meta "$id" base_sha)"; kind="$(meta "$id" kind)"
  [[ -n "$branch" && -n "$project" && -d "$project" && "$kind" == ship && "$(meta "$id" joined)" != 1 ]] || return 0
  sha="$(git -C "$project" rev-parse --verify --quiet "refs/heads/$branch" 2>/dev/null)" || return 0
  JUDGE_SHA="$sha" JUDGE_BRANCH="$branch" JUDGE_PROJECT="$project"
  ahead="?"; [[ -n "$base_sha" ]] && ahead="$(git -C "$project" rev-list --count "$base_sha..$sha" 2>/dev/null || echo "?")"
  if [[ "$sha" == "$base_sha" ]]; then LANDED_WHY="no commits of its own"
  elif ! branch_landed "$project" "$branch" "$sha" "$base" "$pr_base"; then
    JUDGE=kept JUDGE_LINE="branch $branch kept ($ahead commit(s) ahead of base, not landed: $LANDED_WHY)"; return 0
  fi
  at="$(branch_checked_out "$project" "$branch")"
  if [[ -n "$at" && ( -z "$own" || "$(phys_dir "$at")" != "$(phys_dir "$own")" ) ]]; then JUDGE=kept JUDGE_LINE="branch $branch kept (landed: $LANDED_WHY; but it is checked out at $at)"; return 0; fi
  JUDGE=landed JUDGE_LINE="branch $branch: landed ($LANDED_WHY)"
}

declare -gA LANDED_PROJ_LOADED=() LANDED_REF_SHA=() LANDED_TARGET_BASE=() LANDED_TARGET_SHA=()
TASK_TARGET_BASE=""
TASK_TARGET_SHA=""
# Load a project's local branch SHAs and remote default branch ref/SHA in ONE `git for-each-ref`
# call, cached per project in memory for the current run. Always prefers the remote default branch
# (origin/HEAD, else origin/main or origin/master) when a remote exists, so every task in the same
# project is judged against the same ref regardless of how meta.base was recorded. Falls back to
# local main/master only when the project has no remote.
task_landed_load_project() { # <project>
  local project="$1" ref sha sym def_ref="" def_sha=""
  [[ -z "${LANDED_PROJ_LOADED[$project]+x}" ]] || return 0
  LANDED_PROJ_LOADED[$project]=1
  while read -r ref sha sym; do
    [[ -n "$ref" ]] || continue
    LANDED_REF_SHA["$project/$ref"]="$sha"
    if [[ "$ref" == refs/remotes/origin/HEAD && -n "$sym" ]]; then
      def_ref="${sym#refs/remotes/}"
      def_sha="$sha"
    fi
  done < <(git -C "$project" for-each-ref --format='%(refname) %(objectname) %(symref)' \
    refs/remotes/origin/HEAD refs/remotes/origin/main refs/remotes/origin/master refs/heads 2>/dev/null || true)
  if [[ -n "$def_ref" ]]; then
    LANDED_TARGET_BASE[$project]="$def_ref"
    LANDED_TARGET_SHA[$project]="$def_sha"
    return 0
  fi
  if [[ -n "${LANDED_REF_SHA["$project/refs/remotes/origin/main"]:-}" ]]; then
    LANDED_TARGET_BASE[$project]="origin/main"
    LANDED_TARGET_SHA[$project]="${LANDED_REF_SHA["$project/refs/remotes/origin/main"]}"
    return 0
  fi
  if [[ -n "${LANDED_REF_SHA["$project/refs/remotes/origin/master"]:-}" ]]; then
    LANDED_TARGET_BASE[$project]="origin/master"
    LANDED_TARGET_SHA[$project]="${LANDED_REF_SHA["$project/refs/remotes/origin/master"]}"
    return 0
  fi
  if git -C "$project" config --get remote.origin.url >/dev/null 2>&1; then
    LANDED_TARGET_BASE[$project]="NONE"
    LANDED_TARGET_SHA[$project]=""
    return 0
  fi
  if [[ -n "${LANDED_REF_SHA["$project/refs/heads/main"]:-}" ]]; then
    LANDED_TARGET_BASE[$project]="main"
    LANDED_TARGET_SHA[$project]="${LANDED_REF_SHA["$project/refs/heads/main"]}"
    return 0
  fi
  if [[ -n "${LANDED_REF_SHA["$project/refs/heads/master"]:-}" ]]; then
    LANDED_TARGET_BASE[$project]="master"
    LANDED_TARGET_SHA[$project]="${LANDED_REF_SHA["$project/refs/heads/master"]}"
    return 0
  fi
  LANDED_TARGET_BASE[$project]="LOCAL"
  LANDED_TARGET_SHA[$project]=""
}

task_landed_target_base() { # <project> [fallback base]
  local project="$1" base="${2:-}" cached
  task_landed_load_project "$project"
  cached="${LANDED_TARGET_BASE[$project]}"
  case "$cached" in
    NONE)
      if [[ "$base" == origin/* ]]; then
        TASK_TARGET_BASE="$base"
        TASK_TARGET_SHA="$(git -C "$project" rev-parse --verify --quiet "$base^{commit}" 2>/dev/null || true)"
      else
        TASK_TARGET_BASE=""
        TASK_TARGET_SHA=""
      fi
      ;;
    LOCAL)
      TASK_TARGET_BASE="$base"
      TASK_TARGET_SHA="${LANDED_REF_SHA["$project/refs/heads/$base"]:-}"
      if [[ -z "$TASK_TARGET_SHA" && -n "$base" ]]; then
        TASK_TARGET_SHA="$(git -C "$project" rev-parse --verify --quiet "$base^{commit}" 2>/dev/null || true)"
      fi
      ;;
    *)
      TASK_TARGET_BASE="$cached"
      TASK_TARGET_SHA="${LANDED_TARGET_SHA[$project]:-}"
      ;;
  esac
}

# Cached landed check for a ship task in review, computed with branch_landed (same landed logic as
# task_branch_judge). Sets TASK_LANDED=true|false without a subshell so LANDED_SEEN and
# LANDED_PROJ_LOADED stay warm across tasks.
# - Callers that already hold row metadata pass <project> <branch> <base> <base_sha> so reads pay
#   zero meta forks; standalone callers read all needed meta fields in one jq.
# - `landed=true` is final for that SHA and target base with no TTL (landing never reverses).
# - On the read path (default, no --refresh), never runs git fetch, ls-remote or gh: a project's
#   branch and default-ref SHAs are loaded once via `git for-each-ref`, <task-dir>/.landed.json is
#   read in bash (jq fallback), and a cache miss checks only local refs (CR_LANDED_NO_NET=1).
# - With --refresh (called from `sweep --apply`), runs the full network-capable check (fetch + gh
#   for squash-merged PRs, gated by CHARTROOM_LANDED_CACHE_TTL for false entries) and stamps
#   `.changed` when a task newly becomes landed.
# Only a real merge into the default branch ("merged into ...") or a merged PR into that default
# branch ("PR #... merged") counts as landed; "no commits of its own" and "on origin as <branch>"
# (an open PR) do not.
TASK_LANDED=false
task_landed_cached() { # <id> [--refresh] [project branch base base_sha]
  local id="$1" refresh=0 project branch base base_sha target_base pr_base kind joined rev_of
  local sha="" base_ref_sha="" cache ttl now_s cline=""
  local c_sha="" c_base="" c_bsha="" c_bref="" c_at="" c_landed="" c_net="" prev_landed=false
  local f_proj f_branch f_base f_bsha f_kind f_joined f_rev
  local re='^\{"sha":"([^"]*)","base":"([^"]*)","base_sha":"([^"]*)","base_ref_sha":"([^"]*)","checked_at":([0-9]+),"landed":(true|false),"net":(true|false)[,}]'
  [[ "${2:-}" == --refresh ]] && refresh=1
  TASK_LANDED=false
  if (( $# >= 6 )); then
    project="$3"; branch="$4"; base="$5"; base_sha="$6"
  else
    meta_path "$id"
    [[ -f "$META_PATH" ]] || return 0
    IFS=$'\t' read -r f_proj f_branch f_base f_bsha f_kind f_joined f_rev < <(
      jq -r '[(":" + (.project // "")), (":" + (.branch // "")), (":" + (.base // "")), (":" + (.base_sha // "")), (":" + (.kind // "")), (":" + ((.joined // "") | tostring)), (":" + (.review_of // ""))] | @tsv' "$META_PATH" 2>/dev/null || true)
    project="${f_proj#:}"; branch="${f_branch#:}"; base="${f_base#:}"; base_sha="${f_bsha#:}"
    kind="${f_kind#:}"; joined="${f_joined#:}"; rev_of="${f_rev#:}"
    [[ "$kind" == ship && "$joined" != 1 && -z "$rev_of" ]] || return 0
  fi
  [[ -n "$branch" && -n "$project" && -d "$project" ]] || return 0
  task_landed_target_base "$project" "$base"
  target_base="$TASK_TARGET_BASE"
  base_ref_sha="$TASK_TARGET_SHA"
  pr_base="$target_base"
  pr_base="${pr_base#refs/remotes/origin/}"
  pr_base="${pr_base#refs/heads/}"
  pr_base="${pr_base#origin/}"
  [[ -n "$pr_base" ]] || return 0
  sha="${LANDED_REF_SHA["$project/refs/heads/$branch"]:-}"
  [[ -n "$sha" && "$sha" != "$base_sha" ]] || return 0
  ttl="${CR_LANDED_CACHE_TTL:-120}"
  [[ "$ttl" =~ ^[0-9]+$ ]] || ttl=120
  printf -v now_s '%(%s)T' -1
  cache="$CR_HOME/tasks/$id/.landed.json"
  if [[ -s "$cache" ]]; then
    IFS= read -r cline <"$cache" || true
    if [[ "$cline" =~ $re ]]; then
      c_sha="${BASH_REMATCH[1]}"
      c_base="${BASH_REMATCH[2]}"
      c_bsha="${BASH_REMATCH[3]}"
      c_bref="${BASH_REMATCH[4]}"
      c_at="${BASH_REMATCH[5]}"
      c_landed="${BASH_REMATCH[6]}"
      c_net="${BASH_REMATCH[7]}"
    else
      local _cs="" _cb="" _cbs="" _cbr="" _ca="" _cl="" _cn=""
      IFS=$'\t' read -r _cs _cb _cbs _cbr _ca _cl _cn < <(
        jq -r '[(":" + (.sha // "")), (":" + (.base // "")), (":" + (.base_sha // "")), (":" + (.base_ref_sha // "")), (":" + ((.checked_at // 0) | tostring)), (":" + ((.landed // false) | tostring)), (":" + ((.net // false) | tostring))] | @tsv' "$cache" 2>/dev/null || true)
      c_sha="${_cs#:}"; c_base="${_cb#:}"; c_bsha="${_cbs#:}"; c_bref="${_cbr#:}"
      c_at="${_ca#:}"; c_landed="${_cl#:}"; c_net="${_cn#:}"
    fi
    [[ "$c_landed" == true ]] && prev_landed=true
    # landed=true is final per SHA and target base (no TTL expiry).
    if [[ "$c_sha" == "$sha" && "$c_base" == "$target_base" && "$c_landed" == true ]]; then
      TASK_LANDED=true
      return 0
    fi
    if [[ "$c_sha" == "$sha" && "$c_base" == "$target_base" && "$c_bsha" == "$base_sha" && "$c_bref" == "$base_ref_sha" ]]; then
      if (( refresh == 0 )); then
        return 0
      elif (( ttl > 0 )) && [[ "$c_net" == true && "$c_at" =~ ^[0-9]+$ && $(( now_s - c_at )) -lt ttl ]]; then
        return 0
      fi
    fi
  fi
  LANDED_WHY=""
  if (( refresh == 0 )); then
    CR_LANDED_NO_NET=1 branch_landed "$project" "$branch" "$sha" "$target_base" "$pr_base" || true
  else
    branch_landed "$project" "$branch" "$sha" "$target_base" "$pr_base" || true
  fi
  if [[ "$LANDED_WHY" == "merged into "* || "$LANDED_WHY" == "PR #"* ]]; then
    TASK_LANDED=true
  fi
  if (( refresh == 1 )); then
    base_ref_sha="$(git -C "$project" rev-parse --verify --quiet "$target_base^{commit}" 2>/dev/null || true)"
  fi
  if [[ -d "$CR_HOME/tasks/$id" ]]; then
    jq -cn --arg sha "$sha" --arg base "$target_base" --arg bsha "$base_sha" --arg bref "$base_ref_sha" \
      --argjson at "$now_s" --argjson landed "$TASK_LANDED" --argjson net "$( (( refresh == 1 )) && echo true || echo false )" \
      --arg why "${LANDED_WHY:-}" \
      '{sha: $sha, base: $base, base_sha: $bsha, base_ref_sha: $bref, checked_at: $at, landed: $landed, net: $net, why: $why}' \
      >"$cache.tmp.$$" 2>/dev/null && mv "$cache.tmp.$$" "$cache" 2>/dev/null || rm -f "$cache.tmp.$$" 2>/dev/null || true
  fi
  if (( refresh == 1 )) && [[ "$TASK_LANDED" == true && "$prev_landed" == false ]]; then
    stamp_changed
  fi
  return 0
}

# Non-closed cold-review tasks whose meta.review_of names <parent>, one id per line.
review_children_of() { # <parent>
  local parent="$1"
  task_meta_files
  local metas=("${TASK_METAS[@]+"${TASK_METAS[@]}"}")
  [[ ${#metas[@]} -gt 0 ]] || return 0
  jq -r --arg p "$parent" 'select((.review_of // "") == $p and (.closed // "") == "") | .id' "${metas[@]}" 2>/dev/null || true
}

# Guard helper: whether task <id> currently has an open ask on it (sets TASK_OPEN_ASK and returns
# 0 when an ask is open, 1 when none). Checks:
#   - the task's own decision/blocked/failed state (or --breaking while open)
#   - open posted cards (asks_json, .answer == null, .task matching <id> or its short id)
#   - unanswered inbox waiting lines (inbox_items_json, matching lib/route.jq's inbox_about_task)
# Modes for cold reviews (review_of set):
#   full          own decision/blocked/failed all count as open asks
#   review_close  own non-breaking decision, blocked and
#                 failed do NOT hold close; only breaking alerts, open cards, and inbox lines guard
#   desk_only     own non-breaking decision/blocked/failed stay below deck (only breaking/cards/inbox)
TASK_OPEN_ASK=""
task_open_ask_reason() { # <id> [inbox_json] [cards_json] [shorts_json] [mode: full|review_close|desk_only]
  local id="$1" inbox="${2:-}" cards="${3:-}" shorts="${4:-}" mode="${5:-full}"
  local st rev_of sid qid iid
  TASK_OPEN_ASK=""
  st="$(state_of "$id")"
  rev_of="$(meta "$id" review_of)"
  if [[ "$st" == decision || "$st" == blocked || "$st" == failed ]]; then
    if [[ -z "$rev_of" || "$mode" == full ]]; then
      TASK_OPEN_ASK="$id has an open $st"
      return 0
    fi
  fi
  if [[ "$st" != "done" && "$st" != "closed" ]] && breaking_of "$id" "$st"; then
    TASK_OPEN_ASK="$id has an open breaking alert"
    return 0
  fi
  [[ -n "$shorts" ]] || shorts="$(short_ids_json)"
  sid="$(jq -r --arg id "$id" '.[$id] // $id' <<<"$shorts")"
  if [[ -z "$cards" ]] && declare -F asks_json >/dev/null 2>&1; then cards="$(asks_json)"; fi
  if [[ -n "$cards" && "$cards" != "[]" ]]; then
    qid="$(jq -r --arg id "$id" --arg sid "$sid" \
      'first(.[] | select(.answer == null and ((.task // "") == $id or ($sid != "" and (.task // "") == $sid))) | .id) // empty' \
      <<<"$cards" 2>/dev/null || true)"
    if [[ -n "$qid" ]]; then
      TASK_OPEN_ASK="$id has an open question card ($qid)"
      return 0
    fi
  fi
  if [[ -z "$inbox" ]] && declare -F inbox_items_json >/dev/null 2>&1; then inbox="$(inbox_items_json)"; fi
  if [[ -n "$inbox" ]]; then
    iid="$(jq -r -L "$CR_ROOT/lib" --arg id "$id" --arg sid "$sid" '
      include "route";
      first((.waiting // [])[] | select((route_inbox).route == "desk" and inbox_about_task({id: $id, short_id: $sid}))
            | (.short_id // "untagged")) // empty' <<<"$inbox" 2>/dev/null || true)"
    if [[ -n "$iid" ]]; then
      TASK_OPEN_ASK="$id has an open inbox ask ($iid)"
      return 0
    fi
  fi
  return 1
}

# Guard helper for a parent task: open ask on <parent> itself, or a desk ask on any of its open
# cold reviews (breaking alert, open typed ask, open question card, or unanswered inbox line).
parent_open_ask_reason() { # <parent> [inbox_json] [cards_json] [shorts_json]
  local parent="$1" inbox="${2:-}" cards="${3:-}" shorts="${4:-}" rid
  [[ -n "$shorts" ]] || shorts="$(short_ids_json)"
  if [[ -z "$cards" ]] && declare -F asks_json >/dev/null 2>&1; then cards="$(asks_json)"; fi
  if [[ -z "$inbox" ]] && declare -F inbox_items_json >/dev/null 2>&1; then inbox="$(inbox_items_json)"; fi
  if task_open_ask_reason "$parent" "$inbox" "$cards" "$shorts" full; then return 0; fi
  while IFS= read -r rid; do
    [[ -n "$rid" ]] || continue
    if task_open_ask_reason "$rid" "$inbox" "$cards" "$shorts" desk_only; then
      TASK_OPEN_ASK="cold review $TASK_OPEN_ASK"
      return 0
    fi
  done < <(review_children_of "$parent")
  return 1
}

# A task's branch, deleted if its work has landed, else kept. Prints one line saying which and
# why; returns 0 when deleted, 1 when kept, 2 when there is no branch to judge. The delete is
# `update-ref -d <ref> <sha>`: a branch that moved after the check is left alone.
task_branch_prune() { # <id>
  task_branch_judge "$1"
  case "$JUDGE" in
    none) return 2 ;;
    kept) echo "$JUDGE_LINE"; return 1 ;;
  esac
  if git -C "$JUDGE_PROJECT" update-ref -d "refs/heads/$JUDGE_BRANCH" "$JUDGE_SHA" 2>/dev/null; then
    echo "branch $JUDGE_BRANCH deleted (landed: $LANDED_WHY; it was at ${JUDGE_SHA:0:12})"; return 0
  fi
  echo "branch $JUDGE_BRANCH kept (landed: $LANDED_WHY; but it moved while being checked)"; return 1
}

# ---------------------------------------------------------------- change stamp
# $CHARTROOM_HOME/.changed is rewritten after each write of what the board shows, once the write
# is on disk: a task's events.log (log_event) and meta.json (meta_set), inbox.md (inbox_rewrite),
# focus.json, an artifact, a relay into the home and its ack. A view that polls the board
# (crew-view's band, a panel) stats it and reads the board again only when its mtime moved, with
# a slow refresh for what moves with the clock alone (ages, waiting windows, a focus running out)
# and for what writes without chartroom (a line appended with printf >>, a hand edit). The byte
# it holds means nothing: one byte written moves the mtime on every filesystem, with no fork (a
# `touch` would be one). No stamp: an older chartroom, or nothing written since the update.
# A stable contract (README "State format and event protocol").
CR_STAMP=.changed
# (lib/relay.sh passes the other home: shellcheck 0.9.0, on CI's Linux job, does not see that call.)
# shellcheck disable=SC2120
stamp_changed() { { printf . >"${1:-$CR_HOME}/$CR_STAMP"; } 2>/dev/null || true; } # [home]

# ---------------------------------------------------------------- doorbell
# A listener (watch, listen) waits on its own FIFO instead of sleeping, and whatever writes a
# record rings the listeners that read it, once the record is on disk: log_event rings the
# home's watches, mail_post the task's listen, relay the target home's watches. A ring carries
# no data (the records stay the only truth); a lost one costs a fallback round. It is coalesced:
# the ringer opens the FIFO read-write, which never blocks, and writes one byte only when none
# is pending, so not even a stopped listener can fill it and block a ringer.
# FIFOs stay out of the records (a grep -r or a backup could hang on one), at a fixed place like
# tmux's sockets, so a ringer and a listener meet whatever environment each was started in (hc
# and tmux run workers in their server's, not the XO's, so $TMPDIR may differ):
#   ${CHARTROOM_RUNTIME_DIR:-/tmp}/chartroom-<uid>/bells/<home's dir name>-<cksum of its physical path>/
#     <name>-<pid>.fifo     one per listener: watch-<pid>, listen-<task id>-<pid>
#     <name>-<pid>.mark0|1  the watch's scan markers (bell_mark)
# A FIFO whose listener is gone is removed only by a ringer of its own home; a ring into another
# home skips it. A runtime dir not ours, or a filesystem where mkfifo fails: no FIFO, and the
# listener polls as before.
declare -A BELL_DIRS=()
BELL_AT="" BELL_NAME="" BELL_FILE="" BELL_FD="" BELL_PREV="" BELL_MARK=0
bell_root() { local r="${CHARTROOM_RUNTIME_DIR:-/tmp}"; printf '%s/chartroom-%s' "${r%/}" "$EUID"; }
bell_root_ok() { [[ -d "$1" && ! -L "$1" && -O "$1" ]]; } # <root>: ours, and not a link
# Sets BELL_AT to a home's bell directory (not created); 1 when there is none.
bell_dir_of() { # <home>
  BELL_AT=""
  local h="${1%/}" p s=""; h="${h:-/}"
  if [[ -z "${BELL_DIRS[$h]+x}" ]]; then
    p="$(cd -P -- "$h" 2>/dev/null && pwd)" && s="$(cksum <<<"$p")" || p=""
    BELL_DIRS[$h]="${p:+$(bell_root)/bells/${p##*/}-${s%% *}}"
  fi
  BELL_AT="${BELL_DIRS[$h]}"
  [[ -n "$BELL_AT" ]]
}
# Gone for sure: kill -0 fails, and not because a sandbox may not signal it (ps still sees it).
bell_gone() { ! kill -0 "$1" 2>/dev/null && ! ps -p "$1" >/dev/null 2>&1; } # <pid>
bell_ring() { # <home, or "" for this one> <name>: ring every live listener <name>-<pid> there
  bell_dir_of "${1:-$CR_HOME}" || return 0
  bell_root_ok "${BELL_AT%/bells/*}" || return 0
  local f p fd
  for f in "$BELL_AT/$2"-*.fifo; do
    p="${f%.fifo}"; p="${p##*-}"
    [[ "$f" == "$BELL_AT/$2-$p.fifo" && "$p" =~ ^[0-9]+$ && -p "$f" ]] || continue
    if bell_gone "$p"; then
      [[ -n "$1" ]] || rm -f "$f" "${f%.fifo}.mark0" "${f%.fifo}.mark1"
      continue
    fi
    { exec {fd}<>"$f" && { read -r -t 0 -u "$fd" || printf . >&"$fd"; }; exec {fd}>&-; } 2>/dev/null || true
  done
  return 0
}
# This process's FIFO, <name>-<pid>, which bell_wait waits on; BELL_FILE stays empty (and
# bell_wait sleeps) when there can be none here.
bell_open() { # <name>
  bell_close; BELL_NAME="$1"
  bell_dir_of "$CR_HOME" || return 0
  local root="${BELL_AT%/bells/*}"
  [[ -d "$root" ]] || { mkdir -p "${root%/*}" && mkdir -m 700 "$root"; } 2>/dev/null || true
  bell_root_ok "$root" && mkdir -p "$BELL_AT" 2>/dev/null || return 0
  BELL_FILE="$BELL_AT/$1-$$.fifo"; rm -f "$BELL_FILE"
  if ! { mkfifo -m 600 "$BELL_FILE" && exec {BELL_FD}<>"$BELL_FILE"; } 2>/dev/null; then
    rm -f "$BELL_FILE"; BELL_FILE=""; BELL_FD=""
  fi
  return 0
}
# A FIFO removed under a live listener (a tmp cleaner) is made again, so rings find it.
bell_check() { [[ -z "$BELL_NAME" || -p "$BELL_FILE" ]] || bell_open "$BELL_NAME"; }
bell_close() {
  if [[ -n "$BELL_FD" ]]; then exec {BELL_FD}>&-; fi
  [[ -z "$BELL_FILE" ]] || rm -f "$BELL_FILE" "${BELL_FILE%.fifo}.mark0" "${BELL_FILE%.fifo}.mark1"
  BELL_FILE=""; BELL_FD=""; BELL_NAME=""
}
# Wait for a ring, at most <seconds>: 0 when rung (every pending ring is taken), 1 when not.
bell_wait() { # <seconds>
  if [[ -z "$BELL_FD" ]]; then sleep "$1"; return 1; fi
  local c rc=0
  read -r -N 1 -t "$1" -u "$BELL_FD" c || rc=$?
  if [[ $rc -eq 0 ]]; then
    while read -r -t 0 -u "$BELL_FD"; do read -r -N 1 -u "$BELL_FD" c || break; done
    return 0
  fi
  [[ $rc -gt 128 ]] && return 1
  bell_close; sleep "$1"; return 1 # the FIFO failed: poll from here on
}
# Before a scan: touch the next marker; BELL_PREV is the one touched when the previous scan
# started, so a log not older than it may have grown since (bash's -ot, no fork).
bell_mark() {
  BELL_PREV=""
  [[ -n "$BELL_FILE" ]] || return 0
  BELL_PREV="${BELL_FILE%.fifo}.mark$BELL_MARK"; BELL_MARK=$((1 - BELL_MARK))
  { printf . >"${BELL_FILE%.fifo}.mark$BELL_MARK"; } 2>/dev/null || true
}

slugify() {
  local s
  s="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//' | cut -c1-24 | sed -E 's/-+$//')"
  [[ "$s" =~ ^[a-z] ]] || s="t-$s"
  printf '%s' "${s:-task}"
}

# The worker's single instruction, identical on every backend.
# Where a task's worker runs: its own worktree, or the project checkout a read-only scout shares
# (meta checkout, set by scout_checkout). That checkout is never recorded as the task's worktree, so
# nothing that removes, cleans or judges a task's worktree (close, sweep, migrate, move) can reach it.
work_dir() { # <id>
  local w; w="$(meta "$1" worktree 2>/dev/null || true)"
  [[ -n "$w" ]] || w="$(meta "$1" checkout 2>/dev/null || true)"
  printf '%s' "$w"
}
# The main checkout a scout shares, or nothing: only while the task has no worktree of its own (one
# that got a worktree later, or came back from a device with one, shares nothing).
shared_checkout() { # <id>
  [[ -z "$(meta "$1" worktree 2>/dev/null || true)" ]] || return 0
  meta "$1" checkout 2>/dev/null || true
}
# What a scout in a shared checkout is told at launch, after "follow the brief".
checkout_words() { # <id>
  local c; c="$(shared_checkout "$1")"; [[ -n "$c" ]] || return 0
  printf ' You are running in the main checkout of the project (%s): the commander'"'"'s own working copy, not a worktree of yours. Read only: do not modify, stage, commit, stash, check out or reset anything there, and leave no new file in it.' "$c"
}
task_prompt() {
  local moved; moved="$(meta "$1" moved_from 2>/dev/null || true)"
  if [[ -n "$moved" ]]; then
    printf 'Read the brief at %s/brief.md and follow it exactly. Your task id is %s. This task was moved from %s; inspect git status/log and %s/inbox.md and continue from its existing commits.%s' "$(tdir "$1")" "$1" "$moved" "$(tdir "$1")" "$(checkout_words "$1")"
  else
    printf 'Read the brief at %s/brief.md and follow it exactly. Your task id is %s.%s' "$(tdir "$1")" "$1" "$(checkout_words "$1")"
  fi
}

# A short signature of a prompt's text: whitespace runs collapsed and trimmed, so a typed
# message and what the agent's prompt hook received compare equal; first 12 hex of sha256.
text_sig() {
  local h
  if command -v sha256sum >/dev/null 2>&1; then h=(sha256sum); else h=(shasum -a 256); fi
  tr -s '[:space:]' ' ' | sed -E 's/^ //; s/ $//' | "${h[@]}" | cut -c1-12
}

# The kind of the last event line, e.g. "done" (field 2 without the colon).
line_kind() { local k; k="$(awk '{print $2}' <<<"$1")"; printf '%s' "${k%:}"; }

# Has the worker reported since the last dispatch/steer: a terminal event, or a `waiting`
# that nothing has followed yet? (Used to decide whether a turn ending or a process
# exiting is news.) A parked worker (lib/park.sh) is at rest until a revive takes (its note,
# or the resumed agent taking its first prompt, which may finish its turn before the note is
# written), so the launcher's `exited` after a park, or after a resume that failed, is not news.
# A released worker (lib/park.sh) ended for good on purpose: its `exited` is not news either.
# Reads stdin, so callers can cut the log short.
reported_awk() {
  awk '
    ($2=="note:" && $3=="dispatched") || $2=="steered:" { t=0; w=0 }
    $2=="note:" && $3=="dispatched" { p=0 }
    $2=="note:" && ($3=="parked" || $3=="released") { p=1 }
    $2=="note:" && ($3=="revived" || (($3=="park" || $3=="release") && $4=="undone:")) { p=0 }
    $2=="agent:" && $3=="prompt-received" { p=0 }
    $2 ~ /^(decision|blocked|done|failed):$/ { t=1; w=0 }
    $2=="waiting:" { w=1 }
    $2=="progress:" { w=0 }
    END { exit (t || w || p) ? 0 : 1 }'
}
reported_since_dispatch() { events_path "$1"; reported_awk <"$EVENTS_PATH"; }

# The worker's open `waiting` event, when it is the newest thing the worker said (a later
# report, steer or dispatch closes it) and no decision/blocked/failed/done came since the
# last dispatch or steer. Prints one JSON object, or nothing:
#   {on, since, until, deadline, overdue, announced}
# until is the first "YYYY-MM-DDTHH:MM[:SS]Z" in the text; the window runs to until plus
# CHARTROOM_WAITING_GRACE_MINUTES, or, without one, CHARTROOM_WAITING_MAX_MINUTES past
# the event. announced: watch already logged "note: waiting overdue" for this event.
waiting_info() { # <id>
  events_path "$1"
  grep -q ' waiting: ' "$EVENTS_PATH" 2>/dev/null || return 0
  jq -R -s -c --argjson grace "$CR_WAITING_GRACE" --argjson max "$CR_WAITING_MAX" '
    def epoch: try (sub("\\.[0-9]+Z$"; "Z") | sub("T(?<hm>[0-9]{2}:[0-9]{2})Z$"; "T\(.hm):00Z") | fromdateiso8601) catch null;
    [split("\n")[] | capture("^(?<ts>[^ ]+) (?<kind>[a-z]+): ?(?<text>.*)$")?] as $ev
    | ([range($ev | length) | select($ev[.] | (.kind | test("^(progress|waiting|decision|blocked|done|failed|steered)$"))
         or (.kind == "note" and (.text | startswith("dispatched"))))] | last) as $i
    | select($i != null and $ev[$i].kind == "waiting")
    # A report the XO must act on (decision/blocked/failed/done) since the last dispatch or
    # steer outranks a later `waiting`: the task keeps that state.
    | ([range($i) | select($ev[.] | .kind == "steered" or (.kind == "note" and (.text | startswith("dispatched"))))] | last // -1) as $r
    | select([$ev[$r + 1:$i][] | select(.kind | test("^(decision|blocked|failed|done)$"))] | length == 0)
    | $ev[$i] as $w
    | ([$w.text | match("[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}(:[0-9]{2})?(\\.[0-9]+)?Z"; "g").string] | first | if . then epoch else null end) as $until
    | (if $until != null then $until + $grace * 60 else (($w.ts | epoch) // now) + $max * 60 end) as $deadline
    | {on: $w.text, since: $w.ts, until: (if $until != null then ($until | todate) else null end),
       deadline: ($deadline | todate), overdue: (now > $deadline),
       announced: ($ev[$i + 1:] | any(.kind == "note" and (.text | startswith("waiting overdue"))))}
  ' "$EVENTS_PATH"
}

# ---------------------------------------------------------------- short ids

# Short ids: for a generated id (ending in -<4 hex>), the shortest suffix of it (at least 4
# characters, never starting with "-") that no other id in its pool ends with, so the 4-hex
# suffix is the short id and a shared one grows until it differs (foo-21ba / bar-21ba ->
# o-21ba / r-21ba). Any other id (given with `new --id`) is its own short id.
# An open task's pool is the open tasks, so history never changes it; a closed task's pool
# is every task, so no two short ids are ever equal. Prints {"<id>": "<short>", ...}.
short_ids_json() {
  task_meta_files
  local metas=("${TASK_METAS[@]+"${TASK_METAS[@]}"}")
  [[ -e "${metas[0]-}" ]] || { echo '{}'; return 0; } # (empty under nullglob)
  # (a pool by its ids' last 4 characters: only ids that share those can share a longer suffix, so
  # each id is compared with its few, not with the whole history)
  jq -n -c '
    def pool: reduce .[] as $i ({}; .[$i[-4:]] += [$i]);
    def short($pool): . as $id
      | if ($id | test("-[0-9a-f]{4}$") | not) then $id else
        ($pool[$id[-4:]] // []) as $near
        | (first(range(4; $id | length) | $id[-.:] | select(startswith("-") | not)
          | . as $s | select(all($near[]; . == $id or (endswith($s) | not))))) // $id end;
    [inputs | {id, closed: ((.closed // "") != "")}] as $t
    | ([$t[] | select(.closed | not) | .id] | pool) as $open
    | ($t | map(.id) | pool) as $all
    | [$t[] | (if .closed then $all else $open end) as $pool | {key: .id, value: (.id | short($pool))}] | from_entries' "${metas[@]}"
}

# Where a task's record lives, and the seams every record read and write goes through.
# shellcheck source=store.sh
source "${BASH_SOURCE[0]%/*}/store.sh"
