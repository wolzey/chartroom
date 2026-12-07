# Permission cards: a worker's prompts come to chartroom

A Claude or agy worker that needs a permission no longer waits at a prompt only its terminal can answer.
Each call ends one of two ways:
- **The policy answers it**, by the commander's rulings. This covers routine work inside the
  worker's worktree and whatever its brief explicitly grants.
- **It becomes a card for the commander.** The card goes to the watch's wake stream (and the
  XO), `chartroom permit ls` and the app. The answer goes back to the worker, so it carries on.

Codex workers are not covered yet (stage 2 of the design: Codex has its own approval mechanism).

## How it works

Every Claude worker chartroom launches has three hooks in its per-task settings
(`claude_settings_file`). That covers hc, herdr, tmux, cmux and headless.

| Hook | Runs | Does |
|---|---|---|
| `PreToolUse` → `hook <id> pre-tool` | before every tool call, before Claude's own permission check | **Guards** deny (the pattern-kill guard; touching the permit store; answering a permit; rewriting the task's control files). **Grants** and "always" rules allow: an allow here comes before auto mode's classifier. A call that is the **commander's** is sent to a prompt (`ask`) so the next hook makes it a card. A headless worker has no prompt, so the hook holds that call on the card itself. Anything else gets no opinion. |
| `PermissionRequest` → `hook <id> permission` | when Claude would show a permission dialog | The policy answers it, or it becomes a card that the hook waits on. |
| `PermissionDenied` → `hook <id> denied` | when auto mode's classifier refuses a call | Records the refusal, and raises a card offering the commander to allow a retry. |

agy uses a catch-all `PreToolUse` hook in the task's `.agents/hooks.json`. It normalizes
native and legacy file-tool arguments, then applies the same policy's guards, grants, local
rules and commander classes. The hook holds the call until a card is answered or expires;
it does not rely on an approval callback. Unknown tools, including MCP and browser calls, require
cards. `manage_task` status, list,
output and kill apply only to this conversation’s own background tasks and pass without cards.
`send_input` is checked as Bash, including the pattern-kill guard. `update_steps` (the live
checklist) and `update_focus` (the displayed focus phrase) pass without cards. In bypass, `invoke_subagent`,
`define_subagent` and `schedule` are denied until hook inheritance is verified. The hook pins the
permission mode at launch, so changing a setting requires a relaunch to take effect. agy defaults
to bypass mode; `CHARTROOM_AGY_PERMISSION` or task
`permission` can select `auto`, `accept-edits` or `plan` to retain agy's approvals. In those
modes an allowed hook returns no opinion, so agy still decides whether to prompt. An action can
therefore ask twice: once on a chartroom card, then again in agy’s own approval dialog.

