# Backends

Automatic dispatch balances the home's live tasks among signed-in Codex, agy, grok and Claude
agents available on the selected machine. Ties rank agents with usage headroom (including `unknown`
readings) ahead of agents near their limit, then rotate by least recently picked automatically in
this home, with codex, agy, grok, claude only as the final tie-break. It uses hc or herdr only.
`--backend` wins; `--needs mcp|browser` or a brief line `Needs: mcp|browser|claude` selects
Claude for its tools and keeps the task on this machine. Agent selection waits until dispatch, after the brief has been filled.
`CHARTROOM_CODEX_MODEL` is unset by default; configure a model per home. A task's `--model` wins.
`CHARTROOM_REVIEW_NON_CLAUDE=opus` (default; `off` disables) gates new non-Claude ship completion
on a linked hc:claude Opus 5.5 cold review of the brief and diff, launched by the watch.
Scouts and pre-gate tasks are exempt; unchanged diffs reuse their review. See README's Backends
section for review verdicts, queued reviews and the spread counters.

A backend is `<runner>:<agent>`: **where** the worker runs × **which** agent runs. Runners are
`hc`, `herdr`, `cmux`, `tmux` (session runners: a terminal you can watch), `headless` (no terminal),
`command` (any CLI) and `subagent` (the host harness), plus `joined`, which is never
dispatched: a running session joins itself (see the last section). Agents are `claude`, `codex`,
`agy` (Antigravity CLI; full sessions only: `hc:agy`, `herdr:agy`, `node:agy`) and `grok` (xAI's Grok
Build; full sessions only: `hc:grok`, `herdr:grok`, `node:grok`). Old names still work: `codex` = `headless:codex`, `herdr-claude` = `herdr:claude`,
`herdr-codex` = `herdr:codex`.

`chartroom doctor` shows every backend, whether it can run here, why not, and how it steers.
Last verified against: claude 2.1.289 (joined: 2.1.293; hc: 2.1.314), codex-cli 0.158.0, herdr 0.9.1,
hc (herdr-core) 0.1.14 with herdr-app 0.1.9 (hc:codex: hc 0.1.16), tmux 3.x (October 2026); agy 1.5.17 and 1.5.18
in hc 0.1.21 (November 2026; herdr:agy built to the same rules, not run against a signed-in agy);
grok 1.0.92 with hc 0.1.21 (November 2026: launch and turn reporting verified live on an auto-picked
`hc:grok` scout; guard hook and limit-stop layout unverified live, see the grok section).
cmux is implemented against its documented CLI but **unverified on a real cmux install**.

## Selection and fallback

- `chartroom new` without `--backend` (or `--backend auto`) picks at dispatch time,
  after placement, by the home's live-task count. Candidates must be signed in, not out of usage,
  and usable on that machine. Ties break by: (1) agents not near their usage limit ahead of `near`
  agents (`unknown` counts as having room), (2) rotation so the agent least recently picked
  automatically in this home wins, and (3) codex, agy, grok, claude as the final deterministic
  tie-break. Only hc and herdr are selected.
  `CHARTROOM_BACKEND_ORDER` remains a diagnostic order for explicit-backend alternatives;
  it cannot turn automatic selection into a headless fallback.
- An explicit `--backend` never downgrades. If it is unavailable, dispatch exits non-zero with
  the reason and the next viable backend.
- `CI=true` disables session runners. hc needs a running herdr-core (a live socket, checked
  without starting one); herdr needs its server reachable; cmux needs macOS and a
  running app that accepts our socket connection; tmux needs tmux ≥ 3.0; `subagent` needs
  `CHARTROOM_HARNESS=claude`; `command` needs a template.

## Subscription usage, exhaustion, and moving work (lib/usage.sh)

chartroom tracks real subscription/plan usage per agent (and per machine when remote nodes
report different plans, accounts, or numbers) under `$CHARTROOM_HOME/usage/<machine>--<agent>.json`.
The `account` field stores only a non-identifying label: an optional
`CHARTROOM_USAGE_ACCOUNT_<AGENT>` alias (e.g. `work`, `personal`), or `<provider> #<6-hex>`
derived in memory via SHA-256. Claude hashes its orgId, so one organization matches across seats
and machines. Codex hashes the rate-limit payload's accountId, the ChatGPT workspace
(personal or team). Tokens, cookies, emails, and raw account/org UUIDs are never stored or logged.

| Agent | Real usage source | When unavailable (`unknown`) |
|---|---|---|
| `claude` | 1) Claude OAuth usage API (`https://api.anthropic.com/api/oauth/usage`) using Claude Code's active OAuth token (macOS Keychain `"Claude Code-credentials"` first on macOS, else `~/.claude/.credentials.json`, verified against `claude auth status` `orgId` in memory so a stale file from another account is never queried), passed via stdin to `curl -K -`; account-wide windows (`five_hour`, `seven_day`) govern exhaustion, while model-scoped buckets (`seven_day_opus`, `seven_day_sonnet`) display as informational `scoped: true` windows without marking Claude out. 2) Claude Code `statusLine` JSON piped to `chartroom usage record claude` | API key / Bedrock / Vertex billing, signed out, missing or mismatched OAuth token, or HTTP error |
| `codex` | 1) Live `codex app-server` JSON-RPC `account/rateLimits/read` (matches Codex `/status` in real time, reading only the primary `codex` bucket and ignoring model-scoped buckets). 2) Fallback: latest `event_msg` (`payload.type == "token_count"`) with `limit_id == "codex"` under `~/.codex/sessions/` | Not signed in, `app-server` unavailable, and no Codex session files with `rate_limits` |
| `agy` | `agy --output-format json -p=/usage` (via `hc exec` in ssh on macOS); tracks the active model group's `5h` and `weekly` (`7d`) buckets (`remaining_fraction` and `reset_time`) | Not signed in, `GEMINI_API_KEY` mode, or ssh without a running hc core |
| `grok` | `grok usage --json` (shell-route error and team-managed limits reported verbatim; daemon-route JSON parsing unverified until captured live) | Shell route (`grok usage` tells users to run `/usage` inside grok), team-managed limits, unverified daemon JSON, or not signed in |

- **Never guessed; automatic refresh.** Unknown agents are reported as `unknown` with the exact
  reason and are never treated as exhausted. `watch` refreshes local and synced node usage
  automatically every `CHARTROOM_USAGE_REFRESH_MINUTES` (5; `0` disables; one refresh at a time), and enrolled nodes
  refresh their own readings into `$XDG_STATE_HOME/chartroom/usage/` for every heartbeat, which
  carries them as `usage` lines (`lib/nodeprobe.sh`: model-only windows marked `:s`, the agent's
  own limit flag, the last worker stop's reset and time, a failed read's error and when it was
  recorded when the last good reading was kept, and a trailing flag field. A flag this chartroom
  does not know is ignored. `undated` and a stop written where no reading exists yet are the
  flags it keeps. A failed read with no recorded time is not counted as after the stop); the brain reads those lines with
  the same evaluator as its own readings, in `nodes` at once and in its kept records at each
  refresh. A sample time the line does not carry stays missing. Readings
  older than `CHARTROOM_USAGE_STALE_MINUTES` (30) are flagged stale with their age. Once a
  window's `resets_at` passes, it stops locking out the agent automatically (marked reset until a
  fresh reading arrives; never estimated).
- **Skipping exhausted agents.** An agent is out when any active account-wide window is at or
  above `CHARTROOM_USAGE_LIMIT_PCT` (default 95; warn at `CHARTROOM_USAGE_WARN_PCT`, 80), when
  the agent itself reports no more use allowed (Codex `ordinaryUsageAllowed: false`,
  `rateLimitReachedType` or `spendControlReached`: `limit_reached`, while the reading is fresh), or after
  a worker hits a usage-limit stop (`hit_limit`), until `resets_at` (or fallback cooldown
  `CHARTROOM_USAGE_COOLDOWN_MINUTES`, 60), or until a fresh reading clears the stop (next point).
  `spread_local_backends`, `spread_node_agents`,
  re-dispatch of already-dispatched automatic tasks (placed on a node too), `place_remote_lacks`, and `$CR_BACKEND_ORDER`
  fallback all skip out agents; an explicit `--backend` for an exhausted agent prints a warning
  with its reset time. `chartroom doctor` and `chartroom nodes` report exhausted agents with their
  reset times. Agents whose usage state is `near` stay eligible but rank last at equal live count
  after agents with room (including `unknown`) during automatic selection, and still rotate if
  every candidate is near its limit.
