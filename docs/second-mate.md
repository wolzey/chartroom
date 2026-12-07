# Second Mate

The **Second Mate** is an opt-in, per-home background service that handles routine crew wakes so the **First Mate (XO)** stays focused on talking with the commander and handling genuine decisions.

It is the second layer of a three-stage supervision stack:

- **Stage 1 (deterministic policy-from-rulings + audit attribution):** `chartroom rule permit` attaches narrow deterministic rules to live rulings in `rulings.log` (eliminating rule-shaped permission cards at 0 ms / $0), and `permit answer` / `permit audit` track attribution across `commander`, `app`, `xo`, `second-mate`, and `policy` (see `docs/permits.md`).
- **Stage 2 (this service):** Per-home daemon on the brain, filtered XO wake stream, fail-open liveness fallback with cursor rewind, worker ownership locks + optimistic preemption, mechanical authority fence, short fresh `claude -p` judgment runs, audit log, and app visibility.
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
| `CHARTROOM_SECOND_MATE_MODEL` | `opus` | Model for judgment runs |
| `CHARTROOM_SECOND_MATE_ROUTINE_MODEL` | same as `_MODEL` (`opus`) | Model for routine stall/nudge runs |
| `CHARTROOM_SECOND_MATE_HEARTBEAT` | `15` | Heartbeat interval in seconds |
| `CHARTROOM_SECOND_MATE_STALE_SECONDS` | `45` | Heartbeat staleness threshold before XO falls back to full stream |
| `CHARTROOM_SECOND_MATE_WATCH_STALE_SECONDS` | `180` (or `3 × STALE`) | Child-watch hang threshold (seconds without `[@tick]`) before restarting child watch |
| `CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS` | `120` | Seconds `watch --once` holds `[second-mate down]` so brief flaps/restarts recover without waking the XO |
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
| `[second-mate es-xxxx]` & `[second-mate down/back]` | No | **Always** | Escalations, verified `done`, and service health transitions. |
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
- On clean stop (`SIGTERM`), the daemon removes `heartbeat.json` and rings `bell_ring "" watch`.
- In `watch --once`, a transient `up -> down` transition is held for `CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS` (default 120 s) so a brief flap or service restart that comes back within ~2 min never wakes the XO twice (`[second-mate down]` + `[second-mate back]`). Breaking events, commander tells, relays, and escalations still wake immediately during the hold; once the outage lasts past the hold (or immediately in streaming `watch`):
  1. XO's watch emits `[second-mate down] service stopped or stale (last heartbeat <age> ago); watch fell back to the full stream`.
  2. **Cursor rewind:** XO's watch rewinds each open task's offset to `min(xo_off, sm_committed_off)` from `$CR_HOME/.watch-cursor.second-mate.committed` (which the daemon updates only **after** a wake batch is handled or escalated), replaying any event consumed right before a crash.
  3. **Open-permit rescan:** Any currently open, unescalated blocking permission card not already emitted in the rewind is emitted immediately.
  4. The app's `Pusher` hold (120 s) remains an independent backstop.
- On `down -> up`: XO's watch emits `[second-mate back] service running (pid <pid>); watch returned to filtered stream`.

## Worker Ownership, Locking & Mechanical Authority Fence

- **Ownership:** While the second mate is live, it owns routine worker steers (nudges, thin-report bounces, cold-review rework, technical clarifications). The First Mate steers workers only to relay the commander's words or resolve an escalation.
- **Per-task locks:**
  - `tasks/<id>/.sm-lock` serializes second-mate runs per task while allowing up to `MAX_CONCURRENT` (default 3) distinct tasks in parallel.
  - `cmd_steer` holds `task_lock` on **all** backends during delivery.
  - **Optimistic preemption (`--if-unchanged <bytes>`):** Before spawning a judgment run, the daemon snapshots `events.log`'s byte size `N`. If the task closes, is accepted, or receives a commander/XO steer or new worker event before `steer --by second-mate --if-unchanged N` runs, `cmd_steer` aborts with exit 78 (`note: aborted stale steer`) so the commander always preempts an in-flight second-mate judgment.
  - Permission cards remain atomic first-answer-wins via `noclobber`.