The agy hook timeout is the card wait plus 60 seconds; the wait is pinned at launch. Invalid
payloads, unavailable task records and broker errors deny; a call the policy cannot judge is held
on a `commander:unjudged` card (see Security). Its launcher refuses to start if
hook creation fails. The [backend notes](../skills/chartroom/references/backends.md#agy-antigravity-cli-hcagy-herdragy-nodeagy)
cover tool names and limits. The later discussion of Claude's classifier, transcripts and
fail-open hook behavior describes Claude only.

### Answering a card

```
chartroom permit ls                      # open cards (--all: answered, expired, lapsed)
chartroom permit show p-1a2b             # one card as JSON
chartroom permit answer p-1a2b once      # allow this call
chartroom permit answer p-1a2b always    # allow this pattern until the task closes
chartroom permit answer p-1a2b deny --note "use the staging project instead"
chartroom permit answer 71b6/p-1a2b once # the card of that task (its id or short id)
```

- **A card's id** is `p-` and 8 hex digits, never one another card of this home had. Cards from a worker on a
  device are made there, where this home's ids cannot be seen; if two tasks ever have one id, a plain id means
  the one card of them still open. With none or several open, the answer is refused and names each as
  `<task>/<p-id>`: an answer lets a call run, so it is never guessed. The app always names the task.

- **The first answer wins.** A second answer is refused and names the first.
- **The wait.** The hook waits up to `CHARTROOM_PERMIT_WAIT_SECONDS` (900), then denies. The
  worker is told to post a `decision` naming what it needed. Nothing hangs, and nothing runs
  unapproved.
- **A late answer.** An allow given after the wait ran out becomes a one-time pre-approval of
  that exact call, and the worker is steered to run it again.
- **Retry cards.** A card raised by `PermissionDenied` works the same way, because the worker has
  already moved on.
- **A card Claude goes on without closes at once.** That happens when its terminal's dialog was
  answered, or the worker stopped. Claude does not stop a waiting hook when the terminal answers,
  so the hook watches for the call's result in the session transcript. It also closes the card on
  a signal or when its parent claude is gone. Either way it logs
  `permit: closed p-xxxx: the worker went on without chartroom's answer`, and the task is no longer
  `decision`. An allow given later is kept as a pre-approval.
- **"Always for this task"** stores the pattern shown on the card (also printed in the `asks` line
  and in `permit ls`). A prefix or glob pattern covers one plain command only, never a line that
  chains, substitutes or redirects something else onto it, so `npm test:*` does not cover
  `npm test && git push`. For Bash that is Claude's own
  suggested rule (`npm run test:*`) when it gives one, otherwise the exact command. For a file
  tool it is the path; for any other tool, the exact call. The rule ends when the task closes.
  `close` moves the task's `permits/` record into `tasks/<id>/permits/`, where nothing reads it as
  policy.
- **`--by`, `--via` and `--ruling`.** `--by app` is the app's answer; `--by commander` (the
  default) is an answer given on the commander's own word; `--by xo` marks an answer the XO gave
  directly under a standing ruling; `--by second-mate` marks an automated answer under a standing
  ruling. `--via` records the channel (`xo`, `terminal`, `app`, `second-mate`). `--ruling <r-id>`
  cites a **live** ruling in `rulings.log` (required for `--by second-mate`; superseded or retired
  rulings are refused). `--by second-mate` re-evaluates the card's entire call through `lib/permit.jq`
  and checks every matched class (never just the card's headline rule): it may answer a call when
  chartroom's policy allows it as local work (`local:*`) or under the cited ruling's own structured
  permit rule (`chartroom rule permit`), **or** when the call falls in `commander:unlisted` or
  `commander:elsewhere` with no forbidden class anywhere on the line **and** every program in the
  Bash command is on the explicit known-safe allowlist (read-only tools, plain shell/local file
  utilities, direct test runners, linters, formatters, and type checkers; or a safe file tool
  outside protected targets) so a live standing ruling can cover it by judgment. **Unknown means forbidden**: any program not on the
  allowlist (including cloud/cluster/infra CLIs such as `aws`, `gcloud`, `az`, `kubectl`, `helm`,
  `terraform`, `pulumi`, `flyctl`, `vercel`, and unknown tools), any network client (`curl`, `wget`,
  `http`, `xh`, `nc`, `ssh`, `scp`, `rsync`, `tsh`, `rclone`, `WebFetch`, ...), any `mcp__*` or
  unknown tool, and everything else is refused and must be escalated (`permit escalate --by
  second-mate`, which hands the card to the XO and keeps the app's push hold): `guard:*`,
  `commander:secrets`, `commander:money`, `commander:controls` (including `crontab`, `launchctl`,
  `systemctl`, `at`, `chsh`, `defaults write`), `sudo`, protected write targets (system dirs, shell
  rc/profile files, `~/.gitconfig`, outside `.git/hooks`/`.git/config`, `~/bin` and `PATH` dirs,
  agent-config/Library/secrets dirs, or chartroom-home paths outside the task's work roots —
  compared case-insensitively), unreadable lines/scripts, commands behind a precommand wrapper
  (`sudo`, `doas`, `env`, `exec`, `command`, `builtin`, `nice`, `nohup`, `time`, `timeout`,
  `gtimeout`, `setsid`, `xargs`, `caffeinate`, `noglob`, `nocorrect`, `stdbuf`), and any `outward`, `production` (including
  production reads) or `flags` call not covered by an explicit structured ruling rule.
  `--by second-mate` is also limited to `once` and `deny` (never `always`, so a single card answer
  cannot widen into a task-wide prefix rule; use `chartroom rule permit` for recurring policy rules).
  Later `always` matches log the actual actor (`by the XO's always rule`, `by the commander's always
  rule`, etc.).
- **`chartroom permit audit`.** Aggregates answered cards (across open tasks in `permits/` and
  closed tasks in `tasks/*/permits/`) alongside `by policy (ruling:r-xxxx)` allows from task
  events, grouped by actor (`commander`, `app`, `xo`, `second-mate`, `policy`) and by ruling id.
  Supports `--since <Nd|Nh|YYYY-MM-DD>`, `--by <actor>`, `--ruling <r-id>` and `--json`.

### Ruling-backed policy rules (`chartroom rule permit`)

A live standing ruling in `rulings.log` can carry a narrow, machine-readable permit rule so
rule-shaped work never becomes a card. Put rulings that carry a permit rule on their own narrow
topic (for example `review-temp-checks`, never a catch-all topic like `permits`):

```
chartroom rule add --topic review-temp-checks "reviews may run checks in /var/tmp/review-checks"
chartroom rule permit <r-id> --kind review --root /var/tmp/review-checks
chartroom rule permit <r-id> --cmd "custom-checker"
chartroom rule permit <r-id> --kind scout --grant prod-read
chartroom rule permit test <r-id> Write /var/tmp/review-checks/out.txt --kind review
chartroom rule permit ls [--json]
chartroom rule permit rm <r-id>
```

Omit `--class` on `--root` rules so both file writes (`commander:elsewhere`) and commands run inside
that root (`commander:unlisted`) are covered. Relative redirects after `cd` inside a work root or
scratch copy (`S=/tmp/scr; cd $S/tree && pytest > ../x.log`) resolve against the tracked directory
automatically.

- **Storage and lifecycle.** Specs live in `$CR_HOME/permits/rulings.ndjson` (already protected by
  `guard:store`), cached in `$CR_HOME/permits/.live-ruling-rules.json` with a content fingerprint of
  both `rulings.log` and `permits/rulings.ndjson` so a retired or superseded ruling can never stay
  cached. Only specs whose `r-id` is currently **live** in `rulings.log` apply: retiring a ruling
  deactivates its permit rule at once, and `chartroom rule add` refuses to supersede a ruling with
  an active permit rule unless `--force` is passed.
- **Safety fence (enforced at registration and in `lib/permit.jq`).** `guard:*` always wins first
  (`chartroom rule permit|add|retire|import` and `permit escalate` are denied by `guard:self-answer`).
  Ruling rules can never allow `commander:secrets`, `commander:money`, `commander:controls`, `sudo`,
  remote machines, or any `outward`, `production` or `flags` call except through `--grant prod-read`
  or `--grant comment-pr` (never `push-branch`, `open-pr` or `merge-auto`). Write tools (`Write`,
  `Edit`, `MultiEdit`, `NotebookEdit`) require at least one `--root`. `--root` rejects `/`, `~`,
  system and `/private/*` system directories, `/opt`, `~/.claude`, `~/Library`, `~/.config`,
  `~/.local`, secret directories and `$CR_HOME/permits`. `--cmd` requires plain words (checked under
  `plain_line`, no shells/wrappers, no outward/infra CLIs, no risky verbs such as `api`/`push`/
  `merge`/`deploy`, no inline-code flags).
- **Audit trail.** A match returns `allow` with rule `ruling:<r-id>` and logs
  `permit: allowed <desc> by policy (ruling:<r-id>)`. `rules_render` and `rule list` mark rulings
  with an active policy rule as `[policy]`.

### Grants

A brief's Authority is prose in a file the worker can edit, so the policy does not read it.
Grants that the policy enforces are named. They are set at creation with `--grant`, or later
with `permit grant`. A ship task starts with `push-branch`, `open-pr` and `comment-pr` (`CHARTROOM_DEFAULT_GRANTS`,
or `new --grant none`):

```
chartroom new --project ~/src/app --title "..." --grant push-branch --grant merge-auto
chartroom permit grant <id> open-pr         # permit revoke <id> <name>; permit grants <id>
```

| Grant | Lets through | Never |
|---|---|---|
| `push-branch` | `git push [-u] [origin] [<task branch>\|HEAD:<task branch>]`, and a bare `git push` while the worktree is on the task branch | `--force`, `--delete`, `--mirror`, `--tags`, another branch |
| `open-pr` | `gh pr create` for the task branch, and `gh pr edit` / `gh pr ready` on its PR | `-R/--repo` naming another repository |
| `merge-auto` | `gh pr merge [<task branch>] --squash --auto` | `--admin`, `--merge`, `--rebase`, `--delete-branch`, a PR number, `-R` naming another repository |
| `comment-pr` | `gh pr comment [<task branch>]` | `-R` naming another repository |
| `prod-read` | Calls that only read production or the feature-flag service. **curl:** no method but `GET`/`HEAD`, and any file it writes (`-o`, `-D`, `-c`, `--output-dir`) inside the work roots or `/dev/null`. **kubectl:** `get`, `describe`, `logs`, `top`, `events`, `explain`, `config view\|get-contexts`, `rollout status\|history`. **gcloud:** `describe`, `list`, `get-credentials`, `logging read`, `get-iam-policy`. A kubectl or gcloud read is covered on any cluster or project. A curl read is covered only when the call is a production or flags match, since a GET to any other host could carry data out. | A body or upload (`-d`, `--json`, `-F`, `-T`, even with `-G`), a config file (`-K`), a method or word the line cannot read (`-X "$M"`, `curl $OPTS`), a command fed by `xargs`, a secret (any kubectl word naming one, any `--raw`, `gcloud secrets versions access`), `exec`, `port-forward`, `cp`, `ssh`, and anything that changes |

A grant covers its own matches only. Production and flags matches are covered by `prod-read`;
outward-facing ones by the other grants. A command that also touches secrets, money or another
machine is still a card. So is a line whose other commands the local rule would not pass:
`git push origin <task branch>; rm -rf ~/x` is a card even with `push-branch`. A gh call's
`-R/--repo` (before or after the subcommand) must name the task's own repository (`owner/repo`,
`github.com/owner/repo` or its URL), and a gh PR call with bundled short flags (`-dR`, `-dH`)
gets no grant. Nor does a line that sets a `GH_*`, `GITHUB_*` or `GIT_*` variable, `HOME` or
`XDG_CONFIG_HOME` (`export GH_REPO=…`, `GIT_DIR=…; export GIT_DIR`, or `${GIT_DIR:=…}` and zsh's
`${(L)GIT_DIR::=…}`, which `set -a` exports), other than a pager, editor,
tracing or author setting. Nor does a command with an environment prefix, `GIT_SSH_COMMAND='ssh -i
key' git push` included: git's ssh program runs on the push, and cards as a variable that changes
what runs. Nor does git or gh named by a path other than a system one (`/usr/bin`, `/bin`,
`/usr/sbin`, `/sbin`, the directories a `PATH` may put first): `./git push origin <task branch>`,
`/tmp/scr/git push ...` or `/opt/homebrew/bin/git push ...` may run a program the worker wrote
(Homebrew's directories are the user's to write), and cards; `git push` and `/usr/bin/git push`
keep the grant. Nor does one `env -P dir` looks up
in `dir`. Nor does a command run in another directory:
by `git submodule foreach`, `npm explore` or `find -execdir`, past a runner's directory option
(`pnpm -C dir`, `pnpm --dir dir`, `uv run --directory dir`, `npm --prefix dir`, `yarn --cwd dir`,
`bun --cwd dir`, `poetry -C dir`, `pdm -p dir`, `mise -C dir`), or past a wrapper's in any spelling
(`env -C dir`, `env -Cdir`, `env --chdir=dir` or a prefix of it, `sudo -D dir`), or a script one
of these runs: it may run in another repository, as `git -C` may. Any other push a runner runs
keeps the grant (`pnpm git push origin <branch>`, `uv run git push origin <branch>`).
`prod-read`
cannot tell which host is production; it judges what a call does, not where it goes. A word
that is only a variable (`$OPTS`) is never trusted, but a variable inside a word
(`https://…/x$EXTRA`) is read as part of a URL. wget, httpie, aws, az, helm, ldcli and MCP tools
are not covered.

## The policy: `lib/permit.jq`

All the rules live in one file. **First match wins:**

1. **`guard:*` → deny.**
   - `guard:store`: the permit store (`$CR_HOME/permits`).
   - `guard:self-answer`: `permit answer|grant|revoke|escalate` and `rule permit|add|retire|import`.
   - `guard:controls`: the task's `meta.json`, `claude-settings.json` or `launch.sh`, or the machine's
     task store (`CHARTROOM_DB`); a Bash line that names the store is a `commander:controls` card.
2. **Questions** (`AskUserQuestion`, `ExitPlanMode`) get no opinion. They are not permissions.
3. **`preapproved:<p-id>` → allow**, once.
4. **`always:<p-id>` → allow.** For Bash, an always answer stores each command of the line by its
   program and fixed leading words: up to four, stopping at the first flag, path, id, number,
   quote or `=` (`gh run view 123 --log | tail -5` stores `gh run view:*` and `tail:*`). A lone
   program stays exact unless it is a read-only filter (`grep`, `head`, `tail`, `jq`, ...; not `rg`,
   `sort` or `uniq`, which can run a program or write a file); so do
   script runners and hosts (`python3`, `node`, `ssh`, `awk`, `sed`, ...) and any command whose
   words name `push`, `api`, `delete`, `merge`, `deploy` or a like verb, where the open part would
   be the branch, the method or the target. A later line is allowed only when every one of its
   commands is covered by a record, it is plain (no `$(...)`, backticks, `<`, `$'...'`, a quote
   escaped outside quotes, `${...}` other than a plain name, `VAR=value`, `sudo`, `xargs`, a wrapper
   given flags, a shell or `eval`, and redirects only to `/dev/null` and the like), and the policy
   without "always" would allow it or card it under the same rule and reason as the answered card:
   `gh pr:*` answered for `gh pr view` never covers `gh pr comment`. A line it cannot read this
   way keeps the whole line as its pattern, matched exactly.
5. **`commander:*` → card**, unless a grant covers every match (then `grant:<name>` → allow):
   - **production:** `prod`/`production` in an infra command; `kubectl`/`helm`/`terraform`/
     `pulumi` changes; `gcloud`/`az`/`aws`/`gsutil` mutations; a database client on a remote host.
   - **secrets:** `.env*` (not `.env.example`); `~/.ssh`, cloud credentials, `.netrc`, `.npmrc`,
     keychains; `op`, `vault`, `security`, `gh auth token`, `gh secret`; printing the
     environment.
   - **flags:** the feature-flag service (`ldcli`, its API's URL, and MCP tools named for it or
     sent to it). Words that only name it are not a use: a web search, a fetched page, the
     input of an MCP tool whose name says it only reads.
   - **money:** Stripe, cloud billing.
   - **outward:**
     - git: `git push`, `git remote add|set-url|remove|rename` (after `-v` too);
     - GitHub: `gh pr|issue|release|repo|workflow` writes, `gh api` writes, and a `gh api` call with a
       word the policy cannot read (`$(...)`, backticks, a variable);
     - publishing: package publish, npm's staged and trusted publishing (`npm stage
       publish|approve|reject`, `npm trust github|gitlab|circleci|revoke`), `docker push`;
     - deploy CLIs;
     - messages: Slack, mail, Jira, Linear;
     - HTTP writes;
     - an MCP tool whose name says send, create, update, delete, ….
   - **elsewhere:** `ssh`/`scp`/`rsync` to a host, `sudo`, a write outside the worktree, a
     command line or value the policy cannot read, git told a config that may run a program
     (below), a variable that changes what runs, running a program the line wrote or made
     executable, and a read-only tool's flag or script the policy cannot read, or a flag of one
     that runs a program (the card says which). A variable zsh modifies or subscripts (`$F:t`,
     `$F[2,3]`) is a word the policy cannot read, and a write to a word that starts with `=`
     (zsh's path of a program, `=gh`) is never local.
   - **controls:** the worktree's `.claude/`, `.mcp.json`, `.git/config`, `.git/hooks`, and
     `git config`.
6. **`local:*` → allow**, only for a prompt Claude would show:
   - reads anywhere, since secrets were carded already, and a web search (`local:search`);
   - writes, tests, installs, local git, a dev server on localhost and scratch files inside the
     worktree, the task dir, the scratchpad and `/tmp`.
7. **Otherwise:** a card for a prompt (`commander:unlisted`). For `PreToolUse`, no opinion:
   Claude's own flow decides.

**How Bash is read.**
- The command is split into commands at `; & | ( ) { }`, backticks and newlines, respecting
  quotes.
- `$(...)`, `` `...` ``, `sh -c '...'` and `eval` are read too. A shell's `-c` script is read
  wherever the shell is named (`find -exec sh -c '...'`, `docker exec x bash -c '...'`).
- Text inside single quotes is data: the shell runs no `$(...)` there, so
  `node -e 'f("$(az account get-access-token)")'` names a token command without running it.
  Inside double quotes it runs, and is read.
- Heredoc bodies are skipped unless they are fed to a shell.
- `cd` is followed, and so are the line's own `VAR=value` assignments (`S=/tmp/x; cat $S/a`).
  An assignment counts only when it always runs, in the line's own shell. It must stand alone
  or after `export`, `declare`, `typeset` or `readonly`, at the line's top level. It must not
  come after `&&` or `||`, or sit in a pipe, a subshell, `$(...)`, a `{ }` group, an `if`, loop
  or `case` body, or the background (`&`). A name is not read at all when the line also
  assigns it some other way: as a command's prefix (`F=x sh -c '...'`), by `NAME+=`, by
  `${NAME::=}`, in a function's body, or in a nested script. Nor is a `readonly` name. `HOME`
  and `PWD` follow the same rule (`PWD=/elsewhere` before `> $PWD/x`). So
  `F=~/.zshrc; false && F=/tmp/scr/x; echo hi > $F` and `F=~/.zshrc; (F=/tmp/scr/x); echo hi > $F`
  card `commander:elsewhere`. A `cd` or path argument read through such a name
  (`cp /tmp/scr/a $F`) cards `commander:unlisted` at the prompt and has no opinion at
  `PreToolUse`, as any path the policy cannot resolve does; a redirect after that `cd` cards
  `commander:elsewhere`. A name keeps a value only while every word that may set it is a plain
  `NAME=value`, as the text shows it: a word spelled otherwise (`F"="x`, `"F"=x`, `F'='x`,
  `F\=x`, `F""=x`, `F$'\x3d'x`) is no assignment for the shell, or it is one that may not run
  (`false && export F\=x`, or in `$(...)`), and the name has no value on that line
  (`HOME"="/w/wt; echo hi > $HOME/.zshrc` cards). An assignment split by a line continuation counts as the shell reads
  it (`false && F\`⏎`=/tmp/scr/x`, `${F\`⏎`::=x}`). A `CDPATH` the line assigns that way leaves
  a relative `cd` unresolved (`CDPATH=~; false && CDPATH=/w/wt; cd .config`). A name a builtin
  sets anywhere on the line (`printf -v F`, `read F`, `for F in`, `mapfile`, `getopts`, `wait -p`,
  zsh's `set -A F`, `unset F`) is not read anywhere on it:
  a loop's next pass, or a function the line calls later, may run the builtin before a read the
  text puts first (`F=/tmp/scr/x; for i in 1 2; do echo hi > $F; printf -v F %s ~/.zshrc; done`).
  A command that may set a name the line does not show (`export $(cat f)`, `printf -v $N`,
  `read $N`, `for $N in`, `.`, `source`, `eval`), or a nameref (`declare -n r=F`), makes every
  name unknown.
- A word it cannot resolve (`$X`, `$(...)`) is never trusted in a command that writes.
- **A variable that changes what runs** cards `commander:elsewhere` on both hooks, and no grant
  covers the line:
  - the loaders' `LD_*` and `DYLD_*` (`LD_PRELOAD`, `DYLD_INSERT_LIBRARIES`);
  - the files a shell sources first: `BASH_ENV`, and zsh's `ZDOTDIR`;
  - bash's `PS4`, whose `$(...)` bash runs for each line it traces, and `SHELLOPTS` and
    `BASHOPTS`, which turn tracing on in the scripts it runs;
  - `EDITOR` and `VISUAL`, the program `git commit` and the like run on a message;
  - git's ssh program, `GIT_SSH_COMMAND` and `GIT_SSH`, which runs on a push or a fetch, under
    the push grant too (`GIT_SSH_COMMAND='ssh -i key' git push` cards);
  - the code node and python load before a script: `NODE_OPTIONS` (`--require`, `--import`,
    a `data:` URL), `PYTHONPATH` (a `sitecustomize.py` there) and `PYTHONSTARTUP`, so
    `PYTHONPATH=src pytest` cards;
  - a name the line computes (`export $(cat vars)`);
  - a `PATH`, or zsh's `path`, that is not plain or may put a directory first that a worker
    writes to (`PATH=/tmp/scr:$PATH git log`), or the directory the command runs in (an empty
    entry, `PATH=:$PATH`); macOS's `env -P dir`, which looks the command up in `dir` alone, as
    `PATH=dir` does; and `unset PATH`, after which `PATH=$PATH:dir` is `:dir`, the current
    directory first.

  It counts whether set as a command's prefix (past `env` too), on its own, by `export`,
  `declare`, `typeset`, `local`, `readonly`, `integer` or `float`, or by `read`, `for`,
  `printf -v`, zsh's `set -A` and the like. Some forms stay local:
  - a plain `PATH`: `:`-joined absolute directories (letters, digits and `._/+@,-`) and the
    `PATH` it had, with that `PATH` first or only `/usr/bin`, `/bin`, `/usr/sbin` or `/sbin`
    before it: `PATH=$PATH:/opt/x`, `"${PATH}:/opt/x"`, `PATH+=:/opt/x`,
    `env -i PATH=/usr/bin npm test`;
  - other variables: `NODE_ENV=test npm test`.

  A `PATH` is read from the word as written, and any other cards, whatever it does: a relative,
  `~` or `$HOME` directory (`$PATH:node_modules/.bin`, `$PATH:~/bin`), an empty entry, zsh's
  `path=(...)`, `path+=(...)` and `set -A path`, a `$PATH` the shell does not expand (`'$PATH'`,
  `\$PATH`, `"$"PATH`, `$\PATH`, `$'\x24PATH'`, a directory's name), and zsh's modifiers
  (`$PATH:tools` is `binools`, `$PATH:gs#/#/tmp/scr:/#` puts `/tmp/scr` before every entry,
  `$PATH[1]` is `/`). An element of an array named past `export`, `local`, `typeset`, `declare`,
  `readonly` or `builtin` (any word `NAME[...`), whatever the array or its subscript, with a value
  or none, is a command line the policy cannot read
  (`commander:elsewhere`, and no grant covers it), in any spelling (`"path[1]"=x`,
  `path\[1\]=x`, past `noglob`): zsh's `export path[1]=/tmp/scr`, `typeset -gx path[1]=...` and
  `export PATH[1,0]=/tmp/scr:` put `/tmp/scr` first, as bash's `declare -x PATH[0]=/tmp/scr`
  does. Not covered: `RUBYOPT`, `RUBYLIB`, `PERL5OPT`, `PERL5LIB`, `NODE_PATH`,
  `ENV`, `IFS`, a pager (git runs one only on a terminal), and npm's `npm_config_script_shell`.
