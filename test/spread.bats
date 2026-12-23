#!/usr/bin/env bats
load test_helper
# The review tests below are a home that opted in to cold reviews; the default (off) has its own tests.
setup() { common_setup; export CHARTROOM_REVIEW_NON_CLAUDE=opus; }
teardown() {
  [[ ! -f "$BATS_TEST_TMPDIR/core.pid" ]] || kill "$(cat "$BATS_TEST_TMPDIR/core.pid")" 2>/dev/null
  return 0
}
core_up() {
  local d="$XDG_STATE_HOME/herdr-core/default" sock="/tmp/cr-spread-$$.sock" i
  mkdir -p "$d"; echo "$sock" >"$d/core.lock"
  perl -MIO::Socket::UNIX -e 'my $s = IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 5) or die "$!"; while (my $c = $s->accept) { close $c }' "$sock" 3>&- &
  echo $! >"$BATS_TEST_TMPDIR/core.pid"
  for i in $(seq 1 50); do [[ ! -S "$sock" ]] || return 0; sleep 0.1; done
  return 1
}

@test "automatic full sessions balance the home, honor MCP and explicit backends, and skip missing logins" {
  use_fake hc agy
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc"
  mkdir -p "$FAKE_HC_DIR"
  core_up
  # Login-only CLIs; --dry-run never launches a worker.
  printf '#!/usr/bin/env bash\nexit "${CODEX_LOGIN_RC:-0}"\n' >"$BIN/codex"
  printf '#!/usr/bin/env bash\necho '\''{"loggedIn":true}'\''\n' >"$BIN/claude"
  chmod +x "$BIN/codex" "$BIN/claude"
  id="$(new_task)"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:codex"* ]]
  busy="$(new_task --backend hc:codex)"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:agy"* ]]
  second="$(new_task --backend hc:agy)"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:claude"* ]]
  # Claude carries the highest share: the opt-out must override the picker.
  new_task --backend hc:claude >/dev/null
  new_task --backend hc:claude >/dev/null
  new_task --backend hc:claude >/dev/null
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:codex"* ]]
  mcp="$(new_task --needs mcp)"
  run cr dispatch "$mcp" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:claude"* ]]
  printf '\nNeeds: git python browser\n' >>"$CHARTROOM_HOME/tasks/$id/brief.md"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:claude"* ]]
  explicit="$(new_task --needs mcp --backend hc:codex)"
  run cr dispatch "$explicit" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:codex"* ]]
  fresh="$(new_task)"
  CODEX_LOGIN_RC=1 run cr dispatch "$fresh" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" != *"hc:codex"* ]]
  run cr status --spread --json
  [ "$status" -eq 0 ]; [ "$(jq '[.[].live] | add' <<<"$output")" -eq 6 ]
  cr homes add crew "$CHARTROOM_HOME" >/dev/null
  run cr status --spread --json --all-homes
  [ "$status" -eq 0 ]; [ "$(jq '.[0].result | map(.live) | add' <<<"$output")" -eq 6 ]
  run cr dashboard --json --all-homes
  [ "$status" -eq 0 ]; [ "$(jq '.[0].result.agents | length' <<<"$output")" -eq 4 ]
  run cr board --all-homes
  [ "$status" -eq 0 ]; [[ "$output" == *"agents:"* ]]
}

reviewable_task() {
  id="$(new_task --backend hc:codex)"
  cr worktree "$id"
  wt="$(meta_of "$id" worktree)"
  echo 'reviewable change' >>"$wt/README"
  git -C "$wt" add README; git -C "$wt" commit -qm 'feat: reviewable change'
  set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'
}
review_runner() {
  use_fake hc claude
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc"
  mkdir -p "$FAKE_HC_DIR"
  core_up
}

