#!/usr/bin/env bats
load test_helper

setup() {
  common_setup
  cr init >/dev/null
  export CHARTROOM_REVIEW_NON_CLAUDE=opus
  export CHARTROOM_SWEEP_ONLY_UNDER="$BATS_TEST_TMPDIR"
}

teardown() {
  [[ ! -f "$BATS_TEST_TMPDIR/core.pid" ]] || kill "$(cat "$BATS_TEST_TMPDIR/core.pid")" 2>/dev/null
  return 0
}

core_up() {
  local d="$XDG_STATE_HOME/herdr-core/default" sock="/tmp/cr-hygiene-$$.sock" i
  mkdir -p "$d"; echo "$sock" >"$d/core.lock"
  perl -MIO::Socket::UNIX -e 'my $s = IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 5) or die "$!"; while (my $c = $s->accept) { close $c }' "$sock" 3>&- &
  echo $! >"$BATS_TEST_TMPDIR/core.pid"
  for i in $(seq 1 50); do [[ ! -S "$sock" ]] || return 0; sleep 0.1; done
  return 1
}

@test "cold review excludes lockfiles from source.diff, cleans review.diff.tmp, and releases worktree on verdict and superseding generation" {
  use_fake hc claude
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc"
  mkdir -p "$FAKE_HC_DIR"
  core_up

  id="$(new_task --backend hc:codex)"
  cr worktree "$id"
  wt="$(meta_of "$id" worktree)"
  echo 'real code change' >>"$wt/README"
  echo 'huge-lockfile-noise' >"$wt/pnpm-lock.yaml"
  git -C "$wt" add README pnpm-lock.yaml
  git -C "$wt" commit -qm 'feat: change with lockfile'
  set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'

  cr event "$id" done 'ready for review'
  cr review-sync "$id"
  rid="$(meta_of "$id" review_task)"
  [ -n "$rid" ]
  # review.diff.tmp is moved, not duplicated in the parent task dir
  [ ! -e "$CHARTROOM_HOME/tasks/$id/review.diff.tmp" ]
  # source.diff contains real change and excludes pnpm-lock.yaml
  grep -q '^+real code change' "$CHARTROOM_HOME/tasks/$rid/source.diff"
  ! grep -q 'huge-lockfile-noise' "$CHARTROOM_HOME/tasks/$rid/source.diff"

  # Give the review task a worktree and a report, then post verdict
  cr worktree "$rid" >/dev/null
  rwt="$(meta_of "$rid" worktree)"
  [ -d "$rwt" ]
  echo 'review findings' >"$CHARTROOM_HOME/tasks/$rid/report.md"

  cr event "$rid" done 'Verdict: Rework — P1 fix needed'
  cr review-sync "$rid"

  # Verdict releases the review worktree and source.diff while keeping report.md
  [ ! -d "$rwt" ]
  [ -z "$(meta_of "$rid" worktree)" ]
  [ ! -e "$CHARTROOM_HOME/tasks/$rid/source.diff" ]
  [ -f "$CHARTROOM_HOME/tasks/$rid/report.md" ]

  # Rework creates gen 2; if gen 2 had a lingering worktree and gen 3 supersedes it, gen 2's worktree is released
  echo 'second change' >>"$wt/README"
  git -C "$wt" commit -qam 'fix: second change'
  cr event "$id" done 'second pass ready'
  cr review-sync "$id"
  rid2="$(meta_of "$id" review_task)"
  [ "$rid2" != "$rid" ]
  cr worktree "$rid2" >/dev/null
  rwt2="$(meta_of "$rid2" worktree)"
  [ -d "$rwt2" ]

  echo 'third change' >>"$wt/README"
  git -C "$wt" commit -qam 'fix: third change'
  cr event "$id" done 'third pass ready'
  cr review-sync "$id"
  rid3="$(meta_of "$id" review_task)"
  [ "$rid3" != "$rid2" ]
  [ ! -d "$rwt2" ]
  [ -z "$(meta_of "$rid2" worktree)" ]
}