- **Detecting worker limit stops.** `watch_look` (and `guest_usage_look_all` / `node usage-look`
  on enrolled nodes) checks for usage-limit stops only on idle/stopped session workers (never
  while mid-turn) or headless error output. For Claude workers with a readable session transcript,
  it trusts the structured transcript (`isApiErrorMessage` with `apiError: "usage_limit_reached"`,
  or `error: "rate_limit"` with a real limit banner) and never falls back to screen scraping when
  the transcript confirms a normal turn. Otherwise it matches whole-line anchored limit banners in
  the bottom 4 non-footer lines (normalizing curly apostrophes, requiring Codex's `■`/error prefix
  on interactive screens, joining up to 2 wrapped lines to keep split reset times, and rejecting
  prose/tool blocks `●`/`⎿`/`•`/`✦` along with their indented continuations). agy's screen
  patterns use real strings from the `agy` binary (`Usage limit reached`, `individual quota
  reached`, `RESOURCE_EXHAUSTED` / `exhausted your capacity`), and grok's use real strings from the
  `grok` 1.0.92 binary (`You hit your free usage limit.`, `You hit your weekly limit.`,
  `You've hit the credit/rate limit for your plan.`, `You've hit your spending cap.`,
  `You’ve hit your team’s API rate limit.`, `You’ve reached your free Grok Build usage limit`),
  though neither agent's live interactive limit-stop screen layout has been observed live yet. On a match, chartroom marks only that
  machine's agent out until its reset time (a clock-only one such as "3am" or "3:05 PM", and a
  relative one, read from the earliest the stop can have happened: its transcript entry, its
  headless output, or the last look that saw the worker not stopped, never from when it was first
  noticed) (or fallback cooldown / `chartroom usage clear`, or a fresh reading that clears it:
  below) and raises
  `agent: out-of-usage: <agent>[ on <node>] resets <time>; available: <agents> (move with: chartroom move <id>)`
  once per stop: again after a re-dispatch or steer, once the worker is seen working again however
  it was resumed, or for a stop with another reset time.
- **A fresh reading clears a stop.** A reading of the same machine sampled after the stop
  (`sampled_at > hit_limit.at`) that succeeded, with every account-wide window under
  `CHARTROOM_USAGE_LIMIT_PCT` and no `limit_reached`, clears it, a "monthly spend limit" stop
  included; the writer keeps it as `cleared_hit` with the reading that cleared it (the brain too,
  for a stop a node cleared itself). A statusline reading never clears its own stop: Claude Code's
  payload names no sample time, so the record clock is stored for age and the reading is marked
  undated. Written with the bare label, that reading does not hand the stop to another account, and
  the stop stands. A wrapper that adds `timestamp` or `sampled_at` dates the reading when that time
  parses and is no more than two minutes ahead. A number at or above 1e12 is epoch milliseconds.
  A time from after the stop, with room, clears it; one from before does not. While that undated
  reading still holds a live stop, the next routine refresh still reads the dated API. A machine
  that cannot read its own usage (its agent is not on
  PATH, or every read since the stop has failed, including a failure the heartbeat carries with
  when it was recorded (a failure with no recorded time does not count), or the only record is a stop with no reading yet, which the heartbeat
  marks, or its newest reading is undated and names an account; a bare undated reading is not this
  case, and any other machine waits for its own next reading) is judged
  by the other machines' stored readings of that agent,
  each account (alias or `#<6-hex>` label; a bare label stands for its machine) by its newest
  reading after the stop, with room or not; a live stop there newer than that reading counts as no
  room. The machine's own account decides when it names one and has such a reading: room clears,
  none keeps the stop. Otherwise a reading of an unmatched account (any account when the machine
  names none, a bare-label one when it does) with room leaves it `unknown` (`hit_state: stale`),
  not out. An undated reading is not that case: the stop stands. A reading still at the limit, a
  failed one, one taken before the stop, or one of another named account clears nothing. `chartroom usage` and `doctor` print why (`hit_note`,
  never on a row that is out); `usage --json` / `nodes --json` carry `hit_state` and `hit_note`.
- **Moving work (`chartroom move <id>`).** Pre-checks target usage, brief readiness, and node
  eligibility before stopping the old worker; refuses `--node <device>` for started tasks with
  local commits or worktree edits so remote dispatch never strands unpushed work (recalling a
  remote task home with `chartroom move <id>` or `--node here` is lossless via `node_recall`).
  Clears runner handles (plus agent-specific `model`/`effort`/`permission`/`sandbox` when
  switching agents), preserves the non-Claude cold-review requirement (`review_required=1`)
  whenever a Codex, agy or grok ship task moves to Claude, records handoff notes in `tasks/<id>/inbox.md`,
  and re-dispatches onto another available agent (`--agent` or `--backend` to choose explicitly;
  `--dry-run` to preview; `--force` to override exhaustion). Tasks with Claude-only needs
  (`mcp`/`browser`/`claude`) refuse automatic moves off Claude unless `--agent` or `--force` is
  given. The task's brief, branch, worktree, commits, and uncommitted changes are kept intact —
  unlanded work is never discarded.

## Common to all

- Every ship task gets its own git worktree on branch `chartroom/<id>` (prefix:
  `CHARTROOM_BRANCH_PREFIX`), branched from the base ref's commit at `new` time. Scouts get
  a detached worktree, or none for `subagent`. The worktree lives at
  `<repo>/.worktrees/chartroom_<id>` when the repo gitignores `.worktrees`, otherwise at
  `$CHARTROOM_HOME/worktrees/<repo>/<id>`.
- The worker gets one line: "Read the brief at … and follow it exactly." The brief carries
  the protocol: events, report, stop at decisions, no push.
- Workers append events with `chartroom event` (to `tasks/<id>/events.log`, or the store for a task
  born in it); `chartroom watch` turns the lines that need you
  into wakes. A line written through `chartroom event` (or a hook) rings `watch`, which wakes
  within a fraction of a second; a line appended any other way, a launcher's `exited` among them,
  is read within `CHARTROOM_WATCH_INTERVAL` (3 s), by the light round that looks, without a fork,
  at every log and task record changed since the last scan.
- New worktrees have no `node_modules` or other build products. The worker installs
  dependencies itself. Say so in the spec when it matters.

## Steering modes

| Mode | Backends | What `steer` does |
|---|---|---|
| live | hc, herdr, cmux, tmux, headless:claude | Delivers now and confirms it was taken: Claude in hc/herdr/tmux/cmux by the prompt hook's signature of the submitted text, headless:claude by the replayed message, herdr without the hook by its agent state or the text on screen; Codex sessions report `submitted, not verified` |
| between-runs | headless:codex, command | Refuses while running; afterwards resumes (`codex exec resume`) or re-runs the template with the message. `command` also has `steer --inbox` (best effort) |
| host | subagent | Records it; you deliver it with your harness's message tool |
| mailbox | joined:<agent> | Writes to the joined session's mailbox; "delivered" only once its listener (or `listen --check`) read it, else "queued, not yet read" |

## First-launch trust dialogs

Claude Code and Codex both gate a never-seen folder behind a "trust this folder" dialog in
interactive mode. Policy, identical on every session runner: chartroom reads the dialog and
answers it **only** for a worktree it created itself for this task (`worktree_created=1` in
meta). Claude's cursor starts on "No, exit" (answer: Down, Enter); Codex's on "1. Trust and
continue" (answer: Enter). Any other dialog, or any folder chartroom did not create, is left
alone and raised as `agent: awaiting-input`. chartroom never edits `~/.claude.json` or
`~/.codex/config.toml` to pre-trust a path. (Verified on codex 0.158: a per-run
`-c projects."<path>".trust_level="trusted"` override does **not** suppress the dialog.)
Headless runs (`claude -p`, `codex exec`) show no dialog.

