#!/usr/bin/env bats
# A read-only scout runs in the project's main checkout, with no worktree of its own, when that
# checkout is clean and at the task's base. Nothing chartroom does to a task (close, --discard,
# sweep, stop) removes or changes that directory, and a checkout that holds uncommitted work is
# never used and never touched.
load test_helper

setup() {
  common_setup
  unset CHARTROOM_SCOUT_CHECKOUT # (the default: main)
  PHYS="$(cd "$PROJECT" && pwd -P)"
  # the worker: writes where it ran and what it was told, then reports done
  WORKER="pwd -P >{task_dir}/cwd; printf '%s' {prompt} >{task_dir}/prompt; $STUB {id}"
}

scout() { new_task --kind scout --backend command --command "$WORKER" "$@"; }
# everything about the main checkout that must not change: its files, its index, its branch, its commit
files() { { git -C "$PROJECT" status --porcelain --branch; git -C "$PROJECT" rev-parse HEAD; ls -A "$PROJECT"; }; }
snap() { { git -C "$PROJECT" status --porcelain --branch; git -C "$PROJECT" rev-parse HEAD; git -C "$PROJECT" worktree list --porcelain | grep -c '^worktree '; ls -A "$PROJECT"; }; }
ran_in() { for _ in $(seq 1 50); do [[ -s "$CHARTROOM_HOME/tasks/$1/cwd" ]] && break; sleep 0.1; done; cat "$CHARTROOM_HOME/tasks/$1/cwd"; }
settled() { for _ in $(seq 1 50); do events "$1" | grep -q ' done: \| exited: ' && return 0; sleep 0.1; done; return 1; }
# (the note about the checkout is written just after the done line: wait for it, not for done)
noted() { for _ in $(seq 1 100); do events "$1" | grep -q "is not as this scout found it" && return 0; sleep 0.1; done; return 1; }

@test "a scout runs in the clean main checkout, with no worktree, and its brief and prompt hold it to read-only" {
  id="$(scout)"
  before="$(snap)"
  grep -q "project's MAIN CHECKOUT, the commander's own working copy" "$CHARTROOM_HOME/tasks/$id/brief.md"
  grep -q 'do NOT modify, stage, commit, stash, check out or reset' "$CHARTROOM_HOME/tasks/$id/brief.md"
  grep -q 'do NOT leave untracked files there' "$CHARTROOM_HOME/tasks/$id/brief.md"
  ! grep -q 'Work only inside your worktree' "$CHARTROOM_HOME/tasks/$id/brief.md"
  cr dispatch "$id" >/dev/null
  [ "$(ran_in "$id")" = "$PHYS" ]
  [ -z "$(meta_of "$id" worktree)" ]; [ -z "$(meta_of "$id" worktree_created)" ]
  [ "$(meta_of "$id" checkout)" = "$PHYS" ]
  events "$id" | grep -q "note: runs read-only in the main checkout $PHYS, clean and at its base"
  grep -q "You are running in the main checkout of the project ($PHYS)" "$CHARTROOM_HOME/tasks/$id/prompt"
  grep -q 'Read only: do not modify, stage, commit, stash, check out or reset anything there, and leave no new file in it' "$CHARTROOM_HOME/tasks/$id/prompt"
  [ ! -e "$CHARTROOM_HOME/worktrees" ]
  settled "$id"
  [ "$(snap)" = "$before" ]
  # a ship task's brief and place are as they were
  ship="$(new_task --backend command --command "$WORKER")"
  grep -q 'Work only inside your worktree' "$CHARTROOM_HOME/tasks/$ship/brief.md"
  cr dispatch "$ship" >/dev/null
  [ "$(ran_in "$ship")" = "$(meta_of "$ship" worktree)" ]; [ "$(meta_of "$ship" worktree)" != "$PHYS" ]
  [ -z "$(meta_of "$ship" checkout)" ]
}

