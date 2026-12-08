# shellcheck shell=bash
# agents.sh - how to start each agent CLI, independent of where it runs.
#
# Agents: claude (Claude Code), codex (Codex CLI), agy (Antigravity CLI), grok (xAI's Grok Build).
# Every function here prints arguments one per line so callers can `mapfile` them without
# word-splitting.

KNOWN_AGENTS='claude|codex|agy|grok'

# agy runs only as a full session: in hc, in herdr, or on a node's hc. Its headless mode (-p) is
# not a worker (the commander's rule: workers run as full sessions), and the generic tmux/cmux
# path reads Claude's and Codex's screens, not agy's.
AGY_RUNNERS='hc|herdr|node'
# grok likewise (lib/agents.sh, grok section): full sessions only, never headless.
GROK_RUNNERS='hc|herdr|node'
agent_runs_on() { # <agent> <runner>: 0 when chartroom runs that agent on that runner
  case "$1" in
    agy) [[ "$2" =~ ^($AGY_RUNNERS)$ ]] ;;
    grok) [[ "$2" =~ ^($GROK_RUNNERS)$ ]] ;;
    *) return 0 ;;
  esac
}

# (agy installs itself in ~/.local/bin, which a GUI launcher's PATH may lack; grok's installer
# puts it in ~/.grok/bin and links it from ~/.local/bin when that is on PATH)
agent_bin() {
  local b; b="$(bin_of "$1")"
  [[ -z "$b" && "$1" == agy && -x "$HOME/.local/bin/agy" ]] && b="$HOME/.local/bin/agy"
  if [[ -z "$b" && "$1" == grok ]]; then
    if [[ -x "$HOME/.local/bin/grok" ]]; then b="$HOME/.local/bin/grok"
    elif [[ -x "$HOME/.grok/bin/grok" ]]; then b="$HOME/.grok/bin/grok"; fi
  fi
  printf '%s' "$b"
}

# ---------------------------------------------------------------- agy (Antigravity CLI)
#
# Verified on agy 1.5.17 with hc 0.1.21 (skills/chartroom/references/backends.md). agy reports its
# state over OSC 7501, which hc reads as Claude's: working, idle, done, and blocked (kind
# permission or question) at a trust dialog, an approval or a question; hc counts its turns and
# refuses to type into a blocked agy (exit 9). So an agy worker needs no hooks for chartroom to see
# it. Its PreToolUse hook gates every tool through chartroom's permission broker. There is
# no prompt receipt hook, and no session id chartroom picks to resume.
AGY_LIMITS="bypass by default; the broker gates all tools and cards hold calls needing an answer; no sandbox; invoke_subagent, define_subagent and schedule denied in bypass; plugin inheritance unverified; steers are taken but not checked against their text; never parked (no resume)"

# agy discovers hooks in every workspace folder, including the task's --add-dir. A catch-all
# also gates MCP, browser, background input and future tools: unrecognized tools need a card.
# Its hook timeout must outlast the broker's wait; the broker answers in agy's own protocol.
agy_permit_hooks() { # <id> <resolved permission>
  local d c; d="$(tdir "$1")/.agents"
  mkdir -p "$d"
  c="CHARTROOM_HOME=$(printf '%q' "$CR_HOME") CHARTROOM_PERMIT_WAIT_SECONDS=$CR_PERMIT_WAIT CHARTROOM_AGY_LAUNCH_PERMISSION=$2 $(printf '%q' "$CR_BIN") hook $1 agy-pre-tool"
  # Pin the wait and permission mode to this launch, even if home/task settings change mid-session.
  # A missing/broken chartroom must deny too, before its shell can return a hook error.
  c+=" || printf '%s\\n' '{\"decision\":\"deny\",\"reason\":\"chartroom permission hook failed; this call is refused\"}'"
  jq -n --arg c "$c" \
    --argjson wait "$((CR_PERMIT_WAIT + 60))" \
    '{"chartroom-permit": {PreToolUse: [{matcher: ".*", hooks: [{type: "command", command: $c, timeout: $wait}]}]}}' >"$d/hooks.json"
}

# The task wins over the home's default, including on a node (node_payload carries this value).
agy_permission() { # <id>
  local p; p="$(meta "$1" permission)"; p="${p:-$CR_AGY_PERMISSION}"
  [[ "$p" =~ ^(bypass|auto|accept-edits|plan)$ ]] || die "agy has no permission mode '$p' (its modes: bypass, auto, accept-edits, plan)"
  printf '%s' "$p"
}

