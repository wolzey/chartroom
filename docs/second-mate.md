# Second Mate

The **Second Mate** is an opt-in, per-home background service that handles routine crew wakes so the **First Mate (XO)** stays focused on talking with the commander and handling genuine decisions.

It is the second layer of a three-stage supervision stack:

- **Stage 1 (deterministic policy-from-rulings + audit attribution):** `chartroom rule permit` attaches narrow deterministic rules to live rulings in `rulings.log` (eliminating rule-shaped permission cards at 0 ms / $0), and `permit answer` / `permit audit` track attribution across `commander`, `app`, `xo`, `second-mate`, and `policy` (see `docs/permits.md`).
- **Stage 2 (this service):** Per-home daemon on the brain, filtered XO wake stream, fail-open liveness fallback with cursor rewind, worker ownership locks + optimistic preemption, mechanical authority fence, multi-agent provider fallback (`claude,codex,agy,grok`) with single-turn structured JSON judgment for permit triage and fallback runs (plus multi-turn `claude -p` tool-use for complex non-permit wakes), audit log, and app visibility.
- **Stage 3 (planned):** Declarative home-level scheduled checks (`$CR_HOME/schedules.json`) executed by the second mate daemon with a read-only probe + hash gate.

## Enabling and Rollout

The second mate is opt-in per home via `$CR_HOME/config`:

```bash
# $CR_HOME/config
CHARTROOM_SECOND_MATE=shadow   # observe only: logs would_* to audit.ndjson, zero writes, XO stays on full stream
# or
CHARTROOM_SECOND_MATE=on       # active: handles routine wakes, XO receives filtered stream
```

Recommended rollout sequence:

1. Attach deterministic `chartroom rule permit` rules to high-frequency rulings first (`chartroom permit audit` highlights top candidates).
2. Enable `CHARTROOM_SECOND_MATE=on` on a low-volume home and run `chartroom second-mate service on` (or `chartroom second-mate start`).
3. On high-volume homes, run `CHARTROOM_SECOND_MATE=shadow` for 24–48 hours and compare `chartroom second-mate log` against what the XO did before flipping `CHARTROOM_SECOND_MATE=on` in `$CR_HOME/config`. The running daemon reloads mode changes automatically (or run `chartroom second-mate service on` / `chartroom second-mate stop && chartroom second-mate start` to apply immediately); until the daemon's heartbeat reports `mode: "on"`, the XO stays on the full stream and `chartroom second-mate status` flags any mode mismatch.

### Configuration Keys

| Key (`$CR_HOME/config` or env) | Default | Meaning |
|---|---|---|
| `CHARTROOM_SECOND_MATE` | `off` | `off`, `shadow` (observe + audit only), or `on` (active + filtered XO stream) |
| `CHARTROOM_SECOND_MATE_AGENTS` | `claude,codex,agy,grok` | Ordered provider fallback chain for judgment runs; picks the first installed, signed-in agent not out of usage and retries on the next healthy agent if a runtime rate/usage limit occurs |
| `CHARTROOM_SECOND_MATE_MODEL` | `opus` | Claude model for non-permit judgment runs |
| `CHARTROOM_SECOND_MATE_ROUTINE_MODEL` | same as `_MODEL` (`opus`) | Claude model for routine stall/nudge runs |
| `CHARTROOM_SECOND_MATE_PERMIT_MODEL` | *(empty — uses `_MODEL`)* | Optional faster/cheaper Claude model override for permit-card triage (for example `sonnet`); non-permit wakes keep `_MODEL`/`_ROUTINE_MODEL` |
| `CHARTROOM_SECOND_MATE_HEARTBEAT` | `15` | Heartbeat interval in seconds |
| `CHARTROOM_SECOND_MATE_STALE_SECONDS` | `45` | Heartbeat age past which the service counts as not alive |
| `CHARTROOM_SECOND_MATE_WATCH_STALE_SECONDS` | `180` (or `3 × STALE`) | Child-watch hang threshold (seconds without `[@tick]`) before restarting child watch |
| `CHARTROOM_SECOND_MATE_DOWN_SECONDS` | `300` | How long the service must stay stopped or stale, sleep not counted, before the XO's watch falls back to the full stream and wakes with `[second-mate down]`; `0` falls back at once (but for the hold below) |
| `CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS` | `120` | Seconds `watch --once` holds `[second-mate down]` from when its cursor first saw the service not up, so brief flaps/restarts recover without waking the XO; on top of the grace above (a down needs both past); `0` turns it off |
| `CHARTROOM_SECOND_MATE_TIMEOUT` | `90` | Wall-clock cap in seconds for judgment runs (120 s for `done`/review; `min(90, seconds_left - 30)` for blocking permit cards) |
| `CHARTROOM_SECOND_MATE_MAX_CONCURRENT` | `3` | Maximum concurrent per-task judgment runs |
| `CHARTROOM_SECOND_MATE_MAX_RETRIES` | `2` | Cap for stall nudges, thin-`done` bounces, and cold-review rework rounds before mandatory escalation |