@test "close, close --discard, stop and sweep never remove or change the main checkout a scout ran in" {
  id="$(scout)"; cr dispatch "$id" >/dev/null; settled "$id"
  before="$(snap)"
  run cr sweep --apply; [ "$status" -eq 0 ]
  [ "$(snap)" = "$before" ]
  run cr close "$id"
  [ "$status" -eq 0 ]
  [[ "$output" == *"left $PHYS as it is (the project's main checkout: chartroom never removes or cleans it)"* ]]
  [[ "$output" == *"closed $id"* ]]
  [ "$(snap)" = "$before" ]; [ -d "$PROJECT/.git" ]
  run cr sweep --apply; [ "$status" -eq 0 ]
  [ "$(snap)" = "$before" ]

  # the commander's own work appears in the checkout while a scout is in it: closing, even with
  # --discard (which force-removes a task's own worktree), leaves every byte of it
  id="$(scout)"; cr dispatch "$id" >/dev/null; settled "$id"
  echo 'mine' >"$PROJECT/notes.txt"; echo 'edit' >>"$PROJECT/README.md" 2>/dev/null || echo 'edit' >"$PROJECT/tracked-later.txt"
  git -C "$PROJECT" add -A; echo 'unstaged' >"$PROJECT/scratch.txt"
  before="$(snap)"; sum="$(cat "$PROJECT/notes.txt" "$PROJECT/scratch.txt")"
  run cr stop "$id"; [ "$(snap)" = "$before" ]
  run cr sweep --apply; [ "$status" -eq 0 ]; [ "$(snap)" = "$before" ]
  run cr close "$id" --discard
  [ "$status" -eq 0 ]
  [[ "$output" == *"left $PHYS as it is"*"uncommitted or untracked path(s) now, and was clean when the scout started"* ]]
  [ "$(snap)" = "$before" ]; [ "$(cat "$PROJECT/notes.txt" "$PROJECT/scratch.txt")" = "$sum" ]
  [ -n "$(git -C "$PROJECT" diff --cached --name-only)" ]
  run cr sweep --apply; [ "$status" -eq 0 ]; [ "$(snap)" = "$before" ]
}

@test "a main checkout with uncommitted or untracked work is left alone: the scout gets a worktree" {
  echo 'half done' >"$PROJECT/wip.txt"
  before="$(snap)"; kept="$(files)"
  id="$(scout)"; cr dispatch "$id" >/dev/null
  wt="$(meta_of "$id" worktree)"
  [ -n "$wt" ]; [ "$wt" != "$PHYS" ]; [ "$(ran_in "$id")" = "$wt" ]
  [ -z "$(meta_of "$id" checkout)" ]
  events "$id" | grep -q 'note: gets a worktree of its own, not the main checkout: the main checkout has uncommitted or untracked work (1 path(s)), which is left alone'
  ! grep -q 'main checkout of the project' "$CHARTROOM_HOME/tasks/$id/prompt"
  [ "$(files)" = "$kept" ]; [ "$(cat "$PROJECT/wip.txt")" = 'half done' ]
  settled "$id"; cr close "$id" >/dev/null
  [ ! -d "$wt" ]; [ "$(snap)" = "$before" ]

  # staged work counts the same
  rm "$PROJECT/wip.txt"; echo 'staged' >"$PROJECT/staged.txt"; git -C "$PROJECT" add staged.txt
  id="$(scout)"; cr dispatch "$id" >/dev/null
  [ -z "$(meta_of "$id" checkout)" ]; [ -n "$(meta_of "$id" worktree)" ]
  git -C "$PROJECT" diff --cached --name-only | grep -q '^staged.txt$'
}

@test "--worktree, the home's setting, and a checkout off its base each get a worktree" {
  id="$(scout --worktree)"; cr dispatch "$id" >/dev/null
  [ -z "$(meta_of "$id" checkout)" ]; [ "$(ran_in "$id")" = "$(meta_of "$id" worktree)" ]
  events "$id" | grep -q 'not the main checkout: a worktree of its own was asked for (--worktree)'

  id="$(scout)"; CHARTROOM_SCOUT_CHECKOUT=worktree cr dispatch "$id" >/dev/null
  [ -z "$(meta_of "$id" checkout)" ]; [ -n "$(meta_of "$id" worktree)" ]

  # the checkout has moved on from the task's base (a commit of the commander's): not what the scout was asked to read
  id="$(scout)"; base="$(meta_of "$id" base_sha)"
  git -C "$PROJECT" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m 'chore: local work'
  head="$(git -C "$PROJECT" rev-parse HEAD)"
  cr dispatch "$id" >/dev/null
  [ -z "$(meta_of "$id" checkout)" ]
  events "$id" | grep -q "not the main checkout: the main checkout is at ${head:0:12}, not the task's base ${base:0:12}"
  [ "$(git -C "$(meta_of "$id" worktree)" rev-parse HEAD)" = "$base" ]
  [ "$(git -C "$PROJECT" rev-parse HEAD)" = "$head" ]

  # a re-dispatch judges again: a scout that had the checkout loses it once the checkout is dirty
  id="$(scout)"; cr dispatch "$id" >/dev/null; [ "$(meta_of "$id" checkout)" = "$PHYS" ]; settled "$id"
  echo 'now dirty' >"$PROJECT/wip.txt"
  cr dispatch "$id" >/dev/null
  [ -z "$(meta_of "$id" checkout)" ]; [ -n "$(meta_of "$id" worktree)" ]
  [ "$(cat "$PROJECT/wip.txt")" = 'now dirty' ]
}