@test "done queues a cold review; verdicts gate accept and unchanged diffs reuse it; tally counts tasks" {
  reviewable_task
  echo 'biased worker report' >"$CHARTROOM_HOME/tasks/$id/report.md"
  cr event "$id" done 'implementation ready'
  [ -z "$(meta_of "$id" review_task)" ]
  [ "$(meta_of "$id" review_pending)" = 1 ]
  run cr accept "$id"
  [ "$status" -ne 0 ]; [[ "$output" == *"chartroom review-sync $id"*"chartroom watch"* ]]
  cr review-sync "$id"
  rid="$(meta_of "$id" review_task)"
  [ -n "$rid" ]
  [ "$(meta_of "$rid" backend)" = hc:claude ]
  [ "$(meta_of "$rid" model)" = claude-opus-5-5 ]
  [ "$(meta_of "$rid" review_of)" = "$id" ]
  grep -q "^+reviewable change" "$CHARTROOM_HOME/tasks/$rid/source.diff"
  ! grep -q 'biased worker report' "$CHARTROOM_HOME/tasks/$rid/brief.md"
  # No runner exists yet: failure is visible and a later sync retries the same review.
  [ -n "$(meta_of "$rid" review_error)" ]
  run cr status --json
  [ "$(jq -r --arg id "$rid" '.[] | select(.id==$id) | .state' <<<"$output")" = blocked ]
  review_runner
  cr review-sync "$id"
  [ "$(meta_of "$id" review_task)" = "$rid" ]
  [ -n "$(meta_of "$rid" dispatched)" ]
  [ -z "$(meta_of "$rid" review_error)" ]
  cr event "$rid" done 'finished without a verdict'
  cr review-sync "$rid"
  [ "$(meta_of "$rid" review_checked)" = 1 ]
  [ -z "$(meta_of "$rid" review_pending)" ]
  run cr watch --once --timeout 1
  [ ! -e "$CHARTROOM_HOME/tasks/$rid/.review-next" ]
  run cr accept "$id"
  [ "$status" -ne 0 ]
  cr event "$rid" done 'Verdict — Clean: no findings'
  cr review-sync "$rid"
  run cr accept "$id"
  [ "$status" -eq 0 ]
  cr event "$id" done 'same implementation delivered twice'
  cr review-sync "$id"
  [ "$(meta_of "$id" review_task)" = "$rid" ]
  [ "$(meta_of "$id" review_generation)" = 1 ]
  run cr accept "$id"
  [ "$status" -eq 0 ]
  echo 'changed implementation' >>"$wt/README"
  git -C "$wt" commit -qam 'fix: changed implementation'
  cr event "$id" done 'changed implementation ready'
  cr review-sync "$id"
  next="$(meta_of "$id" review_task)"
  [ "$next" != "$rid" ]
  run cr accept "$id"
  [ "$status" -ne 0 ]
  cr event "$next" done 'Verdict: Needs changes — P1 missing boundary check'
  cr review-sync "$next"
  run cr status --spread --json
  [ "$(jq '.[] | select(.agent=="codex") | [.clean,.rework]' -c <<<"$output")" = '[0,1]' ]
  run cr app snapshot --json
  [ "$status" -eq 0 ]
  [ "$(jq '.agents[] | select(.agent=="codex") | [.clean,.rework]' -c <<<"$output")" = '[0,1]' ]
  mkdir -p "$CHARTROOM_HOME/.push"; echo '{}' >"$CHARTROOM_HOME/.push/$id.json"
  cr event "$id" done 'guest completion belongs to the brain'
  cr review-sync "$id"
  [ "$(meta_of "$id" review_task)" = "$next" ]
}