Codex then shows "Hooks need review" for any hook it has not seen: a project's `.codex/hooks.json`,
in each new worktree (it trusts by path), and a per-run `-c hooks...` too. chartroom never trusts
one, because hooks run outside the sandbox. By default it raises `agent: awaiting-input`, and
`CHARTROOM_CODEX_HOOKS_DIALOG=skip` takes Esc instead, in a worktree chartroom created (the agent
starts without those hooks; the log says so).

## The Bash guard

A pattern kill stops every process that matches, so one worker's `pkill -f "next dev"` stops the
commander's dev server and other workers' too. Every Claude worker chartroom launches with
`--settings` (hc, herdr, tmux, cmux; both hook modes) gets a `PreToolUse` hook on `Bash` that runs
`chartroom hook <id> pre-bash`. It denies `pkill`, `killall`, and a `kill` fed by `pgrep`, `pidof`
or `ps | grep` (`$(...)`, backticks, `xargs`, also behind `sudo`, `env`, `timeout` or a quoted
`sh -c` script), and tells the agent to stop only processes it started, by their PID, or its own
port's listener (`lsof -ti tcp:<port> -sTCP:LISTEN`). `kill <pid>` and that `lsof` form pass. Each
refusal logs `note: blocked a pattern kill: <command>`. It reads the command line, not a script it
runs. Verified on Claude Code 2.1.329: the deny holds under `bypassPermissions`.

Every interactive Codex worker (hc, herdr, tmux, cmux) gets the same guard as a per-run hook,
`-c hooks.PreToolUse=[{matcher="Bash", ... "chartroom hook - guard"}]`: the guard alone, never the
permission broker, with the task taken from `CHARTROOM_TASK`. Codex runs a per-run hook only once it
is trusted, and keeps that trust in `~/.codex/config.toml` by the hook's text
(`/<session-flags>/config.toml:pre_tool_use:0:0` and a hash), not by task or folder. So the text
names no task, and the first Codex worker on a machine (per home, and again whenever chartroom's
path or the home changes) shows "Hooks need review" once, raised as `agent: awaiting-input` like any
dialog. The commander trusts it there (Review hooks shows Source `Session flags` and the command),
and later workers start without it. chartroom never trusts it for them. Esc, or
`CHARTROOM_CODEX_HOOKS_DIALOG=skip`, starts that worker unguarded. Verified on codex-cli 0.160.0:
Codex sends `tool_name: "Bash"` and `tool_input.command`, the deny blocks the command and the
agent sees the advice, a relaunch with the same hook shows no dialog, and an allowed command runs.

Every agy worker (hc, herdr, node) gets the guard through its permission broker: chartroom writes
`tasks/<id>/.agents/hooks.json` at each launch, a catch-all `PreToolUse` hook running
`chartroom hook <id> agy-pre-tool`. The task folder is an explicit workspace (`--add-dir`), so
agy loads the hook even when its current directory is not recognized as a workspace. It takes
`toolCall.name` and `toolCall.args`, and returns `{"decision":"allow"}` or `{"decision":"deny"}`.
The pattern-kill refusal still runs before the policy or task lookup. See the agy section for
coverage and limits.