@test "a clean checkout that is only behind its upstream, the base, is fast-forwarded; never otherwise" {
  git clone -q --bare "$PROJECT" "$BATS_TEST_TMPDIR/origin.git"
  git -C "$PROJECT" remote add origin "$BATS_TEST_TMPDIR/origin.git"
  git -C "$PROJECT" fetch -q origin; git -C "$PROJECT" remote set-head origin -a >/dev/null
  br="$(git -C "$PROJECT" branch --show-current)"
  git -C "$PROJECT" branch -q --set-upstream-to="origin/$br"
  land() { # a commit lands on the remote and is fetched
    rm -rf "$BATS_TEST_TMPDIR/other"; git clone -q "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/other"
    git -C "$BATS_TEST_TMPDIR/other" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m "feat: $1"
    git -C "$BATS_TEST_TMPDIR/other" push -q origin HEAD; git -C "$PROJECT" fetch -q origin
  }
  export CHARTROOM_FETCH_FRESH_SECONDS=3600
  land one; old="$(git -C "$PROJECT" rev-parse HEAD)"; new="$(git -C "$PROJECT" rev-parse "origin/$br")"; [ "$old" != "$new" ]
  # a hook of the repository's own does not run for it
  mkdir -p "$PROJECT/.git/hooks"; printf '#!/bin/sh\ntouch "%s/hook-ran"\n' "$BATS_TEST_TMPDIR" >"$PROJECT/.git/hooks/post-merge"; chmod +x "$PROJECT/.git/hooks/post-merge"

  # turned off: nothing moves, the scout gets a worktree at the base
  id="$(scout)"; [ "$(meta_of "$id" base_sha)" = "$new" ]
  CHARTROOM_SCOUT_FF=off cr dispatch "$id" >/dev/null
  [ -z "$(meta_of "$id" checkout)" ]; [ "$(git -C "$PROJECT" rev-parse HEAD)" = "$old" ]

  # dirty and behind: nothing moves
  echo wip >"$PROJECT/wip.txt"
  id="$(scout)"; cr dispatch "$id" >/dev/null
  [ -z "$(meta_of "$id" checkout)" ]; [ "$(git -C "$PROJECT" rev-parse HEAD)" = "$old" ]; [ "$(cat "$PROJECT/wip.txt")" = wip ]
  rm "$PROJECT/wip.txt"

  # clean and behind: fast-forwarded, and said
  id="$(scout)"; cr dispatch "$id" >/dev/null
  [ "$(meta_of "$id" checkout)" = "$PHYS" ]; [ "$(git -C "$PROJECT" rev-parse HEAD)" = "$new" ]
  [ "$(git -C "$PROJECT" branch --show-current)" = "$br" ]; [ -z "$(git -C "$PROJECT" status --porcelain)" ]
  events "$id" | grep -q "note: fast-forwarded the clean main checkout $PHYS ($br) from ${old:0:12} to its upstream ${new:0:12}, the task's base"
  [ ! -e "$BATS_TEST_TMPDIR/hook-ran" ]

  # not under a scout that is reading it: the next one gets a worktree while the first is open
  land two; newer="$(git -C "$PROJECT" rev-parse "origin/$br")"
  second="$(scout)"; cr dispatch "$second" >/dev/null
  [ -z "$(meta_of "$second" checkout)" ]; [ "$(git -C "$PROJECT" rev-parse HEAD)" = "$new" ]
  events "$second" | grep -q "is not moved while $id reads it"

  # local commits of the commander's own (ahead, or diverged): never moved
  settled "$id"; cr close "$id" >/dev/null
  git -C "$PROJECT" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m 'chore: mine'
  mine="$(git -C "$PROJECT" rev-parse HEAD)"
  id="$(scout)"; cr dispatch "$id" >/dev/null
  [ -z "$(meta_of "$id" checkout)" ]; [ "$(git -C "$PROJECT" rev-parse HEAD)" = "$mine" ]
}

@test "a scout that leaves something in the main checkout is called out at done, and the file is not removed" {
  id="$(new_task --kind scout --backend command --command "echo oops >left-behind.txt; $STUB {id}")"
  cr dispatch "$id" >/dev/null; settled "$id"; noted "$id"
  events "$id" | grep -q "note: the main checkout $PHYS is not as this scout found it; it has 1 uncommitted or untracked path(s) now, and was clean when the scout started. Look before closing"
  run cr close "$id"; [ "$status" -eq 0 ]
  [ "$(cat "$PROJECT/left-behind.txt")" = oops ]
}