@test "watch starts review asynchronously and retries a fatal Git failure after worktree recovery" {
  reviewable_task
  mv "$wt" "$wt-away"
  cr event "$id" done 'ready while checkout is unavailable'
  run cr watch --once --timeout 2
  # Watch spawns the retry worker and returns without waiting for its Git/dispatch.
  for i in $(seq 1 100); do
    rid="$(meta_of "$id" review_waiting_task)"
    if [[ -n "$rid" && -n "$(meta_of "$rid" review_error)" ]]; then break; fi
    sleep 0.1
  done
  [ -n "$rid" ]
  [[ "$(meta_of "$rid" review_error)" == *"diff is unavailable"* ]]
  run cr status --json
  [ "$(jq -r --arg id "$rid" '.[] | select(.id==$id) | .state' <<<"$output")" = blocked ]
  mv "$wt-away" "$wt"
  review_runner
  cr review-sync "$id"
  [ "$(meta_of "$id" review_task)" = "$rid" ]
  [ -z "$(meta_of "$rid" review_error)" ]
  [ -n "$(meta_of "$rid" dispatched)" ]
  grep -q '^+reviewable change' "$CHARTROOM_HOME/tasks/$rid/source.diff"
}

@test "scouts and legacy tasks are exempt and explicit skip-review releases one gated ship" {
  for kind in scout ship; do
    id="$(new_task --backend hc:codex --kind "$kind")"
    set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'
    if [[ "$kind" = ship ]]; then set_meta "$id" 'del(.review_gate)'; fi
    cr event "$id" done 'old or report-only work'
    cr review-sync "$id"
    [ -z "$(meta_of "$id" review_task)" ]
    run cr accept "$id"
    [ "$status" -eq 0 ]
  done
  id="$(new_task --backend hc:agy)"
  set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'
  cr event "$id" done 'gated work'
  run cr accept "$id"
  [ "$status" -ne 0 ]
  run cr accept "$id" --skip-review
  [ "$status" -eq 0 ]
  [ "$(meta_of "$id" review_skipped)" = 1 ]
  cr review-sync "$id"
  [ -z "$(meta_of "$id" review_task)" ]
}

@test "leading review verdicts override negated words in prose and propagate to notes and tallies" {
  reviewable_task
  cr event "$id" done 'implementation ready'
  cr review-sync "$id"
  rid="$(meta_of "$id" review_task)"
  check_verdict() {
    cr event "$rid" done "$1"
    cr review-sync "$rid"
    [ "$(meta_of "$rid" review_result)" = "$2" ]
    [ "$(meta_of "$id" review_result)" = "$2" ]
    events "$id" | tail -1 | grep -q "cold review $rid finished: $2$"
    run cr status --spread --json
    [ "$(jq -r --arg verdict "$2" '.[] | select(.agent=="codex") | .[$verdict]' <<<"$output")" = 1 ]
  }
  check_verdict 'Clean: no rework needed' clean
  check_verdict 'Not clean: P1 x' rework
  check_verdict 'Rework: clean once P1 is fixed' rework
  check_verdict 'VERDICT: Clean: no rework needed' clean
  check_verdict 'Verdict: Not clean: P1 x' rework
  check_verdict 'Verdict: Rework: clean once P1 is fixed' rework
}