# Signed in? `agy models` lists the account's models, or says "Please sign in" and exits 1 at once
# (it never opens a browser or waits). Asked once per process. Empty: signed in.
# agy keeps its sign-in in a Mac's login keychain, which is closed to an ssh session (a command
# from a client home runs in one): there `agy models` says "Please sign in" though agy is signed
# in (verified on agy 1.5.18). So from an ssh session it is asked inside the hc core (`hc exec`, a
# core started in the login session, where workers run too), as lib/nodeprobe.sh asks logins; with
# no core answering, a Mac says it cannot tell rather than "not signed in".
AGY_LOGIN_WHY="" AGY_LOGIN_ASKED=""
agy_login_why() {
  if [[ -z "$AGY_LOGIN_ASKED" ]]; then
    local b out rc=0 run=()
    AGY_LOGIN_ASKED=1; b="$(agent_bin agy)"
    if [[ -n "${CHARTROOM_GATE:-}${SSH_CONNECTION:-}${SSH_CLIENT:-}" ]]; then
      if hc_probe >/dev/null 2>&1; then run=(env -u HC_TERMINAL_ID "$(hc_bin)" exec --timeout 20 --)
      elif [[ "$(uname -s)" == Darwin ]]; then run=(none); fi
    fi
    if [[ -z "$b" ]]; then AGY_LOGIN_WHY="agy not on PATH"
    elif [[ "${run[0]:-}" == none ]]; then
      AGY_LOGIN_WHY="agy's sign-in cannot be read from an ssh session (macOS keeps the login keychain closed there) and no hc core answers to ask in the login session: open Herdr, or run chartroom doctor on this machine itself"
    else
      if [[ ${#run[@]} -gt 0 ]]; then out="$(cd / && "${run[@]}" "$b" models </dev/null 2>&1)" || rc=$? # (hc bounds it)
      elif command -v perl >/dev/null 2>&1; then out="$(cd / && perl -e 'alarm shift; exec @ARGV or exit 127' 20 "$b" models </dev/null 2>&1)" || rc=$?
      else out="$(cd / && "$b" models </dev/null 2>&1)" || rc=$?; fi
      if [[ $rc -ne 0 ]]; then
        if grep -qi 'sign in' <<<"$out"; then AGY_LOGIN_WHY="agy is not signed in here (run agy once in a terminal and finish its Google sign-in)"
        else AGY_LOGIN_WHY="agy models failed (exit $rc): $(grep -v '^Fetching' <<<"$out" | head -1 | cut -c1-120)"; fi
      fi
    fi
  fi
  [[ -z "$AGY_LOGIN_WHY" ]] || { printf '%s' "$AGY_LOGIN_WHY"; return 1; }
}

# agy's flags, shared by hc, herdr and nodes. Resolve the task folder because agy compares real
# paths (a symlink such as macOS /tmp otherwise reads as outside the workspace).
agy_args() { # <id>
  local m e p
  m="$(task_model "$1" agy)"; e="$(meta "$1" effort)"; p="$(agy_permission "$1")" || return 1
  [[ -n "$m" ]] && printf '%s\n' --model "$m"
  [[ -n "$e" ]] && printf '%s\n' --effort "$e"
  if [[ "$p" == bypass ]]; then printf '%s\n' --dangerously-skip-permissions
  else printf '%s\n' --mode "$p"; fi
  agy_permit_hooks "$1" "$p" || return 1
  printf '%s\n' --add-dir "$(phys_dir "$(tdir "$1")")"
}

# ---------------------------------------------------------------- grok (xAI's Grok Build)
#
# Built against grok 1.0.92 and its own docs (~/.grok/docs/user-guide; references/backends.md).
# grok reports its state over OSC 7501 to Herdr 2, which hc is (verified in hc 0.1.21: a grok
# at its sign-in screen reads `blocked`, kind auth, "Sign in to Grok"; its docs: working, waiting
# on an approval, a question or a sign-in, done, failed). So, as for agy, hc sees its prompts and
# counts its turns, and herdr starts it itself (`--kind grok`, herdr 0.9.5). Like agy, it joins
# the automatic full-session spread wherever it is installed and signed in.
# What chartroom does not give it: no permission cards, grants or holds (its own approvals come up
# as `agent: awaiting-input`), its prompts are not checked against their text (no prompt hook), and
# it is never parked (grok can resume a session by id, but chartroom's park is Claude's only).
GROK_LIMITS="only the pattern-kill guard hook: its own approvals wake the XO as awaiting-input, but no permission cards or grants; steers are taken but not checked against their text; never parked (chartroom does not resume grok sessions); it also runs your own Claude hooks (grok reads ~/.claude/settings.json)"

# The pattern kill guard for grok. grok loads hooks only from user-wide places (~/.grok/hooks/*.json,
# ~/.grok/hooks-paths, config.toml, the Claude and Cursor files) and from the project itself, never
# from an --add-dir folder, and a GROK_CONFIG overlay may not add hooks. So chartroom keeps one file of
# its own in ~/.grok/hooks, rewritten at every grok launch, whose command does nothing unless the
# launcher's CHARTROOM_TASK is set: the commander's own grok sessions are untouched, and nothing
# goes in the worktree. grok sends PreToolUse {toolName: run_terminal_command, toolInput.command}
# and takes {hookSpecificOutput.permissionDecision: deny} (its docs, 10-hooks.md); it runs a user
# hook only in a folder it trusts, which a chartroom worktree is (--trust, grok_args). One side effect
# on a machine that had no user hook for grok before (no ~/.grok/hooks, no hooks in ~/.claude/settings.json):
# grok's docs say that while any user hook exists, its folder trust asks in every new folder, the
# commander's own sessions there included.
grok_guard_file() { printf '%s/hooks/chartroom-guard.json' "${GROK_HOME:-$HOME/.grok}"; }
grok_guard_hooks() {
  local f c
  f="$(grok_guard_file)"; mkdir -p "${f%/*}"
  c="[ -n \"\${CHARTROOM_TASK:-}\" ] || exit 0; exec $(printf '%q' "$CR_BIN") hook - guard"
  jq -n --arg c "$c" '{hooks: {PreToolUse: [{matcher: "run_terminal_command", hooks: [{type: "command", command: $c, timeout: 30}]}]}}' >"$f.tmp.$$" && mv -f "$f.tmp.$$" "$f"
}

# Signed in? `grok models` lists the models, headed "You are not authenticated." when there is no
# sign-in (exit 0 either way; grok 1.0.92). It never opens a browser: a grok session started signed
# out does (its sign-in screen), which is why a launch asks first. grok keeps its sign-in in
# ~/.grok/auth.json, a file (its docs, 02-authentication.md), not the macOS keychain, so unlike agy
# an ssh session reads it as the login session does. Asked once per process. Empty: signed in.
GROK_SIGN_IN="grok login in a terminal on this machine and finish the browser sign-in, or grok login --device-auth over ssh"
GROK_LOGIN_WHY="" GROK_LOGIN_ASKED=""
grok_login_why() {
  if [[ -z "$GROK_LOGIN_ASKED" ]]; then
    local b out rc=0
    GROK_LOGIN_ASKED=1; b="$(agent_bin grok)"
    if [[ -z "$b" ]]; then GROK_LOGIN_WHY="grok not on PATH"
    else
      if command -v perl >/dev/null 2>&1; then out="$(cd / && perl -e 'alarm shift; exec @ARGV or exit 127' 20 "$b" models </dev/null 2>&1)" || rc=$?
      else out="$(cd / && "$b" models </dev/null 2>&1)" || rc=$?; fi
      if grep -qi 'not authenticated' <<<"$out"; then GROK_LOGIN_WHY="grok is not signed in here (run $GROK_SIGN_IN)"
      elif [[ $rc -ne 0 ]]; then GROK_LOGIN_WHY="grok models failed (exit $rc): $(grep -v '^[[:space:]]*$' <<<"$out" | head -1 | cut -c1-120)"; fi
    fi
  fi
  [[ -z "$GROK_LOGIN_WHY" ]] || { printf '%s' "$GROK_LOGIN_WHY"; return 1; }
}

# grok's flags for a task: its model (-m) and effort (--reasoning-effort), its permission mode (meta
# permission, in grok's own words: default, acceptEdits, auto, dontAsk, bypassPermissions, plan;
# empty is grok's own default, auto in its terminal UI), --trust for a worktree chartroom created itself (the
# folder trust its dialog would ask for, which chartroom answers only for its own worktrees: any
# other folder's dialog is the commander's; grok records the trust for the repository's main
# checkout, seen live, so the commander's own grok sessions there skip the dialog too), and no
# update check. No --add-dir for the task folder:
# grok 1.0.92 refuses one ("additionalDirectories is not supported: a session works only in its
# cwd") and the session never starts. Its sandbox is off by default, so the worker reaches its brief,
# report and event helper by their paths, as its permission mode allows. The update check:
# grok checks for one at each launch ([cli] auto_update), and a worker must not stop for it, as
# Codex's would (--no-auto-update is the per-session switch; grok's own sessions still update).
# A launch asks this first, in its own shell: a die inside grok_args (read through `mapfile < <(...)`)
# would not stop it.
grok_mode_check() { # <id>
  local p; p="$(meta "$1" permission)"
  [[ -z "$p" || "$p" =~ ^(default|acceptEdits|auto|dontAsk|bypassPermissions|plan)$ ]] || die "grok has no permission mode '$p' (its modes: default, acceptEdits, auto, dontAsk, bypassPermissions, plan)"
}
grok_args() { # <id>
  local m e p
  printf '%s\n' --no-auto-update
  m="$(task_model "$1" grok)"; e="$(meta "$1" effort)"; p="$(meta "$1" permission)"
  [[ -n "$m" ]] && printf '%s\n' -m "$m"
  [[ -n "$e" ]] && printf '%s\n' --reasoning-effort "$e"
  if [[ -n "$p" ]]; then grok_mode_check "$1"; printf '%s\n' --permission-mode "$p"; fi
  [[ "$(meta "$1" worktree_created)" == 1 ]] && printf '%s\n' --trust
  grok_guard_hooks
}

# Codex sandbox per task: meta "sandbox" wins; else scouts get workspace-write (network on,
# writes limited to the worktree + task record) and ship tasks get CHARTROOM_CODEX_SHIP_SANDBOX
# (default danger-full-access). Why: recent codex refuses every .git write under
# workspace-write, so a sandboxed worker cannot commit. The brief's worktree-only rule is
# the control; set CHARTROOM_CODEX_SHIP_SANDBOX=workspace-write for a stricter posture.
codex_sandbox_args() { # <id>
  local d mode
  d="$(tdir "$1")"
  mode="$(meta "$1" sandbox)"
  if [[ -z "$mode" ]]; then
    if [[ "$(meta "$1" kind)" == scout ]]; then mode="$CR_CODEX_SCOUT_SANDBOX"; else mode="$CR_CODEX_SHIP_SANDBOX"; fi
  fi
  case "$mode" in
    workspace-write) printf '%s\n' -s workspace-write -c sandbox_workspace_write.network_access=true --add-dir "$d" ;;
    danger-full-access|read-only) printf '%s\n' -s "$mode" ;;
    *) die "unknown codex sandbox '$mode' for $1" ;;
  esac
}

