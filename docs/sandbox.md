# Permissions and the Claude sandbox

Chartroom does not broker a worker's tool calls. A worker runs under its agent's own permission
and sandbox mode, set at launch, and chartroom puts one hook in front of its shell: the
pattern-kill guard. This page says what each agent runs with, what the guard refuses, what
chartroom writes into a Claude worker's sandbox settings, and how a home from before the
permission broker was removed is read.

## What each agent runs with

| Agent | Mode | Setting |
|---|---|---|
| Claude, interactive (`hc:claude`, `herdr:claude`, `cmux:claude`, `tmux:claude`) | Claude's own default, or the mode you set | `CHARTROOM_CLAUDE_PERMISSION`, `new --permission` |
| Claude, headless (`headless:claude`) | `acceptEdits` plus an allowed-tools list | `CHARTROOM_CLAUDE_HEADLESS_PERMISSION`, `CHARTROOM_CLAUDE_ALLOWED_TOOLS` |
| Codex | `workspace-write` for a scout, `danger-full-access` for a ship task | `CHARTROOM_CODEX_SCOUT_SANDBOX`, `CHARTROOM_CODEX_SHIP_SANDBOX` |
| agy | `bypass` (`--dangerously-skip-permissions`) | `CHARTROOM_AGY_PERMISSION` (`auto`, `accept-edits` or `plan` restores agy's own approvals) |
| Grok | Grok's own default, or the mode the task sets | `new --permission` |

A prompt an interactive agent shows in its own terminal is answered there (`chartroom attach`).
Chartroom reports a worker that sits at one as stuck (`awaiting-input`); it does not answer it.

What a task may do outward (push its branch, open a pull request, merge) is what its brief says.
Chartroom no longer enforces that by name: there are no grants.

## The pattern-kill guard

Claude, Codex, agy and Grok workers carry a `PreToolUse` hook that runs
`chartroom hook <id> guard`. It reads the shell command and refuses, at once:

- `pkill` and `killall`;
- a `kill` fed by `pgrep`, `pidof` or `ps | grep`, in a substitution, a pipe to `xargs`, or a
  loop.

The refusal tells the worker to stop only what it started, by PID, or its own port's listener
(`lsof -ti tcp:<port> -sTCP:LISTEN`), and adds one `note: blocked a pattern kill: …` line to the
task's events. A `kill` by PID, `pgrep` by itself, and every other command pass with no answer
from chartroom. The guard never waits, never writes outside the task's event log, and wakes
neither the XO nor the commander. A hook that cannot read its input allows the call.

Settings files written by an earlier chartroom name the hooks `pre-bash`, `pre-tool`,
`agy-pre-tool`, `permission` and `denied`. A worker still running with one keeps working: the
first three run the guard only, and the last two do nothing.

## Claude Code's OS sandbox

`CHARTROOM_CLAUDE_SANDBOX` decides whether a Claude worker's settings carry a `sandbox` block:

- `auto` (the default): written when this machine's sandbox probe is ok (`chartroom doctor` and
  `chartroom nodes` report the probe);
- `on`: written, and the launch is refused when the probe is not ok;
- `off`: never written.

The block turns the sandbox on with `autoAllowBashIfSandboxed`, `failIfUnavailable`, and
`allowUnsandboxedCommands: false`. Inside it:

- **Writes** go to the task's worktree, its own git dir, the shared object store, its own branch
  ref and reflog, the tool caches (`~/.npm`, `~/.cargo/registry`, `~/.cargo/git`, `~/go/pkg/mod`,
  `~/.cache`, and `~/Library/Caches` on macOS), and any path in `CHARTROOM_SANDBOX_ALLOW_WRITE`. Git hooks and config, the
  worktree's `.git` file, `.claude/` and `.mcp.json`, and the second mate's state files are
  denied.
- **Reads** of `~/.ssh`, `~/.config/gh`, `~/.netrc`, `~/.npmrc`, `~/.pypirc`, `~/.docker/config.json`,
  git, cargo, gem and yarn credential files, `~/.gnupg`, `~/.vault-token`, `~/.config/op`, Claude's own credentials and every other
  chartroom home are denied. That does not block the macOS keychain.
- **Network** reaches the package hosts (`registry.npmjs.org`, `registry.yarnpkg.com`,
  `pypi.org`, `files.pythonhosted.org`, `proxy.golang.org`, `sum.golang.org`,
  `static.crates.io`, `index.crates.io`, `objects.githubusercontent.com`,
  `raw.githubusercontent.com`) plus the comma-separated hostnames in
  `CHARTROOM_SANDBOX_ALLOW_DOMAINS`. `none` leaves the list out, and Claude asks instead.
- **Excluded commands** run outside the sandbox, under Claude's own permission mode:
  `chartroom event`, `chartroom artifact add`, `chartroom attachment add`, `git push`,
  `git fetch`, `git pull`, `git ls-remote` and `gh`.
  Claude matches the whole call: one in a chain, a loop, a pipe, a redirect or `git -C` stays inside,
  where GitHub is out of reach. Every brief tells the worker to run them bare, and a ship task's
  brief names the ones pull request work needs.

A sandboxed launch unsets `NPM_TOKEN` and `NODE_AUTH_TOKEN`.

The block is left out when another Claude settings file already widens the sandbox: a non-empty
`sandbox.excludedCommands`, `sandbox.filesystem.allowWrite` or `sandbox.network.allowedDomains`,
or a `permissions.allow` entry matching `Edit(` or `WebFetch(`, in the user settings directory
(`CLAUDE_CONFIG_DIR` or `~/.claude`), the worktree's `.claude/settings.json` or
`settings.local.json`, or the managed settings. A settings file that cannot be read or is not
JSON counts the same. `auto` then launches without the block and logs which file; `on` refuses
the launch. A bad domain list refuses the launch before the agent's command line is built.

A task dispatched to a device carries the resolved `on` or `off`, whether `auto` was asked for,
and the brain's domain list, so the device does not probe again.

agy, Codex and Grok do not use this block.

## A home from before

Earlier versions ran a permission broker: a Claude or agy worker's tool calls went through a
policy, and what the policy would not answer became a permission card (`p-xxxx`) that waited on
the XO, the second mate or the commander. That is removed. What it left in a home is tolerated
and ignored:

| Left behind | Now |
|---|---|
| `permits/` in the home | not read, not written, not copied by `migrate`; delete it when you like |
| `permit:` lines in a task's `events.log` | shown as history; they change no task's state and wake no one |
| the store's permit rows | not read, not written, not dropped |
| `CHARTROOM_DEFAULT_GRANTS`, `CHARTROOM_PERMIT_*`, `CHARTROOM_SECOND_MATE_PERMIT_MODEL` in `config` | ignored |
| `chartroom permit …`, `chartroom rule permit …` | stop with a line saying the broker is gone |
| `chartroom new --grant <name>` | accepted and ignored, with a warning |
| `chartroom steer --allow-merge` | refused: there is no merge token; say it in the steer |
| a device or brain on an older version | a `permit-sync` or a pushed card is acknowledged and dropped; update every machine together |

A task that was waiting on a card when its home was updated reads as `working`. Steer it, or
restart its worker, so it runs under the new settings.