@test "grok joins the spread rotation: spread_pick, auto dispatch, node placement, doctor and default order" {
  # The picker itself: grok wins when it has the fewest live tasks, and when it is the only agent.
  counts='[{"agent":"codex","live":2},{"agent":"agy","live":2},{"agent":"grok","live":0},{"agent":"claude","live":1}]'
  run bash -c 'source "$1/lib/spread.sh"; spread_pick "$2" "$3" 0' _ "$REPO_ROOT" "$counts" '["codex","agy","grok","claude"]'
  [ "$status" -eq 0 ]; [ "$output" = grok ]
  run bash -c 'source "$1/lib/spread.sh"; spread_pick "$2" "$3" 0' _ "$REPO_ROOT" "$counts" '["grok"]'
  [ "$status" -eq 0 ]; [ "$output" = grok ]

  # A machine where grok is the only signed-in, usable agent: automatic dispatch picks hc:grok.
  use_fake hc grok
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc"
  mkdir -p "$FAKE_HC_DIR"
  core_up
  run cr doctor --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.backends[]|select(.backend=="hc:grok").available' <<<"$output")" = true ]
  [ "$(jq -r '.auto' <<<"$output")" = hc:grok ]
  [ "$(jq -r '.order | map(select(endswith(":grok"))) | join(" ")' <<<"$output")" = "hc:grok herdr:grok" ]
  [ "$(jq -r '.agents.grok.signed_in' <<<"$output")" = true ]
  [ "$(jq -r '.agents.grok.usable' <<<"$output")" = true ]
  id="$(new_task)"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:grok"* ]]

  # Signed out: automatic dispatch skips grok and doctor reports it unusable.
  FAKE_GROK_SIGNED_OUT=1 run cr doctor --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.agents.grok.signed_in' <<<"$output")" = false ]
  [ "$(jq -r '.agents.grok.usable' <<<"$output")" = false ]
  [ "$(jq -r '.auto' <<<"$output")" = null ]
  FAKE_GROK_SIGNED_OUT=1 run cr dispatch "$id" --dry-run
  [ "$status" -ne 0 ]; [[ "$output" == *"no backend available"* ]]

  # With all four agents signed in, fair share walks codex -> agy -> grok -> claude.
  use_fake agy
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN/codex"
  printf '#!/usr/bin/env bash\necho '\''{"loggedIn":true}'\''\n' >"$BIN/claude"
  chmod +x "$BIN/codex" "$BIN/claude"
  new_task --backend hc:codex >/dev/null
  new_task --backend hc:agy >/dev/null
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:grok"* ]]
  new_task --backend hc:grok >/dev/null
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:claude"* ]]

  # Node rows include grok when installed, signed in, and not out of usage; skip it when out.
  rows='[{"machine":"mini","local":false,"device":{"status":"online"},"runner":{"hc":"up"},"tools":{"grok":{"status":"ok"}},"logins":{"grok":{"status":"ok"}},"usage":{"grok":{"out":false}}}]'
  run bash -c 'source "$1/lib/core.sh"; source "$1/lib/spread.sh"; spread_local_backends() { :; }; spread_node_agents "$2"' _ "$REPO_ROOT" "$rows"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.[0].spread_agents' <<<"$output")" = '["grok"]' ]
  rows_out='[{"machine":"mini","local":false,"device":{"status":"online"},"runner":{"hc":"up"},"tools":{"grok":{"status":"ok"}},"logins":{"grok":{"status":"ok"}},"usage":{"grok":{"out":true}}}]'
  run bash -c 'source "$1/lib/core.sh"; source "$1/lib/spread.sh"; spread_local_backends() { :; }; spread_node_agents "$2"' _ "$REPO_ROOT" "$rows_out"
  [ "$status" -eq 0 ]
  [ "$(jq -c '.[0].spread_agents' <<<"$output")" = '[]' ]
}

@test "grok ship tasks get automatic Opus cold reviews and tally clean/rework in spread and snapshot" {
  id="$(new_task --backend hc:grok)"
  cr worktree "$id"
  wt="$(meta_of "$id" worktree)"
  echo 'grok change' >>"$wt/README"
  git -C "$wt" add README; git -C "$wt" commit -qm 'feat: grok change'
  set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'
  cr event "$id" done 'grok implementation ready'
  [ "$(meta_of "$id" review_pending)" = 1 ]
  run cr accept "$id"
  [ "$status" -ne 0 ]
  review_runner
  cr review-sync "$id"
  rid="$(meta_of "$id" review_task)"
  [ -n "$rid" ]
  [ "$(meta_of "$rid" backend)" = hc:claude ]
  [ "$(meta_of "$rid" model)" = claude-opus-5-5 ]
  [ "$(meta_of "$rid" review_agent)" = grok ]
  cr event "$rid" done 'Verdict: Clean — no findings'
  cr review-sync "$rid"
  run cr accept "$id"
  [ "$status" -eq 0 ]
  run cr status --spread --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '.[] | select(.agent=="grok") | [.clean,.rework]' <<<"$output")" = '[1,0]' ]
  run cr status --spread
  [[ "$output" == *"grok 0 live, reviews 1 clean / 0 rework"* ]]
  run cr app snapshot --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '.agents[] | select(.agent=="grok") | [.clean,.rework]' <<<"$output")" = '[1,0]' ]

  # A second grok ship with a Rework verdict tallies rework alongside clean.
  id2="$(new_task --backend hc:grok)"
  cr worktree "$id2"
  wt2="$(meta_of "$id2" worktree)"
  echo 'grok rework' >>"$wt2/README"
  git -C "$wt2" add README; git -C "$wt2" commit -qm 'feat: grok rework'
  set_meta "$id2" '.dispatched="2026-01-01T00:00:00Z"'
  cr event "$id2" done 'second grok change'
  cr review-sync "$id2"
  rid2="$(meta_of "$id2" review_task)"
  cr event "$rid2" done 'Verdict: Rework — P1 edge case'
  cr review-sync "$rid2"
  run cr status --spread --json
  [ "$(jq -c '.[] | select(.agent=="grok") | [.clean,.rework]' <<<"$output")" = '[1,1]' ]
}