- **A program the line wrote or made executable** cards `commander:elsewhere` on both hooks:
  `printf ... > /tmp/scr/x.sh; chmod +x /tmp/scr/x.sh; /tmp/scr/x.sh`. Both halves must be on
  the same line.
  - The writes counted are a redirect, `tee`, `touch`, `chmod`, `truncate`, `install`, `cp`,
    `mv`, `ln`, `rsync`, `sed -i` and `perl -i`; the file an option names (`base64 -o`,
    `uudecode -o`, `patch -o`, `curl -o`, `wget -O`, `openssl -out`, `dd of=`); and what a
    decompressor writes (`gunzip x.sh.gz` writes `x.sh`, as `gzip`, `xz`, `bzip2` or `zstd -d`
    do). A directory counts too when the line copies into it (`cp`, `mv`, `ln`, `install`,
    `rsync`), changes it with `chmod -R`, or unpacks into it (`tar x`, `unzip`, `patch`).
  - The runs counted are a file run as the command, by a shell, `source` or `.`, as an
    interpreter's script, or fed to a shell on stdin (`bash < x.sh`, and `/dev/stdin`,
    `/dev/fd/0` or `-` as the script is that file), and a directory so run that holds a file the
    line wrote (`python3 d` runs `d/__main__.py`, `node d` its `index.js` or `package.json`'s
    main, `uv run d`).
    - An interpreter's script is its first operand, or the next one too when an option just
      before may take that one as its value: `python3 -W ignore x.py`, `perl -I lib x.pl`,
      `node --import tsx x.ts` run `x.*`. python's own options are known, so
      `python3 -u x.py out.txt` runs `x.py` alone. deno's permission flags take a value only
      after `=`. An option's value past its `=` or glued to a short one counts too: a file it
      loads first (`node --require=x.js y.js`, `node --import=x.mjs y.js`, `ruby -rx.rb y.rb`).
      So does the source file a compiler runs: `java A.java`, `swift a.swift`, and each `.go`
      file of `go run`.
    - A runner's own files count too: make's makefiles (`make -f mk`, `-sf mk` in a cluster,
      `-f -` read on stdin, the ones `MAKEFILES` lists, or a `Makefile` the line wrote, then
      `make`, in `-C dir` or `-sC dir`), the `package.json` whose scripts `npm`, `pnpm`, `yarn` or
      `bun` run (`npm run t`, `npm test`, `npm install`, and `npm -w dir`'s), the program a
      JavaScript launcher runs from `node_modules/.bin` (`npx eslint`, `npm exec`, `pnpm exec`,
      `bunx`), the module `python3 -m` runs from the directory it runs in (`-m evil` runs
      `evil.py`, or a package's `__main__.py` or `__init__.py`; `-m pytest` a `pytest.py` there),
      and a test file a test runner is given (`pytest x.py`, `python3 -m pytest x.py`,
      `npx jest x.test.js`).
    - A script whose name the line does not pin down counts too, when a file the line wrote may
      be it: a glob, a brace, an unresolved `$X` or `$(...)` (each matched by where its path
      starts and how it ends: `printf x > /tmp/scr/a.py; python3 /tmp/scr/*.py` cards,
      `node --test test/*.js > /tmp/scr/log` does not; a start or end that a `.`, `..` or empty
      part, an expansion past the start, a brace or a group may move pins nothing, nor does a
      wild part that starts with a `.`, which bash 3.2 matches to `..`: `/tmp/sc*/./a.py`,
      `sub/$(echo ..)/a.py` and `sub/.*/a.py` may be any file; so may one with an expansion that
      can split it into words, `$(echo /tmp/scr/a.py x)/x.py`, an unset `$X/x.py` or a value
      with a blank, since the script is then its first word: only `$(git rev-parse
      --show-toplevel)`, `$(pwd)` and a commit's id read as one word, where the working directory
      has no blank and the line leaves `IFS` and git's repository variables alone), and `<(...)` or a pipe into a shell, on a
      line that writes any file (`printf ... > /tmp/scr/a.sh; cat /tmp/scr/a.sh | bash`).
      `/dev/null` and the like are not files the line wrote (`node --test test/*.js 2>/dev/null`).
      So may the script of an interpreter, shell or runner fed by `xargs` or `find -exec`
      (`echo /tmp/scr/a.py | xargs python3`), of an interpreter that may read its program from
      stdin with no file fed in by `<` (`cat /tmp/scr/a.py | python3`, `python3 -` or
      `/dev/stdin`, a heredoc or a `<<<` string, `exec < a.py`), and a script on another file
      descriptor (`python3 /dev/fd/3 3< a.py`), each by its path resolved (`/dev/./fd/3`,
      `/dev/fd//3`), or a name that may be one's path (`/dev/fd/$N`, `${X}3`). An interpreter may
      read its program from stdin when it has no script word, and, on a line where something may
      feed its stdin (a pipe, a `<`, `>(...)` or a coprocess), when no word is surely its script:
      an option's glued value is not one (`perl -Mstrict`, `ruby -rdate`, `python3 -Wmodule`), nor
      a word an option may take (`node -r ./lib.js`), nor one past an option the policy does not
      size (`node --no-warnings x.js 2>&1 | tee build.log` cards; with no pipe, `node
      --no-warnings x.js > build.log` stays local). Code given on the line or a question is not such a program: python's `-c`,
      `-m`, `-V` (its options are known, `-Bc` too), and `node -e`, `-p`, `--test`, `ruby -e`,
      `perl -e` or `-ne`, `php -r`, `lua -e`, `osascript -e`, each spelled alone or past flags
      that take no value (`php -a` reads its code from stdin).
    - `uv run a.py` runs `a.py`, and so does `uv run` its first word past its options, whatever its
      name (`uv run --script a`, `uv run d`), in `--directory dir` when given.
  - Paths are compared without ASCII case (`A.PY` and `a.py` are one file, as macOS takes them;
    other letters are compared as written, so `É.py` and `é.py` are not), and with `/tmp`, `/var` and `/etc` the same
    directories as `/private/tmp`, `/private/var` and `/private/etc`, which they link to on
    macOS: a file written under one name and run under the other cards.

  A script already in the worktree or the task folder runs as before
  (`scripts/privacy-gate.sh`, `scripts/build.sh > build.log`). Making it executable on the same
  line does card: `chmod +x scripts/a.sh && scripts/a.sh`. Not covered:
  - what a compiler, a package manager or `git checkout` writes;
  - a file a program writes by its own script (`awk`'s `print >`, `sed`'s `w`);
  - a file a runner finds by itself (a test runner's glob operand, or one it finds in no
    directory it is given: `pytest . > out.txt` and `go run . > out.txt` card, as a directory
    run that holds what the line wrote), `conftest.py`, a
    config file (`jest.config.js`, `.npmrc`, `.yarnrc.yml`, `bunfig.toml`), a file a makefile
    `include`s, the `node_modules/.bin` program a package script runs (`npm run lint` running
    `eslint`) or one in a parent directory's `node_modules`, and the packages `npm --workspaces`,
    `pnpm --filter` or `yarn workspace` pick;
  - a package a compiler builds from a directory it is not given as a word (`go test ./...`),
    and a module a
    script imports from beside it (`python3 x.py` importing a `json.py` the line wrote);
  - `yarn <bin>`, which runs a `node_modules/.bin` program as `npx` does;
  - another name for the same file through a symlink the line made (other than `/tmp`).
- A command past a prefix that is not `NAME=value` (`A+=1 npm test`, or past `env`,
  `env 'x y=1' npm test`) is read as the command it is (`A+=1 git push` is a push), and is never
  local; nor is an append on its own (`HISTFILE+=x; ls`), as before the reader took it.
- A word that names what runs is never guessed. The words read are:
  - the command
  - the first word a tool is told after its options (its verb: the `push` of `git push`, the
    `publish` of `npm publish` or `cargo +nightly publish`)
  - the later words that name what a tool does: a build tool's goals (`make`, `mvn`, `gradle`,
    `sbt`, `lein`, `rake`, `mix`), the word after `dotnet nuget`, `pod trunk`, `dart pub` and
    `swift package-registry`, the script `npm run` runs, the word after `git stash`, `git
    worktree`, `git submodule`, `git bisect` and `git remote`, and the words of `git branch`,
    `git tag` and `git config`
  - the program a package runner or another launcher runs (`npm exec -- $(echo node)`,
    `uv run $(echo python)`)
  - node's script

  If one of them holds `$(...)`, a backtick or `$X`, zsh's leading `=`, or is empty, the command
  is unread and cards `commander:elsewhere` on both hooks. So do `make build $(echo deploy)`,
  `npm run $(echo deploy)` and `git branch $(echo -D) main`. A brace expansion with an empty
  alternative makes the whole line unread wherever it stands (`git {,push}`,
  `git -C {,.} push`), since bash drops the empty word and zsh keeps it. So does an unquoted glob
  in the command or in such a word with no `/` (`npm publis*`, `git pus?`, `make build deplo?`),
  since a file in the worktree can turn it into any verb, and so does zsh's alternation glob
  after a command's word (`git (push|zz)`).
- npm takes a command by any prefix that names only it, and by camelCase. The policy reads them
  as npm does (npm 11's list): `npm publ`, `npm exe`, `npm own`, `npm run-s` and
  `npm distTag` are `publish`, `exec`, `owner`, `run` and `dist-tag`. A prefix of two commands
  (`npm expl`) runs nothing.
- To find those words, the reader steps over a tool's options:
  - It skips the value of an option it knows takes one (`npm -w pkg`, `make -C "$(...)"`,
    `make -j 4`, `gh -R "$REPO"`, `git --attr-source HEAD`).
  - It skips npm's `true` or `false` after a yes/no option (`npm --json false`).
  - It skips pnpm's `recursive`, and cargo's `+toolchain`.
  - A JavaScript package manager's publish verbs (`publish`, `unpublish`, `dist-tag`, `owner`,
    ...) are found past its options the same way: `npm -w pkg publish`, `npm -s publish` and
    `pnpm --filter web publish` card as a publish.
  - So are npm 11's staged and trusted publishing: `npm stage publish` uploads a version,
    `npm stage approve` publishes it and `npm stage reject` removes it, and `npm trust github`,
    `gitlab` or `circleci` lets a CI workflow publish with no token (`npm trust revoke` removes
    that). They card as a publish past npm's options and by a prefix of `stage` or `trust`
    (`npm -w pkg stage publish`, `npm stag publish`, `npm stage --otp 1 approve x`). npm takes
    their subcommand only as written; `npm stage list`, `view` and `download` and
    `npm trust list` only read, and stay local.
  - After any other option, both of the next two words are checked, unless the option is known
    to take no value (`npx -y`, `npm -s`, `--no-...`).
  - Past 64 option words, the command is unread.
- An expansion glued into an option word can split into more words, and one of them can be the
  verb or the whole command: `npm --workspace=$(echo pkg publish)`,
  `git -$(echo -no-pager push)`, `nice -n$(echo 5 git push)`, and before the program a runner or
  launcher runs, `npm exec --$(echo yes git push)`, `uv run -$(echo q git push)`. In an option's name
  (`-$(...)`, `--no-pager$(...)`) the command is unread; in its value (`--opt=$(...)`,
  `-n$(...)`) the value cannot be read (below). Quoted, it is one word. This includes
  `make -j$(nproc) test`, which cards `commander:elsewhere` on both hooks
  (`make -j$(echo 4 deploy)` runs a deploy). Quoted, `make -j"$(nproc)" test` is one word but
  still cards `commander:unlisted`, as any argument holding a `$` does outside a read. Write the
  number: `make -j8 test`.
- The value a reader skips must be one word. An unquoted expansion there can split into the verb
  or vanish so the next word takes the slot (`npm -w $(echo pkg publish)`,
  `W=x; git -C ${W#x} . push`), and so can a glob with no `/`. Such a value cards
  `commander:elsewhere` ("a value the policy cannot read") on both hooks. These read as one
  word:
  - a quoted value (`git -C "$DIR" status`, `make -C "$(...)" test`)
  - pwd's output, `$(pwd)`, `$(pwd -P)` or `` `pwd` ``, on a line with no `cd`, `pushd` or
    `popd` and none of the forms below that may set a variable: it is the working directory's
    path (`env FOO=$(pwd) npm test`, `git -C $(pwd) status`)
  - `$NAME` with no letter, digit, `_`, `:` or `[` right after it, or exactly `${NAME}`, when
    the variable is:
    - set on the line to a one-word literal before it (`W=/w/wt; git -C $W status`),
      standing alone at the line's start or after `;` or a newline. It doesn't count past a
      pipe, `||`, `&` or a subshell, or once the name appears bare again (`unset E`, `E=`).
    - or an uppercase name the line neither sets nor names bare, read from the environment, in
      a git read (`status`, `log`, `diff`, `show`, ...) that stays a read, or has no verb, when
      the variable is empty: `git -C $DIR status`, `git -C $PWD log -1`. Its value is the
      environment's, which the hook cannot see: it may point outside the worktree, and a name
      the worker never set is empty, so its option takes the next word for its value. So
      anywhere else it cards: `git -C $DIR reset --hard`, `make -C $DIR test`,
      `npm --prefix $PWD test`, `nice -n $N git status`, and `gh -R $REPO pr view 1` and
      `kubectl -n $NS get pods` (empty, `kubectl -n get pods` runs `pods`; `git -C $U status -C
      /other reset --hard` resets `/other`). It cards, too, in a program a fetching launcher
      runs, which may come from the registry (`npx git -C $DIR status`), and in a nested script,
      where a double-quoted value becomes code (`sh -c "git -C $DIR status"`). Behind a wrapper
      with no value, or in a list, it is still a git read: `nice git -C $DIR status`,
      `true && git -C $DIR status`. Not one the shell sets itself (`$_`, `$IFS`,
      `$BASH_REMATCH`, `$RANDOM`), and `$PWD` only on a line with no `cd`, `pushd` or `popd`.
      `$PWD`, `$(pwd)` or `$HOME` cards when that directory's path holds a blank or glob character.

    Neither counts on a line that may set a variable some other way: `eval`, `source`, `read`,
    `export`, `printf -v`, `getopts`, `trap`, zsh's `print -v` and `vared`, a function, a
    compound command, `IFS`, or a `${...}` that is more than a name (`${W::=}`).

  `git rev-parse`'s output is no exception: its options can make it print any word.
  An environment variable may be empty, so the command is also read without it. A lowercase variable the line does
  not set (`git -C $dir status`) still cards; quote it.

  Arguments past the words read stay as they were: `git commit -m "$(cat msg)"`, `ls *.md` and
  `npx -y prettier --write *.md` are still local.
- What a package runner or another launcher runs is read as if typed directly:
  - **A JavaScript launcher runs any program.** That is npx, bunx, pnpx; the exec, x or dlx of
    npm, pnpm, yarn and bun (also past `pnpm -r`, `--filter`, `yarn workspace <name>` and
    `yarn workspaces foreach`); and corepack's package manager. Each gives the program it runs
    that program's verdict: `npx git push origin main` and `pnpm exec git push` card as a push,
    `npx prettier --check .`, `npx tsc` and `pnpm exec jest` stay local, and `npx git branch -D
    main` and `npx tee ~/.zshrc` card. A program the policy does not list cards as `unlisted`
    (`npx vite build`, `npx create-vite app`): such a launcher fetches a package it does not find
    and runs its code. `npx create-vite app` cards on purpose: create-vite is a package nobody
    installs, so npx always fetches and runs it. Where a launcher fetches a package (npx, bunx, pnpx, uvx, `npm exec`,
    `bun x`, `pnpm dlx`, `yarn dlx`), a scoped package is its whole name (`npx @evil/tsc` is not
    `tsc`), and a wrapper's name (`time`, `env`, `nohup`, `nice`, `command`, ...) is the package
    it fetches, not the wrapper: both card as packages the policy does not list. The words past
    either are still read as a command, so `npx time git push` and `npx @evil/git push` are
    still pushes.
    - A URL or git spec is a package too, not a path in the worktree: a word with a `:` before
      its first `/` (`npx github:o/r`, `npx https://host/x.tgz`, `npx git+https://host/r.git`,
      `npx -y git+ssh://host/r`, `npx file:../x`), and an `owner/repo` word with one `/`, which
      npm reads as a GitHub repository (`npx o/r`). So does such a spec after a package's name
      and `@` (`npx eslint@o/r`, `npx eslint@github:o/r`), which npm fetches under that name.
      All of these card as packages the policy does not list. npm reads a word with more than one `/` as a path, and so does the policy;
      `npx ./tools/x` still runs the worktree's own code.
    - The package `-p` or `--package` names is the one fetched, not only the bin run from it:
      `npx -p <pkg> <bin>`, `npx --package <pkg> <bin>`, `npm exec --package=<pkg> -- <bin>`,
      `pnpm --package=<pkg> dlx <bin>`, `bunx -p`, `bun x --package` and `yarn dlx -p`. It is
      read as `npx <pkg>` reads it: `npx -p evil-pkg tsc` and `npx -p typescript tsc` card as
      unlisted, as `npx evil-pkg` and `npx typescript` do, and `npx -p eslint eslint .` stays
      local, as `npx eslint .` does. A scoped package, a wrapper's name or a spec there cards
      as a package. (npm's own `-p` is `--parseable`.) npm reads its options anywhere before a
      `--`, so a `--package` after `npm exec`'s or `npm x`'s command is read too:
      `npm exec tsc --package=evil-pkg` cards. npx puts a `--` before the command, so
      `npx tsc --package=x` and `npm exec tsc -- --package=x` hand it to `tsc` and stay local.
      npm and npx strip every leading dash before they match an option, so `---package=<pkg>`
      and `-package=<pkg>` are `--package`, and to npx, `--p=<pkg>` is `-p`. Like
      `npx create-vite app`, these card at the prompt (`PermissionRequest`); `PreToolUse` gives
      them no opinion.
    - npm also takes the package from the environment: `npm_config_package=<pkg> npx <bin>`
      (in any case, as npm reads its config names) installs and runs `<pkg>` as `-p` does. So
      a value set on the line is read as `-p <pkg>` is, whether it is a prefix, an assignment
      or `export npm_config_package=<pkg>`: `npm_config_package=evil-pkg npx tsc` cards as
      unlisted, and `npm_config_package=eslint npx eslint .` stays local. One set where its
      value cannot be read (`read`, a `for` loop's variable, `printf -v`,
      `npm_config_package="$P"`) cards.
    - deno and go fetch packages too. `deno run npm:<package>` is read as `npx <package>` is:
      `deno run -A npm:vite build` cards as unlisted, as `npx vite build` does, and
      `deno run -A npm:eslint .` stays local. `deno run` of a URL or a `jsr:` spec
      (`deno run -A https://host/x.ts`, or deno 2's `deno -A https://host/x.ts`, with no
      `run`) and `go run <module>@<version>`
      (`go run example.com/x/cmd@latest`) card as a package the policy does not list, and the
      words past them are still read as a command. After a `go run` flag that is in neither of
      the policy's lists of go's flags (`-debug-trace <file>` is hidden), the next word may be
      its value, so both words after it are read for the module
      (`go run -debug-trace t example.com/x@latest`). deno's permission flags take a value
      only after an `=` (`--allow-net=host`). So the word after `-A`, `--allow-all`,
      `--allow-<x>` or `--deny-<x>` alone is the script, and a URL past it is the script's
      argument: `deno run -A main.ts http://localhost:8000` stays local. After another deno
      flag, either of the next two words may be the script. `deno run main.ts`, `go run .` and
      `go run ./cmd/x` run the worktree's own code and stay local. `deno serve`, `deno test`
      and `deno bench` take a module as `deno run` does (`deno serve -A https://host/x.ts`
      cards), and `deno x` is deno's `npx`: `deno x npm:<pkg>`, `deno x jsr:<pkg>`, and a bare
      name read as `npm:<name>` (`deno x evil-pkg` cards, `deno x eslint .` stays local).
    - An initializer fetches and runs a package too. `npm init <spec>` (and `npm create`,
      `npm innit`) is `npx create-<spec>`, as npm documents it, and so are `pnpm create`,
      `yarn create` and `bun create`. `@scope` is `@scope/create` and `@scope/<name>` is
      `@scope/create-<name>`, so `npm init evil-thing` cards as `npx create-evil-thing` does. A
      URL, git spec or `owner/repo` is a package the policy does not list. A bare `npm init`,
      `npm init -y`, `pnpm init`, `bun init` and a local template (`bun create ./t`) stay
      local.
  - **A Python launcher that fetches a package** does the same: `uvx`, its long form
    `uv tool run`, and `pipx run`. A program the policy does not list cards as `unlisted`
    (`uvx ruff check .`, `uvx zz-cli`), as `npx` does; `uvx pytest` stays local. A URL or git
    spec there is a package too (`uvx git+https://host/r.git`). The package `--from` names
    (`uvx --from <pkg> <bin>`, `uv tool run --from=<pkg> <bin>`) is read as `uvx <pkg>` reads
    it, as `-p` is for npx: `uvx --from evil-pkg pytest` and
    `uvx --from git+https://host/r.git pytest` card, and `uvx --from pytest pytest` stays local.
  - **A Python or Ruby runner** runs a program from the project's own environment: `uv run`,
    `poetry run`, `pipenv run`, `pdm run`, `hatch run` and `hatch env run`, `rye run`, and
    `bundle exec` (or `bundler exec`, and bundler's own short forms `bundle e`, `ex` and `exe`).
    `uv run git push` and `bundle exec git push` card as a push. A program the policy does not
    list counts only by a verdict stricter than unlisted, so `uv run ruff check .` and
    `bundle exec rspec` stay local, though `ruff check .` and `rspec` typed directly card as
    unlisted: carding every such line would stop most Python and Ruby work. Such a program's
    later words are read, though: from each word that names a program the policy lists (git,
    gh, npm, docker, kubectl, aws, curl, ssh, a shell, an interpreter, a runner or a wrapper,
    by its last path part), the rest is read as that program's command and gets its direct
    verdict. So `uv run xcrun git push`, `bundle exec arch -arm64 git push` and
    `uv run script -q out git push` card as a push. Each such word counts, not only the first,
    since the program's own option may take one (`script -q cargo git push`); a harmless line
    like `uv run xcrun echo git push` cards too. `bundler` itself is not listed, so
    `bundler exec rspec` still cards as unlisted.
  - **A runner's own first word** must be one of its commands, written in full: uv's, poetry's,
    pdm's, pipenv's, hatch's, rye's, pipx's, bundler's and corepack's. Any other word
    there makes the command unread: bundler runs a program named `bundler-<word>` for a word it
    does not know (`bundle zz exec git push`), and poetry and bundler take a prefix of a command
    (`poetry ru git push` is `poetry run git push`), so a prefix cards too. RubyGems' version
    word before bundler's (`bundle _1.17.2_ exec ...`) is stepped over, as RubyGems drops it.
    npm's words come from npm's own table (a prefix is the command it names), and npm runs
    nothing for any other word.
  - **hub** is read as git as well (`hub push --force origin main` cards as a push), besides
    its own reading, which the policy does not list. Its own GitHub commands (`hub
    pull-request`, `hub release`, `hub delete`, ...) keep their direct verdict under a runner:
    `uv run hub delete owner/repo` cards as unlisted.
  - **Any runner's interpreter, shell, runner or precommand wrapper** is read strictly:
    `yarn node -e`, `uv run python -c`, `bundle exec ruby -e`, `npx npx node -e`,
    `npx env node -e` and `corepack yarn node -e` get the verdict of the inline code. A
    launched `exec` (`npx exec git push`) is a command line the policy cannot read.
  - **Bare pnpm, yarn or bun, and yarn's or bun's `run`** may run a word as a program when no
    package script has that name (pnpm 12 ran `pnpm echo`, bun ran `bun run echo`). That word
    is read as if typed directly, but only a verdict stricter than unlisted counts.
    `pnpm git push --force origin main`, `bun run git push` and `pnpm wrangler deploy` card;
    `pnpm build`, `yarn lint` and `bun run dev` stay local. A word the policy does not list is
    taken for a script, and its later words are read as a Python runner's program's are
    (`pnpm xcrun git push` cards). The tools' own commands (`pnpm install`, `bun test`)
    are not read this way. npm's and pnpm's `run` refuse a program.
  - **Other launchers:** `npm explore <pkg> -- <command>`, `yarn exec` (its words are shell code)
    and `bun exec`, `deno run npm:<package>`, `mise exec|x -- <command>` and `mise exec -c`,
    `asdf`, `rbenv`, `pyenv`, `nodenv`, `goenv`, `jenv` and `plenv exec`, `rustup run`,
    `nix run <installable>` (its program named by the attribute: `nixpkgs#git` runs `git`),
    `nix shell|develop -c`, `nix-shell --run`, `direnv exec <dir>`, and `dotenv` and
    `dotenvx run`. Their command is read as if typed directly, and the words before it must
    each be one word.
  - **git's own command carriers** are read as `sh -c`: `git submodule foreach`,
    `git rebase -x|--exec` (also bundled, `-ix`), `git bisect run`, `git grep -O<pager>`,
    `git difftool -x|--extcmd`, and the `--upload-pack` or `--exec` of `git fetch`, `pull`,
    `clone` (`-u`), `ls-remote` and `archive`. git takes a long option by any prefix that
    names only it (`--exe=`), and so does the reader. These options are matched as written, so
    after `rebase`, `difftool`, `fetch`, `pull`, `clone`, `ls-remote`, `archive` and `grep` any
    word the line cannot resolve, or an unquoted glob, makes the command unread: it may be the
    carrier (`git rebase $(echo -x) '...'`, `X=-x; git rebase $X '...'`, `git rebase -? '...'`,
    a file named `-x` matching the glob). So `git fetch origin "$BRANCH"` cards too.
  - **find's `-exec` and fd's `-x`** the same way: any word of a `find` or `fd` command that the
    line cannot resolve, or an unquoted glob, makes it unread (`find . $(echo -exec) git push \;`,
    `find . -exe? ...`, `fd . $(echo -x) ...`, `find "$DIR" -name x`). The word a find primary
    takes as its value (`-name`, `-path`, `-type`, `-newer`, `-mtime`, ...) is its value whatever
    it holds, so there it is a value slot: quoted, it is one word (`find . -name "$PAT"` runs);
    unquoted, it cards as a value the policy cannot read (`find . -name $PAT`). A quoted word in
    a primary's place (`find . "$X" ...`, `find . -name -name "$X" ...`) or in the command
    `-exec` runs (`find . -exec grep "$Q" {} \;`, where `$Q` may be the `;` that ends it) still
    makes the command unread.
  - **A precommand wrapper's options** are stepped over: `nice -n 5`, `timeout -s KILL 5`,
    `xargs -n 1`, `env -u X`, `sudo -u u`, `stdbuf -o L`. So `nice -n 5 git push` cards as a
    push. Such a line also reads the wrapper's value as the command, as the reader did before it
    knew the options, so `nice -n 5 true` still cards. `env -S '...'` holds a command line of
    its own, and is unread. Past `env` or `sudo`, `NAME=value` is an argument, not the shell's
    assignment, so an unquoted expansion in its value splits and the words past the first become
    the command: `env X=$(echo 1 git push --force origin main)`, `` env X=`...` ``, and
    `env X=$W` with a `W` of several words. Such a value cards `commander:elsewhere`; quoted
    (`env FOO="$(pwd)" npm test`) or literal, it is one word. So is pwd's output (`$(pwd)`,
    `$(pwd -P)`, `` `pwd` ``) on a line with no `cd`, `pushd` or `popd`, where `$PWD` reads as
    one word: `env FOO=$(pwd) npm test` runs, and like `$PWD` it cards when the working
    directory's path holds a blank or glob character.
  - **xargs puts its input where the line cannot see it**: past the command's last word, or in
    each word that holds its replace string (`-I {}`). If that is the verb or the command
    (`echo push | xargs git`, `printf push | xargs -I{} git {} --force`), the command is unread;
    elsewhere (`echo x | xargs git log`) it is an argument. The same goes for the path
    `find -exec|-execdir|-ok` and `fd -x|-X` give a command in its `{}`.
  - **A shell script that holds such a string** is code the line cannot read, wherever the string
    falls in it: `printf push | xargs -I{} sh -c 'git {} --force origin main'` pushes. A shell's
    `-c` script that holds xargs's replace string (`-I R`, `-i`, `--replace`), or find's or fd's
    `{}` (and fd's `{/}`, `{//}`, `{.}`, `{/.}`), is unread, even for a harmless command
    (`ls | xargs -I{} sh -c 'wc -l {}'`). Pass the path as an argument instead
    (`find . -exec sh -c 'wc -l "$1"' _ {} \;`), which reads as before. A runner's or launcher's
    own script that holds it (`npx -c`, `mise exec -c`, `nix-shell --run`) is unread too.
  - **A runner's own shell script** (`npx -c '...'`, `npm exec -c|--call '...'`,
    `pnpm exec -c ...`) gets the verdict of `sh -c` and of each command in it.
  - **Node running a package manager's script.** `node node_modules/npm/bin/npm-cli.js publish`
    is read as `npm publish`, and npm's own `node_modules/npm/bin/npx-cli.js` as `npx`, by its
    file name first (`node .../npx-cli.js --call '...'` is `npx --call '...'`).
  - These are followed 8 levels deep. Past that, or where one command reads as more than 12
    commands (`npm exec --u npm exec --u ...`, which reads two ways at each level), the command
    is unread.
- A Bash line the policy fails to read is carded, but the guards that read its text alone still
  deny it (the permit store, the task's control files, a permit answer or the second mate's
  commands).
- Code given inline is never local: `python3 -c`, `node -e`, `perl -e`, or a heredoc or stdin
  fed to an interpreter. Neither is git told to run something else (`-c`, `--config-env`,
  `GIT_*=`), or git deleting shared things (`branch -D`, `stash drop|pop|clear`, `tag -d`,
  `worktree remove`).
- **git told a config that may run a program** cards `commander:elsewhere` on both hooks, for a
  read as for any other subcommand. Many config keys name a program git runs as it reads:
  `git -c diff.external=<cmd> diff` and `git -c core.fsmonitor=<cmd> status` run `<cmd>` with
  no terminal, and `core.pager`, a diff or filter driver's command, an alias, `core.sshCommand`,
  `credential.helper`, `gpg.program` and `include.path` are of the same kind. So a key given
  before the subcommand by `-c <key>=<value>` or `--config-env <key>=<var>` cards, unless it is
  inert: `user.*`, `color.*`, `advice.*`, `core.quotePath` and `init.defaultBranch` (in any
  case, as git reads them). An inert key keeps a command where it was: `git -c user.name=x
  commit` cards `commander:unlisted`, as before. A read given any `-c`, even an inert key
  (`git -c color.ui=always log`), or a `GIT_` variable, cards `commander:elsewhere` under the
  read-only tools' flag check, as a flag that runs a program. `--config-env` is never local,
  even with an inert key. This holds
  wherever git runs: past a wrapper, from a runner or launcher (`pnpm git ...`,
  `npx git ...`, `uv run git ...`), and for `hub`. The same goes for git config set by the
  environment on the line: `GIT_CONFIG_PARAMETERS`, the `GIT_CONFIG_COUNT`,
  `GIT_CONFIG_KEY_<n>` and `GIT_CONFIG_VALUE_<n>` list, a config file named by
  `GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM` or `GIT_CONFIG`, and `GIT_EXTERNAL_DIFF` (the
  program `git diff` runs). A command that sets one by its name on the line cards: a prefix,
  an assignment, `env`, any builtin that sets a variable it is given the name of (`export`,
  `declare`, `typeset`, `local`, `readonly`, `read`, `printf -v`, `getopts`, `let`, `mapfile`,
  `wait -p`, zsh's `print -v`, ...), a `for` or `select` loop's variable (which `set -a` exports),
  a nameref to one (`declare -n r=GIT_CONFIG_PARAMETERS`) and `${NAME:=...}`, also as zsh
  writes it with flags or modifiers before the name (`${(L)NAME::=...}`, `${=NAME::=...}`,
  `${~NAME::=...}`, which assign as `${NAME::=...}` does). So does a command
  that sets a variable whose name is an expansion the policy does not read, which may be any
  of these, `GIT_DIR` or another: `export $V` or `export "$V"` (with `V=NAME=value`),
  `declare "${P}NAME=..."`, `read "$N"`, `printf -v "$N"`, bash's `${!N:=...}` and zsh's
  `${(P)N::=...}`. A line with one of these, or a loop over `GIT_DIR`, gets no grant either.
  A config file the worker wrote and git finds by itself is not read: a nested repository's
  own `.git/config` (`git -C sub status`), `HOME` or `XDG_CONFIG_HOME` pointed at the
  worktree, or a file `source`d under `set -a`. Like the worktree's own code below, the
  policy does not inspect files.
- **What `local:bash` does allow: running the worktree's own code.** That covers `node x.js`,
  `python3 -m pytest`, `scripts/check.sh` and `./gradlew`. That code can do anything a worker
  could type, so a worker that writes a script and runs it gets past the classes above. The policy
  gates what is visible on the command line; it does not inspect files.
- A grant never covers a command with git's global options before the subcommand (`-C`, `-c`),
  nor one xargs, find or fd feeds words to (`echo main | xargs git push origin`).

It is a policy classifier for routine work, not a sandbox. What it cannot read never becomes an
allow, only a card or no opinion. To change a rule, edit `lib/permit.jq`. `test/permit.bats` has
the table of example calls and their verdicts.

## The record and the audit trail

`$CR_HOME/permits/<task>/` holds:
- `grants.json`;
- one `<p-id>.json` per card, with its `<p-id>.answer.json` (written once) and `<p-id>.late.json`;
- `always.ndjson`;
- `pre/<sig>` one-time pre-approvals.

It sits outside every directory a worker is given.

Every outcome is a `permit:` line in the task's `events.log`:

```
permit: allowed Edit /…/wt/lib/a.sh by policy (local:files)
permit: allowed Bash "git push -u origin cap/x" by the task's grant (push-branch)
permit: asks p-1a2b: Bash "git push origin main" (commander:outward, git-push); waits 15m, then denies. Answer: …
permit: allowed p-1a2b once by commander (via xo): Bash "git push origin main"
permit: denied p-3c4d: no answer within 15m (expired)
permit: auto mode refused Bash "…". Reason: [Unsanctioned Communication]
permit: refused Bash "chartroom permit answer p-1a2b once" (guard:self-answer)
```

`permit:` is a core event kind. `chartroom event <id> permit …` is refused.

## Cost and volume (measured)

- **Each hook call costs about 85 ms** on an M-series Mac (a bare `chartroom version` is 36 ms).
  The policy's jq is 14 ms of that. It runs on every tool call of every Claude worker.
- **Replayed against 45,775 Bash commands from 244 past worker transcripts,** `PreToolUse` gives no
  opinion on 93% of them. The other 6.9% become cards:
  - 1,902 outward: `git push` 931, Azure DevOps API writes and PR updates or creates about 510,
    `gh pr` writes;
  - 440 secrets: cloud access tokens, `.env` reads;
  - 387 elsewhere: other machines, writes outside the worktree;
  - 370 production; 21 controls; 14 flags; 2 money.

  Grants (`push-branch`, `open-pr`, `merge-auto`) and "always" cover most of the outward ones.
- **Replayed as prompts** (`PermissionRequest`, what Claude would ask about), 56% are allowed by
  the `local:*` rules. Most of the rest is inline code (`python3 - <<EOF` file edits) and lines
  outside the worktree. Real prompts are far rarer than calls: about a dozen in one busy home's history.

## Security, and what it is not

The worker runs as the same Unix user as the XO and the app, so this is a set of layers, not a
sandbox:
- **The record is out of the worker's reach.** It is not under `tasks/<id>/` or the worktree. A
  tool call that touches it is denied in `PreToolUse`, before Claude's own flow.
- **`permit answer`, `grant` and `revoke` refuse a worker.** A worker is detected by its
  environment (`CHARTROOM_TASK`), or by an ancestor process started with a task's
  `claude-settings.json` in this home or a registered one. A refusal is logged and raises a
  `[breaking]` decision.
- **A worker cannot loosen its own settings.** Settings are rewritten at every launch and resume.
  Edits to the task's control files are denied, and edits to the worktree's `.claude/` are cards.
- **The audit trail.** Every answer records who gave it (`by`) and how (`via`).
- **A call the policy cannot judge fails closed.** The policy runs for at most
  `CHARTROOM_PERMIT_EVAL_SECS` (20; whole seconds up to 30), and its jq is killed at the limit.
  When the policy's input cannot be built, or the policy fails, runs out of time or gives anything
  but one verdict, the hook logs `permit: unjudged` and never stays silent: `PreToolUse` holds a
  `commander:unjudged` card (on every runner, agy included), `PermissionRequest` denies and tells
  the worker to retry with a simpler command or post a `decision`, and an auto-mode refusal gets
  no retry card. A payload the hook cannot read is denied.
- **The one fail-open path.** A `PreToolUse` hold that dies (a stopped worker) falls through to
  Claude's flow, because a timed-out `PreToolUse` does not block. The hold therefore denies itself
  before its timeout (the settings give `CHARTROOM_PERMIT_WAIT_SECONDS` + 60).

A real boundary, Claude Code's sandbox with the record unreadable from a worker's Bash, is a
planned follow-up.

## What Claude Code does here (verified on 2.1.330)

- **`PermissionRequest` fires for real prompts.** It fires in default and auto mode, interactive
  and `-p`, and its allow or deny settles the call.
- **A hook's `ask` reaches it interactively, but not in `-p`.** Interactively, a `PreToolUse`
  `ask` shows the dialog and `PermissionRequest` runs (and can answer it). In `-p`, the `ask` is
  refused. That is why headless workers hold the card in `PreToolUse` instead.
- **Long holds are honoured.** A 640 s hold under `timeout: 900` was answered and applied.
- **A hook that times out is cancelled**, and the call falls back to Claude's normal flow.
- **Auto mode's classifier refusals cannot be reversed afterwards.** `PermissionDenied` can only
  tell the model it may retry.
- **A `PreToolUse` allow comes before the classifier.** I ran a harmless `mkdir` outside the
  working directory in auto mode, with `--debug-file`, twice:
  - **Without the hook,** the permission decision took 471 ms: the classifier's round trip.
  - **With the hook's `allow`,** the log says "Hook approved tool use for Bash, bypassing
    permission prompt" and the decision took 10 ms. That is too fast for a remote classifier call.

  This does not show that a call the classifier would *refuse* passes. The `denied` hook logs
  `although chartroom allowed it` if a granted call is still refused, so the first real worker
  with a grant shows it. If it shows up, the fallback is a `permissions.allow` rule for the granted
  shapes, or `--permission-mode default` for granted workers.
- **Hooks merge across settings.** The user's own `PreToolUse` hooks run beside a worker's
  `--settings` hooks; both appear in the same debug log.
