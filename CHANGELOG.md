# Changelog

All notable changes to chartroom. Versions follow SemVer. Before 1.0, minor versions may
change CLI flags. The event-log line format, the brief protocol, and `meta.json` `schema` 1
are stable from 0.1.0.

## [Unreleased]

### Removed
- **The permission broker.** Chartroom no longer intercepts a worker's tool calls or holds one on a permission card. A worker runs under its agent's own permission and sandbox mode. This supersedes every permission-card, grant and `permit` entry below and in earlier versions.
  - Gone: `lib/permit.sh`, `lib/permit.jq`, `lib/agy-permit.jq`; the blocking `PreToolUse`, `PermissionRequest` and `PermissionDenied` hooks; the `permits/` card queues; the push hold on cards; the second mate's card triage; grants; the steer merge token; the app's permission card and its `permit` action; `docs/permits.md` (what still applies is in `docs/sandbox.md`).
  - `chartroom permit …` and `chartroom rule permit …` stop with a line saying so. `chartroom new --grant` is accepted and ignored with a warning. `chartroom steer --allow-merge` is refused. `chartroom rule list --json` no longer carries a `permit` key.
  - A ship task's brief no longer lists default grants (`CHARTROOM_DEFAULT_GRANTS`): what a task may do outward is what the XO writes under Authority.
  - Kept: the pattern-kill guard (`chartroom hook <id> guard`) for Claude, Codex, agy and Grok, which refuses `pkill`, `killall` and a `kill` fed by `pgrep`, `pidof` or `ps | grep` at once, never waits, and wakes no one. The hook names older settings files use (`pre-bash`, `pre-tool`, `agy-pre-tool`) run that guard only; `permission` and `denied` do nothing.
  - Kept: Claude Code's OS sandbox block (`CHARTROOM_CLAUDE_SANDBOX`), the prompt-received and notify hooks, and the trust dialog handling.
  - Homes from before work unchanged: a `permits/` folder, `permit:` lines in `events.log`, the store's permit rows, and `CHARTROOM_DEFAULT_GRANTS`, `CHARTROOM_PERMIT_*` or `CHARTROOM_SECOND_MATE_PERMIT_MODEL` in a `config` are tolerated and ignored. A `permit:` line no longer changes a task's state or wakes the XO.
  - A brain accepts and drops a `permits` push or a `permit-sync` from a device on an older version. Update the brain and its devices together.

### Changed
- **Lean chartroom: faster commands, lighter scouts, opt-in reviews, timed waits.**
  - **Quick scouts.** A scout answers in its `done` event (a headline plus `--detail`) and writes no `report.md` and no page. `chartroom new --report` asks for both. The second mate and the XO's verify step accept a solid `done` with no report from such a scout.
  - **Scouts in the main checkout.** A scout gets no worktree when the project's main checkout is clean (nothing modified, staged or untracked) and at the task's base: it runs there, read-only. The checkout is never recorded as the task's worktree, so `close`, `close --discard`, `stop` and `sweep` do not remove or clean it. A checkout with uncommitted work, mid-merge or mid-rebase, or not at the base is left alone and the scout gets a worktree; so does `new --worktree`, and every scout with `CHARTROOM_SCOUT_CHECKOUT=worktree`. A clean checkout that is only behind its own upstream, the task's base, is fast-forwarded first and the log says so (`CHARTROOM_SCOUT_FF=off`: never). Claude's sandbox denies writes to a shared checkout, and a `done` that leaves it changed is noted.
  - **Local cold reviews are opt-in.** `CHARTROOM_REVIEW_NON_CLAUDE` now defaults to `off`. Set it to `opus` in a home's config to gate every new Codex, agy and grok ship task as before, or pass `chartroom new --review` for one ship task.
  - **Waits are bounded and a silent stop is rechecked.** A `waiting` event with no UTC time now wakes the XO after `CHARTROOM_WAITING_MAX_MINUTES`, default 10 (was 120), and `chartroom event` says so when a wait names no time. A worker that stops without reporting, and is still stopped and silent `CHARTROOM_SILENT_RECHECK_MINUTES` (10) later, wakes the XO once more as `waiting overdue`. A `waiting` event no longer resets the second mate's nudge cap. Briefs tell workers to finish rather than wait, and never to loop, sleep or poll.
  - **Claude's advisor tool is off for workers.** A worker's settings file sets `CLAUDE_CODE_DISABLE_ADVISOR_TOOL=1`, whatever the machine's `advisorModel`. `CHARTROOM_CLAUDE_ADVISOR=on` turns it back on.
  - **Faster `status`, `board`, `show`, `todo` and `artifact list`.** Artifacts are read with one `jq` (paths passed as arguments, so any character in a path is safe), every task's record is read once per command, and the search for which open tasks name each other runs once with ripgrep when it is installed (`CHARTROOM_RG=off`: grep, as before). On a 547-task home: `status` 30.4s to 7.8s, `board` 34.5s to 16.9s, `show` 11.3s to 4.0s, `artifact list` 4.5s to 0.2s, with identical output.
  - **`chartroom new` does not wait on `git fetch`.** A repository fetched within `CHARTROOM_FETCH_FRESH_SECONDS` (300) is not fetched again; otherwise the fetch runs in the background and `dispatch` cuts the work from what it brought, waiting up to `CHARTROOM_FETCH_WAIT_SECONDS` (20) for it. With a 3-second fetch, `new` took 3.5s and now takes 0.3s.
  - **A task that stays on this machine reads no other machine at dispatch.** Its placement line names this machine only, with the reason it stays, and this machine's probe skips the tool and sign-in checks the task does not need. A pinned `dispatch --dry-run` went from 14.3s to 3.8s.
- **Direct-to-desk permission escalation and second-mate local judgment:**
  - Added `CHARTROOM_PERMIT_ESCALATE_DIRECT` (`desk|xo`, defaulting to `desk` when `CHARTROOM_SECOND_MATE=on`, else `xo`). In `desk` mode, `chartroom permit escalate --by second-mate` writes `p-xxxx.escalated.json` with `direct_desk: true` and skips emitting `[second-mate es-xxxx] ... (permit)` wakes to the main session while keeping `guard:self-answer` tampering as a `--breaking` alert to both the desk and the main session, and keeping open cards passively visible in `chartroom status` and `chartroom permit ls`.
  - Updated `lib/route.jq`, `lib/app/snapshot.jq`, `lib/lanes.jq`, `lib/app/server.py`, and `app/src/needs.js` so permission cards with `escalated.direct_desk == true` surface immediately on the App Desk (`Needs me`) and trigger Web Push without the 120 s hold (while legacy second-mate escalation records without `direct_desk` still keep the hold).
  - Updated `permit_card()` and `permit_second_mate_forbidden()` to pass the card's actual `scratchpad_dir` into policy evaluation and allow routine task-confined `commander:elsewhere` / `commander:unlisted` local commands (such as `sed -i`, `awk`, `git commit`/`rebase`, `pnpm`, `grep`, `cat <<EOF`, `python3` in the worktree/scratchpad, and loopback `nc -z localhost`) to reach second-mate judgment instead of fast-escalating, while keeping hard fast-escalation for `guard:*`, `commander:secrets`, `commander:money`, `commander:controls`, `commander:production`, `commander:flags`, `commander:outward`, cloud/cluster/infra CLIs, non-local network clients, unknown programs/tools, precommand wrappers, explicit write targets outside the task's work roots, protected write locations, and access inside `$CR_HOME` outside the task's own work roots.
  - Updated `templates/second-mate-prompt.md` and `docs/second-mate.md` with clear guidance for judging routine local commands and direct-to-desk escalation routing.

### Fixed
- **Briefs name plain commands for GitHub.** Claude's sandbox lets `gh` and `git push` reach GitHub only when the whole call is that one command, and no brief said so: a loop over `gh api`, or a chain ending in `git push`, failed or stopped at a prompt that woke the XO. Every brief now says to run them bare. A ship or joined brief names the ones pull request work uses, and says that a merge is only the exact one the XO named (`gh pr merge <n> --match-head-commit <sha>`). A cold reviewer is told to read code with its own tools or one literal command per call. None of it widens what a task may do: that is still its Authority section.
- **A worker's own Chrome no longer raises keychain dialogs.** `artifact pdf` always passed `--use-mock-keychain --password-store=basic`; a worker or reviewer that started Chrome itself was never told to, and under a temporary HOME macOS put a "Keychain Not Found" dialog on the commander's screen at every start. Every brief (ship, scout, joined, cold review) now says to pass both flags and a throwaway profile, and a test fails on any headless browser started in this repository without them.
- A guest task on an enrolled node keeps its own folder. The card records the worker's worktree, task dir, scratch, and home. The second mate uses that pair only when the task dir is `*/.local/state/chartroom/node/guests/<home>/tasks/<id>` and the worktree is `worktrees/<project>/<id>` or `<project>/.worktrees/chartroom_<id>`. A card for one task does not cover another task's folder. Bare `~/.local` and `~/.local/bin` stay protected, and a ruling root of that guest folder is accepted. A path with another `/.local/` before `state/chartroom/node/guests` is not that folder.
- `chartroom steer` with `--allow-merge` is a `guard:self-answer` deny, including a detached call that clears the worker mark. A plain steer with a message is not.
- `gh pr edit`, `gh pr ready`, and a PATCH of a pull request trust a pull-request number the task record names. A POST of a review is `comment-pr` for that same number, and `event=COMMENT` submits it. `event=APPROVE` and `event=REQUEST_CHANGES` stay cards.
- A lease push needs an explicit refspec. `--body-file -` and `-F -` stay cards.
- **Second mate Stage 2 follow-ups and flap mitigation:**
  - Retry-card answers (`permit_tell_worker`) now reach busy workers without `--if-unchanged` preemption once `permit_write_once` wins, escalate to the XO if steer delivery fails, and routine policy-allowed calls no longer falsely abort normal `--if-unchanged` steers.
  - Steered `command`/`headless` workers and `review_kick` cold-review launches spawn detached (`setsid` + double-fork), with `AbandonProcessGroup=true` (LaunchAgent) and `KillMode=process` (systemd) so service stops, timeouts, and watch restarts do not kill workers or in-flight cold reviews.
  - Hardened the second-mate mechanical fence (`exec_env_var` covers `GIT_*`/`LD_*`/`DYLD_*`/`HOME`/`XDG_CONFIG_HOME` across `export`, `declare`, `printf -v`, `read`, `mapfile`, `readarray`, and `set -a`/`set -o allexport`; write-target protection includes `~/.bash_aliases`/`~/.zsh_aliases`/`~/.shrc`; sandbox hook denies dotfile/secret globs, `*.env` reads, and mismatched `chartroom` binaries on `PATH`).
  - Replaced check-then-remove stale-lock recovery for symlink locks (`.sm-state.lock`, `.committed.lock`, `.audit.lock`, `.sm-lock`) with `flock`-serialized atomic `rename(2)` takeover (including reused PIDs owned by another user).
  - Reduced loaded-host flapping: raised default `CHARTROOM_SECOND_MATE_WATCH_STALE_SECONDS` to `180` s (with mid-round `[@tick]` heartbeats) and added `CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS` (default `120` s) so `watch --once` holds transient `[second-mate down]` flaps that recover within ~2 min without double-waking the XO.
- **Claude Bash sandbox follow-ups.** A refused sandbox dies in the launcher shell before argv is built, so the worker does not start with an empty settings path. Excluded Bash is `chartroom event`, `artifact add` and `attachment add` (bare name and absolute binary; a leading `NAME=value` is judged as excluded) plus `git push`, `git fetch`, `git pull`, `git ls-remote` and `gh`, and those lines take the unsandboxed verdict. The worker has `CHARTROOM_HOME` in its environment. Claude's excludedCommands still match only a Bash call that is exactly those commands. A line that contains one of those heads anywhere (a chain, env, `git -C`, or a redirect) is not thinned: the policy uses the unsandboxed verdict. Writes to a worktree gitfile, `commondir`, `gitdir`, and `config.worktree` are on denyWrite and still card while sandboxed. The worktree's `.claude` directory and `.mcp.json` are on denyWrite. Headless Codex and a herdr pane export `CHARTROOM_HOME` before the agent starts. Git that deletes shared refs, the stash, or objects outside the worktree still cards while sandboxed, as do `git filter-branch`, `git filter-repo`, `bfg`, `git symbolic-ref`, `git maintenance`, `git branch -c` and `-C`, and `git credential` with `git credential-*`. `rm`, `mv`, `truncate`, and `find -delete` card when the line names `--git-common-dir`, `GIT_DIR`, `.git/objects`, or `.git/refs`. A scratch `rm` does not. Read-only reflog and notes show do not, while a plain `git gc` does, because gc prunes by default. An unsandboxed worker still cards every `update-ref`, `reflog`, `gc`, `prune`, `replace` and `notes`. allowWrite inside the git common dir is the object store, this worktree's git dir, and this task's branch ref, its lock file, and its reflog. It does not include `refs/heads/main`, `packed-refs`, or another worktree's directory. A readable write under the shared git directory, other than this worktree's own git dir and its own branch ref, still cards. `failIfUnavailable` is set whenever the block is written, including `auto`. `network.allowedDomains` lists ten package-download and read hosts (`registry.npmjs.org`, `registry.yarnpkg.com`, `pypi.org`, `files.pythonhosted.org`, `proxy.golang.org`, `sum.golang.org`, `static.crates.io`, `index.crates.io`, `objects.githubusercontent.com`, `raw.githubusercontent.com`). `github.com`, `crates.io` and `rubygems.org` are not defaults. `CHARTROOM_SANDBOX_ALLOW_DOMAINS` appends hostnames, and `none` omits the key. A host that is not listed asks, which reaches a permission card. Omitting the key is not a silent deny. A sandboxed `git "$V"` or `git -c alias.*` cards. A non-Bash tool whose `command` is not a string is judged instead of crashing the policy. `~/.ssh`, `~/.config/gh`, `~/.netrc`, `~/.git-credentials`, `~/.config/git/credentials`, `~/.gnupg`, `~/.vault-token`, `~/.claude/.credentials.json`, `~/.config/op`, `~/.cargo/credentials`, `~/.cargo/credentials.toml`, `~/.gem/credentials` and `~/.yarnrc.yml` stay on `denyRead`. That denies those files. It does not block the macOS keychain. The Linux probe runs `bwrap --ro-bind / / --unshare-net --proc /proc true`. `git push` and `gh` already run outside the sandbox. The task's second-mate control files are denyWrite, cargo writes are limited to the registry and git checkouts, and a missing tool's cache directory is not created. Thin mode stays off when another Claude settings file widens the sandbox (a non-empty `sandbox.excludedCommands`, `sandbox.filesystem.allowWrite`, or `sandbox.network.allowedDomains`, or a `permissions.allow` entry of `Edit(` or `WebFetch(`, including a file that cannot be read or is not JSON). `auto` launches without the block and records which file. `on` refuses the launch. A sandboxed `git fetch` or `git pull` that passes `--update-head-ok` or `-u`, `--prune` or `-p`, the remote `.`, or a refspec containing `:` or starting with `+` cards, because those commands run outside the sandbox. Ordinary `git fetch origin` and `git pull` stay excluded. `registry.npmjs.org` and `registry.yarnpkg.com` stay allowed for installs. A sandboxed launch withholds `~/.npmrc`, `NPM_TOKEN`, and `NODE_AUTH_TOKEN`. A sandboxed excluded `git fetch`, `git pull`, `git ls-remote` or `git push` that passes `--upload-pack`, `--receive-pack`, `--exec`, `-c`, `--config-env`, `--git-dir` or `--work-tree`, names a filesystem path or a `file://` remote, or is not running in the worktree, cards. Ordinary `git fetch origin`, `git pull --ff-only origin main` and `git ls-remote origin HEAD` from the worktree do not. `git -C` is not that card. A bad domain list fails the launch before argv is built. A node dispatch sends the resolved `on` or `off` and whether `auto` was asked for. The guest does not probe again. When `auto` was asked for and the probe was ok, widening Claude settings launch without the block and record which file. Explicit `on` still refuses.

### Added
- **`CHARTROOM_REVIEW_AGENTS`: whose work a home's cold reviews gate.** The list was fixed at Codex, agy and grok; it is now a setting with that default, so nothing changes until a home sets it. With `CHARTROOM_REVIEW_NON_CLAUDE=opus`, `CHARTROOM_REVIEW_AGENTS="codex grok"` stops gating agy. `chartroom move` and a re-dispatch onto another agent read the same list. `new --review` still gates its one task whatever the agent. `doctor` has a `review:` line (`review` in `--json`) with both settings, and names an entry that is no agent.
- **Finished hc workers that cannot park are released, and dead hc terminals are ended.** An agy, grok or Codex worker never parks (nothing resumes it), so one that had reported sat in RAM until its task closed, and the shell Herdr's keep leaves in place of a dead agent stayed in `hc ls` for good.
  - **Release.** A finished hc worker (`review`, `done`, `failed`, or stopped without reporting) that cannot park and has been at rest for `CHARTROOM_PARK_AFTER_MINUTES` (default 60; `0` off) is released: its screen goes to `pane.log`, its terminal ends (`hc kill`, `hc rm`), and its worktree, branch, commits, `report.md` and record stay. Also a Claude worker with no session id or transcript. The watch does it in its idle-park pass, and so do `sweep --apply` and `chartroom park --due`.
  - **Never** a worker mid-turn, blocked at a dialog, waiting, at a decision or blocker, prompted since its turn ended, running a tool command, on screen in Herdr, joined, or on another machine.
  - **It is not lost.** Meta `released` and `note: released (...)` are written before the terminal ends. `status` reads `live: stopped`, the watch wakes nothing, and `steer` and `attach` say it was released and that `chartroom dispatch <id>` starts a fresh worker. `dispatch` clears the record.
  - **Dead shells.** A task's terminal that hc turned into a shell is ended once the task's log is as old as the grace, unless a command runs in it or it is on screen. A worker lost mid-task keeps reading `gone`.
  - **`sweep` reads hc.** `sweep --apply` also ends hc terminals no worker runs in any more: a closed task's, and a shell under a terminal its task no longer records. Only terminals on this machine that carry this home's labels and name one of its tasks. It does so before it kills processes, so a terminal ends through hc and keep has nothing to replace. The plan carries `releasable` and `hc_strays`; a session that this sweep releases is no longer raised as needing a human.