spread_setup_all_agents() {
  export CHARTROOM_MACHINE_NAME=desk
  use_fake hc agy grok
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc"
  mkdir -p "$FAKE_HC_DIR"
  core_up
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN/codex"
  printf '#!/usr/bin/env bash\necho '\''{"loggedIn":true}'\''\n' >"$BIN/claude"
  chmod +x "$BIN/codex" "$BIN/claude"
}

write_usage_state() { # <agent> <ok|near|out|unknown> [machine]
  local agent="$1" kind="$2" mach="${3:-desk}" fut now_iso
  mkdir -p "$CHARTROOM_HOME/usage"
  now_iso="$(jq -rn 'now | floor | todate')"
  fut="$(jq -rn '(now | floor) + 86400 | todate')"
  case "$kind" in
    ok)
      jq -cn --arg a "$agent" --arg m "$mach" --arg s "$now_iso" --arg r "$fut" \
        '{schema:1,agent:$a,machine:$m,local:true,status:"ok",sampled_at:$s,recorded_at:$s,
          windows:[{id:"7d",label:"7d",used_pct:10,left_pct:90,resets_at:$r,active:true,scoped:false}]}' \
        >"$CHARTROOM_HOME/usage/${mach}--${agent}.json" ;;
    near)
      jq -cn --arg a "$agent" --arg m "$mach" --arg s "$now_iso" --arg r "$fut" \
        '{schema:1,agent:$a,machine:$m,local:true,status:"ok",sampled_at:$s,recorded_at:$s,
          windows:[{id:"7d",label:"7d",used_pct:85,left_pct:15,resets_at:$r,active:true,scoped:false}]}' \
        >"$CHARTROOM_HOME/usage/${mach}--${agent}.json" ;;
    out)
      jq -cn --arg a "$agent" --arg m "$mach" --arg s "$now_iso" --arg r "$fut" \
        '{schema:1,agent:$a,machine:$m,local:true,status:"ok",sampled_at:$s,recorded_at:$s,
          windows:[{id:"7d",label:"7d",used_pct:98,left_pct:2,resets_at:$r,active:true,scoped:false}]}' \
        >"$CHARTROOM_HOME/usage/${mach}--${agent}.json" ;;
    unknown)
      jq -cn --arg a "$agent" --arg m "$mach" --arg s "$now_iso" \
        '{schema:1,agent:$a,machine:$m,local:true,status:"unknown",sampled_at:$s,recorded_at:$s,
          windows:[],reason:"usage unavailable"}' \
        >"$CHARTROOM_HOME/usage/${mach}--${agent}.json" ;;
  esac
}