## Wake Routing

When `CHARTROOM_SECOND_MATE=on` and the daemon heartbeat is live (`second_mate_alive`), `chartroom watch` defaults to `--role first-mate` (filtered) while the daemon runs `chartroom watch --role second-mate --cursor "$CR_HOME/.watch-cursor.second-mate"`.

| Wake / Event | Second Mate | First Mate (XO) | Handling |
|---|---|---|---|
| `[commander cm-xxxx]` (app tells) | No | **Always** | Commander's words go straight to XO. |
| `[relay rl-xxxx]` (other homes) | No | **Always** | Inter-XO coordination stays with XO. |
| `[xo] context: ...` | No | **Always** | XO's own context-handoff threshold. |
| `--breaking` events & `guard:self-answer` | No | **Always** | Never filtered or delayed. |
| `[second-mate es-xxxx]` & `[second-mate down/back]` | No | **Always** | Escalations, verified `done`, and service health transitions (a down only after `CHARTROOM_SECOND_MATE_DOWN_SECONDS` and, in `watch --once`, `CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS`; see Liveness). A stale or repeated escalation is acked instead (see Quiet wakes). |
| `permit: asks` — forbidden class (secrets, money, controls, prod-write, push/merge/deploy) | Fast-escalate (0 LLM) | Via `es-xxxx` (immediate) | Daemon runs `permit escalate --by second-mate` in <50 ms. |
| `permit: asks` — remaining cards | **Judgment** | Only if escalated | Answers with `--by second-mate --ruling <r-id>` if a live ruling clearly covers it; otherwise escalates. |
| `decision` — plan approval (`plan ready for approval`) | Fast-escalate (0 LLM) | Via `es-xxxx` (immediate) | Plan gates always go to the commander. |
| `decision` — other non-breaking | **Judgment** | Only if escalated | Steers technical within-spec / ruling-covered choices; escalates product/scope/risk/authority calls. |
| `done` (regular task) | **Judgment** | Only after verified | Verifies `report.md`, `git log`/`diff --stat`, validation evidence, and cold-review state; bounces thin reports (max 2x); else logs `note: verified by second-mate` and escalates `verified-done`. |
| Cold review task (`review_of` set) | **Judgment** | Only on escalation | On `Clean`, escalates parent as `verified-done`; on `Rework`, steers original worker with findings (max 2 rounds), then escalates. |
| `stalled`, `turn-ended`, `exited`, `lost`, `revive failed`, `waiting overdue` | **Judgment** | If cap hit / unrecoverable | Peeks and nudges up to retry cap (2), then escalates. |
| `blocked`, `failed` (non-breaking), `awaiting-input`, `out-of-usage` | **Judgment** | Only if escalated | Fixes routine issues; escalates credentials, dialogs, usage exhaustion, or human blockers. |

Use `chartroom watch --role full` to override filtering for debugging.

## Escalation Channel (`es-xxxx`)

Escalations are written via `mailbox_put` as `kind: "escalation"` records (`es-<hex4>`), so they work identically on file homes, SQLite store homes (`CHARTROOM_STORE=sqlite`), and laptop client homes (`brain_watch1`).