- **A dispatch queues when every machine is full, and starts by itself when one has room.** `chartroom dispatch` used to be refused when every machine that could run a task was at its CPU or memory limit, and nothing tried it again. ([the queue](docs/multi-machine.md#5-placement))
  - **Queued, not refused.** The task's state is `queued`, `dispatch` prints `queued: <id> waits for a machine (...)` and **exits 0** (it exited 1). `--no-queue` refuses for one call and `CHARTROOM_QUEUE=off` for a home, both exactly as before. A script that read exit 0 as "a worker runs" should read the first word.
  - **Started with no one asking.** The app server runs a pass over the queue when a device's heartbeat arrives and once a minute while a task waits; the watch does where no app server runs; `close`, `stop`, `node limits` and `set node=` ask for one. A pass is the ordinary dispatch of each waiting task, oldest first, under one lock, and each placement's hold keeps two tasks off a machine with room for one. A queued task that starts wakes no one.
  - **Refused at once when room would not help.** A task that needs a tool no machine has, or an agent signed in nowhere, is refused as before, and the refusal now says "as things are" and names what each machine lacks instead of "dispatch it again when one has room". A machine that is away counts as coming back when its last heartbeat says it has what the task needs.
  - **A pinned task** waits for its own machine; `chartroom set <id> node=any` lets it go where there is room. A device that refuses for room as it takes the work puts the task back in the queue, where it was a `failed` event.
  - **Waiting long.** After `CHARTROOM_QUEUE_STALE_MINUTES` (30) the XO is woken once (`queue stalled: ...`) and the board shows the task On hold; it stays in the queue. A waiting task that no machine can run any more leaves it with a `failed` event.
  - `chartroom queue [--json]` lists what waits on every home of the brain; `chartroom queue drain [--force]` runs one pass. `chartroom stop <id>` takes a queued task out; `status`, `show`, the board and the app's Queued column show it. Never in Needs me. No device update is needed.
- **The sweep runs by itself.** `chartroom sweep --apply` no longer waits for an XO to remember it, and needs no cron job or LaunchAgent of its own.
  - On the brain, the app server runs it in every home registered on its machine, one home at a time, every `CHARTROOM_AUTO_SWEEP_HOURS` (default `6`; `0` turns it off). Client homes are left to their brain. A sweep that runs out of time (30 minutes) is ended with everything it started, and the next home goes on.
  - On an enrolled device, the agent (`chartroom device run`) runs it in each guest home on the same setting, beside its heartbeats.
  - The rules are the sweep's own, unchanged: work in flight, a worktree with changes in it, a branch that has not landed and a project's own checkout are never touched.
  - The time of the last pass is kept across restarts, and the first pass comes one interval after the first start. Each home's `sweep.log` has every act; the app's log and the agent's log get a line only for a home where something was freed or the sweep failed. `chartroom doctor` and `chartroom app doctor` show the timer and the last pass.
- `chartroom sweep --all-homes [--apply] [--json]` sweeps every home on this machine in turn, each by its own rules and settings, with one `== <home>` section each (`--json`: an array of `{home, path, current, result}`). Client homes are left out.
- `push-branch` allows `--force-with-lease` and `--force-if-includes` only when the line names a refspec and every destination is the task branch or a name stacked on it. A bare lease stays a card, as do a lease of any other branch, `--force`, `-f`, `--tags`, `--mirror`, a `+` refspec, and a delete.
- A read-only `gh api graphql` call, including a shorthand `{ ... }` query, is local. A mutation, `--input`, or `-X` stays outward.
- `open-pr` covers `gh pr edit` and `gh pr ready` for the current branch, or for a pull-request number the task record names, and a PATCH of that pull request. A `--body-file` must be inside the read roots (worktree, task dir, scratch, or a temp root); `--body-file -` and `-F -` stay cards. A `gh` call pinned to the task's own repository may run from a work root such as the task dir's `work` copy. Outside the worktree, create needs `--head` of the task branch, and edit, ready, and comment need an explicit target.
- `comment-pr` covers POST comments and a POST review on a pull request the task record names, `gh pr comment --body-file` inside the read roots, and `resolveReviewThread` with an inline id or a bound variable. `event=COMMENT` on that review submits it. `event=APPROVE` and `event=REQUEST_CHANGES` stay cards. A glued field key is only `body` or `in_reply_to`, plus `event=COMMENT` on a review. A `#` comment or a `"""` block string in that document is refused. `open-pr` covers the PATCH, and not the review or `resolveReviewThread`.
- `chartroom steer <id> --allow-merge <pr>:<sha>` mints a 15-minute single-use token so `gh pr merge <pr> --squash --match-head-commit <sha>` can pass once. Only the coordinator can mint it, and the policy denies `steer` with `--allow-merge` as `guard:self-answer`. The sha is 7 to 40 hex characters; GitHub compares a full 40-character sha. An environment that points `gh` at another repository, host, or token is not covered. An expired token is refused as expired. The token syncs to a node, which keeps the first copy and its consumed sidecar.
- **Claude Bash OS sandbox.** `CHARTROOM_CLAUDE_SANDBOX` (`auto`, `on`, or `off`; default `auto`) wraps only the Bash tool in Claude Code's OS sandbox when the machine's probe is ok. `auto` follows the probe, `on` refuses the launch when the probe is not ok, and `off` leaves Bash unsandboxed. A sandboxed Claude Bash line that stays inside the sandbox, with no high-risk class, is allowed (`local:sandboxed`), except git that deletes shared refs, the stash, or objects outside the worktree. A line Claude runs outside the sandbox takes the unsandboxed verdict. Secrets, money, controls, production, flags, outward calls, writes outside the work roots, and pattern kills still stop. `chartroom doctor` and `chartroom nodes` report the probe, and a node dispatch carries the resolved `on` or `off`.
- **Second mate multi-agent provider fallback and single-turn structured JSON judgment:**
  - Added `CHARTROOM_SECOND_MATE_AGENTS` (default `claude,codex,agy,grok`) and `CHARTROOM_SECOND_MATE_PERMIT_MODEL` (optional fast/cheaper Claude model override for permit triage) in `lib/core.sh`.
  - Replaced the single-provider Claude usage-limit check in `lib/second-mate.sh` with a multi-provider selector that walks `CHARTROOM_SECOND_MATE_AGENTS`, picking the first installed, signed-in agent with remaining usage, and immediately recording the hit (`usage_record_hit_limit`) and retrying on the next healthy provider when a runtime usage/rate-limit error occurs (escalating only when all configured agents are exhausted/unavailable).
  - Added headless invocation and output/usage parsing for all four providers (`claude -p`, `codex exec --json -s read-only`, `agy --output-format json --mode plan`, `grok -p --output-format json --permission-mode default`), logging `agent` on every judgment row in `audit.ndjson` and exposing the fallback list in `chartroom doctor` and `chartroom second-mate status`.
  - Added single-turn structured JSON judgment mode (`{"actions": [...]}`) under `CHARTROOM_SECOND_MATE_RUN=1` with no shell/Bash or write tool access (Claude `--tools "" --strict-mcp-config --settings`, Codex `-s read-only --ignore-user-config -c 'mcp_servers={}' -c features.shell_tool=false` leaving only built-in read-only capability where the CLI cannot drop read tools, agy `--mode plan --sandbox` with a workspace deny-all `PreToolUse` hook, Grok `--tools "" --disable-web-search --disallowed-tools ... --deny ... --max-turns 1`, where a `max_turn_requests` stop with no JSON falls back to the next healthy agent) for permit-card triage across all four agents and for non-Claude fallback runs; the daemon validates every action and executes it through `bin/chartroom` under `CHARTROOM_SECOND_MATE_RUN=1` so `second_mate_fence()` enforces identical rules across every provider, rejecting and safely auto-escalating disallowed or failed actions (`always`, forbidden cards, invalid/retired rulings, failed non-note actions alongside a note). Multi-turn `claude -p` tool-use remains for complex non-permit wakes.
- Landed ship work routes to **FYI · Shipped** (row A13 in `lib/route.jq`) and cold reviews close
  with their parent:
  - `status_rows` carries a cached `landed` flag (per-task `.landed.json`) for ship tasks in
    `review`, checked via `branch_landed` (`task_landed_cached`) against the project's remote
    default branch (local fallback only when no remote exists) with a `baseRefName` filter on
    merged PRs. A13 uses a stricter landed check than `close` because `close` deletes any branch
    safely backed up on origin or merged into a feature branch, whereas **Shipped** means merged
    into the default branch. `landed=true` is final per SHA with no TTL, read paths (`status`,
    `board`, `todo`, `app snapshot`) never hit the network (local refs and `.landed.json` only),
    and `chartroom sweep --apply` refreshes remote merges and squash-merged PRs via `git fetch` /
    `gh`.
  - Row A13 routes a landed ship task in `review` (whose done line asks nothing and with no open
    ask on it) to **FYI · Shipped** across all three surfaces: `snapshot.fyi` and the app's
    **FYI · Shipped** group (excluded from Needs me badge counts and push notifications), the
    board's `shipped` lane, and `chartroom todo`'s `fyi` section.
  - `chartroom accept <parent>` and `chartroom close <parent>` cascade to close the parent's open
    cold-review tasks (`review_of` = parent, including non-breaking `decision` / pending
    permission waits, `blocked`, and `failed` rounds) with their worktrees, stopping any running
    review first in a subshell and archiving its permits.
  - Open-ask guard (`task_asks` / `done_asks` in `lib/route.jq`, `task_open_ask_reason` /
    `parent_open_ask_reason` in `lib/core.sh`): blocks A13 routing, refuses `accept`, and skips
    review cascade while an ask is open on the parent (own `decision`/`blocked`/`failed`,
    `--breaking`, open posted card, or unanswered inbox line referencing the task).
  - `chartroom sweep` (`--apply` and dry run) includes an orphan cold-review pass that closes open
    review tasks whose parent is already closed, lists them, and skips any review with an open ask
    on itself or on its closed parent.
  - The XO skill (`skills/chartroom/SKILL.md`, Report and land) accepts verified work that landed
    under a live ruling (when the report asks nothing and no ask is open) and reports it once as
    Shipped, and notes including task short ids in task-related inbox lines.
- **Gone cold** on the app's Needs me (the commander's ruling): an ask left open
  14 days or more folds under a collapsed **Gone cold** section at the bottom, with its count (the
  header adds "· N gone cold") and an amber age. Its card asks "Still want it?":
  - **Keep** (`Enter` on its row; `chartroom todo keep <ref>` or `snooze keep <ref>`) starts its
    age again, back on the desk for another 14 days. It is its own record (`keeps.ndjson`, or a
    store doc of kind `keep`), so a later snooze never undoes it.
  - **Drop** (`chartroom todo drop <ref>`) tells the XO, as the commander's words, that it was
    dropped.
    - An inbox question is ticked off first, as `todo done` does, with the message and runbook
      drafts folded inside it, or a draft on its own (its tell carries its project). What `tell`
      would refuse (the ref, words that read like a secret, which then leave the item's text out)
      is settled before anything is ticked; if writing the tell still fails, the drop says so and
      how to tell the XO.
    - A task, its question (`ev-<task>-<n>`, its open one only) or a card the XO posted (`q-`) is
      only told about: nothing is closed or withdrawn. The XO withdraws the card, or closes or parks
      the task, and asks before it discards work that has not landed. The drop is recorded after the
      tell (`drops.ndjson`, or a store doc of kind `drop`), so the app shows the item as sent and
      `chartroom todo` lists it under a `dropped` line until the XO acts, and it is never dropped
      twice. A newer question from the same task is open again.
  - The server's existing endpoints carry both: `snooze` with `"keep": true`, `done` with
    `"drop": true`.
  - The rule lives in `lib/route.jq` alone (`cold_days`, `cold_at`, `gone_cold`): age counts from
    the later of when an item was asked and when it was last kept. The snapshot stamps each
    item's `kept_at` and `cold_at` (and `counts.cold`), cards still in the push's hold
    (`holding`) included, the app only compares `cold_at` with its
    clock, and `chartroom todo` lists the same items last, under a "gone cold" line. A permission
    card, an initiative's story approval (nothing records when its stories were proposed) and
    anything `--breaking` never fold. A kept item sorts by the age its row shows, from its keep.
    A jump to a folded item, from search (⌘K) or a notification, opens the section first.
    `chartroom todo` dates a task's question from its own line, as the app does, so a later
    progress line does not make the two disagree. `chartroom board` marks gone-cold items in Needs
    you. `todo keep` (and `snooze keep`) refuses a ref that names no item, and takes an id typed in
    upper case. Drop sends its ref as `item`, so a server older than it refuses (400) rather than
    ticking an item off with nobody told. After updating, restart the app server
    (`chartroom app stop && chartroom app serve --daemon`).
- Shared desk router (`lib/route.jq`), included by `lib/app/snapshot.jq`, `lib/lanes.jq` and
  `lib/todo.jq`, so the app's **Needs me**, the board's **Needs you** and `chartroom todo` route
  tasks, tagged inbox items and open drafts through one table and one shared open-asks/focus
  helper. Open posted cards and proposed stories are on the desk in Needs me, the board and
  `chartroom todo`. An answered or withdrawn posted card stays on Needs me as sent for 48 hours
  and is not on the board or `chartroom todo`. Permission cards follow the hold, and the board and todo list one once the
  router puts it on the desk. Untagged inbox lines stay on the board and todo until tagged. First rules:
  `--breaking` tasks and `[breaking]` drafts always reach the desk first (even from a cold review
  or an owned draft); non-breaking cold review tasks (`review_of` set, carried by `status_rows`)
  stay off the desk in every state, finished ones (`review`/`done`) stay out of the board's lanes
  instead of piling into On hold or Ready (active ones stay in `in_progress`, stalled/failed/blocked/decision
  ones in `on_hold`, placed by `lib/route.jq`), and all non-closed reviews appear under their
  parent task's `reviews` on the board and **Reviews** on its ticket (`chartroom app task <id> --json`);
  recorded chat approvals ("Approvals given in chat, not yet in a brief") stay off Needs me;
  `awaiting-input` leaves the board's Needs you lane (and focus held counts) for the second mate
  or XO; and non-breaking message or runbook drafts owned by an open ask fold inside that ask's
  attachments (rendered on its app card with Copy and Mark done, including answered cards and
  permission cards for desk tasks, and shown as indented `↳` sub-lines in `chartroom todo` and
  `crew-view`), while unowned drafts stay on the desk across all three surfaces (openable via
  `chartroom artifact show` in `crew-view`) and follow focus mode consistently across `status`,
  `board`, `todo` and the app.
- Permission cards follow the hold (`CHARTROOM_APP_PUSH_HOLD`, 120 s by default), decided in the
  shared desk router. An open card stays off Needs me while that hold is still running. The task's
  own decision stays on Needs me during that hold, and a breaking task is never dropped. A listed
  card replaces a decision that is not breaking. The card is listed once the hold has passed, once
  the XO hands it over with `chartroom permit escalate`, or once a blocking card has no more than
  the hold left on its clock. A cold review's card uses the same rule. The app server passes the
  hold it started with into each snapshot, and the push sends a card when Needs me lists it. A
  snapshot read that fails after the hold still sends the card. A card with no created time is
  listed and pushed at once. Expired and lapsed cards stay on the desk for the same hour as before.
  The board and `chartroom todo` list that same card, and drop a decision that is not breaking
  while the card is listed. Opening the card shows the decision only when it is still the task's
  last event. `chartroom todo done`
  does not answer a card; `chartroom permit answer <p-id> once|always|deny` does. One unreadable
  permission file skips that file, and an empty or whitespace-only answer is no answer.
  A task whose title is a single letter still resolves as that task. A posted card the commander
  dropped leaves the board and `chartroom todo` together. A snoozed item leaves the board and
  `chartroom todo`, the same as Needs me, and the draft it owns leaves with it. A dropped task
  or inbox ask leaves the board and `chartroom todo`.
- The phone push sends a Needs me item only when its route is the desk. An item routed to fyi
  or fold is not pushed. A card still inside its hold is stamped below and is not pushed while
  that hold is running; once the hold is over, a failed confirming read can still send it. An
  item with no route is still a desk item (a fleet sign-in has none). Landed ship work can
  route to FYI.
- grok (xAI's Grok Build) as a crew agent, for full sessions only (`hc:grok`, `herdr:grok`, or
  `node:grok` on a device where grok is signed in). It is in the default backend order and joins
  the automatic spread rotation alongside Codex, agy and Claude wherever it is signed in; unknown
  usage never locks it out, real limit or rate-limit screen banners mark it out until reset/clear,
  and new grok ship tasks are gated by automatic Opus cold reviews like Codex and agy. It starts as `grok <brief>` with `-m`,
  `--reasoning-effort` and `--permission-mode` from the task, `--no-auto-update`, and `--trust` for a worktree chartroom
  made (no `--add-dir`: grok refuses one). hc reads grok's state over OSC 7501: its prompts wake the XO
  with grok's words, an unreported turn wakes, and it is never typed into while blocked. Doctor and
  the node probe show its version and sign-in (`grok models`: "You are not authenticated."), and a
  signed-out grok never starts, because it would open a browser sign-in. Its one hook is the pattern
  kill guard, in `~/.grok/hooks/chartroom-guard.json`, because grok loads no hooks from an added
  folder. The guard acts only when `CHARTROOM_TASK` is set, so the commander's own grok sessions are
  untouched. grok is never parked. Built against grok 1.0.92 and hc 0.1.21, and run live on the Studio.
- Subscription usage awareness: `chartroom usage` reads each agent's real quota (Claude's OAuth
  usage endpoint, Codex's app-server or session files, agy's `/usage`; grok reads unknown) on this
  machine and, by heartbeat, on enrolled nodes. Automatic dispatch, re-dispatch, placement and
  fallback skip an agent that is out until its reset; `doctor`, `nodes` and the app's
  **Usage** page show what each subscription has left. The watch detects a worker's
  limit stop, wakes the XO once per stop with the agents that have room, and `chartroom move`
  re-dispatches the task onto one of them, keeping its branch, worktree and edits.
- Automatic new work balances signed-in Codex, agy, grok and Claude full sessions by live task count,
  breaking ties by usage headroom (`ok` and `unknown` ahead of `near`), then rotating by least
  recently picked automatically in this home (with codex, agy, grok, claude only as the final
  tie-break), plus a local Claude opt-out for MCP/browser needs. Status and dashboards show
  the spread and task-level review outcomes; doctor reports agent usability locally and on nodes.
- New non-Claude ship tasks queue cold Opus 5.5 reviews through the watch before acceptance.
  Reviews retry unavailable Git or runners, reuse unchanged diffs, and accept case-insensitive
  verdicts. Scouts and pre-gate tasks are exempt; `accept --skip-review` records a per-task bypass.
- Codex and agy workers get the pattern kill guard too. agy: chartroom writes the task folder's
  `.agents/hooks.json` (a `PreToolUse` hook on `run_command`, `chartroom hook <id> guard`); agy loads
  it because the task folder is a workspace folder, so nothing goes into the worktree, and it needs no
  trust. Verified on agy 1.5.18, interactive and `-p`. Codex: every interactive Codex worker (hc, herdr, tmux,
  cmux) starts with a per-run `PreToolUse` hook on `Bash`, `chartroom hook - guard`. It runs the
  guard alone, never the permission broker, and takes the task from `CHARTROOM_TASK`, so the hook's
  text names no task. Codex trusts a per-run hook by its text, so the first Codex worker on each
  machine shows "Hooks need review" once. The commander trusts it there, and later workers start
  without the dialog. chartroom never trusts it for them, and Esc starts that worker unguarded.
  Verified on codex-cli 0.160.0: the deny blocks `killall -l`, the agent sees the advice, the
  task logs `note: blocked a pattern kill: ...`, a relaunch shows no dialog, and `echo` still runs.
- **agy (Antigravity CLI) as a crew agent, in full sessions only**: `hc:agy`, `herdr:agy`, and `node:agy` on a device where agy is
  signed in. Its brief goes in as `agy -i`, with the task's folder as `--add-dir` (by its real path) and `--model`, `--effort`,
  `--mode` from the task. hc reads agy's own state (OSC 7501: working, done, blocked with the dialog's kind and words), so a
  prompt wakes the XO as `awaiting-input: hc: agy is waiting on a permission: <its words>`, a turn that ends unreported wakes,
  and the stall watchdog knows its spinner. Its folder trust dialog is answered only for chartroom's own worktree. Doctor shows
  agy's version and whether it is signed in (`agy models`), and what it lacks: chartroom installs only the pattern-kill guard
  hook for it, so no permission cards or grants; its steers are taken but not checked against their text; it is never parked.
  A dispatch where agy is not signed in stops before it starts a terminal. Never `headless:agy`, `tmux:agy` or `cmux:agy`.
  From an ssh session (a client home's command) the sign-in is asked inside the hc core, since a Mac's keychain is closed to
  ssh; with no core answering, a Mac says it cannot tell instead of "not signed in". On a node, the device agent asks hc about
  its agy workers every 5 s and logs their prompts and unreported turns, so the XO is woken for them as for one on the brain.
- `CHARTROOM_CODEX_MODEL` and `CHARTROOM_AGY_MODEL` (usually in a home's `config`): the model a Codex or agy worker gets when
  its task names none; `new --model` still wins, and a task on a device carries it there.
- An "always" answer on a Bash line covers each of its commands by the program and its fixed leading words (`gh run view:*`),
  so the next run with other ids or flags matches; never a command chained in, a substitution, a redirect off `/dev/null`,
  or another kind of call than the one answered. Script runners, hosts and verbs like push, api, delete or merge stay exact.
- The XO's watch wakes it once when its own session's context passes `CHARTROOM_XO_HANDOFF_TOKENS` (200k), to write a
  handoff note and start fresh (the chartroom skill's Context handoff).
- A ship task gets `push-branch`, `open-pr` and `comment-pr` by default (`CHARTROOM_DEFAULT_GRANTS`; `new --grant none` for none).
  `push-branch` covers every branch the task pushes, its own and others it made, but never main, master, develop, staging,
  production, trunk, release*, its base, or a branch named for another task; never a force or a delete; `GIT_SSH_COMMAND` may
  prefix it, nothing else. `comment-pr` covers replies on review threads of the task's own pull requests (those its record
  names) and resolving a thread.
- No `awaiting-input` wake for a task whose permission card was answered in the last 5 minutes (`CHARTROOM_PERMIT_QUIET_SECONDS`).
- What a brief names of the home goes along by prefix, pattern or folder too, read-only, and is brought up to date on each steer,
  so such a task can run on any machine; only a worktree of this machine, or a file that cannot go, keeps it here.
- `chartroom nodes --for <id>`: each machine and why it would take that task now, or not.
- `chartroom node prepare <name> <repo>...`: clone and set up a repo on a node now, ahead of the task that needs it.
- `chartroom recall <id>`: a task placed on another machine comes back, its record kept and its branch brought home, to be
  dispatched again here (`set <id> node=here`). `stop` cancels a device's clone or setup that is still under way.
- The fleet's env store carries a repo's package-registry login too (`npm-login`), only the lines of the registries its own `.npmrc`
  names. On a node it is a 0600 file chartroom owns, given to the setup as `NPM_CONFIG_USERCONFIG`. A `${VAR}` in such a
  line takes its value from the owner's login shell.
- **A node can take work of a project it has no checkout of** (`chartroom node limits <name> --clone on`; off at first): it clones the
  project from GitHub with its own gh login, runs the project's setup once (`setup=` in `projects.md`, else the repo's own, with
  `mise install` for the tools it pins), and the worker starts there. A clone or setup that fails refuses the task with the reason, and
  the task goes to the next machine. A missing checkout is then a small cost in placement, not a refusal. A brief's
  paths are moved to where the node has the project. `needs=env` (or a brief that names an `.env`) keeps a task off a clone
  without one, unless the fleet's store has it.
- **The fleet's env files** (`chartroom env`): each repo's gitignored `.env` files from one owner machine the commander names,
  production values left out on that machine, kept encrypted on the brain and given encrypted to a node that clones the repo.
  A machine shares only after `chartroom device share-env on` there. Every copy is logged by name, never by value. Revoking a
  node deletes its copies. See docs/multi-machine.md, section 6.
- **Placement:** `chartroom dispatch` sends each hc task to the machine with the most room, the brain
  included, when a device is enrolled.
  - **Two limits per node,** the share of its CPU and of its memory in use above which it takes
    nothing new: `chartroom node limits` shows and sets them (`node limits mini 80/70`), and Fleet shows
    them. Use is measured: CPU busy time over the last minute and Activity Monitor's Memory Used, not
    load or the kernel's free level. `CHARTROOM_NODE_MAX_WORKERS` is no longer read.
  - **What a task needs:** `new --needs docker`, `set <id> needs=`, `needs=` in `projects.md`; a node without it
    never gets the task, nor one without the project's checkout or the agent's sign-in.
  - **Files of the home that the brief names** go along with the task.
  - A burst is spread by what each node was just given. The device checks its limits again as it
    takes the work, and a refused task goes to the next node.
  - `chartroom git <id> log|diff|...`: read-only git in a task's worktree on whichever machine it is.
  - `CHARTROOM_PLACEMENT=spread|pack|local`, `dispatch --dry-run`, `dispatch --over-limit`, `--node here`,
    `set node=any`. With no room anywhere, dispatch is refused with each node's numbers.
- `chartroom migrate-home`: move a home from another machine into this one, one home at a time,
  triage first.
  - **triage:** every open task lands in a bucket (landed, needs the commander's word, stale with
    unlanded work, live), with a prefilled `decisions.tsv`.
  - **snapshot, freeze, settle:** tar.gz snapshots on both machines; the client frozen (new,
    dispatch, steer and attach refuse there) and its live workers parked; the commander's
    decisions applied (close, accept, or bundle into a `git bundle`).
  - **move:** every record (records only), the open tasks' Claude and Codex conversations, their
    branches by read-only `git fetch`, and their uncommitted changes. Rulings merge by time,
    `commander.md` on the client's base, and inbox, relays, config and the XO's memory are
    unioned.
  - **verify:** the union, checked.
  - **finish:** the client's home renamed and replaced by a stub.
  - **rollback, materialize, restore, reap.**

  A moved Claude worker resumes its own session in the same worktree path; its worktree is rebuilt
  on first use. The watch never replays a moved task's history.
- The app's Fleet has two more views, Atom and Dashboard, beside its list. A session in either opens
  its quick view: answer, steer, accept, or its ticket.
- `chartroom node probe` names each agent (a worker by its task, an XO by its home, any other by its
  directory and tab). Fleet shows them, its CPU and memory in use against its limits, and docker
  where it is installed; a machine on an older chartroom still shows how many agents, with no names.

### Changed
- **Fewer XO wakes.** What wakes the XO and changes nothing for the commander is cut at the source
  (docs/second-mate.md, Liveness and Quiet wakes). What the second mate may approve and the permit
  policy's verdicts are unchanged.
  - A worker's brief teaches it to batch shell work: multi-step work goes in one script in its
    scratchpad, run by the same fixed line each time (`S=<dir>; bash $S/job.sh > $S/job.txt 2>&1;
    cat $S/job.txt`), so one "always" answer on that line covers every later run, and code is read
    with the Read, Grep and Glob tools rather than Bash. Anything outward-facing, destructive or
    needing a grant (a push, a PR command, a merge, a deploy, a message, a secret, a write outside
    the worktree and scratchpad) never goes in the script: it runs on its own line, with its own
    card.
  - `chartroom watch` wakes with `[second-mate down]` only once the service has stayed stopped or
    stale for `CHARTROOM_SECOND_MATE_DOWN_SECONDS` (new, 300; `0` takes a down at once, with no grace and no allowance for sleep, and leaves the rest of this list as it is). Until
    then the stream stays filtered, and a service back within that window picks up from its
    committed cursor, so a restart wakes no one. The grace counts from the last heartbeat, and a
    stale heartbeat a clean stop takes away leaves it counting from the last one the watch read. Routine wakes wait up to the threshold before the
    XO gets them while the service is truly dead. A daemon alive in another mode still drops the
    filter with no grace; a beat that lands while the watch reads the heartbeat (the first after a
    sleep) is up, not another mode. `watch --once`'s hold (`CHARTROOM_SECOND_MATE_DOWN_HOLD_SECONDS`,
    counted from when its cursor first saw the service not up) applies on top: a down needs both
    past.
  - The time the machine slept is not counted toward a down: the part of every known sleep after
    the service was last heard from (macOS `kern.sleeptime` to `kern.waketime`, each time a watch
    reads them, or a clock jump a watch saw across its own wait or its own start, kept in
    `.watch-woke-at` and counted in the same round), overlaps once. A wake alone restarts nothing, so a Mac that dark-wakes every minute after a second or two
    asleep still gives one down for a dead service, and a two-second sleep after a long one does
    not take the long one's allowance away.
  - `[second-mate back]` comes only after a down that cursor's XO was told of. Each cursor keeps
    this, and the grace's start, on its own `@sm` line, so a client home's XO is told what it saw.
  - The fall-back stream no longer replays what a full-stream XO read in an earlier outage with no
    start since: every rewind floors at `second-mate/xo-consumed.tsv`, as a fresh cursor's did. A
    client home's XO counts too: the brain's gate records its round once the client acks it (or it
    printed nothing), if that round committed a down or an off. The floor is the home's: what one
    XO had in an outage is not replayed to another XO's cursor of the same home.
  - The fall-back stream no longer replays what was settled. It skips lines the filtered stream
    already printed (`[breaking]`, `guard:self-answer`), cards answered or run out since, and cards
    the second mate already handed the XO.
  - A state wake (stall, lost worker, machine not heard from, prompt up, usage-limit stop, failed
    revive, waiting window run out) or a second-mate escalation of a state (`stuck`, `blocked`),
    matching the last one the XO was given for the same task, with no other wake for the task and
    nothing new in its log since, is not given again. Its words are compared exactly but for ISO
    times, durations and ages (a duration only as a word of its own, not inside a name like
    `build 3d4e5f`), and a prompt or a usage stop exactly, so a new prompt or a usage
    stop resetting at another hour is news; a
    state the second mate logged from a probe (`note: probe:`) matches its note, and probe lines and
    the second mate's own nudges (with a Claude worker's echo of a delivered one) and card answers
    are not news; a held-back escalation is skipped, never acked, and takes the place of the open
    ones it repeats, which are acked, so one stays open per state, and `second-mate ack` of the
    one the XO was shown acks it too, as it does a repeat that comes after that ack. Another wake for the task, an escalation of any reason
    included, makes a state news again. Worker reports, turn ends, hc's own error wake, cards, escalations of a
    card, decision, review or verified done, breaking lines, the commander's words and relays are
    never held back; an agent's error the second mate escalates is `blocked`, and held back like
    any other. The record is kept in the watch's cursor (`@said:` lines), so it commits with it:
    a client home's gate round never acked gives the same wakes again, and each cursor has its own.
    A closed task's records leave the cursor.
  - An escalation that is only an agent's error (the second mate's fail-safe escalation of hc's
    error wake alone, reason `blocked`, plain or as a probe's `note: probe:` line) for a task since
    resumed or finished is acked, not given. Resumed is counted from the error's own time when the
    summary carries it (the probe's), not only from the escalation's, and a steer of the second
    mate's own before it escalated is not a resume.
    One that carries a worker's decision, blocked report or question is always given, and a steer
    counts as resuming only once the agent took it.
  - The XO skill states the silence rule: a routine wake (a card answered, a stale alert acked, a
    resume after sleep, a flap) or one that changes nothing for the commander ends the turn with no
    text, and the XO never repeats a status or a pending question it has already given.
- The XO skill now states plainly that a turn handling only routine wakes ends with no chat text
  at all. Cards answered under a ruling or standing word are silent, and unasked sweep summaries
  that freed something are silent too. It speaks only for commander decisions, finished work
  ready for their nod, real failures or risks, or direct answers.
- **The app replaces the web dashboard.** `chartroom dashboard` (and `dashboard open`) opens the
  app, as `chartroom app open` does; from a client home it asks the brain for its app's tailnet
  address and opens that here, with no ssh tunnel (an older brain that answers with a loopback
  address gets an error saying to update chartroom there). `dashboard url | status` print the
  app's address or why there is none, `dashboard stop` ends only an old web dashboard (and an old
  client tunnel) left running from before, and `dashboard --json` is still the board's lanes.
  `chartroom sweep` ends a leftover dashboard server by itself. `chartroom artifact open <ref>`
  opens the page in the app's viewer (`#/p/<home>/<task|inbox>/<owner>/<slug>`), and `doctor`
  prints an `app:` line instead of the dashboard's. The app gains what the dashboard had: a
  **Usage** page (Fleet → Usage, `#/usage`, ⌘K) with each agent's plan, used and left per window,
  resets, reading age and live workers, merged across homes; "Pages and drafts" on a ticket and
  in Needs me (a sandboxed page viewer with Download PDF, a draft's text with Copy; ⌘K lists open
  pages); and a ticket's "Terminal" (`chartroom peek`, read-only, every 10 s while open). The
  app's files include `final.md`. `chartroom board` and `chartroom radar` stay in the terminal;
  `init --dashboard-port` is ignored with a warning, and `chartroom homes` no longer shows the
  PORT and DASHBOARD columns. After upgrading, run `chartroom dashboard stop` (or
  `sweep --apply`) in each home and `chartroom install-skills`
  ([docs/upgrading.md](docs/upgrading.md)).