# The model a task's worker runs: its own (new --model), else the home's default for its agent
# (CHARTROOM_CODEX_MODEL, CHARTROOM_AGY_MODEL), else nothing (the agent's own default). Claude's
# default stays Claude's.
task_model() { # <id> <agent>
  local m; m="$(meta "$1" model)"
  if [[ -z "$m" ]]; then
    case "$2" in codex) m="$CR_CODEX_MODEL" ;; agy) m="$CR_AGY_MODEL" ;; esac
  fi
  printf '%s' "$m"
}

codex_model_args() { # <id>
  local m e
  m="$(task_model "$1" codex)"; e="$(meta "$1" effort)"
  [[ -n "$m" ]] && printf '%s\n' -m "$m"
  [[ -n "$e" ]] && printf '%s\n' -c "model_reasoning_effort=$e"
  return 0
}

# Codex calls `notify` with a JSON argument when a turn completes; chartroom turns
# that into an `agent: turn-ended` event (no screen scraping).
codex_notify_args() { # <id>
  printf '%s\n' -c "notify=[\"$CR_BIN\",\"hook\",\"$1\",\"codex-notify\"]"
}

# The pattern kill guard for Codex (pattern_kill): a per-run PreToolUse hook on Bash that runs
# `chartroom hook - guard`, the guard alone (no permission broker: that is Claude's). Codex runs a
# per-run hook only once it is trusted, and keeps that trust by the hook's own text ("/<session-
# flags>/config.toml:pre_tool_use:0:0" and its hash in ~/.codex/config.toml), so the text names no
# task: the hook reads it from CHARTROOM_TASK, which the launcher exports. Its first launch on a
# machine (per home) shows "Hooks need review" once; the commander trusts it there, and every later
# worker starts without the dialog. Verified on codex-cli 0.160.0: tool_name Bash,
# tool_input.command, and the deny is honored.
codex_guard_args() {
  local cmd
  cmd="CHARTROOM_HOME=$(printf '%q' "$CR_HOME") $(printf '%q' "$CR_BIN") hook - guard"
  printf '%s\n' -c "hooks.PreToolUse=[{matcher=\"Bash\",hooks=[{type=\"command\",command=$(jq -n --arg c "$cmd" '$c')}]}]"
}

# Claude Code hooks for interactive sessions (tmux, cmux): turn end, approval/idle
# prompts and prompt receipt become events. Written per task, loaded with --settings, and
# rewritten at every launch and resume, so an edit to the file does not outlive the session.
# "prompt" mode (herdr, which tracks turn state itself) adds only UserPromptSubmit, so
# delivery can be checked against the submitted text without doubling herdr's wakes.
# "headless" (claude -p) has its own turn signals and gets only the permission hooks.
# Every mode carries the permission broker (lib/permit.sh): PreToolUse on every tool (the pattern
# kill guard and the policy's guards, grants and holds), PermissionRequest (a prompt becomes a
# card) and PermissionDenied (auto mode's refusals are recorded). Their timeout outlasts the card's
# wait, so chartroom always answers before Claude would give up on the hook: a PreToolUse hook that
# times out does not block the call.

# lib/nodeprobe.sh, run in its own bash so its kv/have/canon and set -u stay there.
sandbox_probe_file() {
  local root="${CR_ROOT:-}"
  if [[ -z "$root" ]]; then root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; fi
  printf '%s' "$root/lib/nodeprobe.sh"
}
# ok, or no<TAB>reason. The reason has no tab.
sandbox_probe_line() {
  local lib line
  lib="$(sandbox_probe_file)"
  [[ -f "$lib" ]] || { printf 'no\t%s' "sandbox probe is missing"; return 0; }
  line="$(NODEPROBE_LIB=1 bash -c 'source "$1"; sandbox_probe' _ "$lib" 2>/dev/null | awk -F '\t' '$1 == "sandbox" { print; exit }' || true)"
  case "$line" in
    sandbox$'\t'ok) printf ok ;;
    sandbox$'\t'no$'\t'*) printf 'no\t%s' "${line#sandbox$'\t'no$'\t'}" ;;
    sandbox$'\t'no) printf 'no\tunavailable' ;;
    *) printf 'no\tsandbox probe returned nothing' ;;
  esac
}
# ok or no, from a probe's text (a device heartbeat). A missing line is not ok.
sandbox_status_of_text() {
  awk -F '\t' '$1 == "sandbox" { if ($2 == "ok") print "ok"; else print "no"; found = 1; exit } END { if (!found) print "no" }'
}
# emit, skip, or refuse<TAB>reason. CHARTROOM_CLAUDE_SANDBOX_CHECKED=1 means a brain already
# resolved the probe for this machine; do not probe again. on emits. auto emits only
# when CHARTROOM_CLAUDE_SANDBOX_PROBE=ok (that probe was ok). Otherwise auto and off
# skip. A widening settings file then notes and skips for auto, and refuses for on.
claude_sandbox_mode() {
  local mode="${CR_CLAUDE_SANDBOX:-auto}" line why
  case "$mode" in
    off) printf skip; return 0 ;;
    on|auto) ;;
    *) die "CHARTROOM_CLAUDE_SANDBOX must be auto, on or off (got $mode)" ;;
  esac
  if [[ "${CHARTROOM_CLAUDE_SANDBOX_CHECKED:-}" == 1 ]]; then
    if [[ "$mode" == on ]]; then printf emit
    elif [[ "$mode" == auto && "${CHARTROOM_CLAUDE_SANDBOX_PROBE:-}" == ok ]]; then printf emit
    else printf skip
    fi
    return 0
  fi
  line="$(sandbox_probe_line)"
  if [[ "$line" == ok ]]; then printf emit; return 0; fi
  why="${line#no}"; why="${why#$'\t'}"; [[ -n "$why" ]] || why="unavailable"
  if [[ "$mode" == on ]]; then printf 'refuse\t%s' "$why"; else printf skip; fi
}
# on or off for a device, from its heartbeat probe. Return 1 when mode is on and the probe is not ok.
claude_sandbox_resolved() { # <device id>
  local mode="${CR_CLAUDE_SANDBOX:-auto}" probe st
  case "$mode" in
    off) printf off; return 0 ;;
    on|auto) ;;
    *) die "CHARTROOM_CLAUDE_SANDBOX must be auto, on or off (got $mode)" ;;
  esac
  probe="$(fleet_device_json "$1" | jq -r '.probe // ""')"
  st="$(printf '%s\n' "$probe" | sandbox_status_of_text)"
  if [[ "$st" == ok ]]; then printf on
  elif [[ "$mode" == on ]]; then return 1
  else printf off
  fi
}