record_finished_auto() { # <agent> <dispatched iso> [node_placed 0|1]
  local agent="$1" ts="$2" np="${3:-0}" tid
  tid="$(new_task)"
  if [[ "$np" == 1 ]]; then
    set_meta "$tid" ".backend=\"node:$agent\" | .backend_source=\"explicit\" | .node_placed=\"1\" | .node_source=\"auto\" | .dispatched=\"$ts\" | .closed=\"$ts\""
  else
    set_meta "$tid" ".backend=\"hc:$agent\" | .backend_source=\"auto\" | .dispatched=\"$ts\" | .closed=\"$ts\""
  fi
}

@test "spread ranks near-limit codex behind agy with room on local dispatch, doctor, and node rows" {
  spread_setup_all_agents
  write_usage_state codex near
  write_usage_state agy ok
  write_usage_state grok ok
  write_usage_state claude ok

  id="$(new_task)"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:agy"* ]]

  run cr doctor --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.auto' <<<"$output")" = hc:agy ]

  # Same ranking applies to remote node rows via spread_node_agents + spread_select_row.
  rows='[{"machine":"mini","local":false,"device":{"status":"online"},"runner":{"hc":"up"},"tools":{"codex":{"status":"ok"},"agy":{"status":"ok"}},"logins":{"codex":{"status":"ok"},"agy":{"status":"ok"}},"usage":{"codex":{"out":false,"near":true,"state":"near"},"agy":{"out":false,"near":false,"state":"ok"}}}]'
  run bash -c '
    export CHARTROOM_HOME="$2"
    source "$1/lib/core.sh"; source "$1/lib/store.sh"; source "$1/lib/place.sh"; source "$1/lib/spread.sh"
    load_config
    state_of() { echo draft; }
    spread_local_backends() { :; }
    row="$(spread_node_agents "$3" | jq -c ".[0]")"
    spread_select_row "$4" "$row"
    printf "%s\n" "$SELECTED"
  ' _ "$REPO_ROOT" "$CHARTROOM_HOME" "$rows" "$id"
  [ "$status" -eq 0 ]
  [ "$output" = hc:agy ]
}

@test "spread treats unknown grok usage as having room and does not rank it after ok agents" {
  spread_setup_all_agents
  write_usage_state codex near
  write_usage_state agy near
  write_usage_state grok unknown
  write_usage_state claude ok

  id="$(new_task)"
  # grok (unknown) and claude (ok) tie on live=0 and headroom; fixed order grok before claude picks grok.
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:grok"* ]]

  run cr doctor --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.auto' <<<"$output")" = hc:grok ]

  # When codex, agy, and claude all have ok usage and recent auto picks, unknown grok wins rotation.
  write_usage_state codex ok
  write_usage_state agy ok
  record_finished_auto codex "2026-11-30T10:00:01Z"
  record_finished_auto agy "2026-11-30T10:00:02Z"
  record_finished_auto claude "2026-11-30T10:00:03Z"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:grok"* ]]
}

@test "successive automatic picks with nothing live rotate through agents with room instead of repeating codex" {
  spread_setup_all_agents
  write_usage_state codex ok
  write_usage_state agy ok
  write_usage_state grok ok
  write_usage_state claude ok

  id="$(new_task)"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:codex"* ]]
  record_finished_auto codex "2026-11-30T10:00:01Z"

  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:agy"* ]]
  run cr doctor --json
  [ "$status" -eq 0 ]; [ "$(jq -r '.auto' <<<"$output")" = hc:agy ]
  # Node-placed automatic tasks (node_placed=1, node_source=auto) also count in the rotation.
  record_finished_auto agy "2026-11-30T10:00:02Z" 1

  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:grok"* ]]
  record_finished_auto grok "2026-11-30T10:00:03Z"

  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:claude"* ]]
  record_finished_auto claude "2026-11-30T10:00:04Z"

  # Full cycle completed: least recently picked (codex) wins again.
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:codex"* ]]

  # Rapid picks within the same second still rotate instead of sticking on codex.
  record_finished_auto codex "2026-11-30T10:05:00Z"
  record_finished_auto agy "2026-11-30T10:05:00Z"
  record_finished_auto grok "2026-11-30T10:05:00Z"
  record_finished_auto claude "2026-11-30T10:05:00Z"
  record_finished_auto codex "2026-11-30T10:05:00Z"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:agy"* ]]
}