- The default `CHARTROOM_BACKEND_ORDER` puts every agent's full sessions before any headless run:
  `hc:claude hc:codex hc:agy hc:grok herdr:claude herdr:codex herdr:agy herdr:grok cmux:claude cmux:codex tmux:claude tmux:codex headless:codex headless:claude command`.
  With hc up and claude missing, a task with no `--backend` now runs as `hc:codex`, not `headless:codex`. The legacy name
  `--backend codex` still means `headless:codex`.

### Removed
- **The web dashboard** (`lib/dashboard/server.py` and its board, task, radar and pages pages):
  its per-home ports from 4517 (`CHARTROOM_DASHBOARD_PORT`), its themes (`chartroom`, `hud`;
  `CHARTROOM_DASHBOARD_THEME`, `--theme`), `--daemon`, and its network mode (`--expose`, `--host`,
  `CHARTROOM_DASHBOARD_HOST`, the access token in `.dashboard.token`). The app over Tailscale
  replaces the network mode. The `/radar` page's robot scope, stacks and archive are gone with no
  replacement; the app's Fleet shows every session per machine, and `chartroom radar` remains in
  the terminal. A client home's `CHARTROOM_BRAIN_TUNNEL_WAIT` is gone with its tunnel.
  `CHARTROOM_DASHBOARD_RECENT_HOURS` stays, as the board's recent-lane window.