# NUL-separated absolute paths from CHARTROOM_SANDBOX_ALLOW_WRITE (colon or whitespace).
sandbox_extra_writes() {
  local extra="${CR_SANDBOX_ALLOW_WRITE:-${CHARTROOM_SANDBOX_ALLOW_WRITE:-}}" p oldifs
  extra="${extra//:/ }"
  oldifs="$IFS"
  IFS=' '
  # shellcheck disable=SC2086 # colon- or whitespace-separated on purpose
  set -- $extra
  IFS="$oldifs"
  for p in "$@"; do
    [[ -n "$p" ]] || continue
    # Quoted so each pattern stays a literal tilde. Case patterns otherwise expand ~.
    # shellcheck disable=SC2088
    case "$p" in
      '~') p="$HOME" ;;
      '~/'*) p="$HOME/${p#\~/}" ;;
    esac
    [[ "$p" == /* ]] && printf '%s\0' "$p"
  done
}
# Other registered homes, and each one's permits directory. The current home is skipped.
sandbox_other_home_reads() {
  declare -F homes_entries >/dev/null 2>&1 || return 0
  [[ -n "${CR_HOMES_FILE:-}" && -f "$CR_HOMES_FILE" ]] || return 0
  local p cur pp
  cur="$(cd "${CR_HOME:-/}" 2>/dev/null && pwd -P || printf '%s' "${CR_HOME:-}")"
  while IFS=$'\t' read -r _ p; do
    [[ "$p" == /* ]] || continue
    pp="$(cd "$p" 2>/dev/null && pwd -P || printf '%s' "$p")"
    [[ -n "$cur" && ( "$pp" == "$cur" || "$p" == "${CR_HOME:-}" ) ]] && continue
    # A registered home that contains this one (…/chartroom over …/chartroom/personal)
    # would denyRead the current home. A home nested under this one still is denied.
    [[ -n "$cur" && "$cur" == "$pp"/* ]] && continue
    printf '%s\0' "$p" "$p/permits"
  done < <(homes_entries)
}
json_paths() { jq -Rs 'split("\u0000") | map(select(length > 0)) | unique'; }

# First Claude settings file that would widen the sandbox this launch writes, or empty.
# Absent files are ignored. A file that exists and cannot be read, or is not JSON, fails
# closed: Claude merges user, project, and managed settings into the block, and an unread
# file could be the one that adds excluded commands, write paths, or domains.
# Prints the path, or unreadable:<path> / malformed:<path>.
claude_sandbox_widen() { # <id>
  local id="$1" wt cfg f rc
  wt="$(meta "$id" worktree 2>/dev/null || true)"
  cfg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  local -a files=()
  files=("$cfg/settings.json" "$cfg/settings.local.json")
  if [[ -n "$wt" ]]; then
    files+=("$wt/.claude/settings.json" "$wt/.claude/settings.local.json")
  fi
  files+=("/Library/Application Support/ClaudeCode/managed-settings.json" "/etc/claude-code/managed-settings.json")
  for f in "${files[@]}"; do
    [[ -e "$f" ]] || continue
    if [[ ! -r "$f" ]]; then
      printf 'unreadable:%s' "$f"
      return 0
    fi
    # A non-empty list widens. A value that is not an array is treated as widening.
    # permissions.allow widens only for Edit( and WebFetch( entries; any other allow
    # rule is left alone. Empty arrays do not widen.
    if jq -e '
      def listed:
        if . == null then false
        elif type == "array" then length > 0
        else true end;
      def allow_listed:
        if . == null then false
        elif type != "array" then true
        else any(type == "string" and test("^(Edit|WebFetch)\\(")) end;
      ((.sandbox.excludedCommands // null) | listed)
      or ((.sandbox.filesystem.allowWrite // null) | listed)
      or ((.sandbox.network.allowedDomains // null) | listed)
      or ((.permissions.allow // null) | allow_listed)
    ' "$f" >/dev/null 2>&1; then
      printf '%s' "$f"
      return 0
    else
      rc=$?
      if [[ "$rc" -ne 1 ]]; then
        printf 'malformed:%s' "$f"
        return 0
      fi
    fi
  done
}

# Dies in the caller's shell when mode is on and this machine has no OS sandbox.
# A die inside $(...) or < <(...) exits only that substitution, and the launcher
# would start Claude with an empty --settings path. Call this before building argv.
claude_sandbox_gate() { # <id>
  local sm widen
  sm="$(claude_sandbox_mode)" || exit 1
  # claude_settings_file often runs inside $(...). Remember the probe here so that
  # substitution does not probe again, and so a pass then a fail cannot hand it "".
  # Do not print the mode: mapfile would capture it.
  CLAUDE_SANDBOX_MODE="$sm"
  CLAUDE_SANDBOX_MODE_FOR="$1"
  case "$sm" in
    refuse*)
      meta_set_json "$1" sandboxed ""
      die "CHARTROOM_CLAUDE_SANDBOX=on but this machine has no OS sandbox (${sm#refuse$'\t'})"
      ;;
  esac
  # Only when this launch would write the block. auto records the file and continues
  # unsandboxed. on dies here, in the launcher shell, before argv is built.
  if [[ "$sm" == emit ]]; then
    widen="$(claude_sandbox_widen "$1")" || exit 1
    if [[ -n "$widen" ]]; then
      meta_set_json "$1" sandboxed ""
      if [[ "${CR_CLAUDE_SANDBOX:-auto}" == on ]]; then
        die "CHARTROOM_CLAUDE_SANDBOX=on but Claude settings widen the sandbox ($widen)"
      fi
      log_event "$1" note "Claude settings widen the sandbox ($widen); launching without the OS sandbox"
      CLAUDE_SANDBOX_MODE=skip
    fi
  fi
  # A bad domain list dies inside $(claude_sandbox_object), and that substitution does
  # not stop the launcher. Reject it here, in this shell, only when the block would
  # be written. A skip or a widen fallback does not write the block.
  if [[ "${CLAUDE_SANDBOX_MODE}" == emit ]]; then
    if ! sandbox_domain_list_ok; then
      meta_set_json "$1" sandboxed ""
      die "CHARTROOM_SANDBOX_ALLOW_DOMAINS must be comma-separated hostnames, or none"
    fi
  fi
}

# Patterns Claude matches against the text of a Bash call. Not "chartroom *": that would
# also take `chartroom new`, `dispatch`, `set` and `steer` out of the sandbox, and the thin
# rule would then allow them as if they still ran inside it. A pattern with no wildcard is
# the bare command only, so each entry ends in " *". An absolute path does not match a bare
# name. Claude 2.1.339 strips some NAME=value prefixes (TZ, LANG, GOOS) and keeps others.
# The policy treats any leading NAME=value as stripped, so a prefixed excluded command is
# judged unsandboxed. The env command is not stripped. The worker already has CHARTROOM_HOME
# in its environment,
# and briefs name the absolute bin with no prefix. `git push *`, `git fetch *`, `git pull *`,
# `git ls-remote *` and `gh *` leave those calls out so SSH and gh can reach GitHub.
# Claude's excludedCommands still match only a whole call that is exactly those commands.
# The policy does not thin a line that contains one of those heads anywhere (a chain,
# env, git -C, or a redirect): that line takes the unsandboxed verdict.
claude_sandbox_exclusions() {
  local bin="${CR_BIN:-}"
  jq -n --arg bin "$bin" '
    ["chartroom event *", "chartroom artifact add *", "chartroom attachment add *",
     "git push *", "git fetch *", "git pull *", "git ls-remote *", "gh *"]
    + (if $bin != "" then
        ["\($bin) event *", "\($bin) artifact add *", "\($bin) attachment add *"]
      else [] end)'
}

# The domain spec for sandboxed Bash. none omits allowedDomains. Empty keeps the defaults.
# A brain that already chose the spec sets CHARTROOM_SANDBOX_ALLOW_DOMAINS_FROM_BRAIN=1,
# and an empty value then means defaults even when this machine's own config says otherwise.
# Without that flag, an empty environment variable is unset, so the home config still applies.
sandbox_domain_spec() {
  local spec
  if [[ "${CHARTROOM_SANDBOX_ALLOW_DOMAINS_FROM_BRAIN:-}" == 1 ]]; then
    spec="${CHARTROOM_SANDBOX_ALLOW_DOMAINS-}"
  else
    spec="${CR_SANDBOX_ALLOW_DOMAINS:-}"
  fi
  spec="${spec#"${spec%%[![:space:]]*}"}"
  spec="${spec%"${spec##*[![:space:]]}"}"
  printf '%s' "$spec"
}
# 0 when the domain spec is empty, none, or comma-separated hostnames. The same
# check claude_sandbox_object applies, so a bad list dies in the launcher shell.
sandbox_domain_list_ok() {
  local spec
  spec="$(sandbox_domain_spec)"
  jq -en --arg spec "$spec" '
    def host: test("^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$");
    if $spec == "none" or $spec == "" then true
    else ($spec | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)))
      | all(host and (length <= 253))
    end' >/dev/null
}

# Claude Code's sandbox settings. The block wraps only the Bash tool: auth, the keychain,
# transcripts and PreToolUse stay outside it.
# failIfUnavailable is true whenever this block is written, including when the mode is auto,
# so a worker recorded as sandboxed cannot fall back to an unsandboxed Bash. Mode on also
# refuses the launch when the probe is not ok.
# network.allowedDomains is the default package-download and read hosts, plus
# CHARTROOM_SANDBOX_ALLOW_DOMAINS. github.com, crates.io and rubygems.org are not
# defaults. none omits the key. A host that is not listed asks
# (a permission card when the broker is in front). This block does not set a strict deny.
claude_sandbox_object() { # <id> -> JSON object
  local id="$1" wt td common="" dir="" allow denyw denyr excl branch refsafe=0
  wt="$(meta "$id" worktree 2>/dev/null || true)"
  td="$(tdir "$id")"
  # Own dir is empty on a primary checkout (dir == common). Same resolution as sandbox_git_dirs.
  # permit.sh is not sourced yet when the settings file is written.
  if [[ -n "$wt" && -d "$wt" ]]; then
    if { IFS= read -r common; IFS= read -r dir; } < <(git -C "$wt" rev-parse --path-format=absolute --git-common-dir --git-dir 2>/dev/null \
        || git -C "$wt" rev-parse --git-common-dir --git-dir 2>/dev/null); then
      if [[ -n "$common" && "$common" != /* ]]; then
        common="$(cd "$wt" && cd "$common" 2>/dev/null && pwd -P || true)"
      fi
      if [[ -n "$dir" && "$dir" != /* ]]; then
        dir="$(cd "$wt" && cd "$dir" 2>/dev/null && pwd -P || true)"
      fi
      [[ -n "$common" && "$dir" != "$common" ]] || dir=""
    else
      common=""
      dir=""
    fi
  fi
  # The task branch is one relative ref. main and master are never an allow, even if a
  # joined checkout is on them. A name with a slash still allows only that ref and its
  # lock, not the prefix directory: the parent already exists once the worktree does,
  # and a literal allow of the lock file is enough to create it. Allowing the prefix
  # directory would make every sibling ref writable. packed-refs stays off this list. git
  # may warn that it cannot create packed-refs.lock; the commit still lands.
  branch="$(meta "$id" branch 2>/dev/null || true)"
  case "$branch" in
    ""|*..*|*/|*//*|/*|main|master|*[!A-Za-z0-9._/-]*) ;;
    *) refsafe=1 ;;
  esac
  # Skip a tool cache when that tool is not installed. .cache has no one tool.
  # Darwin's Library/Caches is the same kind of cache and is always created.
  local -a caches=()
  command -v npm >/dev/null 2>&1 && caches+=("$HOME/.npm")
  caches+=("$HOME/.cache")
  if command -v cargo >/dev/null 2>&1; then caches+=("$HOME/.cargo/registry" "$HOME/.cargo/git"); fi
  command -v go >/dev/null 2>&1 && caches+=("$HOME/go/pkg/mod")
  if [[ "$(uname -s)" == Darwin ]]; then caches+=("$HOME/Library/Caches"); fi
  if [[ ${#caches[@]} -gt 0 ]]; then mkdir -p "${caches[@]}" 2>/dev/null || true; fi
  allow="$(
    {
      if [[ "$wt" == /* ]]; then printf '%s\0' "$wt"; fi
      # Objects and this worktree's git dir, plus that one branch ref and its reflog.
      # Not the common dir: refs/heads/main, packed-refs, and other worktrees stay out.
      if [[ "$common" == /* ]]; then
        printf '%s\0' "$common/objects"
        if [[ "$dir" == /* ]]; then printf '%s\0' "$dir"; fi
        if [[ "$refsafe" -eq 1 ]]; then
          printf '%s\0' \
            "$common/refs/heads/$branch" \
            "$common/refs/heads/$branch.lock" \
            "$common/logs/refs/heads/$branch" \
            "$common/logs/refs/heads/$branch.lock"
        fi
      fi
      if [[ "$td" == /* ]]; then printf '%s\0' "$td"; fi
      printf '%s\0' /tmp /private/tmp /var/folders /private/var/folders
      if [[ "${TMPDIR:-}" == /* ]]; then printf '%s\0' "${TMPDIR%/}"; fi
      printf '%s\0' "$HOME/.npm" "$HOME/.cache" "$HOME/Library/Caches" "$HOME/go/pkg/mod" \
        "$HOME/.cargo/registry" "$HOME/.cargo/git"
      sandbox_extra_writes
    } | json_paths
  )"
  denyw="$(
    {
      if [[ "$td" == /* ]]; then printf '%s\0' "$td/meta.json" "$td/claude-settings.json" "$td/launch.sh" "$td/second-mate-state.json" "$td/second-mate.md" "$td/.sm-lock"; fi
      if [[ "${CR_HOME:-}" == /* ]]; then printf '%s\0' "$CR_HOME/permits"; fi
      if [[ "${CR_DB:-}" == /* ]]; then printf '%s\0' "$CR_DB"; fi
      # The worktree gitfile only. Denying a primary checkout's .git directory would block commits.
      if [[ -n "$wt" && -f "$wt/.git" ]]; then printf '%s\0' "$wt/.git"; fi
      if [[ "$dir" == /* ]]; then printf '%s\0' "$dir/commondir" "$dir/gitdir" "$dir/config.worktree"; fi
      if [[ "$common" == /* ]]; then printf '%s\0' "$common/hooks" "$common/config" "$common/commondir" "$common/config.worktree"; fi
      if [[ "$wt" == /* ]]; then printf '%s\0' "$wt/.claude" "$wt/.mcp.json"; fi
      printf '%s\0' "$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.profile" "$HOME/.gitconfig"
    } | json_paths
  )"
  denyr="$(
    {
      printf '%s\0' "$HOME/.ssh" "$HOME/.aws" "$HOME/.kube" "$HOME/.config/gcloud" \
        "$HOME/.config/gh" "$HOME/.netrc" "$HOME/.npmrc" "$HOME/.pypirc" "$HOME/.docker/config.json" \
        "$HOME/.git-credentials" "$HOME/.config/git/credentials" "$HOME/.gnupg" \
        "$HOME/.vault-token" "$HOME/.claude/.credentials.json" "$HOME/.config/op" \
        "$HOME/.cargo/credentials" "$HOME/.cargo/credentials.toml" "$HOME/.gem/credentials" \
        "$HOME/.yarnrc.yml"
      if [[ "${CR_HOME:-}" == /* ]]; then printf '%s\0' "$CR_HOME/permits"; fi
      sandbox_other_home_reads
    } | json_paths
  )"
  excl="$(claude_sandbox_exclusions)"
  local spec obj
  spec="$(sandbox_domain_spec)"
  # A bad hostname must fail the launch. jq's error() is that failure.
  obj="$(jq -n --argjson allowWrite "$allow" --argjson denyWrite "$denyw" --argjson denyRead "$denyr" \
    --argjson excluded "$excl" --arg spec "$spec" '
    def host: test("^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*$");
    def defaults:
      ["registry.npmjs.org", "registry.yarnpkg.com", "pypi.org", "files.pythonhosted.org",
       "proxy.golang.org", "sum.golang.org", "static.crates.io", "index.crates.io",
       "objects.githubusercontent.com", "raw.githubusercontent.com"];
    (if $spec == "none" then "none" elif $spec == "" then "defaults" else "extra" end) as $mode
    | (if $mode == "extra" then
        ($spec | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)))
      else [] end) as $more
    | if ($more | any((host | not) or (length > 253))) then error("bad domain") else
        (defaults + $more | reduce .[] as $d ([]; if index($d) then . else . + [$d] end)) as $domains
        | {enabled: true, autoAllowBashIfSandboxed: true, allowUnsandboxedCommands: false, failIfUnavailable: true,
           excludedCommands: $excluded,
           filesystem: {allowWrite: $allowWrite, denyWrite: $denyWrite, denyRead: $denyRead},
           network: ({allowLocalBinding: true} + (if $mode == "none" then {} else {allowedDomains: $domains} end))}
      end')" || die "CHARTROOM_SANDBOX_ALLOW_DOMAINS must be comma-separated hostnames, or none"
  printf '%s\n' "$obj"
}

claude_settings_file() { # <id> [all|prompt|headless] -> path
  local id="$1" mode="${2:-all}" f h sm sb widen
  f="$(tdir "$id")/claude-settings.json"
  h="CHARTROOM_HOME=$(printf '%q' "$CR_HOME") $(printf '%q' "$CR_BIN") hook $id"
  # Reuse the gate's probe for this task. A direct call, or another task, still probes.
  # A refused mode still dies here: the gate is what keeps that die in the launcher shell.
  if [[ "${CLAUDE_SANDBOX_MODE_FOR:-}" == "$id" && -n "${CLAUDE_SANDBOX_MODE+x}" ]]; then
    sm="$CLAUDE_SANDBOX_MODE"
  else
    sm="$(claude_sandbox_mode)"
  fi
  case "$sm" in
    refuse*)
      meta_set_json "$id" sandboxed ""
      die "CHARTROOM_CLAUDE_SANDBOX=on but this machine has no OS sandbox (${sm#refuse$'\t'})"
      ;;
  esac
  # The gate already turned emit into skip when it logged the note. A direct call
  # still has to refuse here, or a settings write could record sandboxed=1.
  if [[ "$sm" == emit ]]; then
    widen="$(claude_sandbox_widen "$id")" || exit 1
    if [[ -n "$widen" ]]; then
      meta_set_json "$id" sandboxed ""
      if [[ "${CR_CLAUDE_SANDBOX:-auto}" == on ]]; then
        die "CHARTROOM_CLAUDE_SANDBOX=on but Claude settings widen the sandbox ($widen)"
      fi
      log_event "$id" note "Claude settings widen the sandbox ($widen); launching without the OS sandbox"
      sm=skip
    fi
  fi
  if [[ "$sm" == emit ]]; then sb="$(claude_sandbox_object "$id")" || exit 1; else sb='{}'; fi
  # Commit and PR attribution off, on every machine (the commander's rule r-cb1b): no Co-Authored-By trailer
  # and no "Generated with" line, whatever the machine's own Claude settings say.
  # A device's guest worker (lib/guest.sh) gets its task folder here rather than by --add-dir:
  # the flag makes Claude ask to add a folder it has not seen, and a guest home is new to it, while
  # a settings file's additional directory is taken as it is (see claude_common_args).
  # The sandbox object is a sibling of hooks, and only when this launch is actually sandboxed.
  # meta sandboxed is set after the file is written, and cleared when the block is not emitted,
  # so a recorded sandboxed=1 always matches a settings file that contains the block.
  jq -n --arg stop "$h stop" --arg notif "$h notification" --arg sub "$h prompt-submit" --arg pre "$h pre-tool" \
    --arg guest "${CHARTROOM_GUEST:-}" --arg tdir "$(tdir "$id")" \
    --arg perm "$h permission" --arg denied "$h denied" --arg mode "$mode" --argjson wait "$((CR_PERMIT_WAIT + 60))" \
    --argjson sandbox "$sb" \
    '{includeCoAuthoredBy: false, attribution: {commit: "", pr: ""}} + (if $guest == "1" then {permissions: {additionalDirectories: [$tdir]}} else {} end) + {hooks:(
    (if $mode == "all" then {Stop:[{hooks:[{type:"command",command:$stop}]}],
      Notification:[{hooks:[{type:"command",command:$notif}]}]} else {} end)
    + (if $mode != "headless" then {UserPromptSubmit:[{hooks:[{type:"command",command:$sub}]}]} else {} end)
    + {PreToolUse:[{hooks:[{type:"command",command:$pre,timeout:$wait}]}],
       PermissionRequest:[{hooks:[{type:"command",command:$perm,timeout:$wait}]}],
       PermissionDenied:[{hooks:[{type:"command",command:$denied,timeout:30}]}]}) } + (if $sandbox == {} then {} else {sandbox: $sandbox} end)' >"$f"
  if [[ "$sm" == emit ]]; then meta_set "$id" sandboxed 1; else meta_set_json "$id" sandboxed ""; fi
  printf '%s' "$f"
}

# A worker that stops processes by name or pattern stops the commander's and other workers'
# too (their dev servers match the same pattern), so the Bash tool refuses it: pkill, killall,
# or a kill fed by pgrep, pidof or ps | grep ($(...), backticks, xargs). kill <pid> is fine.
PATTERN_KILL_ADVICE="chartroom blocked this: pkill, killall and a kill fed by pgrep or ps | grep stop every process that matches, the commander's and other workers' too. Stop only processes you started, by their PID, or your own port's listener (lsof -ti tcp:<port> -sTCP:LISTEN)."

# 0 when <command line> runs a pattern kill. It reads the line as commands split at ; & | ( ) { }
# backticks and newlines (a quoted script after `-c` or `eval` too), each named by its first word
# past VAR=value, or by any later word after sudo, env, xargs, do, then and the like. A quoted
# mention (grep pkill, a commit message) is not a command. Not a shell parser: a script file is
# not read, and a quoted mention after a ; or a newline (a heredoc's line) can read as a command.
pattern_kill() { # <command line>
  local seg runs=" " w i
  local -a words
  while IFS= read -r seg; do
    read -ra words <<<"$seg"
    i=0
    while [[ $i -lt ${#words[@]} && "${words[i]}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; do i=$((i + 1)); done
    [[ $i -lt ${#words[@]} ]] || continue
    if [[ "${words[i]##*/}" =~ ^(sudo|doas|exec|command|builtin|env|nohup|nice|time|timeout|setsid|watch|xargs|do|then|else|!)$ ]]; then
      for w in "${words[@]:i+1}"; do runs+="${w##*/} "; done
    else
      runs+="${words[i]##*/} "
    fi
  done < <(sed -E "s/(^|[[:space:]])(-[[:alpha:]]*c|eval)[[:space:]]+[\"']/\\1;/g" <<<"$1" | tr ';&|(){}`' '\n\n\n\n\n\n\n\n')
  [[ "$runs" == *" pkill "* || "$runs" == *" killall "* ]] && return 0
  [[ "$runs" == *" kill "* ]] || return 1
  [[ "$runs" == *" pgrep "* || "$runs" == *" pidof "* || ( "$runs" == *" ps "* && "$runs" == *" grep "* ) ]]
}

claude_common_args() { # <id> <permission-mode or "">
  local m perm="$2"
  m="$(meta "$1" model)"
  [[ -n "$m" ]] && printf '%s\n' --model "$m"
  [[ -n "$perm" ]] && printf '%s\n' --permission-mode "$perm"
  # (a device's guest worker has it in its settings file instead: claude_settings_file)
  [[ "${CHARTROOM_GUEST:-}" == 1 && "$(backend_runner "$1")" =~ ^($SESSION_RUNNERS)$ ]] || printf '%s\n' --add-dir "$(tdir "$1")"
}

# Full argv (one per line) for an interactive agent session. <hooks:1|0|prompt>
# <session> (claude): "session" starts the session under meta session_id (--session-id),
# "resume" resumes it (--resume), so a parked worker can be brought back (lib/park.sh).
interactive_argv() { # <id> <agent> <hooks> [session|resume]
  local id="$1" agent="$2" hooks="$3" ses="${4:-}" b
  b="$(agent_bin "$agent")"; [[ -n "$b" ]] || die "$agent not on PATH"
  printf '%s\n' "$b"
  case "$agent" in
    claude)
      local perm sid settings_file; perm="$(meta "$id" permission)"
      if [[ -n "$ses" ]]; then
        sid="$(meta "$id" session_id)"; [[ -n "$sid" ]] || die "no session id recorded for $id"
        if [[ "$ses" == resume ]]; then printf '%s\n' --resume "$sid"; else printf '%s\n' --session-id "$sid"; fi
      fi
      claude_common_args "$id" "${perm:-$CR_CLAUDE_PERMISSION}"
      # A die inside $(...) does not stop this function. Capture the path and refuse
      # an empty one, so --settings is never printed with nothing after it.
      if [[ "$hooks" == 1 || "$hooks" == prompt ]]; then
        if [[ "$hooks" == prompt ]]; then settings_file="$(claude_settings_file "$id" prompt)" || return 1
        else settings_file="$(claude_settings_file "$id")" || return 1
        fi
        [[ -n "$settings_file" ]] || return 1
        printf '%s\n' --settings "$settings_file"
      fi
      ;;
    codex)
      # Interactive codex otherwise self-updates on launch and exits, losing the brief.
      printf '%s\n' -c check_for_update_on_startup=false
      codex_sandbox_args "$id"; codex_model_args "$id"; codex_guard_args
      [[ "$hooks" == 1 ]] && codex_notify_args "$id"
      ;;
    agy) agy_args "$id" || return 1 ;; # (hc and herdr read its turn state themselves)
    grok) grok_args "$id" ;; # (likewise: hc and herdr read its state; its one hook is the guard)
    *) die "unknown agent '$agent'" ;;
  esac
  return 0
}