- Wake line format: `[second-mate es-xxxx] [<project>] [<task>] ([held] )?(<reason>) <summary>` (respects `focus` mode unless `breaking: true`).
- Unacked escalations replay on a fresh XO watch start and appear in `chartroom status`.
- Ack explicitly with `chartroom second-mate ack <es-id>...`. Escalations are also auto-acked when their referenced permit card is answered or when the task is accepted or closed.
- Calling `chartroom permit escalate <p-id> --by second-mate` hands the card to the XO: it emits an `es-xxxx` escalation to the XO mailbox and logs `handed <p-id> to the XO (by second-mate)`. It writes no `p-xxxx.escalated.json`, so the app keeps its usual Web Push hold (`CHARTROOM_APP_PUSH_HOLD`) on the card, like any other card. The second mate never addresses the commander: only the XO's own `chartroom permit escalate <p-id>` pushes a card to them at once (breaking cards still push at once).

## Liveness & Fail-Open Fallback (Zero Silent Drops)

- The supervisor loop atomically writes `$CR_HOME/second-mate/heartbeat.json` every 15 s (`{pid, started, at, epoch, version, mode, in_flight, last_wake_at}`) while its child `watch --role second-mate` is making verified progress (`[@tick:<epoch>]` heartbeat lines on the wake FIFO, emitted both during long rounds and between rounds). If the child watch stops emitting ticks for `CHARTROOM_SECOND_MATE_WATCH_STALE_SECONDS` (default 180 s, or `3 * CHARTROOM_SECOND_MATE_STALE_SECONDS` if higher), the supervisor withholds fresh heartbeats and restarts the child watch so the daemon never looks healthy while wedged without flapping on loaded machines.
- If a background judgment handler dies abnormally (`kill -9`, `set -e`, OOM) before finishing, the wake batch file is kept until the supervisor reaps exit 0; on a non-zero or signalled exit, the supervisor escalates the surviving batch (`outcome: "handler-died"`) so wakes are never silently dropped.
- `second_mate_alive()` checks `CHARTROOM_SECOND_MATE=on`, valid `heartbeat.json`, live PID with `second-mate run` argv, and heartbeat age `<= 45 s`.
- On clean stop (`SIGTERM`), the daemon removes `heartbeat.json` and rings `bell_ring "" watch`, so the XO's watch looks within ~1 s (and then waits out the grace and hold below).
- **Grace before a down.** A service that is stopped or stale is not yet down. The XO's watch stays on the filtered stream until the service has been so for `CHARTROOM_SECOND_MATE_DOWN_SECONDS` (300), counted from its last heartbeat (or, with none, from the last one the watch read before it went, as when a clean stop takes away a stale one, or else from when the watch first saw it gone). A service back within that window picks up from its committed cursor (below), so the XO never hears of it: a restart, an upgrade or a crash that launchd restarts wakes no one. The cost is latency: while the service is truly dead, routine wakes wait up to the threshold before the XO gets them (the app's push hold still puts permission cards in front of the commander). A daemon that is alive but beats in another mode (`shadow`) drops the filter with no grace (at once, but for `watch --once`'s hold, below). A watch that reads the heartbeat as stale and then sees the daemon alive asks again of the file as it is then, so a beat landing between its reads (the first after a sleep) is up, never another mode.
- **Sleep is not a down.** The time the machine slept is not counted toward a down. The watch keeps a record of the sleeps it learns of (`$CR_HOME/.watch-woke-at`, one `<fell asleep> <woke>` line each, the newest 100 once past 200): the kernel's last sleep (macOS `kern.sleeptime` and `kern.waketime`), each time it reads them, and each clock jump it saw itself, a round that came longer than its wait plus `CHARTROOM_SECOND_MATE_STALE_SECONDS` after the last one (from when the wait would have ended until that round; a watch's first round, after its own start). The part of every recorded sleep after the service was last heard from comes off the service's time gone, overlaps counted once (a jump's start is an estimate and can come before the last heartbeat: its part after counts). A watch counts its own jump in the same round's check, before it decides. Only sleeps: a wake alone restarts nothing, so a Mac that dark-wakes every minute after a second or two asleep (on a USB-C event, say) still gives a dead service one down once it has been gone the threshold, less those seconds; and a two-second sleep after a long one does not take the long one's allowance away, as the kernel's own record of it would. A sleep no watch learned of (one the kernel replaced before any watch read it, with no watch waiting across it) counts as time gone, and a round slow for its own work counts as a sleep of its overrun. On Linux there are no kernel times, so only the jumps a watch saw count: a host that suspends with no watch running treats the sleep as time gone.
- **The `watch --once` hold.** On top of the grace, `watch --once` holds a down for `CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS` (120) from when its cursor first saw the service not up (kept on the cursor as `@sm_down <epoch>`), so a brief flap or service restart that comes back within that time never wakes the XO twice (`[second-mate down]` + `[second-mate back]`). It counts wall time from first sight, where the grace counts from the last heartbeat less sleep, so each covers a case the other does not; a down needs both past. A daemon beating in another mode skips the grace but not the hold. Breaking events, commander tells, relays, and escalations still wake at once while either holds. Streaming `watch` has the grace only.
- On `up -> down` (past the grace and, in `watch --once`, the hold):
  1. XO's watch emits `[second-mate down] service stopped or stale (last heartbeat <age> ago); watch fell back to the full stream`, once, and notes on its own cursor that it told the XO (`@sm\tdown`). Each cursor (the home's, each client home's) keeps its own state on that line: `since=<epoch>` while it waits out the grace for a service gone with no heartbeat to date it by, and `quiet` for a down it was never told of.
  2. **Cursor rewind:** XO's watch rewinds each open task's offset to `min(xo_off, sm_committed_off)` from `$CR_HOME/.watch-cursor.second-mate.committed` (which the daemon updates only **after** a wake batch is handled or escalated), replaying any event consumed right before a crash. What an XO's full stream read before the service started is not replayed: a starting service folds what the XO's cursors read into its committed cursor. Nor is what a full-stream XO read in an earlier outage with no start since (a heartbeat that went stale, then resumed): every rewind also floors at `second-mate/xo-consumed.tsv`, which the next start folds in. A client home's XO reads through the brain's gate, on a `.watch-cursor.gate.<pid>` copy the watch records nothing for (it may never be acked); the gate records the round once it commits (the client acked it, or it printed nothing), if the cursor it committed holds a down or an off. The floor is the home's, not each cursor's: what one XO had in an outage (the home's own, or a client's) is not replayed to another XO's cursor of the same home. A cursor that first looks while another already took the outage over (a cursor holding a down, or `second-mate/xo-consumed.tsv`) rewinds only past what no full-stream XO consumed, without a down of its own (`quiet`).
  3. **Replay of what was settled is skipped:** within the rewound range, lines the filtered stream already printed (`[breaking]` reports, `guard:self-answer` refusals), `permit: asks` for a card answered or run out since, and a card the second mate already handed the XO as an escalation are not printed again.
  4. **Open-permit rescan:** Any currently open, unescalated blocking permission card not already emitted in the rewind, and not handed to the XO by the second mate, is emitted immediately.
  5. The app's `Pusher` hold (120 s) remains an independent backstop.