### Fixed
- Three more ways a worker could run a push, publish or a fetched package with no card, all live on main
  (docs/permits.md):
  - **git told a config that runs a program.** `git -c diff.external='<cmd>' diff`, `git -c core.fsmonitor=<cmd>
    status` and `git -c core.pager='<cmd>' log` were allowed as git reads, and git runs `<cmd>` for the first two
    with no terminal: `git -c diff.external='git push --force origin main' diff` was a push. A key given before the
    subcommand by `-c` or `--config-env` now cards `commander:elsewhere` on both hooks, unless it is inert
    (`user.*`, `color.*`, `advice.*`, `core.quotePath`, `init.defaultBranch`). That holds past a wrapper, from a runner
    or launcher (`pnpm git`, `npx git`, `uv run git`) and for `hub`. So does git config set by the environment on the
    line: `GIT_CONFIG_PARAMETERS`, the `GIT_CONFIG_COUNT`/`GIT_CONFIG_KEY_<n>`/`GIT_CONFIG_VALUE_<n>` list,
    `GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM` or `GIT_CONFIG`, and `GIT_EXTERNAL_DIFF`, whether it is a prefix, `env`,
    a builtin that sets a name it is given (`export`, `declare`, `read`, `printf -v`, `getopts`, ...), a `for` or
    `select` loop's variable, which `set -a` exports (`set -a; for GIT_CONFIG_PARAMETERS in ...; do git status; done`),
    a nameref or `${NAME:=...}`. A variable whose name is an expansion (`V=GIT_CONFIG_PARAMETERS=...; export $V`,
    `read "$N"`, `printf -v "$N"`, `${!N:=...}`, zsh's `${(P)N::=...}`) may be any of them, or `GIT_DIR`: it cards, and
    a line with one, or with a loop over `GIT_DIR`, gets no push-branch grant. An inert key keeps a command where it was
    (`git -c user.name=x commit` is `unlisted`, as before); a read given any `-c` cards under the read-only tools' flag check. Lines that carded
    before and now card under another rule: `git -c alias.p='!...' p`, `git --config-env core.pager=X log` and
    `export GIT_CONFIG_GLOBAL=... && git push` (`elsewhere`, where they were `unlisted` or `outward`), and
    `git -c remote.origin.pushurl=/x push origin <branch>` (`elsewhere`, still with no grant).
  - **npm's staged and trusted publishing.** `npm stage publish`, `npm stage approve <id>` (which publishes),
    `npm stage reject <id>`, `npm trust github|gitlab|circleci ...` (which lets a CI workflow publish with no token)
    and `npm trust revoke` card as a publish, past npm's options and by a prefix (`npm -w pkg stage publish`,
    `npm stag publish`). `npm stage list|view|download` and `npm trust list` only read, and stay local.
  - **A package named by `-p`, `--package`, a URL or a git spec.** `npx -p evil-pkg tsc`, `npx --package evil-pkg
    tsc`, `npm exec --package=evil-pkg -- tsc`, `pnpm --package=evil-pkg dlx tsc` (and `bunx -p`, `bun x --package`)
    checked only the bin's name against the list, and ran the fetched package. The package is now read as
    `npx <pkg>` reads it: an unlisted one cards (`npx -p typescript tsc` too, as `npx typescript` does), and
    `npx -p eslint eslint .` stays local. That holds for a `--package` after `npm exec`'s or `npm x`'s command, up to a `--`
    (`npm exec tsc --package=evil-pkg`; npm reads its options anywhere before one), and for `--package` spelled with
    any number of leading dashes, which npm and npx strip (`npx ---package=evil-pkg tsc`, `npx -package=evil-pkg tsc`, and
    to npx, `--p=evil-pkg`); `npx tsc --package=x` and `npm exec tsc -- --package=x` stay local. So is npm's package set by the environment (`npm_config_package=evil-pkg npx
    tsc`, in any case, as a prefix, an assignment or by `export`; one whose value cannot be read cards), and the package
    `uvx --from` or `uv tool run --from` names (`uvx --from evil-pkg pytest`). A spec with a `:` before its first `/` (`npx github:o/r`,
    `npx https://host/x.tgz`, `npx git+https://host/r.git`, `npx -y git+ssh://host/r`, `npx file:../x`), and an
    `owner/repo` word with one `/`, which npm fetches from GitHub, was taken for a path in the worktree; it cards now
    as a package the policy does not list, and so does such a spec after a listed name's `@` (`npx eslint@o/r .`). deno and go were uneven the same way: `deno run -A npm:<pkg>` read an
    unlisted package as local, and `deno run -A https://host/x.ts` and `go run example.com/x/cmd@latest` were allowed.
    `deno run npm:<pkg>` is now read as `npx <pkg>` is (`deno run -A npm:vite build`, allowed before, cards as
    `npx vite build` does), and a URL or `jsr:` spec for deno (`deno run`, or deno 2's `deno -A <url>` with no `run`),
    or a `<module>@<version>` for `go run` (also past a flag that may take a value, `go run -debug-trace t
    example.com/x@latest`), cards as a package the policy does not list, whatever its last name (a
    listed program's, or a wrapper's such as `npm:time`); `deno run https://host/git push --force origin main` is a push.
    `go run .` and `deno run main.ts` stay local, and so does a local script given a URL past a permission flag
    (`deno run -A main.ts http://localhost:8000`: deno's permission flags take a value only after an `=`). These card at the prompt, as `npx create-vite app` does.
- A worker could still push, publish or run another outward command with no card, through these forms. Each now cards,
  on both hooks and with or without grants (docs/permits.md, "How Bash is read"):
  - **A value that vanishes or splits.** A value the reader skips reads as one word only when it is quoted, a bare
    `$NAME` or exactly `${NAME}`. So `W=x; git -C ${W#x} . push --force origin main`, `${W%x}`, `${W:+}`,
    `${W/x/. push}`, zsh's `$W:s/x//` and `${W::=}`, `$_`, `$BASH_REMATCH`, and a variable set by `printf -v` or
    split by `IFS` card as a value the policy cannot read. `$(git rev-parse ...)` no longer reads as one word: its
    options can make it print any word (`git -C $(git rev-parse --show-toplevel --no-revs push)`). Quote it.
  - **An expansion glued into an option word** (`npm --workspace=$(echo pkg publish)`,
    `git -$(echo -no-pager push)`, `git --attr-source=$(...)`, `env -$(echo i git push ...)`, `nice -n$(...)`,
    `stdbuf -o$(...)`, `timeout -s$(...)`), or before the program a runner runs (`npm exec --$(echo yes git push)`,
    `uv run -$(echo q git push)`, allowed on main), cards unless quoted. That includes the glued `make -j$(nproc)
    test`, which now cards `commander:elsewhere` on both hooks (`make -j$(echo 4 deploy)` runs a deploy). Quoted,
    `make -j"$(nproc)" test` still cards as unlisted, as any argument holding a `$` does; write `make -j8 test`.
  - **npm's abbreviations.** npm takes a command by any prefix that names only it, and by camelCase: `npm exe git
    push`, `npm own add`, `npm explo`, `npm distTag` now read as `exec`, `owner`, `explore` and `dist-tag`, the way
    npm 11 does.
  - **xargs supplying the verb or the command** (`echo push | xargs git`, `printf push | xargs -I{} git {} --force`) is
    unread, as is the path find's `-execdir` or fd's `-x` puts in a command's `{}`. A grant never covers a command
    xargs, find or fd feeds (`echo main | xargs git push origin` with the push grant). A shell's `-c` script that holds
    xargs's replace string or find's or fd's `{}` (`printf push | xargs -I{} sh -c 'git {} --force origin main'`,
    `fd -x sh -c 'git {} ...'`) ran with no card at `PreToolUse`, as on main: it is unread now, even for a harmless
    command (`ls | xargs -I{} sh -c 'wc -l {}'`). Pass the path as an argument (`sh -c '...' _ {}`) to keep it read.
  - **A precommand wrapper's option value** was read as the command: `nice -n 5 git push`, `timeout -s KILL 5 git
    push` and `xargs -n 1 git push` ran with no card at `PreToolUse`. The command past the value is read now, and the
    value is still read as a command too, so `nice -n 5 true` keeps its card. `env -S '...'` is unread. Past `env` or
    `sudo`, `NAME=value` is an argument whose unquoted expansion splits into the command: `env X=$(echo 1 git push
    --force origin main)`, `` env X=`...` ``, `env -i X=$(...)`, `nohup env X=$(...)` and `uv run env X=$(...)` were
    allowed on main, and card `elsewhere` now. `env FOO="$(pwd)" npm test` still runs, and so does
    `env FOO=$(pwd) npm test`: pwd's output reads as one word where `$PWD` does (no `cd` on the line), and cards
    like it when the working directory's path holds a blank or glob character.
  - **A Python or Ruby runner's program**: `uv run`, `uvx` and `uv tool run`, `poetry run`, `pipenv run`, `pdm run`,
    `hatch run` and `hatch env run`, `rye run`, and `bundle exec` or `bundler exec` give it its direct verdict (`uv run
    git push` is a push, `uv run -m twine upload` an upload). `uv tool run --from twine twine upload` was allowed on
    main at both hooks. `uvx`, `uv tool run` and `pipx run` fetch the package they run, so, as with `npx`, a program
    the policy does not list cards as unlisted (`uvx ruff check .`). A project runner's unlisted program stays local
    (`uv run ruff check .`, `bundle exec rspec`), but its later words are read: from each word that names a program
    the policy lists, the rest gets that program's direct verdict, so `uv run xcrun git push --force origin main`,
    `bundle exec arch -arm64 git push ...`, `uv run script -q cargo git push ...` and `pnpm xcrun git push ...`,
    allowed on main, card as a push (and so does the harmless `uv run xcrun echo git push`).
  - **A runner's unknown first word**: bundler runs `bundler-<word>` for a word it does not know, and poetry and
    bundler take a command by a prefix, so `bundle zz exec git push ...` and `poetry ru git push ...` ran a push with
    no card. Any word but a runner's own commands, written in full, is now unread there (uv, poetry, pdm, pipenv,
    hatch, rye, pipx, bundler, corepack). RubyGems' version word is stepped over, and bundler's `e`, `ex` and
    `exe` read as its `exec`: `bundle _1.17.2_ exec git push ...` and `bundle e git push ...` were allowed and are a
    push now.
  - **hub** is read as git too: `hub push --force origin main` and `uv run hub push ...` card as a push. Its own
    GitHub commands keep their direct verdict under a runner (`uv run hub delete owner/repo` cards).
  - **Other launchers**: `mise exec|x`, `asdf`, `rbenv` and the other version managers' `exec`, `rustup run`,
    `nix run`, `nix shell -c`, `nix-shell --run`, `direnv exec`, `dotenv`, `dotenvx run`, `npm explore`, `yarn exec`,
    `bun exec`, `deno run npm:<package>`, find's `-exec` and fd's `-x`.
  - **git's own carriers**, read as `sh -c`: `git submodule foreach`, `git rebase -x|--exec` (also `-ix` and
    `--exe=`), `git bisect run`, `git grep -O<pager>`, `git difftool -x`, and `--upload-pack` or `--exec`. Such an
    option that comes from a substitution, a variable or a glob (`git rebase $(echo -x) '...'`, `X=-x; git rebase $X
    '...'`, `git rebase -? '...'`, `git fetch $(echo --upload-pack) '...' origin`) was allowed on main: after those
    subcommands any word the line cannot resolve, or an unquoted glob, now makes the command unread, and so does one in
    a `find` or `fd` command (`find . $(echo -exec) git push \;`, `fd . $(echo -x) ...`). `git fetch origin "$BRANCH"`
    cards too. The word a find primary takes (`-name`, `-path`, `-type`, ...) is a value slot, so `find . -name
    "$PAT"` still runs, and `find . -name $PAT` cards as a value the policy cannot read.
  - **A substituted or globbed later word**: a build tool's goals (`make build $(echo deploy)`, `mvn clean
    $(echo deploy)`, `make build deplo?`), the word after `dotnet nuget`, `pod trunk`, `dart pub` and
    `swift package-registry`, `npm run $(echo deploy)`, `git stash $(echo drop)`, `git branch $(echo -D) main`.
    `make -j deploy` now cards as `make deploy`: `-j` takes a value only when the next word is a literal number,
    as make does, so a substitution there (`make -j $(nproc)`) is read as a goal it may be, and cards.
  - **A wrapper's name where a launcher fetches a package** (`npx time npm test`, `pnpm dlx env npm test`, `bunx nohup
    ...`, `npm exec command ...`, `uvx time ...`) was stripped as the wrapper, and the line was allowed. Those launchers
    fetch and run a package of that name, so it now cards as a package the policy does not list, and a grant no longer
    covers a push it runs (`npx time git push origin <branch>` with the push grant).
  - **A scoped package** a launcher fetches (`npx @scope/pkg`, `pnpm dlx @scope/pkg`) was read by its last part, so
    `npx -y @acme/zz-cli` and `npx @evil/tsc` were allowed. It now cards as a package the policy does not list,
    and its words are still read (`npx @evil/git push` is a push). A program bare pnpm or yarn runs, and one the
    policy lists, meets its own rules: `pnpm git branch -D main` cards.
  - **Past 64 option words**, the command a launcher, node or a tool's verb names is unread (`npx -y ... -y git push`).
  - **A grant for a push from another repository.** `git submodule foreach 'git push origin <branch>'` pushes from
    the submodule's checkout, and `env -C/other git push origin <branch>` (also `--chdir=`, a prefix of it, or `-iC`)
    from another directory; both were covered by the push grant. A command run in another directory gets no grant
    now: by `git submodule foreach`, `npm explore` or `find -execdir`, past a runner's directory option (`pnpm
    -C|--dir`, `uv run --directory`, `npm --prefix`, `yarn`/`bun --cwd`, `poetry -C`, `pdm -p`, `mise -C`) or past
    `env`'s or `sudo`'s, nor a script one of these runs. Any other push a runner runs keeps it (`pnpm git push
    origin <branch>`).
  These are followed 8 levels deep, and a command read as more than 12 commands is unread, so a chain that reads two
  ways at each level (`npm exec --u npm exec --u ...`) still reads in well under a second.
- git's reads no longer card for an environment variable in a value slot: an uppercase variable the line neither
  sets nor names bare reads as one word in a git read that stays a read, or has no verb, when the variable is empty
  (`git -C $DIR status`, `git -C $PWD log -1` on a line with no `cd`). Anywhere else it still cards: its value may
  point outside the worktree (`git -C $DIR reset --hard`, `make -C $DIR test`, `npm --prefix $PWD test`), or be
  empty and let its option take the verb (`gh -R $REPO pr view 1`, `kubectl -n $NS get pods`,
  `git -C $U status -C /other reset --hard`). It also cards in a program a fetching launcher runs
  (`npx git -C $DIR status`) and in a nested script (`sh -c "git -C $DIR status"`). `$PWD` or `$HOME` cards when
  that directory's path holds a blank or glob character.
- **A fresh reading clears a usage-limit stop.** A worker's limit stop no longer outlives every
  fresher reading until its far-off reset:
  - A reading of the same machine taken after the stop, that succeeded, with every account-wide
    window under `CHARTROOM_USAGE_LIMIT_PCT`, clears it, a "monthly spend limit" (extra-usage
    cap) stop included. The agent's state follows its windows again. The stop is kept in the
    record as `cleared_hit` with the reading that cleared it; it is no longer sent in a node's
    heartbeat, the brain keeps it as `cleared_hit` too when a node clears its own, and a later
    failed reading never brings it back. A reading still at the limit, a
    failed one, or one taken before the stop clears nothing.
  - A machine that cannot read its own usage (its agent is not on PATH, or every read since the
    stop has failed) is judged by the other machines' readings of that agent, each account by its
    newest reading after the stop, with room or not. Any other machine waits for its own next
    reading.
    A newer stop on that account counts as no room. A reading of the same account (alias or
    `#<6-hex>` label) with room clears the stop, and one at the limit keeps it. When the machine
    names no account, or no reading of its account came since, a reading that cannot be matched
    to another named account and has room leaves the stop unknown instead of out. A reading of a
    different, named account clears nothing. `chartroom usage`, `usage --json`, `chartroom
    nodes`, dispatch, placement and `move` all judge it the same way.
  - One usage file that does not parse now drops only itself: `chartroom usage`, `doctor`,
    `nodes` and the app no longer lose every reading over it.
  - `chartroom usage` and `doctor` print why a stop no longer counts
    (`<agent> on <machine>: limit stop at <time> cleared: ...` or `... not confirmed: ...`);
    `usage --json` and `nodes --json` carry it as `hit_state` (`active`, `cleared`, `stale`) and
    `hit_note`, and the app's Usage card says it in words. Nothing is said of a cleared stop on a
    row that is out, and a row that is not known keeps its reason first.
  - A node whose reads keep failing is judged by the other machines. Its heartbeat carries the
    error and when that failed read was recorded; a failure from before the stop does not count.
    A stop written where that machine has no reading yet is judged the same way, including one
    the node wrote itself: the heartbeat marks that placeholder.
  - A Claude statusline names no sample time, so a reading piped from it never clears its own
    stop. It keeps the record clock for age and is marked undated. One written with the bare
    label does not hand that stop to another account: the stop stands. A reading that names an
    account is still cleared by that account. A payload time is kept only when it parses and is
    at most two minutes ahead; a number at or above 1e12 is epoch milliseconds. A time from
    before the stop does not clear it; one from after, with room, does. While an undated reading
    still holds a live stop, the next routine refresh still reads the dated API.
  - A heartbeat flag this chartroom does not know is ignored. A failed read whose recorded time
    is missing does not let the other machines judge that node.
  - Codex readings are labeled by the rate-limit payload's accountId, the ChatGPT workspace
    (personal or team). Seats of one workspace share that label.
  - The app's Usage card no longer puts a cleared stop on a machine that never had one.
- Workspace, directory-flag, `--`-prefixed, and wrapper-launched package publishes (`yarn npm publish`, `yarn workspaces foreach`/`run`, `yarn workspace`, `npm -w`/`--workspace`/`--prefix`/`-C`/`--`, `pnpm -r`/`--filter`/`recursive`, `npm run -w ... deploy`, `npm exec`/`corepack` publish launches, and `npm` publish/unpublish/deprecate abbreviations) now card as `commander:outward` without removing existing cards or over-carding workspace builds and tests.
- The permission hook failed open: when the policy errored or ran past Claude's hook timeout, the hook printed nothing
  and the call ran with no card, so a worker in bypass mode could run `git push` or `npm publish` unchecked. The policy
  now runs for at most `CHARTROOM_PERMIT_EVAL_SECS` (20 s), and a call it cannot judge fails closed: `permit: unjudged`
  in the task's events, a `commander:unjudged` card held at `PreToolUse`, and a deny at `PermissionRequest`.
- A verb the policy could not read ran as local work. `git $(echo push) --force origin main`,
  `npm -w pkg "$(printf publish)"`, `cargo $(echo publish)`, `npm -w pkg publis*` and `git pus? origin main` were
  allowed, because a substituted word counted as unresolvable only without a blank in it, and a glob never did. Now the
  command and the first word a tool is told (its verb) are unread when they hold a `$(...)`, backtick, `$X`, zsh
  `=word` or unquoted glob, or are empty: a `commander:elsewhere` card on both hooks, with or without grants. A
  brace expansion with an empty alternative makes the whole line unread (`git {,push}`, `git -C {,.} push`), since
  bash drops the empty word and zsh keeps it. So is zsh's alternation glob after a command's
  word (`git (push|zz)`). A later word is still compared as written (`npm run $(echo deploy)`). Arguments past the
  verb keep their verdicts (`git commit -m "$(cat msg)"`, `ls *.md`, `npx -y prettier --write *.md`): the reader skips
  the value of an option it knows takes one (`make -C "$(...)" test`, `git --attr-source HEAD`), npm's `true` or
  `false` after a yes/no option, pnpm's `recursive` and cargo's `+toolchain`, and checks both of the next two words only
  after an option it does not know. So `cargo +nightly publish`, `pnpm recursive publish` and `pnpm m publish`,
  allowed before, card as a publish. So do `npm -w pkg publish`, `npm -s publish`, `npm --json false publish`
  and `pnpm --filter web publish`: npm's publish verbs were read only as its first word. The value the reader skips
  must be one word: an unquoted expansion or a glob with no `/` there could split into the verb or vanish
  (`npm -w $(echo pkg publish)`, `E=; npm --prefix $E . publish`, `git -C $(echo . push) --force origin main`, all
  allowed before). Such a value now cards `commander:elsewhere` ("a value the policy cannot read"). A quoted value,
  a variable the line set to a one-word literal before it (`W=/w/wt; git -C $W status`) and
  `$(git rev-parse|merge-base|symbolic-ref ...)` still read as one word. An unquoted `kubectl -n $NS` or
  `git -C $DIR` now cards; quote the value. `yarn dlx -p <pkg>` takes the package: `-p` is no longer read as
  yarn's no-value `--parallel`, so `yarn dlx -p prettier git push` cards as a push.
- A package-manager launcher ran any program as local work: `npx git push origin main`, `pnpm exec git push --force
  origin main`, `pnpm -r exec ...`, `pnpm dlx ...`, `yarn exec ...`, `npm exec ...` and `bunx ...` were allowed. Now
  what npx, bunx, pnpx, an npm, pnpm, yarn or bun exec, x or dlx, or corepack's package manager runs gets the
  verdict it gets when typed directly. A push cards as a push, `pnpm exec jest` and `npx prettier --check .` stay
  local, and a program the policy does not list cards as `unlisted` (`npx create-vite app`, on purpose: npx always
  fetches and runs create-vite).
  Any runner's interpreter, shell, runner or precommand wrapper is read the same way, so these get the verdict of
  the inline code: `npx node -e`, `yarn workspace <name> node -e`, `uv run python -c`, `bundle exec ruby -e`,
  `npx npx node -e`, `npx env node -e`. A runner's own shell script (`npx -c`, `npm exec -c`/`--call`,
  `pnpm exec -c`) gets the verdict of `sh -c` with that script. The program a runner launches is unread when it is
  substituted (`pnpm exec $(echo node) -e ...`). Other programs a Python or Ruby runner launches (`uv run git ...`)
  are not read yet. Bare pnpm, yarn or bun, and yarn's or bun's `run`, may run a word as a program when no
  package script has that name (pnpm 12 ran `pnpm echo`, bun ran `bun run echo`), so `pnpm git push --force
  origin main` was allowed. That word is now read as if typed directly, and only a verdict stricter than unlisted
  counts: pushes, publishes, deploys and unread words card, and `pnpm build`, `yarn lint` and `bun run dev` stay
  local. A program the policy does not list is taken for a script, and its later words are read as a runner's
  program's are (above). `node $(which npm) publish` cards, including past an option such as `--title x`, and
  `node node_modules/npm/bin/npm-cli.js publish` is read as `npm publish`, and `node node_modules/npm/bin/npx-cli.js`
  as `npx` (it was read as npm, so `--call '<push>'` and `npm publish` past it were allowed).
- git's verb is read past `--attr-source <tree>` and `--config-env <name>=<var>`, which take the next word, so
  `git --attr-source HEAD push --force origin main` cards as a push (it was allowed), and `git --config-env ... log` is
  no longer read-only. A Bash line the policy fails to read still meets the guards that read its text, so an error in
  the reader cannot turn a guard's deny into a card.
- A task's push, merge, PR or production-read grant covered that action after a `cd` out of the task's work roots: a
  worker could push or auto-merge from a sibling checkout, or `curl -sO` a production file into `~`, with no card. A grant
  now covers a command only when it runs inside the work roots (git and gh inside the worktree); otherwise it is a card.
- The Bash reader missed three hidden writes: a `$(...)` inside single quotes in `$(( ))` or `(( ))` (bash and zsh both run
  it), a redirect-only command such as `>.zshrc` after a `cd`, and a brace-expanded redirect target such as
  `> /h/tasks/x/{notes,meta.json}` (zsh writes every word). Each now gets the verdict of the plain form.
- zsh's clobber redirects `>!` and `>>!` (also `2>!`, `&>!`, `>&!`) were not read as writes: `echo x >!~/.zshrc` was
  local work. The reader now records the target as both shells spell it (bash writes `!name`, zsh `name`). With a blank
  after the `!` (`>! f`), bash and zsh disagree about which word is the target, so the line is not read and gets a card.
- An input redirect from a secret was not read as a secret's path: `cat < ~/.ssh/id_rsa`, zsh's bare `<~/.aws/credentials`,
  `$(< ~/.ssh/id_ed25519)` and `cd ~/.ssh && <id_rsa` were local work. Each is now a `commander:secrets` card, and a
  bare `< README.md` in the worktree is local work instead of an unlisted card.
- gh's `-R/--repo` before the subcommand (`gh -R other/repo pr merge`), or any flag there (`gh --squash --auto pr
  merge 5`), hid the call from the outward rules; a bundled `-dR other/repo` rode the task's grants; and so did a
  `GH_REPO`, `GH_HOST`, `GH_TOKEN`, `GIT_DIR`, `GIT_CONFIG_*` or `HOME` set earlier on the line. Outward gh calls are now
  classified past `-R/--repo`, a flag before the command's words makes the call outward, a grant covers `-R/--repo`
  only when it names the task's own repository and never a gh PR call with bundled short flags, and a line that sets a
  `GH_*`, `GITHUB_*` or `GIT_*` variable, `HOME` or `XDG_CONFIG_HOME` gets no grant (a pager, editor, tracing,
  author or `GIT_SSH_COMMAND` setting still does).
- Publishing, deploying and merging through a package or forge tool was local work: `cargo publish`, `poetry`/`uv`
  `publish`, `mvn deploy`, `gradle publish`, `dotnet nuget push`, `make deploy`, `npm run deploy`, `twine upload`,
  `gem push`, `glab mr merge` and the like now card as outward calls, and `chartroom rule permit --cmd` refuses them.
- The second mate's fence is an allowlist: `permit answer --by second-mate` answers only a call chartroom's policy allows
  as local work or a verified production read, or one the cited ruling's own permit rule covers. A call no rule covers,
  an unknown program, or a command behind a wrapper such as `noglob`, `stdbuf`, `env` or `exec` escalates.
- The second mate's escalation of a permission card pushed it to the commander's phone at once. It now hands the card to
  the XO (an `es-` record) and the app keeps its usual push hold; only the XO's own `permit escalate` pushes a card at
  once.
- A worker could act as the second mate: forge its escalations and notes, ack real escalations, stop or start it, or sign
  a steer or an answer `--by second-mate`. chartroom refuses each from a worker, and the worker's hook denies them.
- Once the commander answered a file edit or write "always" (one file outside the worktree), the permission policy
  failed on every later call of that tool: it read the always rule's path from the wrong value. agy workers were refused
  every edit, in the worktree too, with "chartroom could not evaluate this call", and nothing reached the task's events.
  Claude workers lost chartroom's verdict for that tool and fell back to Claude's own prompts. The always rule now
  covers its one file, and the tool's other calls are judged as before.
- A worker could write its own grants or task record with a `cd` the shell skips before the write
  (`true || cd /tmp/a/b/c && echo … > ../../../permits/<id>/grants.json`, or the cd after a pipe, `;` or `&`, in a
  subshell or `$(...)`, behind `env`, `!` or a comment): the policy read the write from the cd's directory and allowed it
  as `local:bash`. A cd now moves only the commands joined to it by `&&` alone from the start of their list; any
  other relative write or path must be safe from every directory the line may be in. A write that lands in the permit
  store is refused (`guard:store`), and a cd the line cannot place (zsh's `cd old new`, `~-`, a stack entry, CDPATH)
  is unknown.
- The policy's Bash reader could be fooled by the shell's own quoting, so a command was hidden from it, even a
  force-push to main: an escaped quote (`echo \'; git push --force origin main; echo \'`), a quote in a comment
  (`true #'` then a line), `$'...'`, a heredoc's operator or delimiter in quotes, quotes nested in `$(...)` or
  `${...}`, an escaped command name (`g\it push`), brace expansion (`git {push,--force,origin,main}`, or a second
  branch past a push grant), a heredoc or here-string fed to `/bin/bash`, `"bash"` or a group piped to a shell, or a
  quote inside a `bash -c` or `eval` script. Such a line passed PreToolUse with no card and was allowed as
  `local:bash` on a prompt. Bash is now read as bash and zsh read it (a test checks the commands both shells run
  against the ones the policy reads), and a line the reader cannot be sure of (an unclosed quote, a heredoc with no
  end, a zsh glob qualifier such as `*(e:'cmd':)`, a brace expansion past 64 words) cards as `elsewhere`. A `~name`
  path resolves as the shell does: `~<you>/…/permits/<id>/grants.json` is refused (`guard:store`), and another
  user's home or `~-` is a place the policy cannot know. A line the policy fails on (one was a variable set to a
  value with a newline) cards as `elsewhere` instead of passing with no word. A decision reads the line once.
- `comment-pr` allows review replies under jq 1.8, and the quiet wake after an answered card works on Linux.
- Claude workers on a machine whose own Claude settings leave commit attribution on (a new device) added
  the AI attribution trailer to commits. Every worker's settings now turn commit and PR attribution off.
- A finished worker that its parent never reaped (a zombie) no longer counts as still running at close.
- Closing a task on another machine while its worker there was still running closed the record here and left the worker
  running there. That close now fails as the machine refuses it; `recall` stops the worker and waits for it.
- A brief that names this home's files relative to the home (`tasks/<id>/report.md`), by a prefix or pattern, or names one of its worktrees,
  no longer sends the task to another machine without them. `set <id> node=<this machine's name>` means here.
- Two permission cards could have one id, when a worker on a device raised one the brain already had: the
  new card could not be answered, and an answer could reach the other task's card. Ids are now 8 hex
  digits; `permit answer`, `show` and `escalate` take `<task>/<p-id>`, prefer the one card still open, and
  refuse rather than guess; the app names the card's task. Update each device to make the new ids.
- The app says when a newer Chartroom is installed than the open page runs, with a Reload button. A
  page left open across an update read the new data with its old code, so Fleet said "CPU not
  measured there yet" for every machine.
- The app's note boxes (a grilling round's, a card's, a steer's) stayed one or two lines
  tall whatever was in them. They now grow with their text, typed or accepted from a writing
  assistant, and scroll past 320 px; the line being typed stays above the Submit bar.
- `chartroom app stop` unloads the app's LaunchAgent only when that service runs for the config it
  is called with. A stop with another config (a test's, a second setup's) took down the live app.
- The app's initiative page (and a ticket) no longer reads forever in a busy home: an answer is shown
  even when the home's version moved while it was read, and one read runs at a time.
- Short ids are worked out from the few ids that could share one, not the whole history: an
  initiative of 22 tasks reads in 2 s instead of 14 in a home of 300, and every status read is faster.
- Web Push: a worker's card or decision answered within its hold is not pushed, also when the home
  was not read again in time (a slow home, or nobody looking): it is read once more before the push.
- Read-only tools that write a file their own words name were local work wherever the file was: `sort -o ~/.zshrc x`,
  `uniq x ~/.zshrc`, `xxd -r x ~/.zshrc`, `tree -o ~/.zshrc .`, `yq -i ... ~/.config/gh/hosts.yml`, `git diff
  --output=...` and `gh release download -O ...` overwrote files outside the worktree, or a task's control files, with
  no card. That file is now checked as a redirect's target is: inside the work roots it is still local work, outside
  them a `commander:elsewhere` card, a control file denied, and an "always" covers it no more than a redirect. The
  option is read glued, in a cluster, long or by a prefix of its name (`-o/x`, `-uo x`, `--output x`, `--outp=x`,
  `sort -T`), and past tree's long options that take the next word (`--charset -L -o f`, and `--charsetX`, which tree
  reads as `--charset`); every word past uniq's or
  xxd's first file counts, and a relative `git --output` is read from git's `-C` directory. A write the words do not
  show is a card: yq `--split-exp`, tree `-R`, and any flag of sort, uniq, xxd, tree, yq, sed, awk, find, fd, rg, ag,
  git's diff, log, show, grep and the like, or gh's download, that xargs may add from its input (`echo -o ~/.zshrc |
  xargs sort`) or that a word the policy cannot read before it runs may hold: one an expansion outside quotes may split
  (`sort $(echo -o) ~/.zshrc x`, a loop's `$F`, zsh's `$=F`, `git show $sha`), one whose first character an expansion
  or a glob gives (`git diff "$BASE"...HEAD`, a `*` that a file named `-o` would fill), or an option whose name one
  gives. A word whose first character is a literal other than `-` is read as it is (`git log "refs/heads/$b"`,
  `sed -n 1p docs/*.md`), as is a variable the line surely sets to a word (`S=/tmp/scr; sort -o $S/out x`: once, as
  its own command at the start of a list, in the line's own shell, on a line whose other commands are read-only
  tools that set no variable, with no group, loop, if, `${F:=x}` or arithmetic) and git's
  `$(git merge-base ...)`, `$(git rev-parse ...)` and `$(git symbolic-ref HEAD)` forms that print a SHA or a full ref
  name (`git log $(git merge-base HEAD main)..HEAD`, `BASE=$(git merge-base HEAD main); git diff "$BASE"...HEAD`).
  A sed or awk script and a gh word are read only with no expansion left in them (`N=5; sed -n "${N}p" x` is a read).
  A short ref name is not (a branch may be named `--output=...`), nor such a substitution where printing nothing would
  move a word into an option's value, nor any of these on a line that defines a function or sets `IFS`. So is a flag
  that runs a program: `rg --pre`, `--pre-glob` or `--hostname-bin`, `sort --compress-program` (or a prefix of it),
  `git grep -O` with no command (the pager), git's `-c`, `--config-env` or `--exec-path` or a `GIT_` variable assigned
  in front of that git command (`GIT_EXTERNAL_DIFF=x git diff`; one exported earlier is not read), `fd -x` or `-X` in a
  spelling the carrier reading does not take (`-Hx`, `--exec=`), `ag --pager`. A command `git grep -O<cmd>` or fd's
  exact `-x` is given is read as typed, and its card names it (`fd -x git push ...` is outward).
  Such a card says what it could not read (`a flag the policy cannot read`, `a script the policy cannot read`, `a flag
  that runs a program`), not `a write outside the worktree`. macOS's `sed -I`, a prefix of `sed --in-place` and
  find's `-fprint0` edit or write like `sed -i`; less and
  more are no longer reads (`-o file` copies their input to it).