@test "APFS CoW worktree checkout creates a clean worktree without leaking dirty or untracked main files" {
  echo 'clean tracked file' >"$PROJECT/tracked.txt"
  git -C "$PROJECT" add tracked.txt
  git -C "$PROJECT" commit -qm 'add tracked.txt'

  # Dirty an existing tracked file and add an untracked file in the main checkout
  echo 'dirty main edit' >>"$PROJECT/README"
  echo 'untracked main secret' >"$PROJECT/untracked.local"

  id="$(new_task --backend hc:codex)"
  CHARTROOM_WORKTREE_COW=on cr worktree "$id" >/dev/null
  wt="$(meta_of "$id" worktree)"
  [ -d "$wt" ]
  [ -z "$(git -C "$wt" status --porcelain)" ]
  [ "$(cat "$wt/tracked.txt")" = "clean tracked file" ]
  ! grep -q 'dirty main edit' "$wt/README"
  [ ! -e "$wt/untracked.local" ]
}

@test "sweep prunes idle worktree deps and releases stale clean worktrees at TTL while protecting dirty and active tasks" {
  old_ts="2025-01-01T00:00:00Z"

  # 1. Clean review task idle > 7d -> worktree released at TTL, branch preserved
  stale_id="$(new_task --backend command --command "$STUB {id}")"
  cr worktree "$stale_id" >/dev/null
  stale_wt="$(meta_of "$stale_id" worktree)"
  stale_br="$(meta_of "$stale_id" branch)"
  set_meta "$stale_id" ".dispatched=\"$old_ts\" | .updated=\"$old_ts\" | .created=\"$old_ts\""
  printf '%s done: waiting in review\n' "$old_ts" >"$CHARTROOM_HOME/tasks/$stale_id/events.log"

  # 2. Dirty review task idle > 7d with node_modules -> worktree NOT deleted, only deps pruned
  dirty_id="$(new_task --backend command --command "$STUB {id}")"
  cr worktree "$dirty_id" >/dev/null
  dirty_wt="$(meta_of "$dirty_id" worktree)"
  echo 'uncommitted work' >"$dirty_wt/wip.txt"
  mkdir -p "$dirty_wt/node_modules/pkg" "$dirty_wt/.next"
  echo 'dep' >"$dirty_wt/node_modules/pkg/index.js"
  set_meta "$dirty_id" ".dispatched=\"$old_ts\" | .updated=\"$old_ts\" | .created=\"$old_ts\""
  printf '%s done: waiting with wip\n' "$old_ts" >"$CHARTROOM_HOME/tasks/$dirty_id/events.log"

  # Dry run reports both without mutating disk
  run cr sweep --json
  [ "$status" -eq 0 ]
  [ "$(jq -r --arg id "$stale_id" '.disk_hygiene[] | select(.task == $id) | .action' <<<"$output")" = "release_worktree" ]
  [ "$(jq -r --arg id "$dirty_id" '.disk_hygiene[] | select(.task == $id) | .action' <<<"$output")" = "prune_deps" ]
  [ -d "$stale_wt" ]
  [ -d "$dirty_wt/node_modules" ]

  # --apply releases the stale clean worktree (keeping its branch) and strips deps from the dirty one (keeping wip.txt)
  run cr sweep --apply
  [ "$status" -eq 0 ]
  [[ "$output" == *"1 stale worktree(s) released"* ]]
  [[ "$output" == *"1 idle worktree(s) deps pruned"* ]]
  [ ! -d "$stale_wt" ]
  [ -z "$(meta_of "$stale_id" worktree)" ]
  git -C "$PROJECT" rev-parse -q --verify "refs/heads/$stale_br" >/dev/null
  [ -d "$dirty_wt" ]
  [ -f "$dirty_wt/wip.txt" ]
  [ ! -d "$dirty_wt/node_modules" ]
  [ ! -d "$dirty_wt/.next" ]
}