# ---------------------------------------------------------------- first-launch trust dialog
#
# Both CLIs gate a never-seen folder behind a "trust this folder" dialog. chartroom
# answers it ONLY for a worktree it created itself for this task (meta worktree_created=1),
# and only by reading the dialog first: Claude puts the cursor on "No, exit" (answer: Down,
# Enter); Codex puts it on "1. Trust and continue" (answer: Enter). Anything else is left
# for a human and raised as an `agent: awaiting-input` event. chartroom never edits
# ~/.claude.json or ~/.codex/config.toml to pre-trust a path.
#
# Codex then asks about hooks: "Hooks need review" for any project or per-run hook it has not
# seen, in each new worktree (its trust is by path, and hooks run outside the sandbox), and once
# per machine for chartroom's own guard (codex_guard_args) until the commander trusts it. chartroom
# never trusts one. By default the dialog goes to the XO as `agent: awaiting-input`; with
# CHARTROOM_CODEX_HOOKS_DIALOG=skip it takes Esc in a worktree chartroom created, which starts
# the agent without those hooks.

trust_dialog_up() { grep -qiE 'trust this folder|do you trust' <<<"$1"; }

# Claude's dialog to add a directory it has not worked in (an --add-dir: chartroom gives a worker
# its task's folder that way): the folder it names, or nothing.
adddir_dialog_path() { # <screen> (the last such dialog in it)
  awk '/Adding a new directory:/ { if ((getline line) > 0) { sub(/^[ \t]+/, "", line); sub(/[ \t]+$/, "", line); p = line } } END { if (p != "") print p }' <<<"$1"
}
# The same, for a dialog whose header has scrolled off a short terminal (its options still show):
# read from the runner's recent history when it has one (<runner>_history: hc, tmux).
adddir_dialog_path_of() { # <runner> <id> <screen>
  local p; p="$(adddir_dialog_path "$3")"
  if [[ -z "$p" ]] && grep -qE '(❯|›) *Yes, add it|^ *Yes, add it' <<<"$3" && declare -F "$1_history" >/dev/null; then
    p="$(adddir_dialog_path "$("$1_history" "$2" 2>/dev/null || true)")"
  fi
  printf '%s' "$p"
}
adddir_dialog_up() { grep -qE '(❯|›)? *Yes, add it' <<<"$1"; } # <screen>
# A folder of a task that chartroom made itself: its record's folder, or the worktree it created.
own_task_folder() { # <id> <path>
  local d; d="$(tdir "$1")"
  [[ "$2" == "$d" || "$2" == "$(cd "$d" 2>/dev/null && pwd -P)" ]] && return 0
  [[ "$(meta "$1" worktree_created)" == 1 && -n "$(meta "$1" worktree)" && "$2" == "$(meta "$1" worktree)" ]]
}