@test "spread still picks by rotation when every available agent is near its usage limit" {
  spread_setup_all_agents
  write_usage_state codex near
  write_usage_state agy near
  write_usage_state grok near
  write_usage_state claude near

  id="$(new_task)"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:codex"* ]]
  record_finished_auto codex "2026-11-30T10:00:01Z"

  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:agy"* ]]
  run cr doctor --json
  [ "$status" -eq 0 ]; [ "$(jq -r '.auto' <<<"$output")" = hc:agy ]
  record_finished_auto agy "2026-11-30T10:00:02Z"

  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:grok"* ]]
  record_finished_auto grok "2026-11-30T10:00:03Z"

  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:claude"* ]]
  record_finished_auto claude "2026-11-30T10:00:04Z"

  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:codex"* ]]
}

@test "Claude-only tasks still pick claude even when claude is near its limit and others have room" {
  spread_setup_all_agents
  write_usage_state codex ok
  write_usage_state agy ok
  write_usage_state grok ok
  write_usage_state claude near

  mcp="$(new_task --needs mcp)"
  run cr dispatch "$mcp" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:claude"* ]]

  br="$(new_task)"
  printf '\nNeeds: browser\n' >>"$CHARTROOM_HOME/tasks/$br/brief.md"
  run cr dispatch "$br" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:claude"* ]]
}

@test "fully out agents remain excluded from automatic picks even when least recently used" {
  spread_setup_all_agents
  write_usage_state codex out
  write_usage_state agy near
  write_usage_state grok near
  write_usage_state claude near
  record_finished_auto agy "2026-11-30T10:00:01Z"
  record_finished_auto grok "2026-11-30T10:00:02Z"
  record_finished_auto claude "2026-11-30T10:00:03Z"

  id="$(new_task)"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]; [[ "$output" == *"hc:agy"* ]]
  run cr doctor --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.agents.codex.usable' <<<"$output")" = false ]
  [ "$(jq -r '.auto' <<<"$output")" = hc:agy ]

  write_usage_state agy out
  write_usage_state grok out
  write_usage_state claude out
  run cr dispatch "$id" --dry-run
  [ "$status" -ne 0 ]; [[ "$output" == *"no backend available"* ]]
  run cr doctor --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.auto' <<<"$output")" = null ]
}

@test "cold reviews are off by default: a non-Claude ship is not gated, and close and accept do not wait" {
  unset CHARTROOM_REVIEW_NON_CLAUDE
  id="$(new_task --backend hc:codex)"
  [ -z "$(meta_of "$id" review_gate)" ]
  set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'
  cr event "$id" done 'ungated work'
  [ -z "$(meta_of "$id" review_pending)" ]
  cr review-sync "$id"
  [ -z "$(meta_of "$id" review_task)" ]
  run cr accept "$id"
  [ "$status" -eq 0 ]
  # a task born gated while the home had reviews on is released once the home turns them off
  old="$(CHARTROOM_REVIEW_NON_CLAUDE=opus new_task --backend hc:agy)"
  [ "$(meta_of "$old" review_gate)" = 1 ]
  set_meta "$old" '.dispatched="2026-01-01T00:00:00Z"'
  cr event "$old" done 'gated at birth'
  cr review-sync "$old"
  [ -z "$(meta_of "$old" review_task)" ]
  run cr accept "$old"
  [ "$status" -eq 0 ]
  run cr close "$old"
  [ "$status" -eq 0 ]
}