- **Mechanical fence (`CHARTROOM_SECOND_MATE_RUN=1`):**
  - `bin/chartroom` refuses `accept`, `close`, `remove`, `new`, `dispatch`, `tell`, `relay`, `focus`, `permit grant|revoke`, `rule add|retire|permit`, `node`, `migrate-home`, and any attempt to impersonate `--by commander|xo|app`.
  - `permit answer --by second-mate` requires a currently live `--ruling <r-id>` and is limited to `once` or `deny` (never `always`). It re-evaluates the entire call through `lib/permit.jq` and allows answering when chartroom's policy allows the call as local work (`local:*`) or under the cited ruling's own structured permit rule (`chartroom rule permit`), **or** when the call is in `commander:unlisted` or `commander:elsewhere` with no forbidden class anywhere on the line **and** every program in the Bash command is on the explicit known-safe allowlist (read-only tools, plain shell/local file utilities, direct test runners, linters, formatters, and type checkers; or a safe file tool outside protected targets) — so a live standing ruling can cover it by judgment. **Unknown means forbidden**: any program not on the allowlist, any cloud/cluster/infra CLI (`aws`, `gcloud`, `az`, `kubectl`, `helm`, `terraform`, `pulumi`, `flyctl`, `vercel`, `redis-cli`, `docker`, `podman`, ...), any network client (`curl`, `wget`, `http`, `xh`, `nc`, `ssh`, `scp`, `rsync`, `tsh`, `rclone`, `WebFetch`, ...), any package publish/deploy/migration, any `mcp__*` or unknown tool, `guard:*`, `commander:secrets`, `commander:money`, `commander:controls` (including `crontab`, `launchctl`, `systemctl`, `at`, `chsh`, `defaults write`), `commander:outward`, **all** `commander:production` (including production reads) and `commander:flags`, `sudo`/remote machines, protected write targets (system dirs, shell rc/profile files such as `~/.zshrc`/`~/.bashrc`/`~/.bash_aliases`, `~/.gitconfig`, outside `.git/hooks`/`.git/config`, `~/bin` and `PATH` dirs, agent-config/Library/secrets dirs, and chartroom home outside the task's work roots — all compared case-insensitively), unreadable lines (other than the confined ones below) or external scripts, and precommand wrappers (`sudo`, `doas`, `env`, `exec`, `command`, `builtin`, `nice`, `nohup`, `time`, `timeout`, `gtimeout`, `setsid`, `xargs`, `caffeinate`, `noglob`, `nocorrect`, `stdbuf`) stay fenced and fast-escalate to the XO. *(Per commander ruling `r-9f49` on 2026-12-03, production — including production reads — stays fenced and goes to the XO; this supersedes the Stage 2 plan's earlier text allowing `prod-read` via the second mate.)*
  - **Unreadable but confined cards are the second mate's to judge.** A Bash card for a line the policy cannot fully read (a heredoc, `$(...)`, an unresolved `cd` or variable) goes to a judgment run instead of fast-escalating when `second_mate_may_judge` in `lib/permit.jq` holds (commander ruling `r-6542`, 2026-12-06). That needs all of these:
    - **Run in the task's places.** The card's own cwd is inside the task's worktree, task folder or scratchpad. A card run elsewhere is refused as the fence always refused it ("command runs outside the task's work roots"), whether the policy reads the line whole or not: a system folder counts (Homebrew's `/usr/local` and `/opt/homebrew` are the commander's to write on a Mac, so `prettier --write src` or `pytest -q` there would write or run outside the roots). So is a script or binary run from outside them. Neither counts as the part the policy cannot read; a `cd` the line cannot follow (`cd "$S"`) does.
    - **Confined.** Every path the policy can place (`cd` targets, redirect targets, file arguments, the scripts it runs) is inside the task's worktree, task folder or scratchpad (for this rule any temp directory, `/tmp`, `/private/tmp`, `/var/folders`, which other tasks share too), or is a plain read of a system directory. Nothing is in chartroom's home outside the task's own folder and worktree, and nothing the line names where the policy cannot place it holds one of chartroom's records, a worker's controls, a protected file or git's own files (`permits/`, `meta.json`, `.git/`, `.zshrc`, `.gitconfig`, `.ssh/`, `.aws/`, a `hooks` directory, `git rev-parse --git-common-dir`, ...). The records are every name chartroom writes below its home: its folders, its files (`focus.json`, `rulings.log`, `snoozes.ndjson`, ...), its dotfiles and locks (`.changed`, `.park-ref`, `.push`, `.live-ruling-rules.json`, `.lock`, `run.lock`, ...), a task's (`messages/`, `artifacts/`, `plan.md`, `comments.ndjson`, `events.spool`, ...), the second mate's (`audit.ndjson`, `heartbeat.json`, `xo-consumed.tsv`, ...), and in `permits/` a task's cards and their answers (`p-<id>.json`, `.answer.json`, `.late.json`, `.escalated.json`), `grants.json`, `always.ndjson`, `pre/` and `rulings.ndjson`. A test derives these names from the source (every literal path part after the home, or after a helper that prints a path in it) and from a live home, and fails when the list misses one. That is read from every word holding a `$X` or `$(...)` (blanks inside too: `cp a "$(dirname "$PWD")/permits/t/p.json"`, which also counts as a write the line cannot place, as does such an operand of any command that writes its operands, `mktemp` and the formatters included); from the chain of `cd` operands after a `cd` it cannot follow (`cd -`, `pushd +N` and a bare `pushd`, which go back along the directory stack, too), alone and joined with each later relative word (`cd "$X"; cd .aws; cat credentials`, `cd "$X"; cat meta.json`); and from each of those with the values the line gives its own variables put in (`D=.../permits; cp a "$D/x"`, `for t in permits; do ... "$X/$t/x"`; more than 20 values for one variable refuses the widening). None of those names climbs: no `..` (`cd ../../..` after a lost `cd`, `"$(git rev-parse --show-toplevel)/../.."`, `$(realpath ..)`, `U=../..; cd "$X/$U"`), no `$(dirname ...)`, no `${X%...}` whose pattern holds a `/` (`${PWD%/*}`, `${PWD%"${PWD##*/}"}`), no substitution or substring of `$PWD` or `$OLDPWD` (`${PWD/this/other}`, `${PWD:0:20}`) and no zsh `:h`, since from the worktree `..` holds the other tasks' worktrees and `../../..` is chartroom's home. A write target or `cd` operand holding a parameter operator or a zsh modifier (`"${HOME:-/u/me}/bin/git"`, `"${CHARTROOM_HOME:?}/x"`, `"${HOME-}/x"`, `"${OUT:=/u/me/bin}/git"`, `"${f%.txt}.bak"`, `$HOME:a`) refuses the widening: the policy puts in only a plain `$X` or `${X}`, so such a word is text it cannot place, and its value or default may be chartroom's home or a protected place. So does a value the line gives a variable through one (`D="${CHARTROOM_HOME:?}"; cd "$D"`, `export D=...`, `printf -v D ...`, a loop's `"${HOME:-/u/me}/bin"`), and a `${D:=...}` anywhere on the line, which assigns one. An operator in any other word (`echo "${X:-none}"`) is fine. A path it cannot place does not by itself stop the card. A write target it cannot place (any with a variable or substitution in it, even after a fixed prefix such as `/tmp/$OUT`) does, if the line also names a path outside the roots.
    - **Safe programs only.** Every program is on the known-safe allowlist above, or is a `gh` read (`gh run view`, `gh api` with no write method or field; never a `download`). A program named by a variable (`$G pr merge`), a script run by its path (`$S/probe.sh`), inline code (`python3 -c`, an interpreter's heredoc) and a substituted verb (`git $(echo push)`) still escalate. There is no wrapper, no shell, `source`, `eval` or `xargs`, and no `git -c`, `GIT_*` or other execution-altering variable. Nothing on the line, read or hidden, sets a browser, pager or editor that a program runs for it (`BROWSER`, `GH_BROWSER`, `PAGER`, `GH_PAGER`, `GIT_PAGER`, `MANPAGER`, `EDITOR`, `VISUAL`, `GH_EDITOR`, `GIT_EDITOR`, `GIT_SEQUENCE_EDITOR`, `GH_FORCE_TTY`), or the config that may name one (`GH_CONFIG_DIR`, `XDG_CONFIG_HOME`, `HOME`), whether as a prefix, an `export`, a `read` or a loop's variable: `BROWSER=/tmp/b.sh gh run view 1 --web` runs `b.sh`. `gh run view 1 --web` with none set opens the commander's own browser and stays judged.
    - **Not outward or destructive.** No push, publish, deploy, delete, HTTP write, gh write, other machine, secrets, money or controls, and nothing deletes, moves or unlinks a path the line cannot place: `mv "$S" ...`, and `ln -f`/`ln -sf`, `cp -f`/`--remove-destination` and `tar` given `--remove-files`, `--recursive-unlink`, `--unlink-first`/`-U` or `--delete`, which unlink first. No `ln` links to or from a place it cannot place, and no `tar` option runs a script (`-F`, `--info-script`, `--new-volume-script`, `--rmt-command`).
    - **No file the line writes from its own text is run.** A line that writes a file from its own text and also runs a program that runs or loads files escalates, whatever the file holds (`sm_runs_text_file`): the policy cannot read what that program will run, so a push, a gh write, a forged card answer or a `chartroom` call could hide there. The text may come from a heredoc, a here-string, a process substitution (`bats <(printf ...)`), a command's output into a file (`printf '@test x {...}' > "$S/t.bats"`, `date '+...' > f`, a group's or loop's `{ ...; } > f`; not `/dev/null`), `tee`, `tar`, or a copy of the line's own input (`cp /dev/stdin`, `-`, `/dev/fd/N`, glued too: `-c/dev/stdin`, `--config=-`). A test runner's own report is not such text, and a formatter's or linter's output counts only when another program on the line runs files (`printf ... | shfmt > "$S/t.bats"; bats "$S/t.bats"` escalates; `shellcheck lib/x.sh > "$(mktemp)"` and two `bats` runs into logs stay judged). The programs are every test runner, linter, formatter and checker on the safe list, and `python -m` any of them: a test runner runs its files (pytest finds a `conftest.py` in the cwd), and the others may load a config or plugin file as code (`eslint.config.js`, `.rubocop.yml`'s `require`, mypy's plugins). This also escalates a line that writes a probe with a heredoc and runs an unrelated test (`cat > "$S/probe.sh" <<'EOF' ... EOF; bats test/permit.bats`), and one that adds a note to its own log (`echo done >> "$S/bats.log"`).
    - **Never carried by the hidden part.** The whole line holds none of these words (`sm_outward_text`), and no escaped or decoded text. It is read twice: with its quotes and backslashes taken out (`p\ush`, `"pu""sh"`), and with each backslash escape read as a space (`printf '@test x {\nrm -rf ~\n}'` writes `rm` at the start of a line, which the first reading would glue to the `n`); and both again with each backslash-newline taken out, as a shell running a written file joins the lines (`git pu\` then `sh` on the next line is `git push`). A program's name matches in any case: macOS's disk runs `RM` as `rm`, and `Curl`, `AWS` and `RSYNC` too. The words:
      - `push`, `publish`, `unpublish`, `deploy`, `delete`, and a delete by its program: `rm`, `rmdir`, `unlink`, `shred`, `truncate`, `rmtree`, `rimraf`, `rmSync`, `rmdirSync`, `unlinkSync` (so any `rm` on the line escalates it, a readable one too);
      - an HTTP write: `POST`, `PUT`, `PATCH`, `DELETE` (or `-X`/`--request`/`--method` with one), a long data or upload flag (`--data...`, `--form`, `--upload-file`, `--json`, `--post-...`, `--body-...`), or, when `curl` or `wget` is on the line, a short one (`-d`, `-F`, `-T`, `-K`, alone, clustered or glued: `-sd @f`);
      - a gh write (`gh pr create`, `gh api ... -f`, ...), with gh's options before its noun or its verb (`gh -R acme/widgets pr merge 5`, `gh pr --repo=acme/widgets close 5`, `gh --hostname ghe.example.com api ... -f`); `gh auth token` is read the same way;
      - another machine: `ssh`, `scp`, `sftp`, `mosh`, `nc`, `ncat`, `netcat`, `socat`, `telnet`, `ftp`, `rsync`, `rclone`, `kubectl`, `helm`, `terraform`, `tofu`, `pulumi`, `ansible`, `ansible-playbook`, `aws`, `az`, `gcloud`, `gsutil`, `doctl`, `flyctl`, `heroku`, `vercel`, `netlify`, `wrangler`.

      Read the same two ways, the whole line also names no secret (`sm_secret_text`): a secret's path as the worker's own check reads one (`.env`, `.ssh/`, `id_ed25519`, `.aws/credentials`, `.netrc`, `.npmrc`, a `.pem`, ...), a credentials directory (`.aws`, `.azure`, `.gnupg`, `.kube`, `.docker`), `.git-credentials`, `.pgpass`, gh's `hosts.yml`, or a command that prints a token (`gh auth token`, `gh auth status -t`).

      So a heredoc body that deletes, posts or reaches another machine escalates even when nothing on the line runs it, and a file the line writes and runs escalates for the rule above whatever it holds. What is left to these words is text the line writes but does not run, and the rest of the line. A word split or built at run time (`git "$(printf pu)sh"`) or a library call by another name (`shutil.move`) is not a word this reads: the commander accepted that the second mate's own judgment covers those (r-6542). A later line that runs a file this one wrote is checked on its own.
    - **Nothing runs a value as code.** A value can hold code: kept as data on the line (`X='a[$(rm -rf ~)]'`) or read at run time (a file, or a command's output such as `date +'a[$(cmd)]'`). So the line has no place where the shell runs what a value holds: no arithmetic (`$((...))`, `((...))`, `$[...]`), no array subscript or substring offset holding a name (`${a[$i]}`, `${x:$n}`, `${@:$n}`, `${a[@]:$n}`), no `[[ ]]` comparison and no `-v` test, no indirect `${!X}`, no variable name taken from a value or set to a special one (`read "$n"`, `declare "$n=1"`, `printf -v "$n"`, `read PATH`, `for PS4 in`), no `declare -i`/`-n`, no prompt variable (`PS4` runs its `$(...)` under `set -x`), no zsh `read -t "$n"` (its timeout is an arithmetic), no zsh `${(e)X}`, `${~X}` or `$~X`, no bash `${X@P}`, and no quoted heredoc holding a `$(...)` or backtick that a command other than `cat` or `tee` reads. (`let`, `trap` and an array's compound assignment such as `a=([$n]=1)` run a value too; they are not on the safe list, so such a line escalates for that.) A `$(...)` kept as data that nothing runs is fine: a probe script a quoted heredoc writes with `cat`, or a `grep` pattern in single quotes.

    Only the fence's refusals of an unread line (its unread class, its unresolved paths, its unreadable reason) give way: network clients, chartroom-home paths, protected write targets, wrappers, command runners (`find -exec`, `git rebase --exec`), production variables and remote database URIs still escalate it. An error inside the predicate only refuses the widening, and a Bash verdict that carries no classes (the policy's fallback for an error it caught) is refused outright. When the predicate leaves an unread line to the fence, the fence's refusal says why (`(second mate check: ...)`). The second mate then answers such a card `once` under a live ruling or escalates it, as with any card. The rule changes only who answers a card: the worker's verdicts (allow, card, deny) are unchanged.
  - A worker may not act as the second mate: `bin/chartroom` refuses a worker that runs with `CHARTROOM_SECOND_MATE_RUN=1`, signs a steer or an answer `--by second-mate`, or calls `second-mate ack|note|escalate|stop|start|run|service`, and the worker's permission hook denies those calls (`guard:self-answer`). chartroom tells a worker by `CHARTROOM_TASK` or a Claude ancestor started with a task's settings, as it does for `permit answer`; a worker with no permission hook that is not Claude and clears `CHARTROOM_TASK` is not caught.
  - In `shadow` mode (`CHARTROOM_SECOND_MATE_SHADOW=1`), **all** CLI write commands are refused.
  - Judgment runs use a `PreToolUse` sandbox (`second-mate/sm-settings.json` -> `chartroom second-mate hook`) allowing only read-only `Read`/`Glob`/`Grep` under the task dir/worktree (never `permits/` or `.env`) and plain `$CR_BIN` invocations (no shell chaining, pipes, or redirects).
  - If a judgment run errors, times out, hits Claude usage limits, or records no action on an actionable wake, the daemon **auto-escalates** so no wake is ever silently dropped.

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

- Every processed wake writes a JSON record to `$CR_HOME/second-mate/audit.ndjson` (timestamp, task, wake kind, mode, tier, model, action, cited ruling, ref, duration, token usage, cost, outcome, note).
- Per-task memory lives in `tasks/<id>/second-mate.md` and retry counters in `tasks/<id>/second-mate-state.json`.
- The chartroom app shows a **Second Mate** view (`#/second-mate`) with per-home live status, 24h counts, and recent decisions/rulings; tickets distinguish `The second mate` steers and `second-mate · ruling r-xxxx` permit answers from commander approvals; and a permission card the XO hands over states `"The XO left this one to you."` (the second mate's hand-overs go to the XO, not to the commander)