- A sed script or awk program that writes or runs something was a read: `sed -n 'w ~/.zshrc' x`, `sed 's/a/b/w f'`,
  `sed '1e cmd'`, `awk '{print > "/x"}'`, `awk '{print | "sh"}'` and `awk 'BEGIN{system("...")}'` were local work.
  A sed script is now a read only when it holds nothing but read-only commands (an address with p, d, q, =, n, g, h,
  x and the like, blocks, labels and branches, `y///`, a, i or c's text, and `s///` with flags g, p, i, I, m, M or a
  number); any other script,
  or one in a file (`-f`), is a card, from the worktree too. The script is read as sed gets it, quotes and all, so
  `sed "s'a'b'w f"` (an `s` with `'` for its delimiter) is a card too. An awk program with print or printf to a file or command,
  getline from a command, `system`, `|&` or `@`, or gawk's `-f`, `-E`, `-i` (but `-i inplace`), `-l`, `-o`, `-p`, `-d`
  or `-D`, is a card; `awk '$3 > 100'` and `awk '{print $1}'` stay reads.
- A sed label is read as GNU reads it, so `ta$a w FILE` and `ta$a e CMD` (a branch to the label `a$a`, then a write or a command) card. Right after a label only `}`s and then a blank, `;` or the end may come, since seds differ on whether `}` and `#` end it. A git read's `--output` is resolved in a `-C` given after `--attr-source <value>` too.
- `tree -L1o FILE` (tree's `-L` takes the digits glued to it, so FILE is the `-o` file), and a digit flag before `i`, `s`, `x` or `X` in a cluster (`yq -0i`, `yq -0s`, `fd -1x`), card.
- `git remote -v set-url ...` was a read, as were `add`, `remove`, `rename`, `prune` and `set-head` after `-v`, and a
  push grant carried a remote rewritten that way. `git remote` is now a read only with `-v` or `--verbose` alone, `show`
  or `get-url`, and its outward card reads its first word that is not a flag. `git reflog expire` and `git reflog
  delete` were reads too: reflog is now one only with no subcommand (a flag or a ref first), `show`, `list` or `exists`.
- `gh api --method "$(echo DELETE)" ...`, `gh api -X "$(printf PUT)" ...` and `gh api --method=$M ...` were reads. A
  `gh api` call with a word the policy cannot read (`$(...)`, backticks, a variable) is now an outward card, `gh api
  with a word the policy cannot read`.
- `gh api graphql -fquery='mutation{x}'`, `gh api -Fbody=x ...`, `gh api -iX DELETE ...` and `gh api -iXPUT ...` were
  reads: gh reads a flag in a cluster or with its value glued on. `gh api` is now a read only with no word that may set
  a field, an input or the method (`^-[A-Za-z]*[fFX]`, `--field`, `--raw-field`, `--input`, `--method`), and any such
  word is a `gh api write` card, outward. `gh api -X GET ...` cards too.
- zsh applies a modifier or a subscript to an unbraced variable (`$F:t`, `$F:r`, `$F:s#a#b#`, `$F[2,3]`), so
  `F=x/-o; sort $F:t ~/.zshrc x` hid `-o`, and `F=/w/x; echo hi > $F:s#/w/x#~/.zshrc#` a redirect's target. Such a
  word is no longer read as the variable's value: it is a word the policy cannot read. `${F}:t` is read, as zsh does.
- zsh reads a word that starts with `=` as the full path of the program it names, so `sort -o =gh x`,
  `uniq x =chartroom`, `cp x =gh` and `cat x > =gh` overwrote a program on PATH as local work. Such a write target
  is now a card, `a word zsh reads as a program's path (=cmd)`; reading one (`cat =gh`) is still allowed.
- `chartroom todo done`, `drop`, `keep` and `add` were reads, so a worker could tick, drop or keep the commander's
  asks with no card. `chartroom todo` is a read only with no subcommand, or with `--json`, `--all`, `--color` or
  `--no-color`.
- A variable that a loop, `read`, `printf -v`, `mapfile`, `unset` or `declare -n` (or another flag) set on the line kept
  the value an earlier assignment gave it, so `F=x; for F in ~/.zshrc; do echo hi > $F; done` was local work. Such a
  variable is no longer read, and a sourced file or `eval` makes the policy forget them all. `${N}p` now reads as N's
  value and then `p` (it was read as the value and then `}p`).

## [0.2.0] - 2026-11-22

The first release since 0.1.0. Several features are experimental and off by default: the README's "What is new since 0.1.0" table says which.

### Added
- **A fleet guide** (`docs/fleet.md`): build your own fleet from scratch: an always-on brain, a laptop as a client home, other Macs as devices, the app on a phone, and permission cards, with Tailscale as the recommended network and what works without it.
- **Devices report to the brain.** A machine runs chartroom's device agent and sends the brain its probe every 15 seconds. The brain never reaches out to it, holds no key to it, and asks it to open no port. A task runs on a device only when it is pinned there (below); nothing spreads work across devices by itself yet.
  - **Enrolling:** `chartroom node add` on the brain prints a one-time code (10 minutes). `install.sh --device`, then `chartroom device join <brain-url> <code>`, on the device. Its agent is a LaunchAgent in the login session.
  - **Its own revocable token:** the brain keeps only its sha256; the device keeps it in its login keychain (a 0600 file where there is none). It opens that device's routes only. `node revoke` stops the agent; `node rotate` swaps the token; `node rename` changes the display name.
  - **Fleet and `chartroom nodes`** show a device from its last heartbeat (`online`, `stale`, `lost`, counted only while the brain's app server is up) and no longer probe it over ssh. `nodes --ssh` reads the ssh list alone.
  - **`chartroom doctor`** lists the devices on the brain, and the join and the agent on a device.
- **Pinned dispatch.** `chartroom new --node <device>` or `chartroom set <id> node=<device>` pins a task, and `dispatch` runs it on that device in a guest home of the device's own chartroom.
  - **What comes back:** its event lines (each once, however often they are sent), report.md and plan.md, and its permission cards. An answer given on the brain reaches the worker waiting there.
  - **Steer, stop and peek** go to it over the connection. `status`, the board and the app show its machine, and its liveness comes from the device's heartbeat.
  - **`close`:** the branch comes to the brain first, as a git bundle, fast-forward only into the task's own branch. The device closes its copy only once the brain holds that commit. If any step fails, nothing is deleted.
  - A device accepts pushes only for tasks pinned to it, at that attempt, and never a line only the brain writes (an accept, a close).
- **Commands reach a device over its connection.** Its agent long-polls the brain's app server for them, so the brain still opens nothing to it. `chartroom node ping <name>` makes a round trip. `chartroom node update <name>|--all` fast-forwards a device's chartroom to the brain's commit, only along its own `origin/main`, and its agent restarts onto it. `chartroom device update` does the same by hand on the device.
- **`chartroom app service on|off|status`** (macOS) runs the app server as a LaunchAgent. launchd starts it at login, starts it again if it ends, and so brings it back after a reboot. `app stop` boots the LaunchAgent out, and `app serve --daemon` starts it again.

- The app: a task's page lists its Decisions, every answered card of the task.
  - **What each shows:** each question in its own words, with the answer, the note, when, and where it was answered.
  - **Which cards:** grilling rounds and choice cards the XO posted for the task, answered in the app or recorded by the XO, and the task's own decisions answered in the app.
  - **The initiative:** its page shows its stories' decisions, under "From its tasks".
  - **The round:** a grilling round's page names its task or initiative and links there.
- `chartroom permit escalate <p-id> [--note T]`: the XO hands an open permission card to the commander. The app pushes it at once and marks it "The XO left this one to you", with the note.
- The `prod-read` grant (`chartroom new --grant prod-read`, or `permit grant <id> prod-read`): the permission policy allows calls that only read production or the feature-flag service, for a task whose brief allows read-only production access.
  - **What it lets through:**
    - curl with no method but GET or HEAD, no body, and any file it writes inside the work roots;
    - `kubectl get|describe|logs|top|events`;
    - `gcloud … describe|list|get-credentials`, and `gcloud logging read`.
  - **Never:**
    - a body, upload or config file, a method or word the line cannot read, or a command fed by xargs;
    - a secret's value (any kubectl word naming a secret, any `--raw`, `gcloud secrets versions access`);
    - `exec`, `port-forward`, `cp` or `ssh`, or anything that changes.
  - **Measured:** replayed against one worker's real calls today, 27 of the 46 production and flags cards pass with the grant. The rest are writes, tunnels, or lines the policy cannot read.
  - **Not covered:** wget, httpie, aws, az, helm, ldcli and MCP tools.

- The chartroom app, slice 1: Needs me across every home on the brain, in a React PWA (`app/`,
  no build step: React 18.3.1 and htm 3.1.1 vendored) served by `chartroom app serve`
  (`lib/app/server.py`, stdlib Python) on 127.0.0.1:4516 for Tailscale Serve. Only
  `CHARTROOM_APP_USER` (a Tailscale login) gets in; `--no-auth` is for this machine's own browser.
  - Needs me: decisions, plan approvals, blockers, reviews, inbox questions and drafts, grouped
    Decide / Approve / Unblock / Read, with a quick view to answer in place, a round page for a
    card of several questions, a details page (brief, plan, report, events), filters by home and
    project, a command palette, `j`/`k` and dark and light, in the approved direction-A design.
  - Writes are chartroom verbs only, run on the brain: `tell`, `ask answer`, `accept`, `close`,
    `snooze`, `todo done`, `artifact done`. Every write needs the app's own header, and refuses
    cross-site requests.
  - Every action is instant. The page moves at once, and an outbox in the browser sends the
    action in the background with retries. The server answers `202` and runs the verb in order
    per home, journaled, so a retry or a restart never runs it twice. A failure comes back with
    its reason and a Retry.
  - Bulk actions: select rows (checkbox, `x`, `Shift+J`/`K`, shift-click, `⌘A`) and Mark done,
    Accept, Close or Snooze them all, one queued action per item. Close never discards work.
  - Only an explicit marker recommends an option, one per question at most. An ask with several
    questions is a grilling round on its own page. A `--detail` written into a headline is read
    as its detail.
  - Text measures at least 4.5:1 in light and dark (`test/js/app-contrast.test.js`). Every URL is
    a link, and a GitHub PR or issue reads `repo#123`.
- The chartroom app, slice 2: a task is a ticket.
  - Its open question is answered in place.
  - Its PRs show as Linear-style cards, with state, checks, reviewers and branch from `gh`; rows
    in Needs me carry PR badges.
  - The description (the brief's intent and spec) is edited in place and steered to the worker.
  - The plan and the report are on the page.
  - Attachments come by drop, paste or browse (25 MB each) and steer the worker unless you
    untick the box.
  - The activity sits at the bottom, with a composer: a comment steers the worker, and `@xo`
    asks the XO.
  - Properties are in a slim column: status (Accept or Close), priority and labels.
  - A worker stopped at a prompt nothing can read says so, with the command that opens its
    terminal.
- The chartroom app: permission cards in Needs me (the permission broker's, `chartroom permit`).
  - **The card:** the call in full, where it runs, why, and why it came to the commander, with a countdown to the deny.
  - **The answers:** Allow once, Always for this task (showing the pattern), Deny, and a note.
  - **Missed cards** keep "Allow now (the worker will retry)".
  - **Order:** live cards first, nearest expiry first.
  - **Safety:** no key press, bulk action or snooze answers one.
- The phone's top bar turns on notifications (on a phone, the sidebar's link was out of reach).
- The chartroom app, slice 6: the phone and notifications.
  - **Installable:** a manifest and icons, and a service worker at `/sw.js` that keeps the shell and the last state. Offline, the app opens and says how old its state is; actions wait in the outbox.
  - **The phone:** a tab bar (Needs me, Board, Initiatives, Fleet) below 860 px, with the quick view as a bottom sheet.
  - **Local notifications:** one click turns them on. While the app is open in the background, each new Needs me item shows once; tapping it opens the app on that item (`#/n/<key>`).
  - **Web Push, off by default:** `CHARTROOM_APP_PUSH=on` sends new items to a closed app through the browser maker's push service, encrypted end to end. The sender, `lib/app/push.mjs`, uses node's `node:crypto` only and is checked against the RFC 8291 vector. Keys and subscriptions are kept 0600 beside the pid file. `app doctor` reports push.
- The chartroom app, slice 5: Fleet (`chartroom app fleet --json`, over `chartroom nodes`).
  - **Health per machine:** healthy, needs a look (a failed sign-in, a crew tool missing, disk
    under 15% free) or unreachable, with every check as a chip, the brain first.
  - **Capacity:** worker slots, budgets, power, and whether one more worker fits its budget.
  - **Tabs:** Machines, Workers (the working tasks), and Attempts and XOs, which say plainly
    they come with remote dispatch and the conn lease (one brain, steps 3 and 4).
  - **Needs me:** a failed sign-in is an item with the command to run on that machine; it
    clears at the next check.
  - **Checks:** the server reads every machine every 5 minutes while the app is open, and at
    once on Check again. The node probe now reports `disk_free_pct`.
- The chartroom app, slice 4: initiatives (`chartroom initiative`).
  - **Creating one:** a name and an intent start a shaping round (goal, criteria, scope,
    non-goals).
  - **Stories:** the XO proposes them. The commander edits, drops, adds and reorders them and says
    what waits for what, then approves: the ready ones are dispatched and the dependent ones held
    (they wait in the board's Queued column).
  - **The plan:** the living plan (`initiatives/<id>/plan.md`, the XO's) is the page's main tab.
    Each section takes an inline comment, and an edit goes to the XO as a proposal.
  - **Milestones** come with progress, the current one open and finished ones folded.
  - **Decisions:** every answered card of an initiative becomes a numbered decision, and a later
    one can supersede it.
  - **Closing:** the XO proposes a close with a wrap-up, and the commander confirms it.
  - **Where it shows:** proposed stories are a Needs me item; open initiatives are in the sidebar
    with their progress.
- The chartroom app, slice 3:
  - **The board:** every home's tasks in the seven columns, with a working card's live line,
    filtered by home, project, initiative and machine. A card click shows its quick view (its
    question if it waits on you, else a steer); `j`/`k` move and `o` opens the ticket.
  - **New task from anywhere (`c`):** pick the home, write it, and optionally a project and a
    priority. It reaches that home's XO as a request (`chartroom request`) and waits in Drafting
    until the XO briefs it (`chartroom request done <rq-id> --task <id>`).
  - **The palette** jumps to any task's ticket.
  - **Workers attach evidence:** the brief's protocol now says to use `chartroom attachment add`,
    and that `--detail` goes before the headline.
- `chartroom tell`: the commander's words to the XO from outside its session. One record in the
  home's mailbox, and a `[commander <cm-id>] ...` wake for its `watch`; `tell ack` marks it read.
- `chartroom ask`: question cards. The XO posts a question or a grilling round as a card;
  `ask answer` answers it, a worker's decision (`ev-<task>-<offset>`) or an inbox item. The first
  answer wins, from the app or the terminal, and an answer from the app is told to the XO.
- `chartroom snooze`: keep an item out of Needs me until a time.
- `chartroom app snapshot --json`: one home as the app reads it (lib/app/snapshot.jq maps every
  task onto the design's seven statuses, and builds Needs me).
- The store, stage 1 (off by default). `CHARTROOM_STORE=sqlite` in a home's own `config` makes
  every task born after it a row in one SQLite database per machine
  (`${XDG_STATE_HOME:-~/.local/state}/chartroom/chartroom.db`, `CHARTROOM_DB` moves it), read and
  written by `lib/store.py` (Python's own `sqlite3`, WAL, a busy timeout, one short transaction per
  write). Tasks born before stay files and are read as files: nothing is moved or rewritten.
  - A store task's directory keeps brief, plan, report, artifacts and messages, with no
    `meta.json` or `events.log`. A process outside chartroom (a launch wrapper's `exited:`, the
    brief's fallback) appends to `tasks/<id>/events.spool`, which the store takes in once.
  - An event the store cannot take (locked past 10 s, a damaged database) waits in the spool.
  - `chartroom store doctor|check|legacy|events|meta`. `chartroom set <id> key=value` also takes
    the settings the skill had the XO edit in `meta.json` (model, effort, sandbox, permission),
    beside the ticket's priority, labels, initiative and milestone, for either kind of task.
  - The dashboard refreshes on the home's change stamp and shows a store task's events. The app
    reads a store task's record, events and asks through the same seams (its own records, the
    relays and the commander's words move into the store in the next stage).
  - `status`, `board` and `todo` read every store task in one call to the store (its state, the
    board's PR links, files and last event,
    waiting window, last line, breaking mark and mentions by the same rules as a file task's,
    held together by test/store-parity.bats); only liveness is still asked per open task.
  - A home keeps the database it was born in (`.home-id` records it), so a state directory that
    differs between a terminal and an ssh session or GUI launcher never splits a home's records.
  - Store writes rewrite `tasks/.store-stamp`, and the Herdr panel counts that and a spool line
    as changes.
- `chartroom remove|restore|done <ref>...` and `chartroom removed`: take tasks, inbox items and
  artifacts out of every view at once, or mark them done, by a mark in the store, for items born
  as files or in the store, with no file, worktree, branch or session touched. Many refs per
  call: each is checked on its own and the rest are applied in one transaction; failures are
  reported by ref. 30 days to restore. A live worker is refused unless `--stop`.
- `accept` and `close` take several ids. With the store on, new inbox items and the focus are
  store rows, and `todo done` and `artifact done` mark instead of editing files.
- `sweep --apply` purges what removes no longer need and keeps a daily backup of the store.
- The store, stage (d): the app's own records on it.
  - **New tables:** schema 3 adds `docs` (one JSON doc per kind and id), `mail` (append-only)
    and `compat`, so a newer additive schema never locks an older chartroom out.
  - **Snoozes, cards and answers.** An answer lives where its card does, so the first wins in
    one place.
  - **The mailbox.** A record is born in the receiving home's own database when its switch is
    on. The watch reads it under `@mail`. `chartroom store mail` prints a home's records.
  - **Answering a worker from the app.** An answer to a worker's own ask is steered to the
    worker directly, and the XO is told it was. A worker that can't take it then leaves it to
    the XO, as before.
  - **The app's server** gains `remove` and `restore` actions.
  - **The snapshot** takes a store task's extras from the same read of the store.
  - **`store legacy`** counts the app's files from before.
- Fixes:
  - `status`, `board` and the app's snapshot fail when the store can't be read, instead of
    showing an empty crew.
  - A running watch hears its home's first store mail.
  - The inbox filter works under jq 1.8.
- Client homes (one brain, step 1): `chartroom brain link <target>` makes an empty home a client
  of another machine's home of the same name. Every chartroom command in it then runs there over
  one fixed ssh gate (`chartroom brain gate`: the arguments as JSON on stdin, registered homes
  and client-safe commands only), and a copy of its records sits here at the same paths.
  - Edits to the copy go to the brain as puts, applied only if unchanged there.
  - `watch --once` is acked, so a dropped link replays wakes instead of losing them, and it wakes
    once when the brain has been away 60 s and once when it is back.
  - `attach` shows the brain's worker through this machine's hc link; `dashboard open` goes
    through an ssh tunnel; `artifact copy/export/pdf` land here.
  - An unreachable brain exits 75, "nothing was run".
  - `brain status|pull|fetch|git|unlink` complete it. See docs/client-homes.md.
- `attach <id> --prepare`: resume a parked worker and print where it runs, as JSON, without
  showing it.
- `chartroom nodes`: the machines that can take crew work, this one first, with what each has
  room for and what it can run (stage 1 of [multi-machine dispatch](docs/multi-machine.md), read
  only). Per machine: ssh contact (`ok`, `unreachable`, `auth`, `timeout`, `incompatible`), whether
  it is a node and its budgets, cores (performance and efficiency), load, memory, power and
  battery, keyboard idle time, live agents, logins (claude, codex, gh), tools that work (a docker
  whose daemon does not answer is `down`), project checkouts, and UTIL, its projected use with
  one more worker against its own budgets. `--project PATH` shows which machines have a checkout of
  that project, by its canonical remote. Machines come from `CHARTROOM_NODES`, else the radar's
  list. The only thing run on another machine is the probe script itself, over
  `ssh -o BatchMode=yes <target> 'bash -s'`: nothing needs installing there, and it never starts an
  hc core. On a Mac it checks logins inside the hc core, since an ssh session cannot read the login
  keychain (claude reads `loggedIn: false` there even when logged in).
- `chartroom node init` makes this machine a node: its own budgets (max workers, cpu and memory
  share, battery, priority, project roots) in `~/.config/chartroom/node`, defaults from its own
  probe. It makes no home. `chartroom node probe [--json]` prints what `nodes` reads, and
  `doctor` says whether this machine is a node.
- Permission cards: a Claude worker's permission prompts come to chartroom instead of waiting on
  its terminal (docs/permits.md).
  - **Three hooks on every Claude worker** (hc, herdr, tmux, cmux, and now headless):
    `PreToolUse` (`hook <id> pre-tool`, which replaces `pre-bash`, still accepted),
    `PermissionRequest` and `PermissionDenied`.
  - **One policy file, `lib/permit.jq`.** It allows routine work inside the worktree and what the
    task's grants (`new --grant` or `permit grant`: push-branch, open-pr, merge-auto, comment-pr)
    let through.
  - **The rest becomes a card.** The card wakes the XO as `permit: asks p-xxxx: ...`, and the
    worker's call waits `CHARTROOM_PERMIT_WAIT_SECONDS` (900), then is denied.
  - **`chartroom permit ls|show|answer|grant|revoke|grants`.** Answers are `once`, `always` (until
    the task closes) or `deny` with a note. The first answer wins, and a late allow is kept as a
    one-time pre-approval plus a steer.
  - **Auto mode's classifier refusals** are recorded, with a retry card.
  - **The audit trail.** Every outcome is a `permit:` event, a new core kind that
    `chartroom event` refuses.
  - **A worker cannot answer its own card.** The verbs refuse it, by its environment or a worker
    ancestor, and the hook denies its tool calls that touch the record.
  - **Watch and state.** An open card that a call waits on (not a retry card) makes the task
    `decision`, and the prompt it shows does not wake the XO twice.
  - **A card closes at once if Claude goes on without it** (`permit: closed p-xxxx`): its terminal
    answered the prompt (seen in the session transcript), or the worker stopped. `close` archives
    the record into the task.
- A Bash guard for Claude workers: a pattern kill is refused. A worker's `pkill -f` stopped the
  commander's dev server and other workers' servers, since theirs match the same pattern. Every
  Claude worker chartroom launches with `--settings` (hc, herdr, tmux, cmux) now gets a `PreToolUse`
  hook on `Bash`, `chartroom hook <id> pre-bash`. It denies `pkill`, `killall`, and a `kill` fed by
  `pgrep`, `pidof` or `ps | grep`. The agent is told to stop only processes it started, by their
  PID, or its own port's listener (`lsof -ti tcp:<port> -sTCP:LISTEN`). `kill <pid>` still runs.
  Each refusal logs `note: blocked a pattern kill: <command>`. The deny holds under
  `bypassPermissions` (verified on Claude Code 2.1.329). headless:claude and Codex workers are not
  guarded yet.
- A stall watchdog: a task in flight (not `waiting`, not parked, not at a prompt already raised)
  whose output and events have not changed for `CHARTROOM_STALL_MINUTES` (default 10; `0` turns it
  off) wakes once as `stalled: no output or events for N min ... Last output: ...`, on hc, herdr,
  tmux, cmux, headless and command. New output or an event re-arms it. What ticks by itself is not
  output, and a command still using CPU holds the wake back, up to
  `CHARTROOM_STALL_BUSY_MAX_MINUTES` (default 60). The watch looks at a task at most every
  `CHARTROOM_LOOK_INTERVAL` seconds (default 60).
- Idle hc:claude workers park, and resume on demand. A worker whose agent has been at rest for
  `CHARTROOM_PARK_AFTER_MINUTES` (default 60; `0` turns it off) is parked by the watch: its
  screen goes to `pane.log`, `note: parked (session <id>; ...)` is logged, and its terminal ends,
  freeing its agent and MCP servers (measured on live idle workers: 4 processes and 1.06–1.11 GB
  each). `steer`, `attach` and the Herdr panel's Open worker resume it in a fresh hc terminal in
  the same worktree and tab (`claude --resume <id>`, the message as its first prompt, confirmed
  by the prompt hook): the message is taken about a second after the terminal starts (verified
  on claude 2.1.318). `accept` parks a worker at once; `chartroom park <id>` parks one now and
  `park --due` every one due; `sweep --apply` parks the ones due, and its dry run lists them. A
  worker is never parked mid-turn, blocked at a dialog, joined, while a tool command it started
  still runs (a dev server, a monitor, a background wait), or without a recorded session and its
  transcript. A parked worker reads `live: parked` everywhere, keeps its task state, and is never
  probed by the watch. A resume that fails logs `note: revive failed: ...`, which wakes the XO
  once; the task stays parked. Each hc:claude dispatch now starts claude under a session id
  chartroom picks (`--session-id`, meta `session_id`), and the prompt hook records the id Claude
  reports; a worker from before that is recognised from Claude Code's own session record when
  its transcript is the task's. Codex's notify records its thread id (`thread_id`); hc:codex
  does not park yet (hc reports no turns for Codex).
- The `hc:<agent>` session runner (`hc:claude`, `hc:codex`): workers in herdr-core terminals,
  which the Herdr app shows. Workers on `herdr:*` live in the separate `herdr` server, which the
  app never shows. One terminal per task, named after it, started with `hc run --bg --no-parent
  --no-notify` in the worktree, so it outlives the XO's session and hc types nothing into the
  XO. The terminal runs chartroom's launcher (hc gives it the core's environment, not the
  caller's), with the brief's line as `run`'s task argument, so nothing is typed into a booting
  agent. Labels place it in the app: `herdr.space` of the space named `$CHARTROOM_WORKSPACE` and
  a `herdr.tab` of its own; the app adopts it without moving the person's focus, and chartroom
  names the space and the tab (`<short id> · <title>`). It never uses `space.new`, which focuses
  the new space. Dispatch works with the window closed: the labels are on the hc side, and the
  names follow at the next dispatch or `attach`. `steer` = `hc send`, confirmed by the prompt
  hook's signature (and never typed into a blocked agent); `peek` = `hc read`; `stop` =
  `hc interrupt`; `attach` = `herdr-app do agent.focus`; `close` ends and removes the terminal,
  and the app drops its tab. `watch` wakes from hc's own agent state: blocked, error, a turn
  ending without a report (hc's turn count catches one `watch` never saw working), and a lost
  terminal, including one whose agent hc's keep replaced with a shell; a Codex worker keeps its notify hook for turn ends (`hc:codex` is not yet run against
  a real codex). `doctor` rows `hc:claude` / `hc:codex` are available only when the core answers
  on its socket, which is checked before any `hc` command runs (every `hc` command starts a core
  when none answers).

- Readable events. The radar's side panel and the new task page set a worker's event as a note:
  the kind as a badge and `[breaking]` as a red tag, a headline (the first sentence or clause),
  labelled parts (`Cause:`, `Options:`, `Need:`, `Report:` ...) as headed blocks, numbered options
  as a list with the recommended one marked, several `; `-separated facts as bullets, task-file
  paths as links to that task's page and URLs in a new tab; prose in a proportional face at a
  reading width, monospace only for ids, SHAs, paths and commands. The parser
  (`lib/dashboard/eventfmt.js`) is pure and tolerant: what it cannot place stays as paragraphs,
  and every word comes back in order. Events read as a timeline, newest first, with relative times
  and a filter by kind: a decision or blocker, the XO's steers ("XO → worker") and the worker's
  follow-up form one collapsible thread, a run of progress collapses to the newest, and agent noise
  folds into an "N system events" toggle (buttons with `aria-expanded`).
- A page per task: `/task/<home>/<id>` (`?m=<machine>` for another machine's), linked from the
  radar's panel ("open full page") and every card on the board. The header (title, project, home,
  machine, state, waiting on and until, last activity), the latest decision or blocker, the
  commander's intent, the events timeline, `report.md` rendered as sanitized Markdown with tables
  (`lib/dashboard/markdown.js`), artifacts and pages, the live pane (read-only), and a
  `/continue <id>` copy button; printable and phone-sized. It is a thin client of the radar's
  calls, and of the board for a task the radar does not draw. The server splices its shared
  scripts and styles (`eventfmt.js`, `markdown.js`, `stacks.js`, `eventfmt.css`) into each page at
  `<!--@include:...-->`, so the pages stay self-contained under the same CSP; a shared file that is
  missing, or holds what could end its `<script>` early, keeps the last good page.
- The radar's ships are robots: each state shows in the robot (lit eyes and a blinking antenna
  while working, an hourglass while waiting, a red "!" sign when blocked, a "?" bubble at a
  decision, asleep when silent, broken when lost, docked with a check, tipped over when failed);
  the XOs wear a captain's cap.
- Radar stacks: related tasks (a shared ticket key; one naming the other in its brief or events;
  a branch cut from another's; one project and one title but for a trailing number) stand in one
  stack in the sector of the most urgent member, with a count, fanned out over the map on a click
  (`lib/dashboard/stacks.js`, deterministic). `status --json` rows add `base` and `mentions` (the
  other open tasks a task's brief or events name) for it; an older chartroom's tasks still stack by
  ticket and title.
- The radar's "active only" view, the default: a docked task quiet for `CHARTROOM_RADAR_DONE_HOURS`
  (24) and a task whose session is gone and quiet for `CHARTROOM_RADAR_STALE_DAYS` (3) fold into
  each machine's **archive (N)**, shown with one click (`a`), remembered by the browser; the header
  says "N active · M archived". A breaking report is never archived. `radar machines` prints both
  cutoffs and `/api/radar` carries them.
- `chartroom event <id> <kind> --detail "<the rest>" <headline>`: the rest as the headline's
  `Details:` part, on the same one line. The brief's protocol gains a short rule for writing an
  event (a headline of at most ~140 characters first, then the labelled parts, the long part in
  report.md), and the chartroom skill holds the XO's own steers to it.
- Pages: reports the commander reads in the dashboard and prints to PDF, instead of Claude
  artifacts. `chartroom artifact add <id> --kind page --title T [--description D] <file|->` keeps
  one self-contained HTML file, `tasks/<id>/artifacts/<slug>.html` (an inbox item's under
  `inbox/<i-xxxx>/artifacts/`), beside the usual sidecar, which now also holds `description` and
  `task`. A fragment is wrapped in the default page (`templates/page.html`, `templates/page.css`:
  the title, description, project and date on top; light and dark from the reader's setting; print
  styles with page margins, repeated table headers, unsplit rows, table cells that wrap between words
  (code anywhere) and wrapped code; callouts,
  badges, key-number tiles); a whole document is kept as written. Either way the page policy goes
  first in it (no scripts, nothing fetched; inline styles and `data:` images only), images given as
  files beside the source are inlined as `data:` URIs, and scripts or references to other sites are
  warned about. A page that looks like it holds a secret (the relay check) is refused and nothing
  is saved; `--no-secret-check` is for a false alarm. Refs, `list`, `show`, `copy` and `done` work
  as for the other kinds; a slug that changes kind keeps one text file. New subcommands:
  `artifact open <ref>` (the dashboard's viewer, starting the dashboard if it is not up),
  `artifact export <ref> [--out FILE|DIR]` (the file itself), `artifact pdf <ref> [--out FILE|DIR]
  [--paper SIZE] [--landscape]` (headless Chrome, Chromium or Edge: `CHARTROOM_CHROME`, else PATH,
  else the usual app locations; a copy of the page with the policy first, in a throwaway profile
  that never touches the macOS keychain or the network by itself, with no Chrome left running;
  paper from `CHARTROOM_PDF_PAPER`, default letter; `CHARTROOM_PDF_TIMEOUT`, default 60s), and
  `artifact template [--body]` (the default page around a sample body). `artifact publish <ref>
  --to <provider>` is the documented hook for hosting a page later (Vercel, or a link service of
  our own): it refuses with "publishing is not configured" and uploads nothing. `doctor` reports
  the Chrome it would print with (`pdf` in `--json`), or why there is none.
- The dashboard serves pages: a **pages** link in the header lists them (`/pages`, from the new
  `/api/pages`), and a page's chip on a card opens its viewer (`/pages/<task|inbox>/<id>/<slug>`,
  `lib/dashboard/pages.html`), which shows the page in a sandboxed frame with **Download PDF** (the
  same `artifact pdf`, one print at a time, as an attachment, and never for a request another site's
  page makes, by its `Sec-Fetch-Site`) and **open alone**. A page's HTML is
  served only when its sidecar says it is a page, under its own policy: `sandbox` (so it runs no
  scripts and has an opaque origin even when opened alone), `default-src 'none'` with inline
  styles and `data:` images only, and `frame-ancestors 'self'` with `X-Frame-Options:
  SAMEORIGIN`; its links open in a new tab. Behind the access token like the rest when exposed.
- Workers make pages: the brief's protocol (launched and joined) tells a worker to make one when
  the commander will read the result themselves, with the default template's rules, never a
  secret in it, `report.md` still the XO's record, and the page's ref named in the `done` event.
  The chartroom skill says the same for the XO, and `bearings` and `continue` name a task's page.
- `mods/herdr-chartroom`: the Tasks panel for the Herdr app, now in the repo (every home's open
  tasks from `chartroom radar --json`, in the radar's sectors). A click on a task passes it to
  that task's home's XO: `/continue <full id>` (`$continue` for Codex) typed with `hc send` into
  the agent running in the home's own folder, found in the app's `terminals()`, and that XO's tab
  shown (`agent.focus`). Nothing is typed into a blocked XO (hc refuses without `--force`, never
  passed; its tab is still brought forward, so its question can be answered), a bare shell, a
  remote task, or a home with no XO open; a line under the header says why. The chevron still opens the details, where **Open worker** now lives: `chartroom attach`
  in the task's home for an `hc:*` worker, a tab attached to its herdr agent for `herdr:*`.
  Installed by copying into `~/.config/herdr-app/mods/chartroom` (the app loads a symlinked mod
  folder but does not hot-reload it). The XO lookup (`xo.js`) is unit-tested under node.
  It reads the radar only while on screen (a layout without the panel no longer counts as shown;
  an open overlay or a pane in the shown tab does), and then only after a change instead of once a
  minute: the app's `watchFolder` on each home's `tasks/` (a task's `meta.json`, `events.log`,
  `report.md` or `brief.md`; not a headless worker's `claude.jsonl`) or the state of a listed
  task's worker in `terminals()`, at most once a minute (the old pace, which a busy crew reaches),
  and every 5 minutes regardless (once a minute after a failed read or for a home it cannot watch). The schedule (`schedule.js`) is unit-tested under node.

### Changed
- **The README starts with a quickstart** and a table of what is new since 0.1.0, each feature marked stable or experimental with its default. Long sections moved to `docs/` (`dashboard.md`, `homes.md`, `crew-view.md`, `store.md`, `upgrading.md`, and the app's own section into `app.md`), word for word.
- **The privacy gate** also fails on a tailnet's MagicDNS name and on any email address in a tracked file other than a reserved example domain, a GitHub noreply address or Anthropic's noreply.
- `init` says how to set `CHARTROOM_PROJECT_ROOTS` even when it finds no likely directory; `app serve` with no registered home says how to register one; `install.sh` names the `install-skills` flag to pass.
- chartroom cleans up after itself. The rule "branches are never deleted" becomes "**chartroom never deletes unlanded work**".
  - **At close:** the task's branch is deleted once its work has landed: merged into its base, on origin at that very commit, or a merged pull request at it (asked of `gh`, so a squash merge counts). Otherwise it is kept, and close says why. A branch checked out elsewhere is kept, and a branch that moved during the check is left alone.
  - **`sweep`:** it deletes the branches of closed tasks whose work landed after they closed, removing a leftover clean worktree first. A branch no task record names is never touched.

- The app's cards read like a person wrote them.
  - **What the app tidies, for display only:** chartroom's own ids, paths, page refs and carry notes are dropped; an inbox line's first sentence is its title and never repeats as its body; several questions or steps show as a list.
  - **Finished tasks:** they wait in their own group, "Finished, waiting for your nod", with Accept all. Accept all leaves out any whose report still asks something.
  - **The permission card:** it leads with what the worker wants and why it came, in plain words, with no rule code. The command is folded to its first line, the answers sit on one row, what Always covers is said in a few words, and the repo replaces the path.
  - **The writers:** the XO skill, the brief's worker protocol and the inbox template now ask XOs and workers to write for the commander.

- The app's push waits for the XO first. A worker's permission card or decision is pushed only if it is still open after `CHARTROOM_APP_PUSH_HOLD` (120 s).
  - **Pushed at once:** breaking ones, escalated ones, and a card with less than the hold left.
  - **Withdrawn:** a pushed card answered since is withdrawn by its tag on devices that got it, Apple's excepted. The app closes such notifications when it opens.

- hc and herdr's own `blocked` state now wakes as `agent: awaiting-input: hc: ...` (or `herdr: ...`),
  logged like every other prompt, not as a bare `hc: ...` line.

- `watch` and `listen` wait on a doorbell instead of sleeping, so a wake comes within a fraction
  of a second instead of at the next poll: `chartroom event` (and every hook, note and steer
  record chartroom writes) rings the home's watches, `relay` the target home's, and a joined
  task's `steer` its `listen`. Medians measured on one machine (macOS, 50 live workers or one):
  event → `watch --once` 2.5 s → 0.11 s (one task) and 3.8 s → 0.12 s (50 tasks), relay → the
  other home's watch 2.2–2.7 s → 0.15 s, steer → `listen` 0.6 s → 0.1 s. A ring is one byte in
  a FIFO per listener, outside the home (`/tmp/chartroom-<uid>/bells/`, or
  `CHARTROOM_RUNTIME_DIR`), and carries no data: the files stay the only truth. It is coalesced,
  so not even a stopped listener can block a ringer; a dead listener's FIFO is removed by the
  next ring in its own home. On a ring the watch reads only the logs that changed since its last
  scan. Its full round (every task, the backends' state, overdue waits) still runs every
  `CHARTROOM_WATCH_INTERVAL` (still 3 s): that is how it sees what rings nothing yet (a
  launcher's or wrapper's `exited`, a line appended with `printf >>`, an hc or herdr state
  change). A filesystem without FIFOs: it polls as before.
- The watch's full round reads every task's `meta.json` with one `jq` instead of several per
  task, and skips closed tasks without one: at 50 live workers a round takes 0.5 s instead of
  1.3 s, and an idle watch 14% of a core instead of 27%.
- crew-view 0.5.0: the band reads the board only when something changed, not every 15 seconds. Each
  15-second round stats the home's new change stamp, `<home>/.changed`, without a process;
  chartroom rewrites it after each write of what the board shows (an event, a hook's line, a
  steer, a note, `new`, `dispatch`, `accept`, `close`, an inbox or focus change, an artifact, a
  relay into the home and its ack). The band runs `chartroom board --json` when the stamp's mtime
  moved since the last read began, and at least every 5 minutes for ages, `waiting` windows and
  what writes without chartroom (a worker's `printf >>` fallback, a hand edit). Measured live in
  an idle Claude Code session on a copy of a 10-task home: 38 board runs in 9¼ minutes before,
  3 after (one at wake, one 2 s after a `chartroom event`, one 5-minute refresh). crew-view-pi
  does the same. The stamp's path and meaning are a stable contract (README, "State format and
  event protocol"), for the radar and the Herdr panel too.
- The board leaves out a task closed before its recent window before building its row, and
  `status` every closed task, using the one `jq` over the meta files it already ran. A board
  run's cost now follows the open work and the recent window, not the home's history, and its
  JSON is unchanged. Per board run on copies of three homes (forks; CPU including children): 10
  task dirs 355 → 292, 0.54 → 0.44 s; 65 dirs 2,145 → 1,515, 3.8 → 2.5 s; 215 dirs 5,417 →
  1,385, 8.3 → 2.4 s.
- `watch` takes hc's agent state from hc instead of asking for it: one `hc events` stream per
  watch (a snapshot, then a line per status, turn or terminal change) replaces a `hc get` per hc
  task per round, and only the tasks whose terminal changed are compared. With every open task
  on the stream, or on a runner with nothing to poll, its full round runs every
  `CHARTROOM_WATCH_HC_INTERVAL` (60 s) instead of every 3 s; every `CHARTROOM_WATCH_INTERVAL`
  it still looks, without a fork, at the logs and task records changed since its last scan. No
  herdr command runs while herdr's socket is missing (the watch, `status`, the radar, `sweep`),
  and with a server up each round asks `herdr agent list` once instead of `agent get` per task.
  Measured over 120 s of `watch --once` on a scratch copy of a home with 15 open tasks (6 on hc,
  8 on a herdr server that is down, 1 subagent): 16.2% of a core (9,245 forks, 2,955 execs) →
  1.1% (733 forks, 189 execs); on one with 2 hc tasks, 2.5% → 0.3%. A real Claude Code turn
  ending now wakes 0.02–0.07 s after hc's line (polling: 0.1–2.4 s). What can come later: a
  terminal that vanishes with no event at all, found by the 60 s round's own `hc get`. When the
  stream ends (the core stopped, `hc update`) a full round runs at once and the watch polls
  until a new stream is in; it never starts a core to get one.
- A signal ends `watch` between rounds, so its EXIT trap runs as on any exit (one run from
  inside an interrupted `read -t` could leave the watch spinning); two watches of one cursor no
  longer take each other's temp file.
- A Claude Code XO waits for wakes with `chartroom watch --once` as a background Bash command
  (`run_in_background: true`, no `--timeout`), started again after it handles each batch,
  instead of a streaming `watch` under the Monitor tool whose 30-minute timeout woke the XO to
  re-arm it. A quiet fleet no longer wakes the XO, and starting the next batch is never news to
  the commander. `--once` keeps its own cursor, which a streaming `watch` never moves, so
  `references/harness-claude.md` has the XO check `chartroom status` before relaying anything
  from the first batch in a home that used a stream. `watch` itself is unchanged.
- The default `CHARTROOM_BACKEND_ORDER` starts with `hc:claude`, before `herdr:claude`:
  `hc:claude herdr:claude cmux:claude tmux:claude headless:codex headless:claude command`.
  `herdr:*` is unchanged and still the next choice where herdr-core is not running.
- `write_launcher` (`lib/session.sh`) can hand the launcher's own arguments to the agent
  (`--forward`), which the hc runner uses for the brief's line.
- The privacy gate fails on any author or committer email other than the owner's GitHub noreply
  address or a listed collaborator's (`collaborators`), and on an email in a trailer
  (Co-Authored-By and the like) outside its allowlist (`trailer_ok`: those addresses and
  `noreply@anthropic.com`). A merge through the GitHub web UI stamps the merging account's own
  email, which the name pattern alone can miss. A collaborator's earlier commits on `main` were
  rewritten to their GitHub noreply (same trees, messages and dates), so the whole history passes.
- The open-artifact counts (`status`, `board`, the lanes JSON's `.artifacts`) count pages too:
  `{open, message, runbook, note, page}`, and "1 page" on the status line. A page stays open until
  `artifact done` (read); the todo list does not owe one.
- `chartroom-panel`, a Claude Code mod (`mods/chartroom-panel`): the commander's live Chartroom
  fleet in a read-only pane beside the chat, the sibling of the Pi panel. It reads
  `chartroom status --json` only and shows the unfinished tasks — a row drops off when its `state`
  is `done`/`closed` or its `closed` field is non-null, and is kept otherwise, including a
  `state: decision` row whose worker is `live: done` (the filter never looks at `live`); an
  unknown unfinished state stays visible. Input-needed states (`decision`, `blocked`,
  `awaiting-input`, `waiting-overdue`, `review`) draw yellow, being-worked-on (`working`/`running`,
  `drafting`) green, quiet states (`stopped-silent`, `waiting`, `failed`, `lost`) dim. It
  auto-shows when the session is interactive and the cwd is the home (resolved through
  `chartroom doctor --json`), and never in a crew worker's session (`CHARTROOM_TASK` set or a
  `worktrees` path), nor in a `-p` run. It refreshes every 5 s on a timer with no model call,
  keeps the last tasks visibly STALE on any failure (never an empty fleet on error), and never
  runs `chartroom watch`. `/chartroom-panel [on|off|toggle|refresh|next|prev|pick <id>]` controls
  it (it never shadows `/chartroom`); the pane takes the keyboard on demand, the arrows walk the
  tasks and Enter brings one into the chat by pre-filling `/continue <short_id>` (never
  submitting), Esc hands the keys back. The pane opens with a transparent background, so it blends
  with the chat transcript instead of sitting in the engine's default grey docked-pane surface (a
  theme-safe choice: transparent shows the terminal's own background in a dark or light theme
  alike). While the pane is focused, single-letter keys act on the highlighted task (inert while
  typing in chat): `c` closes it with a two-press confirm (`chartroom close <id>`, keeping the
  branch, never `--discard`; the CLI's exact refusal is surfaced and success never faked; on
  success the task drops on re-poll), and `s` pre-fills a non-mutating recap request into the chat
  prompt. Close is the only mutation; everything else is read-only. The footer lists the keys in
  both states (`Ctrl+X Tab to select` when unfocused; the full `c close · s recap · ↑↓ · Enter ·
  Esc` legend when focused). Auto-show is on by default, and a durable per-home setting can turn it
  off across sessions: `/chartroom-panel default on|off` writes `autoshow=on|off` to a harness-neutral
  `$CHARTROOM_HOME/panel.conf` (KEY=VALUE, not a Claude-Code-only setting, so the Pi/Codex panels can
  read the same switch); unset = on, and a session `/chartroom-panel on|off` still overrides the
  default for that session. **Enter** on the highlighted task now *submits* `/continue <short_id>` in
  one press (fire-and-forget `$.prompt.submit`, focus returns to chat) rather than only pre-filling —
  `/continue` just navigates, so auto-submit is safe — and it never touches the composer, so a draft
  is left intact; the obsolete "copied … paste it at the prompt" notice is gone. `s` recap stays
  fill-only. Auto-show is triggered by **intent**, not the working directory: the panel appears when
  the session becomes the XO (the `/chartroom` or legacy `/captain` skill loads, via `skill.prompt`)
  in any directory, so running the XO from a project repo works; the home for reading `status` is
  still resolved through `chartroom doctor`. It stays inert in crew workers (`CHARTROOM_TASK` /
  `worktrees`) and `-p` runs, and `/chartroom-panel on` works in any eligible session. The auto-show
  intent is caught by three deduped triggers — `skill.prompt`, the `prompt.submit` of the
  `/chartroom`/`/captain` command, and the `Skill` tool call — so it still fires when a builtin
  plugin's `skill.prompt` handler runs first and sends the event past ours (`cc-plugin-sec-default`
  does). **Enter runs `/continue <short_id>` via `$.command.run`** (dispatching the slash command as
  if typed), not `$.prompt.submit` — submitting the text did not re-parse the command, so the
  continue skill never ran and the panel showed a false "sent"; it now shows an honest "running …"
  and a refusal corrects it. Installs alongside `crew-view`; they share no command.
- **The fleet radar** (`/radar` on the dashboard, `chartroom radar`) shows every open task on every
  home of this machine, and of other machines, as a ship on a scope. The six sectors are
  decision, blocked, adrift, under way, holding and docked. It is built to tell *blocked* (the
  worker said so, or the agent is at a prompt) from *waiting* (its own `waiting` report, with a
  countdown to its until-time).
  - **Records.** There is one record per task, keyed by machine, home and id. Each carries an
    honest state and a reason, what it waits on and until when, its last event, and its last
    activity. The state table lives in `lib/dashboard/radar.jq`, and its inferred-wait rule is
    the board's own.
  - **Panel.** Clicking a ship opens a read-only panel with the task's details, the worker's
    newest report, links to its files, and a live tail of its events and terminal (its own
    `chartroom peek`).
  - **XOs.** Each home's XO comes from herdr and sits on a bridge, marked "untracked: no events".
  - **Motion follows state.** Ships move only when their state changes, and a ping marks a real
    new event. With reduced motion they are placed without flights.
  - **Access.** It has keyboard navigation, a table view and a phone layout.
  - **Other machines.** They come from `CHARTROOM_RADAR_MACHINES`, else herdr's saved machines.
    They are read over `ssh -o BatchMode=yes` and only ever read: `status --json --all-homes`,
    `peek` and `cat` of a task file.
  - **Degrading cleanly.** An older chartroom is read as its default home and labelled as such.
    An unreachable machine keeps its last ships, marked stale.
  - **Cost.** The server collects off the request path, only while a radar page is open, with a
    change gate for this machine and process-group timeouts.
  - **Machine label.** `CHARTROOM_MACHINE_NAME` labels this machine (default: the host name).
- Relays between homes: XO-to-XO messages on one machine, with no daemon. `chartroom relay
  <home> [--re <id>] [--project P] [--from <this home>] <message|->` appends one record to the
  other home's mailbox, `relays/inbox.ndjson`, and writes nothing else there; a copy goes to this
  home's `relays/outbox.ndjson`; it prints the relay's id (`rl-<hex>`; rulings keep `r-<hex>`).
  Records are JSON lines (`{schema, kind: "relay", id, from, to, at, text, re, project}`), and
  acks are appended to the same mailbox (`{schema, kind: "ack", id, at}`). The other home's
  `watch` reads its mailbox every round and wakes once per relay,
  `[relay <id>] [from <home>] [<project>] [re <id>] <text>`: the `--once` cursor keeps the
  mailbox's offset under `@relays`, a stream starts at its end, only whole lines are read, a
  relay acked before the watch saw it never wakes, and a mailbox that shrank is never replayed.
  `relay ack <id>...` marks relays handled; `relay list [--all] [--json]` lists the open ones (and
  acked and sent ones). `--re <id>` replies, back to the sender's home the same way, and must name
  a relay between the two homes; a reply does not ack. Open relays show in `status` (`relays: N
  open from other homes`), in `inbox list` under "Relays from other homes" with their ids (`--json`
  gains `relays`), in the lanes JSON (`inbox.relays`) and the dashboard (a list under Needs you,
  never a card or a todo item), and in `inbox list`, `relay list` and `status` with
  `--all-homes`. A relay goes only to a registered chartroom home other than this one, and only
  from a registered home in its own name (`--from` must name this home). It holds at most 2000
  bytes (4000 as written, so each relay is one append), control characters other than newline and tab are dropped, and a message that looks like
  it holds a secret (a private key; an AWS, GitHub, GitLab, Slack, Stripe, Google or npm token; an
  `sk-` API key; a JSON web token; a `password=` assignment) is refused with nothing sent. Focus
  mode never holds a relay. The chartroom skill says when an XO relays (information and requests
  across homes only), that a relay received is a request to weigh, never an order, that anything
  needing the commander's word still goes to the commander, and that relays are shown labelled
  with the home they came from; bearings reads the open ones.
- Several XOs on one machine: one home each (one per company or client, say), side by side.
  A home may keep its own `config` (`KEY=VALUE`, as the config file), which wins over
  `~/.config/chartroom/config` for every key but `CHARTROOM_HOME`.
  `chartroom init --name <n>` writes it with a workspace (`<n>-crew`) and a dashboard port (the
  next free from 4518) of the home's own, and adds the home to a list of homes, `homes` next to
  the config file (`name=path` lines). `chartroom homes [--json]` lists them (path, workspace,
  port, open tasks, dashboard) and warns about a shared workspace or port, a nested home or a
  missing path; `homes add <name> [<path>]` registers an existing home without writing in it,
  `homes rm` unregisters one, `homes path <name>` prints its path for launchers. Without
  `CHARTROOM_HOME`, a command run in a registered home's directory (or below it) resolves that
  home, before the config file; the crew views do the same, and the Claude Code one names the
  home to every `chartroom` run. `CHARTROOM_DASHBOARD_PORT` sets the dashboard's port (`--port`
  still wins); the access cookie is now per port (`chartroom_dashboard_<port>`), so an exposed
  dashboard asks for its token link once after updating; the page's title and header and the
  lanes JSON (`home_name`) name the home. `sweep` leaves another registered home's work alone:
  its workers in a shared project's `.worktrees/`, its orphaned loops and its listeners are
  neither freed nor listed. `status`, `board`, `todo` and the new `inbox list [--json]` take
  `--all-homes`: the command, read-only, in every registered home with that home's own
  settings, one `== <home> · <path>` section each (`--json`: an array of `{home, path,
  current, result}`). `doctor` shows the home's name, its own config, the workspace and the
  dashboard port. The chartroom skill checks at session start that `doctor` names the
  directory it started in, keeps work in its own home and only reads the others; bearings reads
  every home when asked to or when the home oversees the others; join finds a home by its
  registered name.
- Focus mode: one project, or a few, at a time, with a held count so it is never left on by
  accident. `chartroom focus <project>[,<project>...] [--for 30m|4h|1d]` writes `focus.json` in
  the home and says what it covers; `chartroom focus [--json]` shows it; `chartroom focus off`
  ends it and lists what was held. A project is in focus when it equals a name or starts with
  `<name>-` (case-insensitive); `--scope <word>[,...]` narrows that to the items mentioning a
  word (a task's title or id, an inbox item's text), for one incident inside a project. The file
  is a small stable contract other tools can follow: `{"schema": 1, "projects", "scope",
  "since", "until"}`, absent (or past `until`) when off. While a focus is on, an item of another project is held when it
  would ask something of the commander: a task in `decision`, `blocked`, `failed`,
  `awaiting-input` or `done`, or a "Waiting on the commander" inbox item. `status` and `board`
  lead with `🎯 focus: <projects> · N held (since 2h)`, `board` marks held items and each lane's
  held count, and `watch` marks a wake from a project out of focus `[<id>] [<project>] [held]
  <event>` (still a wake: the XO does the routine work silently). `inbox add` says on stderr when
  focus holds the new item. `--for` ends the focus by itself: past its end every reader treats
  it as off, with no process to run, and `focus` says when it ran out. `status --json` rows and
  the lanes JSON's cards gain `breaking`, `in_focus` and `held` (in focus and not held while
  focus is off), and the lanes JSON a top-level `focus` (`{projects, scope, since, until, held}`, null
  while off); nothing else in either changes. The dashboard shows a focus strip with the held
  count, counts only what is in focus in its gauges, alert and tab title (which adds `🎯 N
  held`), dims other projects' cards and keeps them out of the ship's log; the strip's button
  hides them instead, remembered in that browser. The chartroom skill has the XO surface only
  focused projects, end each reply with the held line, and break focus only for a production
  outage, an active security exposure or data loss, labelled as breaking focus; `bearings`
  leads with the focus line, covers only what is in focus, and after `focus off` walks the held
  items first.
- Breaking reports: `chartroom event <id> decision|blocked|failed --breaking <text>` and
  `chartroom inbox add --breaking` start the text with `[breaking] ` (the event line format is
  unchanged). Focus mode never holds such an item, its wake is never marked held, and it leads
  Needs you. Every brief's protocol now tells the worker to use it only for a production outage,
  an active security exposure or data loss.
- crew-view 0.4.0: while focus mode is on, the band leads with `🎯 <projects> · N held` (never
  cut for width) and counts only what is in focus; the `/crew` pane adds the focus line under
  the legend and dims the rows out of focus. The pi crew view shares the code, so it shows the
  same.
- `chartroom todo`: your next steps, one list of what you owe the crew, made from the records
  chartroom already keeps: open "Waiting on the commander" inbox items, open `message` and
  `runbook` artifacts, and tasks in `decision`, `blocked` or `ready`. Breaking first (a
  `[breaking]` or `[urgent]` mark, a breaking card, or the word urgent or asap), then by the
  earliest date in the text, then oldest. `todo done <ref>` removes the inbox line (restoring
  `- (none)` when the section empties) or marks the artifact done; a task is never ticked, it
  clears when the XO relays the answer. `todo add [--project P] <text>` keeps your own item as an
  inbox item. `--all` shows what focus mode holds, `--json` the list. `lib/todo.jq` computes it
  from the board, and `board --json` (so the dashboard's JSON) carries it as `todo`; nothing else
  in the board changes. It reads focus mode's marks (each card's `held`, `in_focus`, `breaking`,
  the board's `focus`) and never decides a hold: urgency only orders the list.
- crew-view 0.4.0: your todo list under the band, built-in todo style (the first three items not
  held, `+N more`, the focus and its held count), and a `/todo` pane of all of it where the row
  with the ring takes `c` (copy), `d` (done, pressed twice), `o` (`/continue <id>`) and `a` (the
  held items). `/todo off` hides the list, `/todo add` and `/todo done` run the CLI's. `/crew todo`
  is the same command, and the way in where the person's own `/todo` command or skill holds the
  name. One chartroom pane at a time: opening the todo pane closes the crew pane and the other way
  around, so `/crew todo` with the crew pane open switches to the list (0.3.0 read `todo` there as
  an item id). A stat of `focus.json` and `inbox.md` every 3 s reads the board at once
  when either changes, so focus mode turning on or off shows without a restart. Registering a
  command no longer stops the mod's start when Claude Code refuses it.
- The pi crew view gains the same list under its band and a `/todo` browser (`o` puts
  `/skill:continue <id>` in the editor); `/todo off` is kept across `/reload`.
- The dashboard shows a "Your next steps" strip above the lanes: the first five items not held,
  each with its short id (a click copies `/continue <id>`) and due date, and the focus with its
  held count.
- Artifacts: drafts that outlive the chat. `chartroom artifact add <id> --kind message|runbook|note
  --title T <file|->` keeps text the XO drafted for the commander (a message to send, commands to
  run, a note) with a task (`tasks/<id>/artifacts/<slug>.md`, plus a `.json` with title, kind,
  project, created, updated, done) or an open inbox item (`inbox/<i-xxxx>/artifacts/`, which
  outlives the item's line; anything else a worker keeps in `artifacts/` is never listed or
  overwritten). Refs are `<id>/<slug>` with the dashboard's short id or inbox tag
  (the id alone when it has one open artifact); adding the same slug again overwrites. `artifact
  list [<id>] [--all] [--json]`, `show <ref> [--path]`, `copy <ref>` (`CHARTROOM_CLIPBOARD`, else
  `pbcopy`, `wl-copy`, `xclip`, `xsel`, else it prints) and `done <ref>`. Dashboard cards (task and
  inbox) show a chip per open artifact that copies the text and opens it in one click, and the
  server serves `/task/<id>/artifacts/<slug>.md` and `/inbox/<i-xxxx>/artifacts/<slug>.md`
  (read-only, the `.md` only). The lanes JSON gains `artifacts` on every card (`[]` when none) and
  a top-level `artifacts` count by kind; nothing else in it changes. `board` prints an item's
  artifact refs on its line, and `board` and `status` end with a count. The chartroom skill has
  the XO save whatever it drafts for the commander to send or run as an artifact and give the
  ref, never the text in chat alone; `bearings` lists open messages and runbooks under Needs
  you, and `continue` names an item's artifacts.
- `chartroom show <id> [--json]`: one item in detail, by any id `resolve` takes (a short id, an
  inbox tag, a full id). The board's card for it, plus what only the task's files say: the
  first lines of the commander's intent, the last five worker events, the outcome (the newest
  `done` or `failed`), the report's path and summary (its "Outcome" section, else its first
  lines), PRs, the open artifacts (as the board lists them, with their refs), the
  worktree and branch, and where the worker runs with the command that takes you there
  (`chartroom attach <id>`), all from disk. `--json` only adds fields to the card's. A task
  closed past the recent window still shows, from its record. It builds a one-task board, and
  `status_rows --id` now reads only that task's record, so a lookup is under a second on a home
  of 160 tasks (and `board` forks once less per task).
- crew-view 0.2.0: the `/crew` pane browses the items, the dashboard's equivalent inside Claude
  Code. Each row is a Button (Tab or the arrows walk them, Enter opens one) and opens into the
  item's detail from `chartroom show --json`, with one-letter actions: `c` puts
  `/continue <id>` in the prompt (Enter runs it; a draft is kept and the line copied instead),
  `y` copies the id, `p` a PR URL, `a` an artifact's text, `r` reads the report in the pane,
  `b` goes back. `/crew <id>` opens an item directly. The band, the XO-only scope and the
  inert-until-the-skill-loads behaviour are unchanged.
- `mods/crew-view-pi`, the same band and browser for pi (0.87 or newer), gated the same way
  (`/skill:captain` or `/skill:chartroom`, or the model reading either skill, in the XO's
  session in the chartroom home); `c` puts `/skill:continue <id>` in the editor. It shares the
  Claude Code mod's lane, band and detail code. Install with
  `pi install <checkout>/mods/crew-view-pi`.
- crew-view 0.3.0: the `/crew` pane closes. Every view's first row reads `q: close`; `q` or Esc
  closes it from any view (Esc also from an idle, empty prompt, where it used to only hand the
  keys back), bare `/crew` toggles it, and a closed pane opens next on the lanes with the ring on
  the row last opened. `/crew off` hides the band (and closes the pane) for the session, and
  `/crew on` brings it back; the 15 s board read rests while neither shows. The pi crew view
  gains the same header, `q` closing from every view, and `/crew off`/`/crew on`, kept across
  `/reload`.
- `chartroom sweep`, and a `sweep` skill (linked by `install-skills`): an audit of what the crew
  left running, and with `--apply` freeing the safe part of it. It finds sessions of finished
  tasks, done tasks safe to close (worktree clean, every commit in the base ref), orphaned
  `watch`/`listen` loops and second dashboards, and dev servers, watchers and daemons running from
  a closed task's worktree or a chartroom worktree path that no longer exists (by working
  directory and argv, whatever the program), with age, CPU time, %CPU, RSS and machine load.
  A dry run by default. `--apply` closes through `chartroom close`, stops closed tasks' sessions
  (a herdr tab or pane only when herdr places it in the task's own tab or worktree), kills the
  rest (TERM, then KILL after 5s, only if the pid still runs what was planned), and logs each act
  to `sweep.log` and the task's events. It never touches in-flight work, never `--discard`s,
  never closes uncommitted, unpushed or unmerged work, and never treats a joined session's
  directory as a worktree; anything else is listed under "needs a human" with the reason, once
  the task has been idle `--idle-hours` (default 24). The default output is one summary line
  plus one short line per item that needs a human (at most 10), so an agent spends few tokens
  on it; `--verbose` lists the safe set item by item, `--json` has everything. All detection
  and rules are code (`lib/sweep.sh`, `lib/sweep.jq`). The chartroom skill runs it at session
  start and when the fleet goes quiet; bearings folds its needs-a-human items into "Needs you".
  macOS and Linux (POSIX `ps` columns; `/proc` or `lsof` for working directories); not on Git
  Bash. New config: `CHARTROOM_SWEEP_IDLE_HOURS` (24), `CHARTROOM_SWEEP_SETTLE_MINUTES` (60).
- `mods/crew-view`, a Claude Code mod: the crew live in the XO's session, as a one-line band
  above the prompt with one emoji per lane and each needs-you item's project
  (`⚓ 🏃 3 · 🙋 2 [shop] 108a, [billing] 9c1e · 💤 1 · ✅ 1 · ❌ 1`, emoji counted as two
  columns so it never overflows) and a `/crew` pane with the legend and the board's lanes,
  polling `chartroom board --json` every 15 s. It wakes only once the session loads the
  `captain` or `chartroom` skill, and only in the XO's session; it stays inert in every other
  (workers, `claude -p`, worktrees), detected from env and files without running a process.
  Listed in the marketplace: `/plugin install crew-view@chartroom`.
- Every question carries its project. `chartroom inbox add --project P <text>` writes
  `- [i-xxxx] <date> — [P] <text>` (a repo path is reduced to its directory name; any other
  name, such as `multi`, is kept), and `chartroom inbox project <i-xxxx> <P>` labels an
  existing item. Inbox items in `dashboard --json` / `board --json` and `resolve --json` gain a
  `project` field (`null` on an unlabelled line, so older inboxes read as before; nothing else in
  the JSON changes). `board` prints `[project]` after the short id on every line, the dashboard
  shows the project above the title on Needs you cards (and next to chat approvals), `status`
  puts the PROJECT column right after ID, and every `watch` wake reads
  `[<id>] [<project>] <event>`. The chartroom, bearings and continue skills make it a hard rule:
  every question, decision or approval the XO puts to the commander leads with
  `**[project]**` (or `**[project · short id]**`, `**[multi]**`, `**[chartroom]**`), and a
  structured question tool's header (AskUserQuestion's chip) is the project name, never a
  generic word.
- The dashboard on the network: `chartroom dashboard --host ADDR` binds another IPv4 address
  and `--expose` every interface (`CHARTROOM_DASHBOARD_HOST` sets the default; it stays
  `127.0.0.1`). Beyond loopback every request but `/healthz` needs an access token
  (`.dashboard.token` in the home, random, `0600`): `?token=` once, then an `HttpOnly` cookie,
  compared in constant time. Starting it prints a warning naming the bound address and one URL
  per interface address, with the token; `--no-token` serves without one (the `Host` guard
  stays). `doctor` shows the bind address, whether a token exists and where a running dashboard
  listens. Read-only as before.
- Joining a running session. Tell an agent session you started yourself "join chartroom" (the
  new `join` skill, linked by `install-skills`) and it becomes a supervised worker of the home:
  `chartroom join` records it as a `joined:<agent>` task in its own directory and branch (no
  new worktree; `close` only marks it closed and never removes or cleans the directory), the
  agent writes its own brief, and re-running join in the same session returns the same task.
  Steering goes through a mailbox: `chartroom listen <id>` blocks until the XO's next message,
  prints it and marks it read, and `steer` reports `delivered` only once it was read, else
  `queued, not yet read`. In Claude Code the listener runs as a background command, so an idle
  session wakes when a message lands (verified on 2.1.293); Codex and other agents use
  `listen --check` between steps. tmux and herdr panes are recorded only when verified as the
  session's own (by process ancestry), for peek, attach and stop. The skill's session-scoped
  hooks report turn ends and prompts through `chartroom hook --session`, found by session id
  in `${XDG_STATE_HOME:-~/.local/state}/chartroom/sessions`; the agent's pid ending is recorded
  once as `exited` and wakes `watch`. `doctor` lists `joined:claude` and `joined:codex` with
  their steering. New config: `CHARTROOM_JOIN_ACK_WAIT` (seconds `steer` waits for the read,
  default 20).
- A rulings ledger. `chartroom rule add --topic <slug> "<text>"` appends the commander's
  lasting preference to `rulings.log` (`<ts> [r-xxxx] topic=... supersedes=... src=... :: text`,
  append-only); the newest ruling in a topic wins and records the one it supersedes, and the
  live set is rendered into a generated block in `commander.md` (or a legacy `captain.md`),
  leaving hand-written text alone. `rule retire`, `rule list [--all] [--json]` (with supersede
  chains) and `rule render` round it out. `rule draft` and `rule import <map> [--apply]` move an
  existing file's hand-written bullets into the ledger once: a dry run by default, and a backup
  under `records/` before anything changes. The chartroom, bearings and continue skills record
  preferences with `rule add` instead of editing `commander.md`, and the template gains the
  empty block.
- README: an optional local hostname for the dashboard (`http://chartroom/`), a Caddy
  reverse proxy on its own loopback address that rewrites `Host` past the rebinding guard.
- A `captain` skill: the chartroom skill under its older name, with a table of the older
  words (captain, `captain.md`, `cap`, the old backend names). `install-skills` links it with
  the others, so `/captain` and a legacy home whose `AGENTS.md` asks for it keep working.
- README: updating chartroom, running it on several machines (what to share, what stays per
  machine), and moving a home from before chartroom (config, skills, a helper shim for briefs
  already handed out).
- Dashboard themes: `chartroom` (the default) and `hud`, a machine-vision look in red and
  amber with scanlines, a header radar and a reticle that locks onto cards. Same lanes and
  cards in both, each with light and dark variants and reduced-motion support. Pick the
  server's default with `chartroom dashboard --theme NAME` or `CHARTROOM_DASHBOARD_THEME` (env
  or config file). A theme menu in the page overrides it per browser, next to a light/dark/auto
  toggle.
- Short ids. Every task has one: its 4-hex suffix (`fix-login-21ba` -> `21ba`), grown to the
  shortest unique suffix when two open tasks share it (`n-21ba`, `g-21ba`); an id given with
  `new --id` is its own short id. Items under "Waiting on the commander" in `inbox.md` carry a
  stable `[i-7f3a]` tag right after the bullet, written once by `chartroom inbox add <text>` or
  `chartroom inbox tag` (for hand-written lines; idempotent), so adding or removing items never
  moves them. `chartroom resolve <id> [--json]` maps a full or short id back to the task or
  inbox item and fails on an unknown or ambiguous one. `status --json` rows and every
  dashboard card gain `short_id` (existing fields unchanged); the dashboard shows it on each
  card's top-right corner and copies `/continue <id>` on click (with a brief "copied").
- `chartroom board [--json] [--color|--no-color]`: the dashboard's lanes in the terminal, built
  from the same `dashboard --json`, one line per item (short id, title, state, last event),
  colored only when stdout is a terminal and `NO_COLOR` is unset.
- A `continue` skill (`/continue <id>`): the XO resolves the id and takes the commander
  straight to the point: the pending question (asked with the agent's question tool,
  recommendation first), the outcome and landing options, or a one-line status.
  `install-skills` links it with the others.
- A `waiting` worker event: a worker records it right before ending a turn to wait on
  something (CI, a review, a timer, a person), with an optional `until <UTC time>`. A stopped
  worker whose newest report is `waiting` is `waiting` in `status` (In progress on the
  dashboard, with what it waits on and until when) instead of `stopped-silent`; past its window
  (until-time + `CHARTROOM_WAITING_GRACE_MINUTES`, default 15, or `CHARTROOM_WAITING_MAX_MINUTES`,
  default 120, without one) it is `waiting-overdue` (On hold). `watch` no longer wakes on a turn
  end or exit right after `waiting`, and wakes once, as `waiting overdue: ...` (recorded as a
  note), when the window runs out. `status --json` rows gain `waiting_on`, `waiting_until` and
  `waiting_since`. The brief protocol documents the new kind.
- `chartroom dashboard open`: reuse this home's dashboard if it answers, else start it as a
  daemon (replacing a stale pid file), then open it in the browser (`CHARTROOM_OPENER`, `open`,
  `xdg-open`, or print the URL). A new `dashboard` skill (`/dashboard`) runs it, and
  `install-skills` links it with the others.
- `chartroom dashboard [--port N] [--open] [--daemon] [--no-gh]`, `dashboard stop|status`, and
  `dashboard --json`: a local, read-only web page of the fleet in five lanes (needs you, in
  progress, on hold, ready for you, recently finished) with counts, last events, PR links and
  the task files. A Python standard-library server bound to 127.0.0.1 only, with a Host-header
  check, inline CSS/JS and no external requests; optional PR states from `gh`, cached, and
  harmless when `gh` is missing or offline. Works on a legacy `~/.captain` home.
- `chartroom status --json` rows also carry `last_at`, `updated`, `dispatched`, `closed`,
  `branch` and `has_report` (existing fields unchanged).
- `inbox.md` in the home: questions waiting on the commander and approvals given in chat
  that are not yet in a brief, so they survive a compaction or restart. `chartroom init`
  creates it (never overwrites), `chartroom status` prints a one-line count of open items,
  the XO skill keeps it current, and `bearings` folds its waiting items into "Needs you".

- A worker's `done` no longer marks its task done: it puts it in a new `review` state (finished,
  awaiting the commander's look), and only the commander ends that. `chartroom close <id>` closes
  it as before; the new `chartroom accept <id>` marks it `done` without closing (a
  `note: accepted` event; the worktree, branch and session stay). `review` shows in `status` and
  `board`, leads into the dashboard's Needs you lane (after `awaiting-input`; its reason says PR
  to review, PR merged or report to read), is on the todo list, is held by focus mode like the
  other asks, and stays in the Claude Code panel in the input-needed colour (the panel still
  hides `done`, now the commander's own accept). The dashboard's Ready for you lane holds accepted
  tasks not yet closed. `sweep` treats `review` as finished but never closes one: it closes only
  accepted (`done`) tasks, and lists a review task's open session as needing a human. Existing
  records are not rewritten: the state is derived from the log, so a task whose `done` event has
  no accept after it reads as `review`. The fleet radar docks a `review` task like a done one
  (labelled review). The `chartroom`, `continue`, `bearings` and `sweep` skills say so.
- `chartroom-panel` mirrors the board: it reads `chartroom board --json` (the dashboard's own lane
  logic) instead of filtering `status --json`, and draws the same five lanes in the same order under
  the same names (Needs you, In progress, On hold, Ready for you, Recently finished), each headed
  with its count and held count as `chartroom board` heads it, each card with the board's reason
  (a worker's finished work shows in Needs you as `awaiting review`, `PR to review` or `report to
  read`), inbox questions included. The header counts what needs you. From the focused pane, `a`
  completes the highlighted task (`chartroom accept`, two-press) beside the existing two-press `c`
  close; both run the CLI with the full id, show its refusal verbatim, and re-poll so the card moves
  as the board says. Enter (`/continue`) and `s` (recap) are unchanged.
- README reads on its own: the comparison with another project is gone; the differences that
  matter are listed under Design.
- Skills: the `chartroom` skill points at the dashboard and `board`; `continue` appends the
  commander's words to the brief's intent when it relays an answer.
- The dashboard page moves: working tasks show a heartbeat, a wake and ticking timers, waiting
  ones ride at anchor with a countdown, needs-you cards glow, cards glide between lanes, new
  events wash in, and counts tick. A ship's log strip shows the newest events. Cards are keyed
  by id instead of rebuilt on every poll. `prefers-reduced-motion` turns the motion off. The
  JSON API is unchanged.

### Removed
- Windows support, in WSL2 and in Git Bash: chartroom runs on macOS and Linux only. WSL2 is not
  special-cased any more, so `dashboard open` there uses only `CHARTROOM_OPENER` or `xdg-open`,
  and `doctor` no longer reports its platform or notes (`platform` and `notes` in `--json`).
  Gone with it: the `CHARTROOM_PLATFORM`, `CHARTROOM_HERDR_ANY_OS` and `CHARTROOM_HC_ANY_OS`
  settings, the dashboard server's `--bash` flag, the Windows CI job, `install.sh`'s launcher
  script (where `ln -s` fails, it now stops), and `install-skills`' directory junctions and marked
  copies. Output and behaviour on macOS and Linux are otherwise unchanged.

### Fixed
- **The app server and kept-alive connections.** A write the app server refused before reading its body (no identity, too large) now ends its connection. Tailscale Serve reuses connections, and the unread body used to be read as the start of the next request, which then failed with a 501.
- `chartroom nodes` and the app's Fleet count a machine honestly.
  - **The crew is counted apart.** A machine's slots are chartroom's own workers (hc terminals carrying a task), not every agent in its hc core. XOs and your own sessions show apart (`11/20 +3 other`), and placement's UTIL counts only the crew. An hc with no event stream still counts every agent, and says so.
  - **The cap is shown, not enforced.** `nodes` and Fleet say that nothing holds work back by max workers until placement ships.
  - **Tools are checked on the PATH a worker gets:** your interactive login shell's (`$SHELL -lic`, where mise and the like live), not an ssh session's. `path_source` says which. One reader, `login_path` (lib/core.sh), serves the probe and the brain's gate. `CHARTROOM_LOGIN_SHELL` replaces `CHARTROOM_BRAIN_LOGIN_SHELL`, which still counts.
  - **A broken tool says why:** its binary and the first line it printed, such as a library dyld cannot load.
  - **Disk:** `nodes` has a DISK column.

- A grant no longer lets the rest of its line through.
  - **The bug:** `git push origin <task branch>; rm -rf ~/x` was allowed whole under `push-branch`, and so was `… && curl … | bash`.
  - **Now:** a grant covers its own command, and every other command on the line must be one the local rule would pass. Otherwise the line is a card.
- The permission broker no longer reads arithmetic (`$((n + 1))`) as a command, nor an empty `{}` (`xargs -I{}`, `find -exec … {}`) as a group that splits the command.
- The permission broker classifies a call by what it runs, not by words it only carries.
  - **Quoted text:** a `$(...)` inside single quotes is data (`node -e 'f("$(az account get-access-token)")'` is no longer a secrets card). Inside double quotes, bare, or in a shell's `-c` script it runs and still cards. A `-c` script is now read wherever the shell is named (`find -exec sh -c '...'`).
  - **Read-only tools:** a web search or fetch that names the feature-flag service is no longer a flags card, and a web search is allowed locally on the prompt path (`local:search`). A read-only MCP tool's input no longer trips the flags check. The flag CLI, its API URL and an MCP tool that writes still card.
  - Inline code stays never-local: when Claude itself would ask about a `node -e` line, it is still a `commander:unlisted` card.
- The app: a grilling round works on the phone.
  - **The cause:** a later stylesheet kept its two desktop columns at every width, so the question was squeezed to one word a line.
  - **Now:** one column, with the question full width and its options as large targets. The question list becomes a progress row ("Question 1 of 3", a dot per question, previous and next); picking an option moves on to the next question.
  - **The bar and the breadcrumb:** the Submit bar sits above the tab bar and never covers an option, and the breadcrumb stays on one line.
- The app: tapping a notification lands on the item, not just the app.
  - **Where it lands:** a task's question, blocker or finished work opens the task's details; a grilling round its page; a permission card or a question with no task opens that card.
  - **The cause:** the tap handler called `navigate()` on the open window. That fails for a window the service worker does not control, and Safari has no `navigate()`.
  - **The fix:** the open window is now told where to go and answers that it heard. A closed app opens at the item, and a page that starts at the start page is sent there.
- A Codex worker at an approval prompt no longer sits unnoticed. hc reports no state for Codex and
  its notify fires only at a turn's end, so nothing woke the XO (one sat 45 minutes). Its terminal
  title says `Action Required` while an approval is up: hc:codex reads that from `hc events` at once,
  tmux:codex from the pane's title, cmux:codex from the screen, each as
  `agent: awaiting-input: Codex approval prompt: <command>`, then `agent: prompt-cleared`.
- `steer` no longer approves a Codex prompt. Text and Enter at its approval overlay ran the command,
  because the overlay drops the text and Enter takes "Yes, proceed", and `hc send` does not refuse
  an agent hc does not know is blocked. `steer` now refuses while a Codex worker is at a prompt.
- A dialog no longer loses a brief or misreports one. Codex's "Hooks need review", which every
  dispatch into a repo with Codex hooks meets, went unrecognised: hc dispatch said "did not take
  the brief" though it was queued, and tmux, cmux and herdr typed the brief at the dialog, which
  drops the text and answers it with Enter. Dispatch now raises it as `agent: awaiting-input` and
  exits 0; on tmux, cmux and herdr the watch delivers the brief once it clears (a herdr start blocked
  at a dialog no longer fails the dispatch). It is never trusted; `CHARTROOM_CODEX_HOOKS_DIALOG=skip`
  takes Esc instead, in a worktree chartroom created.
- Codex's title-generator thread no longer reads as the worker ending its turn. Its notify logged a
  false `agent: turn-ended`, which woke the XO as "stopped its turn without reporting" while the
  worker was just starting, and recorded that thread's id as the worker's `thread_id`.

- Every chartroom command starts with far fewer processes: the config
  file and the home's own config are read once, and the twenty-odd settings each run reads are
  set without a `$(...)`. Each setting forked twice, and ran a three-process `sed` pipeline when a
  config file exists: `chartroom version` forked 44 times (98 forks and 61 programs with a
  three-line config file), now 8 (11 and 9). Lookups, precedence and parsing are unchanged.
- A loop of `watch --once` calls no longer repeats a lost worker or misses an agent's state
  change between calls. A headless or command worker that vanished without an exit record woke
  every `--once` call, so with no `--timeout` the XO was woken again at once, until it closed or
  re-ran the task. The wake is now recorded as `note: lost: ... (pid N)`, like `waiting
  overdue`, so it fires once per process; a later run can still be lost. hc and herdr wakes
  (a blocked prompt, a turn ended without a report, a lost terminal) compared against a fresh
  look at the start of every call, so a change while the XO was handling the last batch became
  the baseline and never woke. The cursor now also keeps each hc/herdr agent's last state (and
  hc's turn count) as `@state:<id>` lines, and the next call wakes on what changed since; a task
  the cursor has never seen starts from no state, as its log is read from the start. A
  streaming `watch` behaves as before.
- herdr dispatch no longer dies on Claude's "trust this folder" dialog. `herdr agent start`
  answers `agent_not_ready` while it is up; chartroom now answers it (only for a worktree it
  created, as before) and delivers the brief. A folder it did not create stops dispatch with a
  message naming the tab. Dispatching again after a start that died closes the stale agent
  that held the task's name (`agent_name_taken`), but only in the tab chartroom recorded for
  the task and never while it is working.
- The dashboard on phones and tablets: the header no longer overlaps itself at tablet widths
  (768px), lane-count labels wrap instead of being cut, no text is under 12px below 1100px,
  every control is a 44px tap target on touch screens, and a card's last event shows up to
  three lines on a phone instead of one cut line.
- A running dashboard shows an updated page. The server read `index.html` once, at start, so
  after `install.sh` updated chartroom it kept serving the old page until restarted; a dashboard
  started before the "every question carries its project" change still showed Needs you inbox
  cards with no project. It now reads the page on each load (keeping the last good one if the
  file is missing or half-written mid-update). A dashboard already running needs one restart to
  pick this up.
- `steer` to a Claude session worker (tmux, cmux, herdr) no longer says `delivered` when only a
  fragment of the message was submitted. The UserPromptSubmit hook now records a signature of
  the submitted prompt (`agent: prompt-received sig=<12 hex> len=<n>`) and delivery is confirmed
  only when it matches the text typed; on a mismatch chartroom clears the input, retypes (at most
  3 times) and then fails. herdr Claude workers get that one hook (prompt mode) for this. Codex
  sessions have no prompt hook and now report `submitted, not verified` instead of `delivered`.
- Messages longer than `CHARTROOM_STEER_INLINE_MAX` (default 300) characters, or with a newline,
  are written to `tasks/<id>/messages/<n>.md` and the agent gets a one-line pointer to it, instead
  of being typed into the TUI where a newline submitted early or a long paste raced Enter.
- Event lines stay one per line: a newline in an event's text (a multi-line steer) is written as
  a space.
- `watch` no longer raises "stopped its turn without reporting" for a joined session that ends a
  turn with its listener armed, its normal resting state; it still does when no listener is armed.
- chartroom works when a GUI app (Claude Desktop, an IDE) launches the agent. Those start a
  login, non-interactive shell, where `env bash` is often macOS's bash 3.2 and Homebrew's dirs
  are missing or come after `/bin`. `bin/chartroom` now finds a bash >= 4 (on PATH, then in
  `/opt/homebrew/bin`, `/usr/local/bin`, `brew --prefix`, Nix profiles and MacPorts'
  `/opt/local/bin`; `CHARTROOM_BASH_SEARCH` replaces that list) and re-runs itself under it,
  with a guard so it cannot loop; with none found, the error names where it looked and how to
  fix it. On macOS it also appends Homebrew's bin dirs to PATH when they exist and are missing,
  after the user's own entries, so backends and the workers they spawn find herdr, tmux, gh and
  jq (`CHARTROOM_PATH_APPEND` replaces the list; empty turns it off). `doctor` shows the bash it
  runs under, what it was re-run from, and a thin PATH (`bash` and `path` in `--json`).
  `install.sh` applies the same search. The `join` skill's hooks read the session id with `sed`
  instead of `jq`, since they run in the launching shell before chartroom can fix its PATH.
- Short ids no longer fail under `nullglob` in a home with no tasks (a latent bug the artifact
  commands hit first).

- Checkouts are LF whatever `core.autocrlf` says (`.gitattributes`). A CRLF checkout stopped
  `bin/chartroom` at its first line.
- A config file with CRLF line endings no longer leaves a CR on every value.
- The dashboard's compiled python cache is no longer tracked.

## [0.1.0] - 2026-10-05

First public cut, extracted from a private tool and generalized.

### Added
- `chartroom` CLI: `init`, `doctor`, `project`, `new`, `worktree`, `dispatch`, `steer`
  (`--inbox`), `stop`, `attach`, `event`, `hook`, `status`, `peek`, `watch` (`--once`,
  `--timeout`, persistent cursor), `close` (`--discard`), `install-skills`, `version`.
- Backends as `<runner>:<agent>`:
  - `herdr:{claude,codex}`: first class, verified on herdr 0.9.1.
  - `cmux:{claude,codex}` (manaflow-ai/cmux, macOS): **implemented against the documented CLI,
    unverified on a real cmux install**. Covered by bats with a stub `cmux`.
  - `tmux:{claude,codex}`: one window per task, pipe-pane log, `attach`.
  - `headless:claude`: pre-assigned session id, live steering over a stream-json FIFO,
    `--resume` after the run.
  - `headless:codex`: `codex exec --json`, `exec resume` between runs.
  - `command`: any CLI from a template. `subagent`: Claude Code only.
- Automatic fallback down `CHARTROOM_BACKEND_ORDER`
  (herdr → cmux → tmux → headless → command), recorded as a `note` event. Explicit choices
  never silently downgrade.
- Agent-native wakes: Claude Code `Stop` / `Notification` / `UserPromptSubmit` hooks and Codex
  `notify` become `agent:` events.
- One trust-dialog policy across runners: answered only for worktrees chartroom created.
- Harness adapters: Claude Code plugin manifest, `references/harness-{claude,codex,generic}.md`,
  an AGENTS.md snippet, and `install-skills` for `~/.claude/skills`, `~/.agents/skills`
  (Codex, Gemini) and `~/.pi/agent/skills`.
- `install.sh`, config file `~/.config/chartroom/config`, `CHARTROOM_*` settings with `CAP_*`
  and `~/.captain` legacy fallbacks, a state `schema` field in `meta.json`.
- Commander / XO / crew persona; `commander.md` (a legacy `captain.md` is kept and read).
- bats suite (no AI CLI or multiplexer needed), shellcheck, and a no-personal-data gate in CI.

### Fixed (relative to the private tool)
- `dispatch` no longer holds the caller's stdout open until a headless or command worker exits.
- `claude -p` with stream-json input doesn't exit on a late stdin EOF; the wrapper ends it
  after its final result.
- Requires bash ≥ 4 explicitly, with a clear error on macOS's bash 3.2.
- The privacy gate also scans symlink targets and every commit's metadata.

[Unreleased]: https://github.com/wolzey/chartroom/compare/v0.2.0...HEAD
[0.2.0]: https://github.com/wolzey/chartroom/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/wolzey/chartroom/releases/tag/v0.1.0