# Prints the keys to send (space-separated, runner-neutral names: down enter), or nothing.
trust_answer_keys() { # <agent> <screen>
  local agent="$1" screen="$2"
  case "$agent" in
    claude)
      if grep -qE '❯ *No, exit' <<<"$screen"; then echo "down enter"
      elif grep -qE '❯ *Yes, I trust' <<<"$screen"; then echo "enter"; fi ;;
    codex)
      grep -qE '› *1\. *Trust and continue' <<<"$screen" && echo "enter" ;;
    # agy (1.5.17): "Do you trust the contents of this project?", the cursor an ASCII ">" on
    # "Yes, I trust this folder" (the first of two), "↑/↓ Navigate · enter Confirm" below.
    agy)
      if grep -qE '^ *> *Yes, I trust this folder' <<<"$screen"; then echo "enter"
      elif grep -qE '^ *> *No, exit' <<<"$screen"; then echo "up enter"; fi ;;
  esac
  return 0
}

# Shared by every session runner. <id> <agent> <screen-fn> <keys-fn>
# screen-fn <id> prints the visible screen; keys-fn <id> <key>... sends named keys.
# 1: a dialog is up that chartroom will not answer, raised as `agent: awaiting-input`.
handle_trust() {
  local id="$1" agent="$2" screen_fn="$3" keys_fn="$4" i scr keys what
  for i in 1 2 3 4 5 6 7 8; do
    scr="$("$screen_fn" "$id" 2>/dev/null || true)"
    # Adding a folder: answered only for the task's own folders, which chartroom made (a device's
    # guest home is new to its Claude, so its task folder is asked about there)
    local add=""
    if adddir_dialog_up "$scr"; then
      add="$(adddir_dialog_path_of "${screen_fn%_screen}" "$id" "$scr")"
      [[ -n "$add" ]] || { log_event "$id" agent "awaiting-input: a dialog to add a folder chartroom could not read; a human must answer it"; return 1; }
    fi
    if [[ -n "$add" ]]; then
      if ! own_task_folder "$id" "$add"; then
        log_event "$id" agent "awaiting-input: a dialog to add $add, a folder chartroom did not make; a human must answer it"
        return 1
      fi
      if grep -qE '❯ *No, exit' <<<"$scr"; then keys="down enter"
      elif grep -qE '❯ *Yes, add it' <<<"$scr"; then keys=enter
      else log_event "$id" agent "awaiting-input: unrecognised dialog to add $add; left for a human"; return 1; fi
      # shellcheck disable=SC2086
      "$keys_fn" "$id" $keys
      log_event "$id" note "added its own folder $add when $agent asked (chartroom made it)"
      sleep 3
      return 0
    fi
    if trust_dialog_up "$scr"; then
      if [[ "$(meta "$id" worktree_created)" != 1 ]]; then
        log_event "$id" agent "awaiting-input: trust dialog for a folder chartroom did not create; a human must answer it"
        return 1
      fi
      keys="$(trust_answer_keys "$agent" "$scr")"
      if [[ -z "$keys" ]]; then
        log_event "$id" agent "awaiting-input: unrecognised trust dialog; left for a human"
        return 1
      fi
      # shellcheck disable=SC2086
      "$keys_fn" "$id" $keys
      log_event "$id" note "accepted workspace trust for its own worktree"
      sleep 3
      return 0
    fi
    # (Before the prompt-box check below: a dialog's own "› 1. ..." line looks like the prompt box.)
    what="$(screen_prompt "$id" "$agent" "$scr")"
    if [[ -n "$what" ]]; then
      if [[ "$what" == *'"Hooks need review"'* && "$CR_CODEX_HOOKS_DIALOG" == skip && "$(meta "$id" worktree_created)" == 1 ]]; then
        "$keys_fn" "$id" esc
        log_event "$id" note "continued past Codex's \"Hooks need review\" dialog without those hooks (CHARTROOM_CODEX_HOOKS_DIALOG=skip): they do not run for this worker"
        sleep 1
        continue
      fi
      prompt_sync "$id" "$what"
      return 1
    fi
    # The agent's main UI is up (prompt box) - no dialog this time.
    grep -qE '(^|[[:space:]])(❯|›|>)[[:space:]]' <<<"$scr" && [[ $i -ge 3 ]] && return 0
    sleep 1
  done
  return 0
}

# The dialogs of a start, one after another: Codex shows folder trust, then its hooks dialog once
# that is answered. 1: one is up that chartroom will not answer (raised by handle_trust).
startup_dialogs() { # <id> <agent> <screen-fn> <keys-fn>
  local i
  for i in 1 2 3; do
    handle_trust "$@" || return 1
    [[ -n "$(screen_prompt "$1" "$2" "$("$3" "$1" 2>/dev/null || true)")" ]] || return 0
  done
  return 1
}