@test "the Claude sandbox of a scout in the main checkout allows no write there and denies the checkout" {
  id="$(scout)"; set_meta "$id" ".checkout=\"$PHYS\""
  obj() { bash -c "source '$REPO_ROOT/lib/core.sh'; source '$REPO_ROOT/lib/agents.sh'; CR_BIN='$CHARTROOM'; load_config; claude_sandbox_object '$1'"; }
  run obj "$id"
  [ "$status" -eq 0 ]
  jq -e --arg p "$PHYS" '[.filesystem.allowWrite[] | select(startswith($p))] | length == 0' <<<"$output"
  jq -e --arg p "$PHYS" '.filesystem.denyWrite | index($p) != null' <<<"$output"
  # a ship task's worktree is writable, as before
  ship="$(new_task)"; wt="$(cr worktree "$ship")"
  run obj "$ship"
  jq -e --arg p "$wt" '.filesystem.allowWrite | index($p) != null' <<<"$output"
}

@test "a scout that commits or switches branch in the main checkout is called out too, though the status is clean" {
  br="$(git -C "$PROJECT" branch --show-current)"
  id="$(new_task --kind scout --backend command --command "git -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m oops; git checkout -q -b elsewhere; $STUB {id}")"
  base="$(meta_of "$id" base_sha)"
  cr dispatch "$id" >/dev/null; settled "$id"; noted "$id"
  [ -z "$(git -C "$PROJECT" status --porcelain)" ]
  head="$(git -C "$PROJECT" rev-parse HEAD)"; [ "$head" != "$base" ]
  events "$id" | grep -q "note: the main checkout $PHYS is not as this scout found it; it is at ${head:0:12} now, and was at ${base:0:12} when the scout started; it is on elsewhere now, and was on $br when the scout started. Look before closing"
  # reported, never undone: the commit and the branch are the commander's to look at
  run cr close "$id"; [ "$status" -eq 0 ]
  [[ "$output" == *"left $PHYS as it is"*"it is on elsewhere now"* ]]
  [ "$(git -C "$PROJECT" rev-parse HEAD)" = "$head" ]; [ "$(git -C "$PROJECT" branch --show-current)" = elsewhere ]
}

@test "a session worker (hc:claude) starts in the main checkout and its longer first prompt is delivered and confirmed" {
  use_fake hc herdr-app claude
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc" FAKE_HERDR_APP_DIR="$BATS_TEST_TMPDIR/app"
  mkdir -p "$FAKE_HC_DIR" "$FAKE_HERDR_APP_DIR"
  d="$XDG_STATE_HOME/herdr-core/default"; CORE_DIR="$(mktemp -d /tmp/crsc.XXXXXX)"; SOCK="$CORE_DIR/s"
  mkdir -p "$d"; printf '%s\n' "$SOCK" >"$d/core.lock"
  perl -MIO::Socket::UNIX -e 'my $s = IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 5) or die "$!"; while (my $c = $s->accept) { close $c }' "$SOCK" 3>&- &
  core=$!; for _ in $(seq 1 50); do [[ -S "$SOCK" ]] && break; sleep 0.1; done
  id="$(new_task --kind scout --backend hc:claude)"
  before="$(snap)"
  run cr dispatch "$id"
  kill "$core" 2>/dev/null; rm -rf "$CORE_DIR"
  [ "$status" -eq 0 ]
  [ -z "$(meta_of "$id" worktree)" ]; [ "$(meta_of "$id" checkout)" = "$PHYS" ]
  grep -qF -- "--name $id --cwd $PHYS --label" "$FAKE_HC_DIR/calls.log"
  want="Read the brief at $CHARTROOM_HOME/tasks/$id/brief.md and follow it exactly. Your task id is $id. You are running in the main checkout of the project ($PHYS): the commander's own working copy, not a worktree of yours. Read only: do not modify, stage, commit, stash, check out or reset anything there, and leave no new file in it."
  [ "$(jq -r '.argv[2]' "$FAKE_HC_DIR/terms/t1.json")" = "$want" ]
  sig="$(printf '%s' "$want" | (source "$REPO_ROOT/lib/core.sh"; text_sig))"
  events "$id" | grep -q "agent: prompt-received sig=$sig len="
  # the trust dialog of a directory chartroom did not make is never answered for the worker
  [ -z "$(meta_of "$id" worktree_created)" ]
  [ "$(snap)" = "$before" ]
}