@test "new --review gates one ship task with the home default off, whatever its agent; a scout refuses it" {
  unset CHARTROOM_REVIEW_NON_CLAUDE
  run cr new --project "$PROJECT" --title 'no review of a scout' --kind scout --review
  [ "$status" -ne 0 ]; [[ "$output" == *"--review is for a ship task"* ]]
  id="$(new_task --backend hc:claude --review)"
  [ "$(meta_of "$id" review_gate)" = 1 ]; [ "$(meta_of "$id" review_opt_in)" = 1 ]
  set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'
  cr event "$id" done 'work the commander wants reviewed here'
  [ "$(meta_of "$id" review_pending)" = 1 ]
  run cr accept "$id"
  [ "$status" -ne 0 ]; [[ "$output" == *"chartroom review-sync $id"* ]]
  run cr accept "$id" --skip-review
  [ "$status" -eq 0 ]
}

@test "CHARTROOM_REVIEW_AGENTS: which agents a home's reviews gate; codex, agy and grok unless it says otherwise" {
  # the default: all three, never Claude
  for a in codex agy grok; do
    id="$(new_task --backend "hc:$a")"
    set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'
    cr event "$id" done "work by $a"
    [ "$(meta_of "$id" review_pending)" = 1 ] || { echo "$a is not gated by default"; false; }
  done
  id="$(new_task --backend hc:claude)"
  set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'
  cr event "$id" done 'work by claude'
  [ -z "$(meta_of "$id" review_pending)" ]
  [ "$(cr doctor --json | jq -c .review)" = '{"setting":"opus","agents":["codex","agy","grok"],"unknown":[]}' ]
  # agy left out, in the home's own config: agy is accepted at once, codex and grok still wait
  echo 'CHARTROOM_REVIEW_AGENTS=codex grok' >>"$CHARTROOM_HOME/config"
  for a in codex grok; do
    id="$(new_task --backend "hc:$a")"
    set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'
    cr event "$id" done "work by $a"
    [ "$(meta_of "$id" review_pending)" = 1 ]
    run cr accept "$id"
    [ "$status" -ne 0 ]
  done
  id="$(new_task --backend hc:agy)"
  set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'
  cr event "$id" done 'work by agy'
  [ -z "$(meta_of "$id" review_pending)" ]
  cr review-sync "$id"
  [ -z "$(meta_of "$id" review_task)" ]
  run cr accept "$id"
  [ "$status" -eq 0 ]
  # an agy task made with --review is still reviewed: the commander asked for that one
  id="$(new_task --backend hc:agy --review)"
  set_meta "$id" '.dispatched="2026-01-01T00:00:00Z"'
  cr event "$id" done 'work by agy, review asked for'
  [ "$(meta_of "$id" review_pending)" = 1 ]
}

@test "CHARTROOM_REVIEW_AGENTS: work moved to another agent keeps its review only when its first agent is listed" {
  review_runner
  export CHARTROOM_REVIEW_AGENTS='codex grok'
  id="$(new_task --backend hc:agy)"
  cr move "$id" --agent claude --no-dispatch
  [ -z "$(meta_of "$id" review_required)" ]
  id="$(new_task --backend hc:codex)"
  cr move "$id" --agent claude --no-dispatch
  [ "$(meta_of "$id" review_required)" = 1 ]
}

@test "doctor says which agents' work a local cold review gates, and names one it does not know" {
  run cr doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"review:   opus, new ship tasks of (codex, agy, grok; CHARTROOM_REVIEW_AGENTS)"* ]]
  # commas and capitals read the same as spaces
  CHARTROOM_REVIEW_AGENTS='Codex, grok' run cr doctor
  [[ "$output" == *"review:   opus, new ship tasks of (codex, grok; CHARTROOM_REVIEW_AGENTS)"* ]]
  CHARTROOM_REVIEW_AGENTS='codex gork' run cr doctor
  [[ "$output" == *"(codex, gork; CHARTROOM_REVIEW_AGENTS); not an agent: gork"* ]]
  unset CHARTROOM_REVIEW_NON_CLAUDE
  run cr doctor
  [[ "$output" == *'review:   off, only `new --review` tasks (when on: codex, agy, grok; CHARTROOM_REVIEW_AGENTS)'* ]]
}