Every grok worker (hc, herdr, node) gets it through grok's own hooks. grok loads hooks only from
user-wide places (`~/.grok/hooks/*.json`, `~/.grok/hooks-paths`, `config.toml`, the Claude and Cursor
settings files) and from the project, never from an `--add-dir` folder, and a `GROK_CONFIG` overlay may
not add hooks (grok's docs, 10-hooks.md and 05-configuration.md). So chartroom keeps one file of its
own, `~/.grok/hooks/chartroom-guard.json` (`$GROK_HOME/hooks` when that is set), rewritten at each grok
launch: a `PreToolUse` hook on `run_terminal_command` whose command does nothing unless
`CHARTROOM_TASK` is set (the launcher exports it), then runs `chartroom hook - guard`. The
commander's own grok sessions are untouched, and nothing goes into the worktree. grok sends
`toolName: "run_terminal_command"` and `toolInput.command`, and takes Claude's
`hookSpecificOutput.permissionDecision: "deny"`. grok runs a user hook only in a folder it trusts,
which a chartroom worktree is (`--trust`). One side effect: grok's docs say that while any user hook
exists, folder trust asks in every new folder. Where the commander already has one for grok (a
`~/.grok/hooks` file, or hooks in `~/.claude/settings.json`, which grok reads), nothing changes; on a
machine with none (the Beelink, November 2026), the first grok worker there makes the commander's own
grok sessions ask once per new folder. Tested against grok's documented payload; the live proof of
the guard hook itself remains to be run on a grok worker.

Not guarded: headless runs, subagents and joined sessions. The pattern-kill guard is separate
from Claude Code's OS sandbox. That sandbox does cover `headless:claude` Bash, and every other
Claude runner, when `CHARTROOM_CLAUDE_SANDBOX` resolves to on (see headless:claude).

**The brief is never typed at a dialog.** The text is dropped and Enter answers the dialog
(verified on tmux, codex-cli 0.158.0). Dispatch exits 0 and says the worker is waiting. hc passes
the brief as the agent's first prompt, which waits behind the dialog (verified: a skipped dialog,
and the brief ran about 4 s later). tmux, cmux and herdr leave meta `brief_pending`, and the
watch's next look delivers the brief once the dialog has gone: `note: the brief went in once the
dialog cleared`, or `agent: awaiting-input: ...` if the agent does not confirm it.

## Stuck workers (lib/stuck.sh)

Each task the watch's full round covers gets a look at most every `CHARTROOM_LOOK_INTERVAL` (60 s):
one read of its terminal, or the size of its output file, plus a few small forks. The look raises
what the agent does not report itself, delivers a brief that waited behind a dialog, and runs the
stall watchdog.

| Stuck state | hc:claude | hc:codex | herdr | tmux, cmux | headless:*, command |
|---|---|---|---|---|---|
| Approval prompt | hc's `blocked`, at once | terminal title, pushed by `hc events`, at once | herdr's `blocked` (Codex: its own title rule) | Claude: `Notification` hook. Codex: title (tmux) or screen, within a look | cannot occur: no terminal |
| Question | hc's `blocked` | a turn end (Codex asks in prose; `request_user_input` was not offered in the default mode) | herdr's `blocked` | Claude: hook. Codex: a turn end | a turn end or `exited` |
| Trust or hooks dialog | at dispatch; later, the screen, within a look | same | at dispatch (herdr reads the hooks dialog as idle); later, the screen, within a look | at dispatch; Codex later, the screen, within a look | none shown |
| Idle with no event | a turn end, then `stalled` | notify's turn end, then `stalled` | a turn end, then `stalled` | hook or notify, then `stalled` | `exited`, or `stalled` |
| Wedged process | `stalled` | `stalled` | `stalled` | `stalled` | `stalled` |

- **Prompts** log `agent: awaiting-input: <what>`, which wakes through the event scan, and
  `agent: prompt-cleared` once gone, so status, the board, the app and a restarted or `--once` watch all
  read the same record. Codex sets its terminal title to `[ . ] Action Required | ...` and
  `[ ! ] ...` in turn while an approval is up (verified on codex-cli 0.158.0). `hc events` carries each
  title change, many a second under its spinner, so the stream's jq reduces them to the one fact
  that matters. Only an overlay's own footer on a screen's last lines counts, never the same words in a
  transcript. A `PermissionRequest` hook also fires at once (verified), but a per-run hook raises
  the "Hooks need review" dialog itself until the commander trusts it, and a hook whose text
  names the task would raise it at every dispatch, so chartroom does not use one. (The Bash guard
  is a per-run hook whose text names no task, trusted once per machine: see "The Bash guard".)
- **`steer` refuses a Codex worker at a prompt.** Typed text and Enter at its approval overlay
  approve the command (verified through `hc send`, which does not refuse because hc does not
  know Codex is blocked).
- **Stalled**: a task whose state is `working`, with no open `waiting`, not parked, not at a prompt
  already raised, whose output and non-note events have not changed for `CHARTROOM_STALL_MINUTES`
  (10; `0` turns it off), wakes once as `stalled: no output or events for N min ... Last output:
  ...`, recorded as a `note`, like `waiting overdue`. New output or an event re-arms it, and
  `tasks/<id>/.stall` keeps its place across restarts. What ticks by itself does not count as
  output: elapsed times, a clock, spinner glyphs, Claude's rotating verb and tip, and any working line
  with `esc to interrupt`. Claude's token count does count, since it moves when the model does.
  A real Codex waiting on a background command prints a new line about once a minute (verified), so
  it does not stall.
- **A long command**: from the point the stall is due, the CPU of what runs under the agent (its
  tools; not the agent's own processes) is sampled per look. At 10% of a core or more, it is at
  work and the wake waits, up to `CHARTROOM_STALL_BUSY_MAX_MINUTES` (60), when it fires anyway and
  says `still using CPU`. A command that is idle (a `sleep`, a hung network call) fires on time.
  cmux cannot name a root process, so it has no such check.
- Not covered: `joined` (the commander's own session) and `subagent` (the host's).

## hc:<agent> (the Herdr app; first in the default order)

The Herdr desktop app (`herdr-app`) shows only terminals run by herdr-core (`hc`), a different
program from the `herdr` CLI/server below; workers on `herdr:*` never appear in it.

- One hc terminal per task, named after the task id, started with `hc run --bg --no-parent
  --no-notify --cwd <worktree>`. `--no-parent`: the worker outlives the XO's session (a child
  ends with its parent unless `--outlive-parent`), and never hangs off whatever terminal
  `HC_TERMINAL_ID` names: that variable leaks into processes started from an hc terminal, and
  into herdr panes, so it can name another home's XO. With no parent hc types no notes into
  the XO's input; chartroom's own wake stream reports the same things (`--no-notify` says so too).
- hc gives a terminal the core's environment, not the caller's (verified: no
  `/opt/homebrew/bin` on its PATH), so the terminal runs `tasks/<id>/launch.sh` as tmux does
  (chartroom's PATH, `CHARTROOM_HOME`, `CHARTROOM_TASK`; `exited` when the agent ends). The
  brief's one line is `hc run`'s task argument, which the launcher hands to the agent as its
  first prompt: nothing is typed into a booting agent. For a program that is not an hc
  template, hc's task argument is just that: the program's last argument (verified).
- **Visible in the app through labels**: each terminal carries `herdr.space=<id>` of the space
  named `$CHARTROOM_WORKSPACE`, `herdr.tab=<a fresh id>` of its own, and `chartroom.workspace`
  / `chartroom.task`. The space id comes from a live worker's labels (hc's own record, so it
  holds with the window closed), else from `herdr-app ls` by name, else a new `sp<32 hex>`.
  The app adopts a labelled terminal at once: an id it does not know becomes a new space or
  tab with that very id (unnamed: the space is called after the folder, the tab by its number),
  and the person's focus does not move (verified). chartroom then names them with
  `herdr-app do space.rename` and `tab.rename` (tab: `<short id> · <title>`). It never uses
  `space.new`, which shows the new space and focuses its pane at once (verified).
- **Window closed** (`herdr-app ls` answers "no Herdr window"): dispatch still works on labels
  alone and notes it; the worker appears when the app opens, under the app's default names
  until the next dispatch or `chartroom attach` names them.
- The brief's delivery is confirmed by Claude's `UserPromptSubmit` hook, which fires for a first
  prompt given as an argument too (verified), so claude gets only that hook (`prompt` mode, as on
  herdr). Codex gets `--no-daemon` (hc's manual: otherwise its commands run outside hc) and keeps
  its `notify` hook for turn ends: hc reports no status and no turns for Codex (verified on hc
  0.1.16 and codex-cli 0.158.0; a program reports its state itself, and Codex does not). Its brief
  counts as taken once an agent event arrives or its screen shows it working. Codex's own
  title-generator thread fires notify too, with a first input message of "Generate a concise,
  single-line task title": chartroom ignores it, as neither a turn end nor the worker's thread.
- Trust dialog: the same policy as every session runner (screen from `hc read`, keys from
  `hc keys`). hc reports no status while the dialog is up. A dialog chartroom will not answer,
  Codex's "Hooks need review" among them, leaves the worker waiting with its brief queued as its
  first prompt (Claude and Codex run it once the dialog is answered, verified): dispatch says so
  and exits 0, and the `awaiting-input` event wakes the XO. Dispatch keeps looking for a dialog
  until the brief is taken, so one that comes up late, or right after the one it answered, is
  caught too.
- `steer` = `hc send` (paste, Enter once nobody is typing), confirmed by the prompt hook's
  signature as for tmux; without the hook, hc's `started` flag or a `working` status. A blocked
  agent (a permission or question dialog) is never typed into: hc refuses without `--force`,
  and chartroom never passes it. hc does not know a Codex is blocked, so chartroom refuses
  that itself, from its title or screen.
- `peek` = `hc read`; `stop` = `hc interrupt` (Esc, and hc reports what happened); `attach` =
  `herdr-app do agent.focus --terminal <t>` (with no window: `hc attach <t>` in a terminal);
  `close` saves the screen to `pane.log`, then `hc kill` and `hc rm`. The app drops a pane whose
  terminal ends and a tab whose last pane goes, window open or not (verified); a space goes with
  its last tab, and the next dispatch makes it again.
- Wakes come from hc's own agent state: `blocked` (as `agent: awaiting-input: hc: ...`), `error`,
  a turn ending (`idle`/`done`) without a report, whether or not `watch` saw it `working` (hc counts
  turns), and the terminal gone (`lost`; an agent that exited on its own wakes through the
  launcher's `exited` instead). hc's states come from the agent itself (OSC 7501); Claude Code
  2.1.314 reports them unprompted (verified). Codex reports none: its turn end wakes through its
  notify event, and its approval prompts through its terminal title (see Stuck workers), which reads
  as `blocked` while up.
- hc pushes that state. While `watch` runs it keeps one `hc events --json --label
  chartroom.workspace=<workspace>`: a snapshot of the workspace's terminals, then a line per
  change (`status`, `turn`, `created`, `lost` then `restarted` or `finished`, `removed`; verified
  with hc 0.1.16 and Claude Code 2.1.318, `blocked` with its `kind` included). The watch reads
  the lines between rounds without a fork and compares only the tasks whose terminal changed, so
  a turn end or a prompt wakes as fast as the line arrives. Its full round asks `hc get` only for
  a terminal the stream does not carry (one started before chartroom labelled them) and while
  the stream is down; once the stream carries every open task, that round runs every
  `CHARTROOM_WATCH_HC_INTERVAL` (60 s) instead of every 3 s, and asks hc about the streamed
  terminals too. So a terminal that vanishes with no event at all wakes within that interval,
  the one wake that can come later than before. When the stream ends (the core stopped or
  restarted, `hc update`), a full round runs at once and the watch polls every
  `CHARTROOM_WATCH_INTERVAL` until a new stream's snapshot is in. It starts a stream only when
  the core answers, never a core. Without a doorbell there is no stream: it polls.
- A lost agent is not a working one: the app turns on hc's keep for every terminal it adopts,
  and keep puts the user's shell in place of a program that dies by a signal or with the core,
  under the same address and name, still live, with no status (verified). chartroom checks that
  the terminal still runs this task's launcher; one that does not is `gone` in `status`, wakes
  `lost: ... hc put a shell in its place`, refuses `steer`, and is ended by `close` or a
  re-dispatch.
- `doctor`: hc on PATH (or `~/.local/bin/hc`), and a core that answers on its socket
  (`$HC_SOCKET`, else the path in `$XDG_STATE_HOME/herdr-core/<session>/core.lock`). The socket
  is checked by connecting to it before any `hc` command runs, because every `hc` command, even
  `hc ls` or `hc server status`, starts a core when none answers (verified, also over a stale
  socket a killed core left behind).
- **Parking (hc:claude).** Each dispatch starts claude under a session id chartroom picks
  (`--session-id`, meta `session_id`, fresh per dispatch); the prompt hook records the id Claude
  reports, which wins. A worker whose agent is at rest (hc status `idle`/`done`, nothing prompted
  since) for `CHARTROOM_PARK_AFTER_MINUTES` (60) is parked by the watch; `accept` and
  `chartroom park <id>` park one at once, `sweep --apply` the ones due. Parking saves the screen
  to `pane.log`, sets meta `parked` and logs `note: parked (session <id>; ...)` **before** it
  ends the terminal (`hc kill`, `hc rm`; the app drops the tab), so the launcher's `exited` that
  follows is not news. Live idle workers measured 4 processes and 1.06–1.11 GB each (launcher,
  claude, its MCP servers); a parked one, none.
  - Never parked: a turn under way or a prompt taken after its turn ended, an agent blocked at a
    dialog, a joined session, a tool command still running under the agent (Claude Code runs
    every tool command, background ones too, in a shell sourcing one of its shell snapshots;
    any shell under the agent counts), no recorded session id, or no transcript for it under
    `~/.claude/projects` (or `$CLAUDE_CONFIG_DIR`). A worker from before ids were recorded is
    recognised from Claude Code's own `sessions/<pid>.json`, only when that session's
    transcript holds the task's brief line. A refusal is kept in `tasks/<id>/.park-check` (one
    look per grace) and noted when its reason changes.
  - `steer` on a parked worker resumes it: a fresh `hc run` in the worktree with the same labels
    (`herdr.space`, the recorded `herdr.tab`) and launcher settings, running
    `claude --resume <id>` with the message (or its one-line pointer) as its first prompt,
    confirmed by the prompt hook's signature and session id, then `note: revived (...)`.
    `attach` (and the Herdr panel's Open worker, which runs it) resumes with no prompt, then
    shows it. Verified on claude 2.1.318: the message is taken 1.06 s after `hc run`, the prompt
    box is up in 1.1–2.1 s for 4–75 MB transcripts, context kept, no trust dialog. An unknown id
    exits 1 ("No conversation found"); a revive that fails logs `note: revive failed: ...`, the
    one wake for it, and the task stays parked. `dispatch` starts a parked task afresh (a new
    session). Park, steer and attach of a parkable worker share a per-task lock, so no park ends
    a worker while a message goes in.
  - The watch never probes a parked worker (`live: parked`), and starts its turn count from 0, so
    a resumed worker's first finished turn counts. `waiting` and `waiting-overdue` hold while
    parked. Its first turn after a resume re-caches the conversation (measured: 33k of 53k
    tokens read from cache, 20 s after parking), which a live worker steered after the prompt
    cache's lifetime pays as well. hc:codex never parks yet. Under hc, Codex's notify fires and
    carries `thread-id`, which chartroom records as `thread_id` (verified on codex-cli 0.158.0),
    but hc reports no status or turns for Codex, so its at-rest check would have to come from
    the notify events, and its revive (`codex resume <thread>`) is not built.
- Untested here: other machines (`hc run --on`).
  `sweep` and the radar still read herdr only (sweep's parking excepted).

## agy (Antigravity CLI): hc:agy, herdr:agy, node:agy

Verified on agy 1.5.18 in hc 0.1.21 on macOS and hc 0.1.22 on Linux (November 2026), against signed-in agy sessions. Both completed a scout without tool approval prompts; Linux no longer asked before each step in bypass mode. herdr uses the same arguments, but remains unverified against a signed-in agy.

- **Start.** hc runs the launcher with the brief's line, which goes to agy as `agy -i "<brief>"` (agy
  takes a first prompt only so). Its flags: `--add-dir <task folder>` by its real path (agy compares
  resolved paths: a folder given through a symlink, as macOS's `/tmp` is, reads as outside its
  workspace, and each write there asks),
  `--model` from the task or the home's `CHARTROOM_AGY_MODEL`, and `--effort` from the task.
  Permissions default to `--dangerously-skip-permissions`. Set `CHARTROOM_AGY_PERMISSION=auto`,
  `accept-edits`, or `plan` in the home's config to use agy's own approvals; `new --permission`
  or `set <id> permission=...` wins for a task (`bypass` restores the default). A node receives
  the resolved home/task setting. Dispatch refuses a node until its running agent advertises
  `agy-permit`; update old nodes before dispatching agy work. herdr starts it with `herdr agent start --kind agy` and the same
  flags; chartroom then types the brief, as for Codex.
- **Permissions.** The pre-tool hook runs `lib/permit.sh` and the shared policy: guards first,
  then prior answers, task grants and commander classes. Routine local work passes; outward
  actions, writes elsewhere and unlisted tools raise blocking permission cards. The hook waits
  for the answer itself, then allows or denies, without an agy approval dialog in bypass mode.
  It denies on expiry (`CHARTROOM_PERMIT_WAIT_SECONDS`, default 900); its timeout is that wait
  plus 60 seconds; both the wait and permission mode are pinned at launch. Malformed payloads, unavailable task records
  and broker errors deny. A card's existing push hold and device answer relay apply unchanged.
  Opting back into agy's approvals retains the broker; an action can ask twice, first on a
  chartroom card and then in agy's own approval dialog.
- **Tool coverage.** The matcher is `.*`, including MCP and browser tools and future tool names.
  The adapter recognizes native `read_file` / `write_file` / `edit_file` (`Path`), and documented
  `view_file` (`AbsolutePath`), `write_to_file` / `replace_file_content` /
  `multi_replace_file_content` (`TargetFile`). `run_command` uses `CommandLine` and optional `Cwd`.
  Directory/search tools accept `Path` and their legacy `DirectoryPath`, `SearchDirectory`, or
  `SearchPath`; web search maps to the policy's read-only tools. `manage_task` status, list, output
  and kill manage only this conversation's background tasks and pass without cards. Target IDs
  must carry this conversation's prefix (`conversationId/task-N`); foreign IDs refuse. `send_input`
  sends `Input` through the Bash policy and pattern-kill guard. `update_steps`
  replaces this conversation's live checklist and `update_focus` replaces its displayed focus
  phrase; both pass without cards (`agy:own-steps`, `agy:own-focus`). Web fetches, MCP calls and other
  unrecognized tools require a card. `invoke_subagent`, `define_subagent` and `schedule` are
  denied in bypass until hook inheritance is verified.
  Original arguments stay on the card and in its signature. The task's hook directory is guarded.
  Google's [hook contract](https://antigravity.google/docs/hooks) documents the legacy names;
  native file-tool names were captured from agy 1.5.18 in an interactive session. The directory/search
  aliases are compatibility mappings tested synthetically: those three tools were absent in live
  1.5.18 capture attempts on macOS (Neon and Flash) and Linux (Neon). Native status includes task
  output; a separate `manage_task output` action is also a compatibility mapping, not live-verified.
- **Sign-in.** `agy models` lists the account's models, or says `Please sign in` and exits 1 at once.
  Doctor shows it (`agy: <version> at <path>, signed in`), an automatic pick skips agy while it is
  signed out, and a dispatch here stops before it starts a terminal (`agy is not signed in here`).
  An explicit `hc:agy` is still placed: a node reports agy's version and sign-in in its probe, and
  placement sends the task only to a machine where agy is signed in. Sign-in is not a fleet health
  check (a machine without agy is not the worse for it). agy keeps its sign-in in a Mac's login
  keychain, which an ssh session cannot open (there `agy models` says `Please sign in` though agy
  is signed in): from an ssh session, as a client home's command runs, the check is asked inside
  the hc core (`hc exec`, in the login session, where its workers run too). With no core answering,
  a Mac says it cannot tell (`agy's sign-in cannot be read from an ssh session ...`) rather than
  "not signed in". A core itself started from an ssh session has the same closed keychain.