- On `down -> up`: XO's watch emits `[second-mate back] service running (pid <pid>); watch returned to filtered stream`, only after a down it told the XO of. A down the XO never heard of (the role was `full`, or the service came back within the grace) has no back.

## Quiet wakes

The XO's watch (`full` or `first-mate`; never the second mate's own intake) gives a state once:

- **Repeated state wakes.** A state wake (a stall, a lost or gone worker, a machine not heard from, a prompt up, a usage-limit stop, a failed revive, a waiting window run out) or a second-mate escalation of a state (`stuck`, `blocked`), whose text matches the last one the XO was given for the same subject (the task; for an escalation, the task and its reason), is not given again while the XO has had no other wake for the task and nothing new has happened in the task's log. The words are compared exactly but for what moves while a state lasts: ISO times, durations and ages ("for 12 min" and "for 19 min" match), a duration only as a word of its own (`3d` in a name like `build 3d4e5f` stays). A prompt and a usage stop are compared exactly, all of them, in a wake or in the second mate's escalation of one (by the prompt, not the escalation's why): a prompt for `scripts/part1.sh` and one for `scripts/part2.sh` differ, as do `timeout 5m npm test` and `timeout 9m npm test`, and usage stops that reset at 4pm and at 9pm. A state the second mate logged from a probe (`note: probe: lost: ...`) is the same state as the note or stream wake it came from. New is any line other than the state lines themselves, the probe lines and the second mate's own nudges (with a Claude worker's echo of a delivered one, `agent: prompt-received`, until the turn it started ends) and card answers: a worker report, a steer, a dispatch, a permission card, a prompt cleared or taken, a process exit, a note of anything else. A held-back escalation is skipped, never acked: the round that held it back may be one a client home's gate never commits. It takes the place of the open escalations it repeats (the same task, reason and words, listed before it), which are acked, so one stays open per state in `status` until it is acked (`second-mate ack`, or an `accept`, `close` or card answer) and the count does not climb with each repeat. Its id is never printed, so `second-mate ack` of the escalation the XO was shown also acks the open ones of the same state after it (a new XO session would otherwise be given the state again), and a repeat that comes after that ack is acked as it is held back. The watch's own acks say so (`"by": "supersede"`, `"repeat"` or `"stale"`), so a state the watch itself acked away, in a round that may never commit, is never taken for one the XO handled. Another wake for the task is any wake or escalation given for it, of any reason: it makes every held-back state of the task news again. Worker reports (`decision`, `blocked`, `failed`, `done`), a turn ended without a report and hc's own error wake (each is its own event), permission cards, escalations of a card, a decision, a review or a verified done, `[breaking]` lines, the commander's words and relays are never held back. An agent's error the second mate escalates has reason `blocked`, so a second identical one with nothing new since is held back like any `blocked` escalation. The record is kept with the watch's cursor, as `@said:` lines beside its `@state:` lines: it commits when the cursor does, so a round whose cursor is never committed (a client home's gate round whose link dropped before the ack, [client-homes.md](client-homes.md)) leaves no record and the next round gives the same wakes again, and each cursor (the home's, each client's) has its own. A closed task's records leave the cursor at its next write.
- **Stale error escalations.** An escalation that is only an agent's error, for a task that has since been resumed or finished, is acked, not given. Only the second mate's fail-safe escalation of hc's error wake alone counts: reason `blocked`, summary `Auto-escalated (failed): <why> — hc: agent reported an error; ...`, its single item, which reads `<time> note: probe: hc: agent reported an error; ...` when the wake came from a probe's log line. One that carries anything else, such as a worker's decision, blocked report or question batched with the error, is always given. Resumed or finished means closed, in review or done, its agent working again, or a report, dispatch or revive in its log after the error, or a steer the agent took (a `prompt-received` after it). After the error is after the second the probe logged it in, when the summary carries that time (`<time> note: probe: hc: ...`), else after the escalation; before the escalation, a steer of the second mate's own is its handling of the error, which it gave up on, and not a resume. A steer is logged before it is typed, so one refused at a dialog or never confirmed resumed nothing.
- A fresh watch start still replays every open escalation, as a new XO session needs them, but gives two alike for one task once.

## Worker Ownership, Locking & Mechanical Authority Fence

- **Ownership:** While the second mate is live, it owns routine worker steers (nudges, thin-report bounces, cold-review rework, technical clarifications). The First Mate steers workers only to relay the commander's words or resolve an escalation.
- **Per-task locks:**
  - `tasks/<id>/.sm-lock` serializes second-mate runs per task while allowing up to `MAX_CONCURRENT` (default 3) distinct tasks in parallel.
  - `cmd_steer` holds `task_lock` on **all** backends during delivery.
  - **Optimistic preemption (`--if-unchanged <bytes>`):** Before spawning a judgment run, the daemon snapshots `events.log`'s byte size `N`. If the task closes, is accepted, or receives a commander/XO steer or new worker event before `steer --by second-mate --if-unchanged N` runs, `cmd_steer` aborts with exit 78 (`note: aborted stale steer`) so the commander always preempts an in-flight second-mate judgment.
  - Permission cards remain atomic first-answer-wins via `noclobber`.
- **Mechanical fence (`CHARTROOM_SECOND_MATE_RUN=1`):**
  - `bin/chartroom` refuses `accept`, `close`, `remove`, `new`, `dispatch`, `tell`, `relay`, `focus`, `permit grant|revoke`, `rule add|retire|permit`, `node`, `migrate-home`, and any attempt to impersonate `--by commander|xo|app`.
  - `permit answer --by second-mate` requires a currently live `--ruling <r-id>` and is limited to `once` or `deny` (never `always`). It re-evaluates the entire call through `lib/permit.jq` and allows answering when chartroom's policy allows the call as local work (`local:*`) or under the cited ruling's own structured permit rule (`chartroom rule permit`), **or** when the call is in `commander:unlisted` or `commander:elsewhere` with no forbidden class anywhere on the line **and** every program in the Bash command is on the explicit known-safe allowlist (read-only tools, plain shell/local file utilities, direct test runners, linters, formatters, and type checkers; or a safe file tool outside protected targets) — so a live standing ruling can cover it by judgment. **Unknown means forbidden**: any program not on the allowlist, any cloud/cluster/infra CLI (`aws`, `gcloud`, `az`, `kubectl`, `helm`, `terraform`, `pulumi`, `flyctl`, `vercel`, `redis-cli`, `docker`, `podman`, ...), any network client (`curl`, `wget`, `http`, `xh`, `nc`, `ssh`, `scp`, `rsync`, `tsh`, `rclone`, `WebFetch`, ...), any package publish/deploy/migration, any `mcp__*` or unknown tool, `guard:*`, `commander:secrets`, `commander:money`, `commander:controls` (including `crontab`, `launchctl`, `systemctl`, `at`, `chsh`, `defaults write`), `commander:outward`, **all** `commander:production` (including production reads) and `commander:flags`, `sudo`/remote machines, protected write targets (system dirs, shell rc/profile files such as `~/.zshrc`/`~/.bashrc`/`~/.bash_aliases`, `~/.gitconfig`, outside `.git/hooks`/`.git/config`, `~/bin` and `PATH` dirs, agent-config/Library/secrets dirs, and chartroom home outside the task's work roots — all compared case-insensitively), unreadable lines or external scripts, and precommand wrappers (`sudo`, `doas`, `env`, `exec`, `command`, `builtin`, `nice`, `nohup`, `time`, `timeout`, `gtimeout`, `setsid`, `xargs`, `caffeinate`, `noglob`, `nocorrect`, `stdbuf`) stay fenced and fast-escalate to the XO. *(Per commander ruling `r-9f49` on 2026-12-03, production — including production reads — stays fenced and goes to the XO; this supersedes the Stage 2 plan's earlier text allowing `prod-read` via the second mate.)*
  - A worker may not act as the second mate: `bin/chartroom` refuses a worker that runs with `CHARTROOM_SECOND_MATE_RUN=1`, signs a steer or an answer `--by second-mate`, or calls `second-mate ack|note|escalate|stop|start|run|service`, and the worker's permission hook denies those calls (`guard:self-answer`). chartroom tells a worker by `CHARTROOM_TASK` or a Claude ancestor started with a task's settings, as it does for `permit answer`; a worker with no permission hook that is not Claude and clears `CHARTROOM_TASK` is not caught.
  - In `shadow` mode (`CHARTROOM_SECOND_MATE_SHADOW=1`), **all** CLI write commands are refused.
  - **Multi-agent provider fallback & single-turn JSON judgment:**
    - Before each judgment run, the daemon walks `CHARTROOM_SECOND_MATE_AGENTS` (default `claude,codex,agy,grok`) and picks the first provider that is not out of usage (`! usage_agent_out <agent>`), installed (`agent_bin`), and signed in (`agent_login_why`).
    - If a provider fails mid-run with a runtime usage/rate-limit error, the daemon records the hit via `usage_record_hit_limit` and **immediately retries** on the next healthy agent in the chain before degrading to batch escalation (only escalating when all configured agents are exhausted or unavailable).
    - **Permit triage (all 4 agents) and fallback runs (`codex`, `agy`, `grok`):** Run in fast single-turn structured JSON mode under `CHARTROOM_SECOND_MATE_RUN=1` with no shell/Bash or write tool access (`claude -p --tools "" --strict-mcp-config --settings "$sm_settings" --max-turns 1` loads 0 built-in tools and 0 MCP servers; `codex exec --json -s read-only --ignore-user-config -c 'mcp_servers={}' -c features.shell_tool=false` disables user MCP servers and the shell tool while leaving only Codex's read-only built-in read capability because the CLI has no flag to drop non-shell read tools; `agy --output-format json --mode plan --sandbox` pairs plan/sandbox mode with a workspace deny-all `PreToolUse` hook; `grok -p --output-format json --permission-mode default --max-turns 1 --tools "" --disable-web-search --disallowed-tools ... --deny "Bash Edit Write Read Grep WebFetch MCPTool"` passes empty `--tools`, disables web search, and denies file/shell/MCP rules under `--max-turns 1` — Grok may still advertise a built-in read tool and stop with `stopReason: "max_turn_requests"` without emitting JSON, in which case `--max-turns 1` prevents using any result and the daemon treats it as no valid answer and falls back to the next configured agent). The daemon parses and validates the JSON `{"actions": [...]}` payload and executes each action itself via `bin/chartroom` under `CHARTROOM_SECOND_MATE_RUN=1`, so `second_mate_fence()` and `permit_cmd_answer()` enforce every rule uniformly regardless of which LLM answered. Disallowed or invalid actions (such as `always`, missing/retired rulings, cross-task cards, forbidden permit classes, or failed non-note actions alongside a note) are rejected and safely auto-escalated.
    - **Complex non-permit wakes on Claude:** Keep the existing multi-turn `claude -p` path with the `PreToolUse` sandbox (`second-mate/sm-settings.json` -> `chartroom second-mate hook`), allowing only read-only `Read`/`Glob`/`Grep` under the task dir/worktree (never `permits/` or `.env`) and plain `$CR_BIN` invocations (no shell chaining, pipes, or redirects).
  - If a judgment run errors, times out, exhausts all configured agents, or records no valid action on an actionable wake, the daemon **auto-escalates** so no wake is ever silently dropped.

## Service Lifecycle (Brain Placement)

The second mate always runs **on the brain** where the home lives (never on a client home).

```bash
# macOS LaunchAgent (dev.chartroom.second-mate.<home-name>) or Linux systemd user unit
chartroom second-mate service on
chartroom second-mate service status
chartroom second-mate service off

# Manual background start/stop fallback (nohup + service.pid)
chartroom second-mate start
chartroom second-mate stop

# Status, audit log, and escalations (also forwarded cleanly from client homes)
chartroom second-mate status [--json]
chartroom second-mate log [--since 24h] [--task <id>] [--kind <wake_kind>] [--json]
chartroom second-mate escalations [--all] [--json]
chartroom second-mate ack <es-id>...
```

- **macOS:** Writes `~/Library/LaunchAgents/dev.chartroom.second-mate.<home-name>.plist` with `RunAtLoad=true`, `KeepAlive={SuccessfulExit: false}`, `AbandonProcessGroup=true`, `ThrottleInterval=10`, `dirname($CR_BIN)` + login `PATH`, and `CHARTROOM_HOME`, logging to `$CR_HOME/second-mate/service.log` (rotated at 5 MB on start).
- **Linux:** Writes `${XDG_CONFIG_HOME:-~/.config}/systemd/user/chartroom-second-mate-<home-name>.service` with `Restart=on-failure`, `RestartSec=10`, `KillMode=process`, and `dirname($CR_BIN)` prepended to `PATH`.
- **Sweep:** `chartroom sweep --apply` recognizes a live `second-mate run` as a valid parent daemon so its `watch --role second-mate` child is never reaped as an orphan, while still reaping an orphaned watch if `second-mate run` died.

## Audit & App Visibility

- Every processed wake writes a JSON record to `$CR_HOME/second-mate/audit.ndjson` (timestamp, task, wake kind, mode, tier, agent, model, action, cited ruling, ref, duration, token usage, cost, outcome, note), and `chartroom doctor` / `chartroom second-mate status` expose the configured `CHARTROOM_SECOND_MATE_AGENTS` fallback chain and `CHARTROOM_SECOND_MATE_PERMIT_MODEL`.
- Per-task memory lives in `tasks/<id>/second-mate.md` and retry counters in `tasks/<id>/second-mate-state.json`.
- The chartroom app shows a **Second Mate** view (`#/second-mate`) with per-home live status, 24h counts, and recent decisions/rulings; tickets distinguish `The second mate` steers and `second-mate · ruling r-xxxx` permit answers from commander approvals; and a permission card the XO hands over states `"The XO left this one to you."` (the second mate's hand-overs go to the XO, not to the commander)