- **Trust dialog.** "Do you trust the contents of this project?", the cursor (an ASCII `>`) on
  `Yes, I trust this folder`. Answered with Enter only in a worktree chartroom created; otherwise it
  is `awaiting-input` and the brief waits behind it. agy records trust by path in
  `~/.gemini/antigravity-cli/settings.json` (`trustedWorkspaces`); chartroom never writes it.
- **State.** agy reports its state over OSC 7501, and hc reads it as it reads Claude's: `working`,
  `idle`, `done`, and `blocked` with the dialog's kind (`permission`, `question`) and its words
  (`Approve Edit: Write: <path>`, `Trust this folder?`, the question itself). hc counts its turns,
  the first one after the trust dialog included (verified with chartroom's launcher in front).
  So: a prompt wakes the XO as `agent: awaiting-input: hc: agy is waiting on a permission: <words>`;
  a turn that ends with no report from the worker wakes as `hc: agent stopped its turn without
  reporting`; the stall watchdog covers a quiet one (agy's braille spinner and its tasks' clocks
  do not count as output; its phase line, `Generating...` or `Editing files...`, does). The trust dialog's own `blocked`, while the
  dispatch answers it, wakes nothing.
- **On a node** (`node:agy`), no watch runs on the device and agy has no reporting hooks (its broker gates tools): the device
  agent asks hc about each guest `hc:agy` worker every 5 s (`chartroom node agy-look`, in the guest
  home) and writes what the brain's watch wakes on into its log, which goes up with the rest:
  `agent: awaiting-input: hc: agy is waiting on a permission: <words>`, and `agent: turn-ended` for
  a turn that ends unreported. The stall watchdog does not cover a node worker.
- **Steer.** `hc send` pastes and presses Enter, and refuses a blocked agy (exit 9, verified), as it
  does Claude; chartroom also reads agy's dialogs on its screen (each ends in a `↑/↓ Navigate · ...`
  line) and refuses before typing on herdr too, since Enter at `> 1. Yes, allow creation` would
  approve it. A steer is `submitted, not verified`: agy takes it (hc's `working`, or a turn), but
  with no prompt hook its text is not checked.
- **Limits** (also in doctor). Hooks classify tool calls; they are not an operating-system sandbox.
  Claude's Bash OS sandbox is not applied to agy.
  The shared shell policy does not inspect scripts or resolve symlink targets. An agy process
  failure or an agy hook timeout can prevent a reply, so the configured hook timeout must outlast
  the broker wait. Arbitrary plugin and subagent tool inheritance has not been verified; plugins require cards,
  while subagent definition/invocation and scheduling are denied in bypass. There is no prompt signature, and workers are never parked:
  chartroom does not pick agy's conversation id for resume.
- `stop` is `hc interrupt` (Esc; verified: `stopped`), `close` ends the terminal, `attach` shows it.
- Never `headless:agy` (`agy -p` is not a worker), `tmux:agy` or `cmux:agy`: `new` refuses them.

## grok (xAI's Grok Build): hc:grok, herdr:grok, node:grok

Built against grok 1.0.92 (`curl -fsSL https://x.ai/cli/install.sh | bash`, binary `grok`; docs at
https://docs.x.ai/build/overview and, after a first run, in `~/.grok/docs/user-guide`) and hc 0.1.21,
November 2026. What was seen live: hc names a grok terminal agent `grok`, reads a signed-out grok
as `blocked` (kind `auth`, "Sign in to Grok"), and ran an auto-picked `hc:grok` read-only scout
through launch, prompt delivery, report, and `done`. The guard hook and interactive limit-stop
layout follow grok's docs and binary strings and remain unverified live.

- **Automatic spread.** Like agy, grok is in `CHARTROOM_BACKEND_ORDER`'s default (`hc:grok`,
  `herdr:grok`) and joins the automatic full-session spread wherever it is installed and signed in
  (locally and on enrolled nodes). An unknown usage reading does not lock it out; a real limit or
  rate-limit banner on a worker's screen marks it out until reset (or fallback cooldown). New grok
  ship tasks are gated on a linked Opus cold review, like Codex and agy.
- **Install.** The installer puts the binary in `~/.grok/downloads`, links `grok` (and a generic
  `agent`) in `~/.grok/bin`, links those from `~/.local/bin` when that is on PATH, and adds
  `~/.grok/bin` to the shell's rc file. chartroom looks on PATH, then `~/.local/bin/grok`, then
  `~/.grok/bin/grok`, as a GUI launcher's or an ssh session's PATH may have neither.
- **Start.** hc runs the launcher with the brief's line as grok's first positional argument (its
  initial prompt). Its flags: `-m <model>`, `--reasoning-effort <effort>`, `--permission-mode <mode>`
  (meta `permission`, in grok's words: `default`, `acceptEdits`, `auto`, `dontAsk`,
  `bypassPermissions`, `plan`; anything else refuses at dispatch; none gives grok's own default,
  `auto` in its terminal UI), `--trust` for a worktree chartroom created itself (grok's folder trust, which also gates the
  hooks; any other folder's dialog is the commander's. grok records the trust for the repository's
  main checkout, not the worktree, so the commander's own grok sessions in that checkout skip the
  dialog too), and `--no-auto-update` (grok checks for an update at each launch; a worker must not stop for
  one, so updating stays the commander's `grok update`). No `--add-dir`: grok 1.0.92 refuses one
  ("additionalDirectories is not supported: a session works only in its cwd") and never starts the
  session; with its sandbox off by default, the worker reaches its task folder by path. herdr starts it with `herdr agent start --kind grok` (herdr 0.9.5 knows grok) and the same
  flags; chartroom then types the brief.
- **Sign-in.** `grok models` lists the models, headed `You are not authenticated.` when there is no
  sign-in, exit 0 either way (grok 1.0.92). Doctor shows it (`grok: <version> at <path>, signed in`,
  or what to run: `grok login` in a terminal there and the browser sign-in, or
  `grok login --device-auth` over ssh), and a dispatch stops before it starts a terminal (`grok is
  not signed in here`): a grok session started signed out opens a browser sign-in on the machine. A
  node reports grok's version and sign-in in its probe, so placement sends `hc:grok` only to a
  machine where grok is signed in; sign-in is not a fleet health check. grok keeps its sign-in in
  `~/.grok/auth.json`, a file, not the macOS keychain, so an ssh session reads it as the login session
  does (its docs; to be confirmed on a signed-in Mac).
- **State.** grok reports over OSC 7501 to Herdr 2, which hc is: working, waiting on an approval, a
  question or a sign-in (blocked, with its kind and words), done, failed; hc counts its turns. So a
  prompt wakes the XO as `agent: awaiting-input: hc: grok is waiting on a permission: <words>`, a turn
  that ends unreported wakes as `hc: agent stopped its turn without reporting`, and the stall
  watchdog covers a quiet one. A launch that finds grok blocked before any turn leaves the brief
  queued behind it, and the watch raises the prompt.
- **On a node** (`node:grok`): as for agy, the device agent asks hc about each guest `hc:grok` worker
  every 5 s (`chartroom node agy-look`) and logs the same lines, which the relay carries to the brain.
- **Steer.** `hc send` pastes and presses Enter; a grok that says it is blocked is never typed into
  (chartroom refuses on hc and herdr alike: `the agent is blocked at a dialog`). A steer is
  `submitted, not verified`: no prompt hook checks its text.
- **What chartroom does not do for grok** (doctor says so): only the pattern kill guard (see "The
  Bash guard"); no permission cards, grants or holds (its approvals reach the XO as
  `awaiting-input`); steers are not checked against their text; never parked (grok can resume a
  session by id, `-s`/`-r`, but chartroom's park and revive are Claude's only). grok also loads your
  own Claude hooks and plugins (`~/.claude/settings.json`; `[compat.claude] hooks = false` in
  `~/.grok/config.toml` turns that off), so a grok worker runs those too.
- Never `headless:grok` (`grok -p` is not a worker), `tmux:grok` or `cmux:grok`: `new` refuses them.

## herdr:<agent> (first class)

- All workers share one herdr workspace labelled `$CHARTROOM_WORKSPACE` (default
  `chartroom-crew`), one unfocused tab per task; the herdr agent name is the task id.
- A brand-new pane is briefly not an "available shell", so `agent start` is retried on
  `agent_pane_busy`. Extra agent flags (sandbox, model, `--add-dir`) are passed after `--`.
- A prompt sent while Claude's startup splash is still up is dropped. chartroom waits for idle,
  then confirms delivery (status `working`, or the text visible) and retries up to 4 times.
- Wakes come from herdr's own agent state: `blocked` (prompt up, as `agent: awaiting-input:
  herdr: ...`), a `working` agent going `idle`/`done` without a report, and an agent that is
  `gone`. Each round asks once, `herdr agent list`, for every herdr task (a herdr without it:
  `agent get` per task). herdr 0.9.5's rules read Codex's approval overlay as `blocked` and its
  "Hooks need review" dialog as `idle` (verified with `herdr agent explain` on real screens), so
  that dialog is told from the screen.
- No server, no herdr command: chartroom looks for herdr's socket in bash first
  (`$HERDR_SOCKET_PATH`, else `$XDG_CONFIG_HOME/herdr/sessions/<HERDR_SESSION>/herdr.sock`, else
  `~/.config/herdr/herdr.sock`, as herdr 0.9.5 reports them). Without it every herdr agent is
  `gone` in `status`, wakes `lost` once, and costs the watch, the radar and `sweep` nothing after
  that; with it a herdr task keeps the watch's full round at `CHARTROOM_WATCH_INTERVAL`.
- `stop` sends Esc; `close` closes the tab; `attach` focuses it.

## tmux:<agent>

- One tmux session `$CHARTROOM_WORKSPACE`, one window per task, running
  `tasks/<id>/launch.sh` (cd into the worktree, exec the agent, record `exited` when it ends).
  `CHARTROOM_TMUX_SOCKET=<name>` uses a separate tmux server (`tmux -L`).
- Output is piped to `tasks/<id>/pane.log` from the start (`pipe-pane`); `peek` shows the live
  screen, or the log once the window is gone.
- Turn ends and prompts come from the agent, not the screen: Claude is launched with
  `--settings tasks/<id>/claude-settings.json` adding `Stop`, `Notification` and
  `UserPromptSubmit` hooks that run `chartroom hook`, and the Bash guard (see "The Bash guard");
  Codex gets `-c notify=[chartroom, hook, <id>, codex-notify]`.
- Delivery to Claude (tmux and cmux) is confirmed against the text actually submitted: the
  `UserPromptSubmit` hook logs `agent: prompt-received sig=<12 hex> len=<n>` (sha256 of the
  prompt, whitespace collapsed), and `steer` says `delivered` only when that matches what it
  typed. If another signature arrives and ours does not within `CHARTROOM_DELIVER_WAIT`, it logs
  `note: delivery mismatch ...`, clears the input (Ctrl-U per wrapped line), retypes, and after
  3 mismatches fails loudly. A prompt the session makes itself (a background task's
  completion notice) arriving first is not a mismatch. Verified on Claude Code 2.1.293,
  including a message sent mid-turn (the hook fires when Claude takes the queued message).
- Messages longer than `CHARTROOM_STEER_INLINE_MAX` (default 300) characters, or with a
  newline, are not typed: they go to `tasks/<id>/messages/<n>.md` and the agent gets a one-line
  pointer ("Message from the XO ...: read <file> and act on it."). Typing them was where text got
  cut (a newline submits early; a long paste races Enter). The confirmation then covers the
  pointer, not the agent's reading of the file.
- Codex's prompt-submitted hook would need a review like any other (see the dialogs above), so for
  Codex sessions delivery confirmation reads the screen ("esc to interrupt") and cannot check the
  text: `steer` says `submitted, not verified`, never `delivered`. Its approval prompts come from
  the pane's title and screen, within a look (see Stuck workers). This is weaker than Claude, and
  Codex may report an intermediate turn end while it is still working.
- `attach` = `tmux attach` (or `switch-client` inside tmux). `close` kills the window.

## cmux:<agent> (macOS; implemented, unverified on real cmux)

- manaflow-ai/cmux. One cmux workspace titled `$CHARTROOM_WORKSPACE`, one surface (tab) per
  task (`workspace create --cwd --command`, then `new-surface`), created unfocused.
- Same launcher, hooks and confirmation as tmux; a Codex prompt is told from the screen alone
  (no title to read). Keys go through `send-key --force` so a trust dialog can be answered. `peek` reads the screen (`read-screen --scrollback`); there is no
  pipe-pane, so `close` snapshots the scrollback into `pane.log` before closing the surface.
- cmux's default socket mode only accepts commands from processes started inside cmux. If
  the XO runs elsewhere, enable automation mode (cmux Settings, or
  `automation.socketControlMode` in `~/.config/cmux/cmux.json`). `doctor` reports a refused socket.

## headless:codex

- Detached (`nohup`) `codex exec --json -C <worktree> -o final.md`, plus the sandbox per task:
  scouts `workspace-write` with network on and `--add-dir <task record>`; ship tasks
  `$CHARTROOM_CODEX_SHIP_SANDBOX` (default `danger-full-access`, because `workspace-write`
  refuses `.git` writes in recent codex, so a sandboxed worker cannot commit). The `sandbox`
  setting (`chartroom set <id> sandbox=<mode>`) wins. This is Codex's sandbox, not Claude's
  Bash OS sandbox (`CHARTROOM_CLAUDE_SANDBOX`).
- Thread id from the first `thread.started` event; `steer` after the run runs
  `codex exec … resume <thread> "<message>"` with the full conversation (verified).
- `model` / `effort` in meta map to `-m` and `model_reasoning_effort`; a task with no model gets the
  home's `CHARTROOM_CODEX_MODEL` (every Codex runner: hc, herdr, tmux, cmux, headless, a device).
- The wrapper appends `exited: … (exit N)`; a process that dies without one is reported `lost`. A
  run whose `codex.jsonl` stops growing wakes as `stalled` (`claude.jsonl` for headless:claude).

## headless:claude

- Detached `claude -p --input-format stream-json --output-format stream-json --verbose
  --replay-user-messages --session-id <uuid>` (the id is pre-assigned and stored in meta), with
  `--permission-mode` (default `acceptEdits`), `--allowedTools` (`CHARTROOM_CLAUDE_ALLOWED_TOOLS`)
  and `--add-dir <task record>`.
- The same settings file carries Claude Code's `sandbox` block when `CHARTROOM_CLAUDE_SANDBOX`
  (`auto`, `on`, or `off`; default `auto`) resolves to on. `auto` follows the machine's probe
  (`chartroom doctor` prints `sandbox:`). `on` refuses the launch when the probe is not ok.
  The block wraps only Bash (`autoAllowBashIfSandboxed`, `allowUnsandboxedCommands: false`,
  `failIfUnavailable: true` in `auto` as well as `on`). `excludedCommands` names
  `chartroom event`, `artifact add` and `attachment add` as the bare name and the absolute
  binary. The policy treats a leading `NAME=value` as stripped, so a prefixed excluded
  command is judged unsandboxed. The launcher exports `CHARTROOM_HOME` and briefs omit
  the prefix. Headless Codex and a herdr pane do the same before the agent starts.
  Also excluded: `git push`, `git fetch`, `git pull`, `git ls-remote` and `gh`.
  Claude's excludedCommands still match only a whole call that is exactly those
  commands. The policy does not thin a line that contains one of those heads
  anywhere (a chain, `env`, `git -C`, or a redirect): it uses the unsandboxed
  verdict. Headless Bash uses the same block; the exclusion
  still goes through the permission hook. `network.allowedDomains` lists the package
  download and read hosts (`registry.npmjs.org`, `registry.yarnpkg.com`,
  `pypi.org`, `files.pythonhosted.org`, `proxy.golang.org`, `sum.golang.org`,
  `static.crates.io`, `index.crates.io`, `objects.githubusercontent.com`,
  `raw.githubusercontent.com`). `github.com`, `crates.io` and `rubygems.org` are
  not defaults. `registry.npmjs.org` and `registry.yarnpkg.com` are for installs.
  A sandboxed launch unsets `NPM_TOKEN` and `NODE_AUTH_TOKEN`, and `~/.npmrc`
  stays on `denyRead`.
  `CHARTROOM_SANDBOX_ALLOW_DOMAINS` appends comma-separated hostnames, and `none`
  omits the key. A host that is not listed asks, which reaches a permission card.
  Omitting the key is not a silent deny. `~/.ssh`, `~/.config/gh`, `~/.netrc`,
  `~/.cargo/credentials`, `~/.cargo/credentials.toml`, `~/.gem/credentials` and
  `~/.yarnrc.yml` stay on `denyRead`. That denies those files. It does not block
  the macOS keychain. `git push` and `gh`
  stay excluded and run outside the sandbox. A sandboxed `git fetch` or `git pull`
  that passes `--update-head-ok` or `-u`, `--prune` or `-p`, the remote `.`, or a
  refspec containing `:` or starting with `+` cards. Ordinary `git fetch origin`
  and `git pull` stay excluded. A sandboxed excluded `git fetch`, `git pull`,
  `git ls-remote` or `git push` also cards when it passes `--upload-pack`,
  `--receive-pack`, `--exec`, `-c`, `--config-env`, `--git-dir` or `--work-tree`,
  names a filesystem path or a `file://` remote, or is not running in the worktree.
  Ordinary `git fetch origin`, `git pull --ff-only origin main` and
  `git ls-remote origin HEAD` from the worktree do not. `git -C` is not that card.
  A bad domain list fails the launch before argv is built.
  Another Claude settings file that lists extra
  excluded commands, write paths, or domains, or allows `Edit(` or `WebFetch(`,
  keeps thin mode off.
  `--permission-mode`, `--allowedTools` and `--add-dir` stay as they are. This is not
  Codex's `sandbox` setting.
  A node dispatch sends the resolved `on` or `off`, whether `auto` was asked for,
  and `sandbox_allow_domains`, so the guest does not probe again and uses the
  brain's domain list. When `auto` was asked for and the probe was ok, widening
  Claude settings launch without the block and record which file. Explicit `on`
  still refuses.
- stdin is a FIFO the wrapper holds open, so `steer` mid-run writes another user message; it
  counts as delivered when claude replays it on stdout (verified; a message queued mid-turn is
  folded into that turn). When the stream ends on a `result` with nothing new for 3s, the
  wrapper closes stdin. claude 2.1.289 does not exit on that late EOF, so after 5s the wrapper
  ends it (`exited: … ended by chartroom after its final result`). The session is already saved:
  a later `steer` runs `claude -p --resume <uuid>` (verified to keep context).
- `final.md` gets the last `result` text; `peek` summarises messages, tool calls and results.

## command

- `meta.command` (or `CHARTROOM_COMMAND`) with `{brief} {prompt} {worktree} {task_dir} {id}`
  placeholders, shell-quoted. Runs detached in the worktree with `CHARTROOM_HOME`,
  `CHARTROOM_TASK`, `CHARTROOM_BIN` exported; output in `output.log`; `exited (exit N)` at the end.
- `steer` re-runs it with `{prompt}` = the message and `CHARTROOM_STEER` set.
  `steer --inbox` appends to `inbox.md` while it runs; the brief tells workers to read it after
  each milestone, but nothing guarantees they do.
- A run whose `output.log` stops growing wakes as `stalled`, with its last lines; one still using
  CPU waits, up to the cap (see Stuck workers).
- This is also the test backend: `test/stub-agent` drives the whole lifecycle with no AI.

## subagent

- Only when `CHARTROOM_HARNESS=claude`. `dispatch` records the task and prints the call to make
  (`run_in_background: true`, `name: <id>`). It dies with your session; the brief and record
  survive, so a restarted XO re-dispatches it. Best for read-only scouts: it shares your
  session's permissions.

## joined:<agent> (a running session that joined itself)

Not a dispatch backend. An agent session the commander started themselves (Claude Code in any
terminal, an IDE or the desktop app; Codex; inside or outside herdr/tmux/cmux) is told "join
chartroom" and runs the `join` skill. The connection starts from the agent's side, so chartroom
never has to reach into its terminal.

- `chartroom join --title T [--kind ship|scout] [--agent A]`, run by the agent from its own
  directory, records the task: project from the cwd's repo, the current checkout and branch as
  the "worktree" as they are (no new worktree, `worktree_created` unset), backend
  `joined:<agent>`, `dispatched` set at once. It prints the id, the brief and the protocol; the
  agent fills the brief's intent and spec itself. Re-running it in the same session (same Claude
  session id, else same agent pid, else same directory) returns the same open task.
- **Steering is a mailbox**: `tasks/<id>/mail/<n>.txt`, read up to the number in `mail/read`.
  The agent keeps `chartroom listen <id>` armed; it blocks until a message lands (`steer` rings
  it, so at once), prints it, marks it read, logs `agent: prompt-received mail #n` and exits. `steer` writes the message and
  reports `delivered` only once it is read (within `CHARTROOM_JOIN_ACK_WAIT`, default 20s),
  otherwise `queued, not yet read` and whether a listener is armed. It never types into the
  agent's terminal.
- **Handles are verified, never trusted from the env**: a tmux pane (`$TMUX_PANE`, on the
  socket from `$TMUX`) or herdr pane (`$HERDR_PANE_ID`) is recorded only if its shell is an
  ancestor of the join command, because nested multiplexers leak stale variables (a tmux server
  started from one herdr pane carries that pane's id into every window). A cmux surface is
  recorded only when no other multiplexer is in the env. Handles serve `peek`, `attach` and
  `stop` (Esc); with none, those fall back to events and mailbox (`attach` explains).
- **Liveness**: the agent's pid (Claude Code's `CLAUDE_PID`, else the nearest ancestor named
  after a known agent). `live` is `listening` while the listener is armed and the agent is not
  mid-turn, `working`/`idle`/`blocked` from hooks or herdr's pane state, `stopped` once the pid
  is gone. `watch` records the pid ending once as `exited: joined agent session ended` and wakes
  on it unless the worker had reported.
- **Hooks (Claude Code)**: the join skill declares Stop, Notification and UserPromptSubmit
  hooks in its frontmatter; Claude Code registers them when the skill is invoked and keeps them
  for the rest of the session. They are static, so they look the task up by the payload's
  `session_id` in `${XDG_STATE_HOME:-~/.local/state}/chartroom/sessions/<id>` (home, task,
  chartroom binary; written by `join`, removed by `close`) and call `chartroom hook --session`.
  A joined session's `idle_prompt` notification is ignored, and `watch` raises no "stopped its
  turn without reporting" wake while its listener is armed: idling on the listener is normal.
  With no listener armed, a silent turn end wakes the XO as for any worker.
- **close** marks the task closed and removes the session registry entry. It never removes or
  cleans the directory and never refuses on uncommitted work (it says there is some). The
  listener sees the close and exits with "stop listening".

What works where (Claude Code verified on 2.1.293 in tmux, October 2026; the rest by design):

| Agent / where | Wakes on `steer` when idle | Turn ends, prompts | peek / attach / stop |
|---|---|---|---|
| Claude Code in tmux | yes: the background listener exits and Claude Code re-invokes the session (verified) | skill hooks (verified: Stop) | pane capture / switch to the pane / Esc |
| Claude Code in herdr | yes (same mechanism) | skill hooks; herdr pane state | herdr pane read / focus tab / Esc |
| Claude Code elsewhere (plain terminal, IDE, desktop) | yes (same mechanism) | skill hooks | events + mailbox only; no attach |
| Codex, other agents | no: `listen --check` between steps and before each turn ends, best effort | none (no session-scoped hooks); pid liveness only | as above per terminal |

Gaps: an agent with no background wake reads messages only when it checks; a session that
ends without the skill's hooks (or a non-Claude agent) is noticed only when its pid disappears.
Background commands keep running while the session lives; if the listener is killed (e.g. the
user stops it), `steer` reports `queued, not yet read ... no listener is armed`.
