#!/usr/bin/env bats
# Subscription usage awareness (lib/usage.sh): real sample parsing, exhaustion skipping,
# doctor/nodes reporting, worker limit-stop detection, chartroom move, and the usage the board and the app show.

load test_helper

setup() {
  common_setup
  export CHARTROOM_MACHINE_NAME=desk
  export CHARTROOM_KEYCHAIN=none
  export CODEX_HOME="$BATS_TEST_TMPDIR/codex"
  export CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/claude"
  mkdir -p "$CODEX_HOME/sessions/2026/11/26" "$CLAUDE_CONFIG_DIR"
  unset CHARTROOM_CLAUDE_USAGE_FILE CHARTROOM_CLAUDE_USAGE_URL CHARTROOM_CLAUDE_PLAN CHARTROOM_CLAUDE_ACCOUNT
  unset CHARTROOM_USAGE_ACCOUNT_CLAUDE CHARTROOM_USAGE_ACCOUNT_CODEX CHARTROOM_USAGE_ACCOUNT_AGY CHARTROOM_USAGE_ACCOUNT_GROK
}

teardown() {
  [[ ! -f "$BATS_TEST_TMPDIR/core.pid" ]] || kill "$(cat "$BATS_TEST_TMPDIR/core.pid")" 2>/dev/null || true
  [[ ! -f "$BATS_TEST_TMPDIR/dash.pid" ]] || kill "$(cat "$BATS_TEST_TMPDIR/dash.pid")" 2>/dev/null || true
  [[ ! -f "$BATS_TEST_TMPDIR/ep.pid" ]] || kill "$(cat "$BATS_TEST_TMPDIR/ep.pid")" 2>/dev/null || true
  return 0
}

core_up() {
  local d="$XDG_STATE_HOME/herdr-core/default" sock="/tmp/cr-usage-$$-$RANDOM.sock" i
  mkdir -p "$d"; echo "$sock" >"$d/core.lock"
  perl -MIO::Socket::UNIX -e 'my $s = IO::Socket::UNIX->new(Local => $ARGV[0], Listen => 5) or die "$!"; while (my $c = $s->accept) { close $c }' "$sock" 3>&- &
  echo $! >"$BATS_TEST_TMPDIR/core.pid"
  for i in $(seq 1 50); do [[ ! -S "$sock" ]] || return 0; sleep 0.1; done
  return 1
}

# Future and past ISO timestamps for deterministic threshold/reset assertions.
iso_offset() {
  jq -rn --argjson off "$1" '(now | floor) + $off | todate'
}

@test "parses real sanitized usage samples for claude, codex, agy, and grok without storing secrets" {
  local fut5 fut7 past
  fut5="$(iso_offset 7200)"
  fut7="$(iso_offset 259200)"
  past="$(iso_offset -7200)"
  local now_iso; now_iso="$(iso_offset 0)"

  # 1. Claude OAuth API sample (via fixture hook) + fake claude auth status containing email/orgId that must never be stored.
  jq --arg r5 "$fut5" --arg r7 "$fut7" \
    '.five_hour.resets_at = $r5 | .seven_day.resets_at = $r7' \
    "$REPO_ROOT/test/fixtures/usage/claude-oauth-api.json" >"$BATS_TEST_TMPDIR/claude-api.json"
  export CHARTROOM_CLAUDE_USAGE_FILE="$BATS_TEST_TMPDIR/claude-api.json"
  export CHARTROOM_CLAUDE_PLAN=max_20x
  export CHARTROOM_CLAUDE_ACCOUNT=claude.ai

  # 2. Codex session JSONL sample with future resets_at epochs.
  local ep5 ep7
  ep5="$(jq -rn --argjson off 7200 '(now | floor) + $off')"
  ep7="$(jq -rn --argjson off 259200 '(now | floor) + $off')"
  jq -c --arg ts "$now_iso" --argjson e5 "$ep5" --argjson e7 "$ep7" \
    'if .payload.rate_limits? then .timestamp = $ts | .payload.rate_limits.primary.resets_at = $e5 | .payload.rate_limits.secondary.resets_at = $e7 else . end' \
    "$REPO_ROOT/test/fixtures/usage/codex-session.jsonl" >"$CODEX_HOME/sessions/2026/11/26/rollout-sample.jsonl"

  # 3. agy fake returning sanitized /usage JSON with future resets.
  jq --arg r5 "$fut5" --arg r7 "$fut7" \
    '.command.data.groups |= map(.buckets |= map(if .window == "5h" then .reset_time = $r5 elif .window == "weekly" then .reset_time = $r7 else . end))' \
    "$REPO_ROOT/test/fixtures/usage/agy-usage.json" >"$BATS_TEST_TMPDIR/agy-usage.json"
  cat >"$BIN/agy" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == *"-p=/usage"* ]]; then cat "$BATS_TEST_TMPDIR/agy-usage.json"; exit 0; fi
echo "Gemini 3 Pro"
EOF
  chmod +x "$BIN/agy"

  # 4. grok fake returning real captured shell-route error and team-managed message.
  cat >"$BIN/grok" <<'EOF'
#!/usr/bin/env bash
if [[ "${GROK_MODE:-shell}" == team ]]; then
  echo 'Usage limits are managed by your team.'
  exit 0
fi
echo 'Error: `grok usage` can'\''t show your plan'\''s usage here yet. Run /usage inside grok instead.' >&2
exit 1
EOF
  chmod +x "$BIN/grok"

  run cr usage --json --refresh
  [ "$status" -eq 0 ]

  # Claude: 5h 12% used / 88% left, 7d 94% used / 6% left -> state=near (between 80 and 95).
  [ "$(jq -r '.[] | select(.agent=="claude") | .state' <<<"$output")" = near ]
  [ "$(jq -r '.[] | select(.agent=="claude") | .plan' <<<"$output")" = max_20x ]
  [ "$(jq -r '.[] | select(.agent=="claude") | .windows[] | select(.label=="7d") | [.used_pct,.left_pct] | @csv' <<<"$output")" = '94,6' ]

  # Codex: 5h 35% used / 65% left, 7d 15% used / 85% left -> state=ok, plan=pro.
  [ "$(jq -r '.[] | select(.agent=="codex") | .state' <<<"$output")" = ok ]
  [ "$(jq -r '.[] | select(.agent=="codex") | .plan' <<<"$output")" = pro ]
  [ "$(jq -r '.[] | select(.agent=="codex") | .windows[] | select(.label=="5h") | [.used_pct,.left_pct] | @csv' <<<"$output")" = '35,65' ]
  [ "$(jq -r '.[] | select(.agent=="codex") | .windows[] | select(.label=="7d") | [.used_pct,.left_pct] | @csv' <<<"$output")" = '15,85' ]

  # agy: Gemini Models group -> 5h 0.5% used / 99.5% left, 7d 0.1% used / 99.9% left -> state=ok.
  [ "$(jq -r '.[] | select(.agent=="agy") | .state' <<<"$output")" = ok ]
  [ "$(jq -r '.[] | select(.agent=="agy") | .plan' <<<"$output")" = "Gemini Models" ]
  [ "$(jq -r '.[] | select(.agent=="agy") | .windows[] | select(.label=="5h") | [.used_pct,.left_pct] | @csv' <<<"$output")" = '0.5,99.5' ]
  [ "$(jq -r '.[] | select(.agent=="agy") | .windows[] | select(.label=="7d") | [.used_pct,.left_pct] | @csv' <<<"$output")" = '0.1,99.9' ]

  # grok (shell route): unknown with clear reason, never guessed.
  [ "$(jq -r '.[] | select(.agent=="grok") | .state' <<<"$output")" = unknown ]
  [[ "$(jq -r '.[] | select(.agent=="grok") | .reason' <<<"$output")" == *"daemon route"* ]]

  # grok (team-managed): unknown with clear reason, never guessed.
  GROK_MODE=team run cr usage --agent grok --json --refresh
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].state' <<<"$output")" = unknown ]
  [[ "$(jq -r '.[0].reason' <<<"$output")" == *"managed by your team"* ]]

  # Claude statusLine secondary input via `chartroom usage record claude`.
  jq --argjson e5 "$ep5" --argjson e7 "$ep7" \
    '.rate_limits.five_hour.resets_at = $e5 | .rate_limits.seven_day.resets_at = $e7' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" >"$BATS_TEST_TMPDIR/claude-sl.json"
  run cr usage record claude --plan max <"$BATS_TEST_TMPDIR/claude-sl.json"
  [ "$status" -eq 0 ]
  run cr usage --agent claude --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].source' <<<"$output")" = claude-statusline ]
  [ "$(jq -r '.[0].windows[] | select(.label=="5h") | .used_pct' <<<"$output")" = 25 ]
  [ "$(jq -r '.[0].windows[] | select(.label=="7d") | .used_pct' <<<"$output")" = 55 ]

  # Stale reading is flagged with age and stale=true.
  jq --arg old "$past" '.sampled_at = $old' "$CHARTROOM_HOME/usage/desk--codex.json" >"$BATS_TEST_TMPDIR/c.tmp"
  mv "$BATS_TEST_TMPDIR/c.tmp" "$CHARTROOM_HOME/usage/desk--codex.json"
  run cr usage --agent codex --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].stale' <<<"$output")" = true ]
  [ "$(jq -r '.[0].age_s >= 3600' <<<"$output")" = true ]

  # Zero secrets, tokens, cookies, emails, or orgIds stored on disk under $CHARTROOM_HOME/usage/.
  run grep -riE 'sk-ant|Bearer|accessToken|refreshToken|cookie|@|orgId' "$CHARTROOM_HOME/usage"
  [ "$status" -ne 0 ]
}

@test "per-machine readings collapse when identical and split per machine when they differ" {
  local fut5; fut5="$(iso_offset 7200)"
  local ep5; ep5="$(jq -rn --argjson off 7200 '(now | floor) + $off')"
  local now_iso; now_iso="$(iso_offset 0)"

  # Record identical claude usage on desk and mini -> mini must automatically be local=false,
  # and both machines should collapse into 1 row.
  jq --argjson e5 "$ep5" '.rate_limits.five_hour.resets_at = $e5 | .rate_limits.seven_day.resets_at = ($e5 + 86400)' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" >"$BATS_TEST_TMPDIR/sl.json"
  cr usage record claude --machine desk --plan max <"$BATS_TEST_TMPDIR/sl.json"
  cr usage record claude --machine mini --plan max <"$BATS_TEST_TMPDIR/sl.json"
  [ "$(jq -r '.local' "$CHARTROOM_HOME/usage/desk--claude.json")" = true ]
  [ "$(jq -r '.local' "$CHARTROOM_HOME/usage/mini--claude.json")" = false ]

  # Record differing codex usage on desk (35%) vs mini (98%) -> should split into 2 rows,
  # and desk's node probe must NEVER emit mini's non-local reading as desk's.
  jq -c --arg ts "$now_iso" --argjson e5 "$ep5" \
    'select(.payload.rate_limits? != null) | .timestamp = $ts | .payload.rate_limits.primary.resets_at = $e5 | .payload.rate_limits.secondary.resets_at = ($e5 + 86400)' \
    "$REPO_ROOT/test/fixtures/usage/codex-session.jsonl" | head -n 1 >"$BATS_TEST_TMPDIR/cx-desk.json"
  jq -c '.payload.rate_limits.primary.used_percent = 98.0' "$BATS_TEST_TMPDIR/cx-desk.json" >"$BATS_TEST_TMPDIR/cx-mini.json"
  cr usage record codex --machine mini <"$BATS_TEST_TMPDIR/cx-mini.json"
  [ "$(jq -r '.local' "$CHARTROOM_HOME/usage/mini--codex.json")" = false ]
  run cr node probe
  [ "$status" -eq 0 ]
  [[ "$output" != *$'usage\tcodex\tok'* ]]
  cr usage record codex --machine desk <"$BATS_TEST_TMPDIR/cx-desk.json"

  run cr dashboard --json
  [ "$status" -eq 0 ]
  # claude collapsed to 1 row listing both machines
  [ "$(jq '[.usage[] | select(.agent=="claude")] | length' <<<"$output")" -eq 1 ]
  [ "$(jq '[.usage[] | select(.agent=="claude") | .machines[]] | length' <<<"$output")" -eq 2 ]
  [ "$(jq -r '.usage[] | select(.agent=="claude") | .per_machine' <<<"$output")" = false ]
  # codex split into 2 rows (desk ok, mini out)
  [ "$(jq '[.usage[] | select(.agent=="codex")] | length' <<<"$output")" -eq 2 ]
  [ "$(jq -r '.usage[] | select(.agent=="codex" and .machine=="desk") | .state' <<<"$output")" = ok ]
  [ "$(jq -r '.usage[] | select(.agent=="codex" and .machine=="mini") | .state' <<<"$output")" = out ]
  [ "$(jq -r '.usage[] | select(.agent=="codex" and .machine=="mini") | .per_machine' <<<"$output")" = true ]
}

@test "exhausted agents are skipped on dispatch and fallback until resets_at passes, and reported by doctor and nodes" {
  use_fake hc agy
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc"
  mkdir -p "$FAKE_HC_DIR"
  core_up
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN/codex"
  printf '#!/usr/bin/env bash\necho '\''{"loggedIn":true}'\''\n' >"$BIN/claude"
  chmod +x "$BIN/codex" "$BIN/claude"

  local fut past ep_fut ep_past now_iso
  ep_fut="$(jq -rn '(now | floor) + 3600')"
  ep_past="$(jq -rn '(now | floor) - 60')"
  fut="$(jq -rn --argjson e "$ep_fut" '$e | todate')"
  past="$(jq -rn --argjson e "$ep_past" '$e | todate')"
  now_iso="$(iso_offset 0)"

  # Mark codex at 96% (>= default 95% threshold) until fut.
  jq -c --arg ts "$now_iso" --argjson e "$ep_fut" \
    'select(.payload.rate_limits? != null) | .timestamp = $ts | .payload.rate_limits.primary.used_percent = 96.0 | .payload.rate_limits.primary.resets_at = $e | .payload.rate_limits.secondary.resets_at = ($e + 86400)' \
    "$REPO_ROOT/test/fixtures/usage/codex-session.jsonl" | head -n 1 | cr usage record codex --machine desk

  # Normally ties pick codex first; with codex out, automatic dispatch must pick agy instead.
  id="$(new_task)"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"hc:agy"* ]]

  # An explicit --backend for an exhausted agent proceeds with a clear warning naming its reset time.
  exp_id="$(new_task --backend hc:codex --kind scout)"
  run cr dispatch "$exp_id" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"explicit backend hc:codex"* ]]
  [[ "$output" == *"$fut"* ]]
  cr close "$exp_id" >/dev/null

  # Mark agy hit-limit as well -> automatic dispatch must pick claude.
  cr usage record agy --hit-limit --resets-at "$fut" --message "Individual quota reached"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"hc:claude"* ]]

  # Configurable threshold: with claude at 88%, default 95% still picks claude, but 85% skips claude too.
  jq --argjson e "$ep_fut" '.rate_limits.five_hour.used_percentage = 88.0 | .rate_limits.five_hour.resets_at = $e | .rate_limits.seven_day.used_percentage = 40.0 | .rate_limits.seven_day.resets_at = ($e + 86400)' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk --plan max
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"hc:claude"* ]]

  CHARTROOM_USAGE_LIMIT_PCT=85 run cr dispatch "$id" --dry-run
  [ "$status" -ne 0 ]
  [[ "$output" == *"no backend available"* ]]

  # Doctor reports exhausted agents with reset times in both text and JSON.
  run cr doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"usage:"*"codex"*"OUT"* ]]
  [[ "$output" == *"usage:"*"agy"*"OUT"* ]]
  run cr doctor --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.usage[] | select(.agent=="codex") | .state' <<<"$output")" = out ]
  [ "$(jq -r '.usage[] | select(.agent=="codex") | .out_resets_at' <<<"$output")" = "$fut" ]

  # Nodes reports exhausted agents in text and JSON, and `node probe` emits read-only usage TSV lines.
  export CHARTROOM_NODES=none
  export CHARTROOM_NODE_CONFIG="$BATS_TEST_TMPDIR/nodecfg/node"
  run cr node probe
  [ "$status" -eq 0 ]
  [[ "$output" == *$'usage\tcodex\tok'* ]]
  run cr nodes
  [ "$status" -eq 0 ]
  [[ "$output" == *"codex:out"* ]]
  [[ "$output" == *"out of usage"* ]]
  run cr nodes --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.nodes[0].usage.codex.out' <<<"$output")" = true ]

  # Once resets_at passes, codex is automatically usable again (never stays locked out forever).
  jq -c --arg ts "$now_iso" --argjson e "$ep_past" \
    'select(.payload.rate_limits? != null) | .timestamp = $ts | .payload.rate_limits.primary.used_percent = 96.0 | .payload.rate_limits.primary.resets_at = $e | .payload.rate_limits.secondary.resets_at = ($e + 86400)' \
    "$REPO_ROOT/test/fixtures/usage/codex-session.jsonl" | head -n 1 | cr usage record codex --machine desk
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"hc:codex"* ]]
}

@test "detects real captured usage-limit stops per agent, parses real reset times, wakes XO once, and ignores prose/code" {
  # 1. Real captured Codex binary strings (curly apostrophe U+2019 + TUI ■ prefix) in both screen and headless modes.
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    run bash -c '
      source "'"$REPO_ROOT/lib/core.sh"'"
      source "'"$REPO_ROOT/lib/usage.sh"'"
      usage_screen_limit codex "$1" screen && usage_screen_limit codex "$1" headless
    ' _ "$line"
    [ "$status" -eq 0 ]
  done <"$REPO_ROOT/test/fixtures/usage/limits/codex-binary-limits.txt"

  # 2. Real captured Claude transcript limit entry (structured + screen + headless).
  local claude_real_txt
  claude_real_txt="$(jq -r '.message.content[0].text' "$REPO_ROOT/test/fixtures/usage/limits/claude-transcript-limit.jsonl")"
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_screen_limit claude "$1" screen
  ' _ "$claude_real_txt"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Nov 23 at 3am (America/Denver)"* ]]

  # Structured Claude session transcript detection (works even if TUI drew under ⎿) and ignores stale errors after resume.
  mkdir -p "$CLAUDE_CONFIG_DIR/projects/demo-proj"
  cp "$REPO_ROOT/test/fixtures/usage/limits/claude-transcript-limit.jsonl" \
    "$CLAUDE_CONFIG_DIR/projects/demo-proj/sess-limit-1234.jsonl"
  run bash -c '
    export CLAUDE_CONFIG_DIR="'"$CLAUDE_CONFIG_DIR"'"
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_claude_transcript_limit sess-limit-1234
  '
  [ "$status" -eq 0 ]
  [[ "$output" == *"Nov 23 at 3am (America/Denver)"* ]]
  # Once a newer normal assistant turn is appended, the older limit error no longer triggers.
  echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Resumed and continuing."}]}}' \
    >>"$CLAUDE_CONFIG_DIR/projects/demo-proj/sess-limit-1234.jsonl"
  run bash -c '
    export CLAUDE_CONFIG_DIR="'"$CLAUDE_CONFIG_DIR"'"
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_claude_transcript_limit sess-limit-1234
  '
  [ "$status" -ne 0 ]

  # 3. Real agy and grok binary limit strings.
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    run bash -c '
      source "'"$REPO_ROOT/lib/core.sh"'"
      source "'"$REPO_ROOT/lib/usage.sh"'"
      usage_screen_limit agy "$1" screen
    ' _ "$line"
    [ "$status" -eq 0 ]
  done <"$REPO_ROOT/test/fixtures/usage/limits/agy-binary-limits.txt"

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    run bash -c '
      source "'"$REPO_ROOT/lib/core.sh"'"
      source "'"$REPO_ROOT/lib/usage.sh"'"
      usage_screen_limit grok "$1" screen
    ' _ "$line"
    [ "$status" -eq 0 ]
  done <"$REPO_ROOT/test/fixtures/usage/limits/grok-binary-limits.txt"

  # 4. Real reset-time parsing: IANA timezones, pipe-epoch, local wall-clock, relative minutes/days.
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    r_den="$(usage_extract_reset_text "You'\''ve hit your monthly spend limit · your weekly limit resets Nov 23 at 3am (America/Denver)")"
    i_den="$(usage_parse_reset_iso "$r_den" 1795000000)"
    r_3pm="$(usage_extract_reset_text "You'\''ve hit your session limit · resets 3pm (America/Denver) · progress saved")"
    i_3pm="$(usage_parse_reset_iso "$r_3pm" 1795700000)"
    r_ep="$(usage_extract_reset_text "Claude AI usage limit reached|1795900000")"
    i_ep="$(usage_parse_reset_iso "$r_ep" 1795700000)"
    r_loc="$(usage_extract_reset_text "You’ve hit your usage limit. Upgrade to Plus, or try again at 3:05 PM.")"
    i_loc="$(usage_parse_reset_iso "$r_loc" 1795700000)"
    printf "%s|%s|%s|%s|%s\n" "$i_den" "$i_3pm" "$i_ep" "$r_loc" "$i_loc"
  '
  [ "$status" -eq 0 ]
  [[ "$output" == "2026-11-23T10:00:00Z|2026-11-26T22:00:00Z|2026-11-28T21:06:40Z|3:05 PM|2026-"*Z ]]

  # 5. A worker hit_limit with a future resets_at holds against a reading taken BEFORE it, even
  #    one whose account-wide windows are below warn (a monthly spend limit while 7d is 58%).
  #    (A reading sampled after it with room clears it: see "a fresh reading with room clears".)
  local ep5_58 ep7_58 fut_3d
  ep5_58="$(jq -rn '(now | floor) + 7200')"
  ep7_58="$(jq -rn '(now | floor) + 300000')"
  fut_3d="$(jq -rn --argjson e "$ep7_58" '$e | todate')"
  jq --argjson e5 "$ep5_58" --argjson e7 "$ep7_58" \
    '.rate_limits.five_hour.used_percentage = 10.0 | .rate_limits.five_hour.resets_at = $e5 | .rate_limits.seven_day.used_percentage = 58.0 | .rate_limits.seven_day.resets_at = $e7' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk --plan max
  # Age the reading by 10 minutes so the stop is clearly newer than it.
  jq --arg t "$(iso_offset -600)" '.sampled_at = $t' "$CHARTROOM_HOME/usage/desk--claude.json" >"$BATS_TEST_TMPDIR/cl.tmp"
  mv "$BATS_TEST_TMPDIR/cl.tmp" "$CHARTROOM_HOME/usage/desk--claude.json"
  cr usage record claude --hit-limit --resets-at "$fut_3d" --message "You've hit your monthly spend limit"
  run cr usage --agent claude --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].out' <<<"$output")" = true ]
  [ "$(jq -r '.[0].hit_active' <<<"$output")" = true ]
  [ "$(jq -r '.[0].out_resets_at' <<<"$output")" = "$fut_3d" ]
  # Explicit `usage clear` clears the lockout cleanly.
  cr usage clear claude >/dev/null
  run cr usage --agent claude --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].out' <<<"$output")" = false ]

  # 6. P2-2: a transient Claude error:"rate_limit" WITHOUT apiError:"usage_limit_reached" or a limit banner
  #    must NOT mark Claude out of subscription usage.
  cat >"$CLAUDE_CONFIG_DIR/projects/demo-proj/sess-429-transient.jsonl" <<'JSON'
{"type":"assistant","isApiErrorMessage":true,"error":"rate_limit","message":{"role":"assistant","content":[{"type":"text","text":"API Error: Request rejected (429) · Rate limited, please retry"}]}}
JSON
  run bash -c '
    export CLAUDE_CONFIG_DIR="'"$CLAUDE_CONFIG_DIR"'"
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_claude_transcript_limit sess-429-transient
  '
  [ "$status" -ne 0 ]

  # 7. P3-5: past month/day dates stay in the current year (never lock out for a year),
  #    while Dec -> Jan year boundary rolls cleanly to next year.
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    p1="$(usage_parse_reset_iso "Nov 23 at 3am (America/Denver)" 1795700000)"
    p2="$(usage_parse_reset_iso "Jan 2 at 3am (America/Denver)" 1798450000)"
    printf "%s|%s\n" "$p1" "$p2"
  '
  [ "$status" -eq 0 ]
  [ "$output" = "2026-11-23T10:00:00Z|2027-01-02T10:00:00Z" ]

  # 8. P3-4: WARN > LIMIT is rejected by config validation.
  CHARTROOM_USAGE_WARN_PCT=96 CHARTROOM_USAGE_LIMIT_PCT=90 run cr usage --json
  [ "$status" -ne 0 ]
  [[ "$output" == *"CHARTROOM_USAGE_WARN_PCT"* ]]

  # Diff / comment / code / agent prose / tool output lines must NEVER trigger a false positive.
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_screen_limit claude "+  echo \"You'\''ve hit your limit · resets 2026-11-27T00:00:00Z\"
# usage limit reached
• Ran grep -i \"usage limit reached\" lib/usage.sh"
  '
  [ "$status" -ne 0 ]

  # Exact cold-review false-positive screens: Claude tool output (⎿), Claude prose (●), Codex prose (•).
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_screen_limit claude "  ⎿  1180:      rx=\"you'\''ve hit your usage limit|usage_limit_reached|usage limit reached\" ;;"
  '
  [ "$status" -ne 0 ]

  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_screen_limit claude "● The watch now wakes the XO when a worker prints \"Claude usage limit reached\", then marks it out."
  '
  [ "$status" -ne 0 ]

  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_screen_limit codex "• I added detection for \"You'\''ve hit your usage limit\" in lib/usage.sh."
  '
  [ "$status" -ne 0 ]

  # Reset-time extraction and parsing preserve full words ("minutes", not "mi") and UTC clock dates.
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    r1="$(usage_extract_reset_text "Resets in 1 hour 20 minutes.")"
    i1="$(usage_parse_reset_iso "$r1" 1795700000)"
    r2="$(usage_extract_reset_text "Try again in 2 days 3 hours 10 minutes.")"
    i2="$(usage_parse_reset_iso "$r2" 1795700000)"
    r3="$(usage_extract_reset_text "You'\''ve hit your limit · resets Nov 30, 10am (UTC)")"
    i3="$(usage_parse_reset_iso "$r3" 1795700000)"
    printf "%s|%s|%s|%s|%s|%s\n" "$r1" "$i1" "$r2" "$i2" "$r3" "$i3"
  '
  [ "$status" -eq 0 ]
  [ "$output" = "in 1 hour 20 minutes|2026-11-26T14:53:20Z|in 2 days 3 hours 10 minutes|2026-11-28T16:43:20Z|Nov 30, 10am (UTC)|2026-11-30T10:00:00Z" ]

  # A weekly limit hit without explicit reset text inherits the 7d window reset (NOT the 5h window).
  local ep5_w ep7_w iso7_w
  ep5_w="$(jq -rn '(now | floor) + 3600')"
  ep7_w="$(jq -rn '(now | floor) + 300000')"
  iso7_w="$(jq -rn --argjson e "$ep7_w" '$e | todate')"
  jq --argjson e5 "$ep5_w" --argjson e7 "$ep7_w" \
    '.rate_limits.five_hour.resets_at = $e5 | .rate_limits.seven_day.resets_at = $e7' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk --plan max
  cr usage record claude --hit-limit --message "You've hit your weekly limit"
  run cr usage --agent claude --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].out_resets_at' <<<"$output")" = "$iso7_w" ]
  cr usage clear claude >/dev/null

  # Interactive worker mid-turn (live=working) must NOT trigger limit detection even if banner text appears.
  mid_id="$(new_task --backend hc:claude)"
  set_meta "$mid_id" '.dispatched="2026-11-26T00:00:00Z"'
  run bash -c '
    export CHARTROOM_HOME="'"$CHARTROOM_HOME"'"
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    load_config
    usage_limit_look "'"$mid_id"'" hc claude "You'\''ve hit your limit · resets 2026-11-27T00:00:00Z" working desk
  '
  [ "$status" -eq 0 ]
  ! events "$mid_id" | grep -q 'out-of-usage'

  # End-to-end watch detection on headless:claude AND headless:codex (with curly apostrophe + error code).
  use_fake hc agy
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc"
  mkdir -p "$FAKE_HC_DIR"
  core_up
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN/codex"
  printf '#!/usr/bin/env bash\necho '\''{"loggedIn":true}'\''\n' >"$BIN/claude"
  chmod +x "$BIN/codex" "$BIN/claude"

  local fut; fut="$(iso_offset 7200)"
  id="$(new_task --backend headless:claude)"
  set_meta "$id" '.dispatched="2026-11-26T00:00:00Z" | .pid="999999"'
  printf '{"type":"result","is_error":true,"result":"You'\''ve hit your weekly limit · resets %s"}\n' "$fut" \
    >"$CHARTROOM_HOME/tasks/$id/claude.jsonl"

  run cr watch --once --timeout 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"agent: out-of-usage: claude resets $fut"* ]]
  [[ "$output" == *"available:"*"codex"* ]]
  [[ "$output" == *"chartroom move $id"* ]]

  # Agent is now recorded as out of usage.
  run cr usage --agent claude --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].out' <<<"$output")" = true ]
  [ "$(jq -r '.[0].out_resets_at' <<<"$output")" = "$fut" ]

  # Running watch again does not duplicate the out-of-usage wake.
  run cr watch --once --timeout 1
  [[ "$output" != *"out-of-usage"* ]]

  # Headless codex with real curly-apostrophe message + structured usage_limit_reached code.
  cid="$(new_task --backend headless:codex)"
  set_meta "$cid" '.dispatched="2026-11-26T00:00:00Z" | .pid="999998"'
  printf '{"type":"error","code":"usage_limit_reached","message":"You’ve hit your usage limit. Upgrade to Plus to continue using Codex, or try again at %s."}\n' "$fut" \
    >"$CHARTROOM_HOME/tasks/$cid/codex.jsonl"
  run cr watch --once --timeout 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"agent: out-of-usage: codex resets $fut"* ]]
}

@test "chartroom move switches an exhausted task to another agent while preserving brief, branch, commits, and uncommitted changes" {
  export CHARTROOM_REVIEW_NON_CLAUDE=opus # (cold reviews are opt-in: this home has them on)
  use_fake hc agy
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc"
  mkdir -p "$FAKE_HC_DIR"
  core_up
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN/codex"
  printf '#!/usr/bin/env bash\necho '\''{"loggedIn":true}'\''\n' >"$BIN/claude"
  chmod +x "$BIN/codex" "$BIN/claude"

  id="$(new_task --backend hc:claude --model claude-opus-5-5)"
  # Dispatch for real so move exercises stopping a live worker, clearing agent-specific model, and re-dispatching.
  run cr dispatch "$id"
  [ "$status" -eq 0 ]
  old_term="$(meta_of "$id" hc_terminal)"
  [ -n "$old_term" ]
  wt="$(meta_of "$id" worktree)"
  branch="$(meta_of "$id" branch)"
  brief_before="$(cat "$CHARTROOM_HOME/tasks/$id/brief.md")"

  # Make one commit AND one uncommitted tracked edit AND one untracked file in the worktree.
  echo 'committed work' >"$wt/work.txt"
  git -C "$wt" add work.txt
  git -C "$wt" commit -qm 'feat: partial work before limit'
  commit_sha="$(git -C "$wt" rev-parse HEAD)"
  echo 'uncommitted edit' >>"$wt/work.txt"
  echo 'untracked scratch' >"$wt/notes.tmp"

  # Simulate claude running out of usage.
  local fut; fut="$(iso_offset 7200)"
  cr usage record claude --hit-limit --resets-at "$fut" --message "You've hit your weekly limit"

  # --dry-run reports destination and kept work without modifying anything.
  run cr move "$id" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"would move $id from hc:claude to hc:codex"* ]]
  [[ "$output" == *"1 commit(s), 2 uncommitted change(s)"* ]]
  [ "$(meta_of "$id" backend)" = hc:claude ]

  # Explicit move onto exhausted claude is refused without --force.
  run cr move "$id" --agent claude --no-dispatch
  [ "$status" -ne 0 ]
  [[ "$output" == *"out of usage"* ]]

  # A task that needs Claude (--needs mcp) must NOT automatically move to codex or agy.
  mcp_id="$(new_task --backend hc:claude --needs mcp)"
  run cr move "$mcp_id" --dry-run
  [ "$status" -ne 0 ]
  [[ "$output" == *"needs Claude"* ]]
  # Explicit --agent overrides with a warning.
  run cr move "$mcp_id" --agent codex --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"Claude-only needs"* ]]
  [[ "$output" == *"would move $mcp_id from hc:claude to hc:codex"* ]]

  # Move automatically onto codex WITH full stop + re-dispatch (no --no-dispatch).
  # Fake codex has no prompt hook; fake hc marks turn/working on run.
  FAKE_HC_NO_HOOK=1 run cr move "$id"
  [ "$status" -eq 0 ]
  [[ "$output" == *"moved $id: hc:claude -> hc:codex"* ]]
  [[ "$output" == *"cleared model=claude-opus-5-5"* ]]

  # Old terminal was stopped/removed; new worker dispatched on hc:codex with model cleared!
  [ ! -f "$FAKE_HC_DIR/terms/$old_term.json" ]
  new_term="$(meta_of "$id" hc_terminal)"
  [ -n "$new_term" ]
  [ "$new_term" != "$old_term" ]
  [ "$(meta_of "$id" backend)" = hc:codex ]
  [ -z "$(meta_of "$id" model)" ]
  [ "$(meta_of "$id" moved_from)" = hc:claude ]
  [ -n "$(meta_of "$id" dispatched)" ]
  # Worktree/branch/commits/uncommitted/untracked/brief all preserved intact.
  [ "$(meta_of "$id" worktree)" = "$wt" ]
  [ "$(meta_of "$id" branch)" = "$branch" ]
  [ "$(git -C "$wt" branch --show-current)" = "$branch" ]
  [ "$(git -C "$wt" rev-parse HEAD)" = "$commit_sha" ]
  grep -qxF 'uncommitted edit' "$wt/work.txt"
  grep -qxF 'untracked scratch' "$wt/notes.tmp"
  [ "$(cat "$CHARTROOM_HOME/tasks/$id/brief.md")" = "$brief_before" ]
  grep -q 'Moved from `hc:claude` to `hc:codex`' "$CHARTROOM_HOME/tasks/$id/inbox.md"
  events "$id" | grep -q 'moved from hc:claude to hc:codex'

  # P1-2: `chartroom move` clearing model/effort must NOT leak IFS=", " into cmd_dispatch
  # (otherwise `for i in $(seq 1 5)` inside runner wait loops collapses to 1 iteration).
  ifs_id="$(new_task --backend hc:claude --model claude-opus-5-5)"
  run bash -c '
    export CHARTROOM_HOME="'"$CHARTROOM_HOME"'"
    export CHARTROOM_MACHINE_NAME=desk
    export FAKE_HC_DIR="'"$FAKE_HC_DIR"'"
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/store.sh"'"
    source "'"$REPO_ROOT/lib/agents.sh"'"
    source "'"$REPO_ROOT/lib/spread.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    load_config
    migrating_guard() { :; }
    cmd_resolve() { printf "%s" "$1"; }
    is_joined() { return 1; }
    valid_backend() { return 0; }
    probe_backend() { return 0; }
    cmd_dispatch() {
      local n=0 i
      for i in $(seq 1 5); do n=$((n + 1)); done
      echo "DISPATCH_SEQ_ITERS=$n"
      [ "$n" -eq 5 ]
    }
    cmd_move "'"$ifs_id"'" --agent codex
  '
  [ "$status" -eq 0 ]
  [[ "$output" == *"DISPATCH_SEQ_ITERS=5"* ]]

  # Moving a Codex ship task onto Claude preserves the required non-Claude Opus cold review gate.
  cr usage clear claude >/dev/null
  run cr move "$id" --agent claude --no-dispatch
  [ "$status" -eq 0 ]
  [ "$(meta_of "$id" backend)" = hc:claude ]
  [ "$(meta_of "$id" review_required)" = 1 ]
  set_meta "$id" '.dispatched="2026-11-26T00:00:00Z"'
  cr event "$id" done 'finished after move to claude'
  [ "$(meta_of "$id" review_pending)" = 1 ]
  run cr accept "$id"
  [ "$status" -ne 0 ]
}

@test "the board and the app's snapshot expose subscription usage with per-machine dispatched live worker counts" {
  local ep5; ep5="$(jq -rn '(now | floor) + 5400')"
  jq --argjson e5 "$ep5" '.rate_limits.five_hour.used_percentage = 82.0 | .rate_limits.five_hour.resets_at = $e5 | .rate_limits.seven_day.used_percentage = 44.0 | .rate_limits.seven_day.resets_at = ($e5 + 86400)' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk --plan max_20x
  jq --argjson e5 "$ep5" '.rate_limits.five_hour.used_percentage = 12.0 | .rate_limits.five_hour.resets_at = $e5 | .rate_limits.seven_day.used_percentage = 15.0 | .rate_limits.seven_day.resets_at = ($e5 + 86400)' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine mini --plan max_20x

  # Undispatched draft must NOT count as a live worker; dispatched local tasks count ONLY on desk (not mini).
  new_task --backend hc:claude >/dev/null
  t_live1="$(new_task --backend hc:claude)"
  t_live2="$(new_task --backend hc:claude)"
  set_meta "$t_live1" '.dispatched="2026-11-26T00:00:00Z"'
  set_meta "$t_live2" '.dispatched="2026-11-26T00:00:00Z"'

  run cr dashboard --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.usage[] | select(.agent=="claude" and .machine=="desk") | .state' <<<"$output")" = near ]
  [ "$(jq -r '.usage[] | select(.agent=="claude" and .machine=="desk") | .live_workers' <<<"$output")" = 2 ]
  [ "$(jq -r '.usage[] | select(.agent=="claude" and .machine=="mini") | .live_workers' <<<"$output")" = 0 ]
  [ "$(jq -r '.usage[] | select(.agent=="claude" and .machine=="desk") | .plan' <<<"$output")" = max_20x ]

  # The app reads the same rows from each home's snapshot, and shows them on its usage page
  # (app/src/usage.js; the merge across homes and what each row says: test/js/app-model.test.js).
  local board="$output"
  run cr app snapshot --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.usage[] | [.agent, .machine, .state, .live_workers, .plan]]' <<<"$output")" = "$(jq -c '[.usage[] | [.agent, .machine, .state, .live_workers, .plan]]' <<<"$board")" ]
  grep -q 'if (p\[0\] === "usage") return { name: "usage" }' "$REPO_ROOT/app/src/main.js"
}

@test "real redacted Claude and Codex response shapes ignore scoped buckets, extra_usage, and mismatched credentials" {
  local fut7 ep7
  fut7="$(iso_offset 320000)"
  ep7="$(jq -rn '(now | floor) + 320000')"

  # 1. Real redacted Claude /api/oauth/usage shape: seven_day=58%, five_hour=null,
  #    seven_day_opus=99%, weekly_scoped=99%, extra_usage.spend_limit_reached=true, spend=100%.
  #    Must read account-wide 7d 58% used / 42% left (state=ok, out=false) while keeping 7d opus
  #    as an informational scoped window (`scoped: true`, excluded from out/near).
  jq --arg r7 "$fut7" \
    '.seven_day.resets_at = $r7 | .seven_day_opus.resets_at = $r7 | .limits |= map(.resets_at = $r7)' \
    "$REPO_ROOT/test/fixtures/usage/claude-oauth-api-real.json" >"$BATS_TEST_TMPDIR/claude-real.json"
  CHARTROOM_CLAUDE_USAGE_FILE="$BATS_TEST_TMPDIR/claude-real.json" CHARTROOM_CLAUDE_PLAN=max_20x \
    run cr usage --agent claude --json --refresh
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].state' <<<"$output")" = ok ]
  [ "$(jq -r '.[0].out' <<<"$output")" = false ]
  [ "$(jq '[.[0].windows[] | select(.scoped != true)] | length' <<<"$output")" -eq 1 ]
  [ "$(jq -r '.[0].windows[] | select(.label=="7d") | [.used_pct,.left_pct,.scoped] | @csv' <<<"$output")" = '58,42,false' ]
  [ "$(jq -r '.[0].windows[] | select(.label=="7d opus") | [.used_pct,.left_pct,.scoped] | @csv' <<<"$output")" = '99,1,true' ]

  # Also when top-level seven_day is null, limits[] fallback uses only active scope==null buckets
  # for exhaustion (out=false, state=ok) while keeping scoped buckets informational (`scoped: true`).
  jq '.seven_day = null' "$BATS_TEST_TMPDIR/claude-real.json" >"$BATS_TEST_TMPDIR/claude-limits-only.json"
  CHARTROOM_CLAUDE_USAGE_FILE="$BATS_TEST_TMPDIR/claude-limits-only.json" CHARTROOM_CLAUDE_PLAN=max_20x \
    run cr usage --agent claude --json --refresh
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].state' <<<"$output")" = ok ]
  [ "$(jq -r '.[0].out' <<<"$output")" = false ]
  [ "$(jq '[.[0].windows[] | select(.scoped != true)] | length' <<<"$output")" -eq 1 ]
  [ "$(jq -r '.[0].windows[] | select(.label=="7d") | [.used_pct,.left_pct,.scoped] | @csv' <<<"$output")" = '58,42,false' ]

  # 2. Claude credential precedence & account orgId cross-check:
  #    Keychain must win over a stale ~/.claude/.credentials.json from another account, and a
  #    mismatched organizationUuid must be rejected instead of querying the wrong account.
  cat >"$CLAUDE_CONFIG_DIR/.credentials.json" <<'JSON'
{"claudeAiOauth":{"accessToken":"tok-stale-wrong-acct","organizationUuid":"org-other"}}
JSON
  cat >"$BATS_TEST_TMPDIR/fake-security" <<'EOF'
#!/usr/bin/env bash
if [[ "${FAKE_KC_MODE:-ok}" == ok ]]; then
  echo '{"claudeAiOauth":{"accessToken":"tok-active-keychain","organizationUuid":"org-live"}}'
  exit 0
fi
exit 44
EOF
  chmod +x "$BATS_TEST_TMPDIR/fake-security"

  # Keychain active token wins over stale .credentials.json when both exist.
  run bash -c '
    export CLAUDE_CONFIG_DIR="'"$CLAUDE_CONFIG_DIR"'"
    export CHARTROOM_KEYCHAIN="'"$BATS_TEST_TMPDIR/fake-security"'"
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_claude_oauth_token "org-live"
  '
  [ "$status" -eq 0 ]
  [ "$output" = "tok-active-keychain" ]

  # When Keychain fails and .credentials.json belongs to a different org (or is unattributed), reject it.
  run bash -c '
    export CLAUDE_CONFIG_DIR="'"$CLAUDE_CONFIG_DIR"'"
    export CHARTROOM_KEYCHAIN="'"$BATS_TEST_TMPDIR/fake-security"'"
    export FAKE_KC_MODE=miss
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_claude_oauth_token "org-live"
  '
  [ "$status" -ne 0 ]
  [ -z "$output" ]

  # Even with CHARTROOM_KEYCHAIN=none (Linux), an explicit organizationUuid mismatch is rejected.
  run bash -c '
    export CLAUDE_CONFIG_DIR="'"$CLAUDE_CONFIG_DIR"'"
    export CHARTROOM_KEYCHAIN=none
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_claude_oauth_token "org-live"
  '
  [ "$status" -ne 0 ]
  [ -z "$output" ]

  # 3. Real redacted Codex app-server `account/rateLimits/read` shape:
  #    Primary "codex" bucket is 26% used / 74% left; model-scoped "codex_scoped_model" is 100% reached.
  #    Must read 26% used / 74% left, state=ok, out=false, source=codex-app-server, and strip accountId/credits.
  jq --argjson e7 "$ep7" \
    '.rateLimits.primary.resetsAt = $e7 | .rateLimitsByLimitId.codex.primary.resetsAt = $e7 | .rateLimitsByLimitId.codex_scoped_model.primary.resetsAt = $e7' \
    "$REPO_ROOT/test/fixtures/usage/codex-appserver-ratelimits.json" >"$BATS_TEST_TMPDIR/codex-as.json"
  cat >"$BIN/codex" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "app-server" ]]; then
  while IFS= read -r line; do
    if [[ "\$line" == *"account/rateLimits/read"* ]]; then
      printf '{"jsonrpc":"2.0","id":2,"result":%s}\n' "\$(jq -c . "$BATS_TEST_TMPDIR/codex-as.json")"
      exit 0
    fi
  done
  exit 0
fi
exit 0
EOF
  chmod +x "$BIN/codex"

  run cr usage --agent codex --json --refresh
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].source' <<<"$output")" = codex-app-server ]
  [ "$(jq -r '.[0].state' <<<"$output")" = ok ]
  [ "$(jq -r '.[0].out' <<<"$output")" = false ]
  [ "$(jq -r '.[0].plan' <<<"$output")" = pro ]
  [ "$(jq -r '.[0].windows | length' <<<"$output")" -eq 1 ]
  [ "$(jq -r '.[0].windows[0] | [.label,.used_pct,.left_pct] | @csv' <<<"$output")" = '"7d",26,74' ]
  # Verify accountId and credit balance are never stored on disk.
  ! grep -qiE 'accountId|00000000-0000-0000-0000-000000000000|balance' "$CHARTROOM_HOME/usage/desk--codex.json"
}

@test "nodes refresh and report live usage and guest limit stops, and watch auto-tracks fresh homes" {
  local fut5 ep5 now_iso
  fut5="$(iso_offset 7200)"
  ep5="$(jq -rn '(now | floor) + 7200')"
  now_iso="$(iso_offset 0)"

  # 1. Node usage-refresh writes to $XDG_STATE_HOME/chartroom/usage (no CHARTROOM_HOME needed)
  #    using the enrolled device NAME ("studio-node") even when it differs from hostname ("mini"),
  #    and `node probe` emits it read-only.
  mkdir -p "$HOME/.config/chartroom"
  echo "CHARTROOM_DEVICE_NAME=studio-node" >"$HOME/.config/chartroom/device"
  jq -c --arg ts "$now_iso" --argjson e5 "$ep5" \
    'select(.payload.rate_limits? != null) | .timestamp = $ts | .payload.rate_limits.primary.used_percent = 97.0 | .payload.rate_limits.primary.resets_at = $e5 | .payload.rate_limits.secondary = null' \
    "$REPO_ROOT/test/fixtures/usage/codex-session.jsonl" | head -n 1 >"$CODEX_HOME/sessions/2026/11/26/rollout-node.jsonl"

  CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" run cr node usage-refresh
  [ "$status" -eq 0 ]
  [ -f "$XDG_STATE_HOME/chartroom/usage/studio-node--codex.json" ]
  CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" run cr node probe
  [ "$status" -eq 0 ]
  [[ "$output" == *$'usage\tcodex\tok\tpro\tchatgpt'* ]]
  CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" run cr node probe --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.usage.codex.out' <<<"$output")" = true ]

  # 2. Guest-side `node usage-look` detects an idle guest worker's limit stop, logs out-of-usage
  #    with the device NAME, and mirrors hit_limit into $XDG_STATE_HOME/chartroom/usage with
  #    local=true so the node's next probe reports claude as out.
  use_fake hc
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc"
  mkdir -p "$FAKE_HC_DIR"
  core_up
  local gid; gid="$(new_task --backend hc:claude)"
  set_meta "$gid" '.dispatched="2026-11-26T00:00:00Z" | .hc_terminal="t-guest" | .hc_launched="1"'
  mkdir -p "$FAKE_HC_DIR/terms"
  jq -cn --arg id "$gid" --arg l "$CHARTROOM_HOME/tasks/$gid/launch.sh" \
    '{address:"t-guest",name:$id,state:"live",argv:["bash",$l],status:{app:"claude-code",state:"idle"}}' \
    >"$FAKE_HC_DIR/terms/t-guest.json"
  printf "You've hit your weekly limit · resets %s\n❯ \n" "$fut5" >"$FAKE_HC_DIR/screen.t-guest"

  CHARTROOM_GUEST=1 CHARTROOM_MACHINE_NAME=mini run cr node usage-look
  [ "$status" -eq 0 ]
  events "$gid" | grep -q "agent: out-of-usage: claude on studio-node resets $fut5"
  [ -f "$XDG_STATE_HOME/chartroom/usage/studio-node--claude.json" ]
  [ "$(jq -r '.local' "$XDG_STATE_HOME/chartroom/usage/studio-node--claude.json")" = true ]
  CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" run cr node probe --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.usage.claude.out' <<<"$output")" = true ]
  [ "$(jq -r '.usage.claude.out_resets_at' <<<"$output")" = "$fut5" ]

  # 3. Automatic watch refresh on a fresh home (with no usage/ directory yet) creates and populates usage/.
  local fresh_home="$BATS_TEST_TMPDIR/fresh-home"
  mkdir -p "$fresh_home/tasks"
  [ ! -d "$fresh_home/usage" ]
  CHARTROOM_HOME="$fresh_home" CHARTROOM_USAGE_REFRESH_MINUTES=5 run cr watch --once --timeout 1
  for _ in $(seq 1 40); do
    [[ -f "$fresh_home/usage/desk--codex.json" ]] && break
    sleep 0.1
  done
  [ -f "$fresh_home/usage/desk--codex.json" ]
}

@test "re-dispatch of auto tasks skips out agents, node wakes list fleet agents, clock resets and move pre-checks hold, pid uses BASHPID, and account labels stay non-identifying" {
  use_fake hc agy
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc"
  mkdir -p "$FAKE_HC_DIR"
  core_up
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN/codex"
  printf '#!/usr/bin/env bash\necho '\''{"loggedIn":true}'\''\n' >"$BIN/claude"
  chmod +x "$BIN/codex" "$BIN/claude"

  local fut ep_fut now_iso
  ep_fut="$(jq -rn '(now | floor) + 3600')"
  fut="$(jq -rn --argjson e "$ep_fut" '$e | todate')"
  now_iso="$(iso_offset 0)"

  # P2-1: Re-dispatching an already-dispatched automatic task whose stored agent is now out
  # must NOT silently re-dispatch onto the exhausted agent; it switches to another available agent,
  # and refuses when no other signed-in full-session agent is available.
  local rid
  rid="$(new_task)"
  set_meta "$rid" '.backend="hc:codex" | .backend_source="auto" | .dispatched="2026-11-26T00:00:00Z"'
  cr usage record codex --hit-limit --resets-at "$fut" --message "You've hit your usage limit"
  run cr dispatch "$rid" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"switching to hc:agy"* ]]
  [[ "$output" == *"would run here, as hc:agy"* ]]
  [[ "$output" == *"$fut"* ]]
  # When all other local agents are also out, re-dispatch refuses rather than sending work to codex.
  cr usage record agy --hit-limit --resets-at "$fut" --message "Usage limit reached"
  cr usage record claude --hit-limit --resets-at "$fut" --message "You've hit your weekly limit"
  run cr dispatch "$rid" --dry-run
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot re-dispatch $rid on hc:codex"* ]]
  [[ "$output" == *"$fut"* ]]
  cr usage clear codex >/dev/null
  cr usage clear agy >/dev/null
  cr usage clear claude >/dev/null
  cr close "$rid" >/dev/null

  # P3-1: A node's out-of-usage event scanned by the brain's watch rewrites `available:` to
  # reflect the brain's fleet-wide view (including the brain's local agents), not just the node's.
  local nid
  nid="$(new_task --backend node:claude)"
  set_meta "$nid" '.dispatched="2026-11-26T00:00:00Z" | .node="dev-mini" | .node_name="mini" | .node_backend="hc:claude"'
  printf '%s agent: out-of-usage: claude on mini resets %s; available: none (move with: chartroom move %s)\n' \
    "$now_iso" "$fut" "$nid" >>"$CHARTROOM_HOME/tasks/$nid/events.log"
  run cr watch --once --timeout 2
  [ "$status" -eq 0 ]
  [[ "$output" == *"out-of-usage: claude on mini resets $fut; available: "*"codex"* ]]
  [[ "$output" == *"(move with: chartroom move $nid)"* ]]
  # Brain also recorded claude as out on mini (not on desk).
  run cr usage --agent claude --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[] | select(.machine=="mini") | .out' <<<"$output")" = true ]
  set_meta "$nid" '.closed="2026-11-26T00:00:00Z"'

  # P3-2: A clock-only reset seen after that hour stays in the past (already reset) instead of
  # rolling +1 day into a ~23h lockout, while an overnight wrap (>6h behind, e.g. 11pm -> 3am)
  # still rolls to tomorrow; Codex's ordinal date + year shape also parses cleanly.
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    # 1795734000 = 2026-11-26T23:00:00Z = 4:00 PM America/Denver -> 3pm already passed 1h ago
    p_past="$(usage_parse_reset_iso "3pm (America/Denver)" 1795734000)"
    # 1795759200 = 2026-11-27T06:00:00Z = 11:00 PM America/Denver -> 3am is 4h ahead tomorrow
    p_wrap="$(usage_parse_reset_iso "3am (America/Denver)" 1795759200)"
    # Codex ordinal date + year
    p_ord="$(usage_parse_reset_iso "Nov 30th, 2026 3:05 PM (UTC)" 1795700000)"
    printf "%s|%s|%s\n" "$p_past" "$p_wrap" "$p_ord"
  '
  [ "$status" -eq 0 ]
  [ "$output" = "2026-11-26T22:00:00Z|2026-11-27T10:00:00Z|2026-11-30T15:05:00Z" ]

  # P3-3: `chartroom move --node mini --agent codex` checks mini's usage BEFORE touching anything.
  export CHARTROOM_FLEET_DIR="$BATS_TEST_TMPDIR/fleet"
  mkdir -p "$CHARTROOM_FLEET_DIR/devices"
  jq -cn '{id:"n-111111111111",name:"mini",aliases:[],host:"mini.local",enrolled:1795700000}' \
    >"$CHARTROOM_FLEET_DIR/devices/n-111111111111.json"
  jq -cn --argjson ls "$(date +%s)" \
    '{last_seen:$ls,caps:["dispatch","place"],probe:"runner\thc\tup\ntool\tcodex\tok\nlogin\tcodex\tok\n"}' \
    >"$CHARTROOM_FLEET_DIR/devices/n-111111111111.seen.json"
  cr homes add test "$CHARTROOM_HOME" >/dev/null
  # codex is ok on desk, but out on mini.
  cr usage record codex --machine mini --hit-limit --resets-at "$fut" --message "You've hit your usage limit"
  local uid
  uid="$(new_task --backend hc:claude --kind scout)"
  run cr move "$uid" --node mini --agent codex --no-dispatch
  [ "$status" -ne 0 ]
  [[ "$output" == *"codex on mini is out of usage"* ]]
  [ "$(meta_of "$uid" backend)" = hc:claude ]
  [ -z "$(meta_of "$uid" node)" ]
  cr close "$uid" >/dev/null

  # P1-1: `chartroom move --node mini` on a started local task with commits/edits MUST refuse
  # even when codex IS available on mini (remote dispatch starts from base_sha and would strand
  # local commits/edits), leaving the old worker untouched.
  cr usage clear codex --machine mini >/dev/null
  local mid old_term mwt msha
  mid="$(new_task --backend hc:claude)"
  run cr dispatch "$mid"
  [ "$status" -eq 0 ]
  old_term="$(meta_of "$mid" hc_terminal)"
  mwt="$(meta_of "$mid" worktree)"
  [ -n "$old_term" ]
  [ -f "$FAKE_HC_DIR/terms/$old_term.json" ]
  echo 'local work' >"$mwt/local.txt"
  git -C "$mwt" add local.txt
  git -C "$mwt" commit -qm 'feat: local commit that must not be stranded'
  msha="$(git -C "$mwt" rev-parse HEAD)"
  echo 'uncommitted wip' >>"$mwt/local.txt"

  run cr move "$mid" --node mini --agent codex --no-dispatch
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot move"* ]]
  # Old worker was NOT stopped, metadata NOT cleared, and commits/edits intact!
  [ -f "$FAKE_HC_DIR/terms/$old_term.json" ]
  [ "$(meta_of "$mid" hc_terminal)" = "$old_term" ]
  [ -n "$(meta_of "$mid" dispatched)" ]
  [ "$(meta_of "$mid" backend)" = hc:claude ]
  [ -z "$(meta_of "$mid" node)" ]
  [ "$(git -C "$mwt" rev-parse HEAD)" = "$msha" ]
  grep -qxF 'uncommitted wip' "$mwt/local.txt"

  # P3-4: Background `usage_device_refresh 0` records subshell $BASHPID (not parent $$) in .refresh.pid.
  run bash -c '
    export XDG_STATE_HOME="'"$XDG_STATE_HOME"'"
    export CHARTROOM_MACHINE_NAME=mini
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    CR_USAGE_REFRESH_MIN=5
    usage_refresh_local() { sleep 0.4; }
    parent_pid=$$
    usage_device_refresh 0
    pf="$XDG_STATE_HOME/chartroom/usage/.refresh.pid"
    for _ in $(seq 1 30); do [[ -s "$pf" ]] && break; sleep 0.02; done
    got="$(cat "$pf" 2>/dev/null || true)"
    wait 2>/dev/null || true
    echo "parent=$parent_pid got=$got"
    [[ "$got" =~ ^[0-9]+$ && "$got" != "$parent_pid" ]]
  '
  [ "$status" -eq 0 ]

  # P3-5: Non-identifying account labels distinguish separate subscriptions without storing raw IDs,
  # split identical-percentage readings across machines, and honor CHARTROOM_USAGE_ACCOUNT_<AGENT>.
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    a1="$(usage_account_label claude claude.ai "org-11111111-aaaa")"
    a2="$(usage_account_label claude claude.ai "org-22222222-bbbb")"
    a3="$(CHARTROOM_USAGE_ACCOUNT_CLAUDE=personal usage_account_label claude claude.ai "org-11111111-aaaa")"
    printf "%s|%s|%s\n" "$a1" "$a2" "$a3"
    [[ "$a1" =~ ^claude\.ai\ #[0-9a-f]{6}$ ]]
    [[ "$a2" =~ ^claude\.ai\ #[0-9a-f]{6}$ ]]
    [[ "$a1" != "$a2" ]]
    [[ "$a1" != *"org-11111111"* && "$a2" != *"org-22222222"* ]]
    [[ "$a3" == "personal" ]]
  '
  [ "$status" -eq 0 ]

  # Two machines with identical Codex percentages/plan but different accountIds split into 2 rows
  # with distinct non-identifying `chatgpt #<6-hex>` labels and zero raw UUIDs on disk.
  jq --argjson e "$ep_fut" \
    '.accountId = "acct-aaaa-1111" | .rateLimits.primary.resetsAt = $e | .rateLimitsByLimitId.codex.primary.resetsAt = $e' \
    "$REPO_ROOT/test/fixtures/usage/codex-appserver-ratelimits.json" | cr usage record codex --machine desk
  jq --argjson e "$ep_fut" \
    '.accountId = "acct-bbbb-2222" | .rateLimits.primary.resetsAt = $e | .rateLimitsByLimitId.codex.primary.resetsAt = $e' \
    "$REPO_ROOT/test/fixtures/usage/codex-appserver-ratelimits.json" | cr usage record codex --machine mini
  ! grep -qiE 'acct-aaaa-1111|acct-bbbb-2222|accountId' "$CHARTROOM_HOME/usage/desk--codex.json" "$CHARTROOM_HOME/usage/mini--codex.json"
  run cr usage --agent codex --json
  [ "$status" -eq 0 ]
  [ "$(jq 'length' <<<"$output")" -eq 2 ]
  [ "$(jq -r '.[0].account' <<<"$output")" != "$(jq -r '.[1].account' <<<"$output")" ]
  [[ "$(jq -r '.[0].account' <<<"$output")" =~ ^chatgpt\ #[0-9a-f]{6}$ ]]
}

@test "quoted limit banners in idle prose never trigger lockouts, wrapped Codex banners keep reset times, scoped Claude buckets display without marking out, and headless/tmux fallback appears in available list" {
  # P2-1a: Claude with a readable session transcript showing a normal reply must trust the
  # transcript and NEVER fall back to screen matching even if the screen quotes a limit banner.
  mkdir -p "$CLAUDE_CONFIG_DIR/projects/demo-proj"
  echo '{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"I documented the banner."}]}}' \
    >"$CLAUDE_CONFIG_DIR/projects/demo-proj/sess-normal-9999.jsonl"
  local tid
  tid="$(new_task --backend hc:claude)"
  set_meta "$tid" '.dispatched="2026-11-26T00:00:00Z" | .session_id="sess-normal-9999"'
  run bash -c '
    export CHARTROOM_HOME="'"$CHARTROOM_HOME"'"
    export CLAUDE_CONFIG_DIR="'"$CLAUDE_CONFIG_DIR"'"
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/store.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    load_config
    usage_limit_look "'"$tid"'" hc claude "You'\''ve hit your limit · resets 3pm" idle desk
  '
  [ "$status" -eq 0 ]
  ! events "$tid" | grep -q 'out-of-usage'
  [ ! -f "$CHARTROOM_HOME/usage/desk--claude.json" ]

  # P2-1b: Idle prose-continuation screens (both indented and col-0 wrapped) quoting limit banners
  # must NOT match for claude, codex, or agy.
  local scr_cl scr_cl0 scr_cx scr_ag scr_ag0 scr_wrap
  scr_cl=$'● I updated the docs. The message users see is:\n  You'\''ve hit your limit · resets 3pm\n❯ \n? for help'
  scr_cl0=$'● I updated the docs. The message users see is:\nYou'\''ve hit your limit · resets 3pm\n❯ '
  scr_cx=$'• Added the limit banner test. Codex prints this when it stops:\n  You'\''ve hit your usage limit. Upgrade to Pro or try again at 3:05 PM.\n› Ask Codex to do anything'
  scr_ag=$'✦ Done. The quota error reads:\n  Usage limit reached. Try again later.'
  scr_ag0=$'✦ Done. The quota error reads:\nUsage limit reached. Try again later.'
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    ! usage_screen_limit claude "$1" screen
    ! usage_screen_limit claude "$2" screen
    ! usage_screen_limit codex "$3" screen
    ! usage_screen_limit agy "$4" screen
    ! usage_screen_limit agy "$5" screen
  ' _ "$scr_cl" "$scr_cl0" "$scr_cx" "$scr_ag" "$scr_ag0"
  [ "$status" -eq 0 ]

  # P3-1: A real Codex ■ limit banner wrapped across two lines preserves its reset time.
  scr_wrap=$'■ You'\''ve hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro), visit\nhttps://chatgpt.com/codex/settings/usage to purchase more credits or try again at 3:05 PM.'
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_screen_limit codex "$1" screen
  ' _ "$scr_wrap"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\t'"3:05 PM" ]]

  # P3-2: Real redacted Claude response includes scoped 7d opus (99%) as an informational window
  # (scoped=true) so dashboard/CLI show it while account-wide state stays ok (out=false).
  local fut7; fut7="$(iso_offset 320000)"
  jq --arg r7 "$fut7" \
    '.seven_day.resets_at = $r7 | .seven_day_opus.resets_at = $r7 | .limits |= map(.resets_at = $r7)' \
    "$REPO_ROOT/test/fixtures/usage/claude-oauth-api-real.json" >"$BATS_TEST_TMPDIR/claude-real-scoped.json"
  CHARTROOM_CLAUDE_USAGE_FILE="$BATS_TEST_TMPDIR/claude-real-scoped.json" CHARTROOM_CLAUDE_PLAN=max_20x \
    run cr usage --agent claude --json --refresh
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].state' <<<"$output")" = ok ]
  [ "$(jq -r '.[0].out' <<<"$output")" = false ]
  [ "$(jq -r '.[0].windows[] | select(.label=="7d") | [.used_pct,.left_pct,.scoped] | @csv' <<<"$output")" = '58,42,false' ]
  [ "$(jq -r '.[0].windows[] | select(.label=="7d opus") | [.used_pct,.left_pct,.scoped] | @csv' <<<"$output")" = '99,1,true' ]

  # P3-4: On a machine without hc/herdr (headless/tmux only), usage_available_agents still lists
  # usable fallback agents instead of saying none.
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN/codex"
  printf '#!/usr/bin/env bash\necho '\''{"loggedIn":true}'\''\n' >"$BIN/claude"
  chmod +x "$BIN/codex" "$BIN/claude"
  run bash -c '
    export PATH="'"$BIN"':$PATH"
    export CHARTROOM_HOME="'"$CHARTROOM_HOME"'"
    export CHARTROOM_MACHINE_NAME=desk
    export CHARTROOM_BACKEND_ORDER="headless:codex headless:claude"
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/agents.sh"'"
    source "'"$REPO_ROOT/lib/spread.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    load_config
    spread_local_backends() { :; }
    probe_backend() { [[ "$1" == headless:codex || "$1" == headless:claude ]]; }
    usage_available_agents claude desk
  '
  [ "$status" -eq 0 ]
  [[ "$output" == *"codex"* ]]
}

# Judge one stored reading as the machine holding it does (lib/usage.sh eval_rec, default thresholds).
local_verdict() { # <record file>
  bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    jq -c --argjson now "$(date +%s)" "$USAGE_EVAL_JQ"'"'"'eval_rec($now; 95; 80; 1800; 3600)
      | {state, out, limit_reached: (.limit_reached == true), hit_active}'"'"' "$1"' _ "$1"
}

# Give the brain a heartbeat from enrolled node "mini" carrying <probe output>, heard at [epoch].
heartbeat_from_mini() { # <probe output file> [last_seen epoch]
  export CHARTROOM_FLEET_DIR="$BATS_TEST_TMPDIR/fleet"
  mkdir -p "$CHARTROOM_FLEET_DIR/devices"
  jq -cn '{id:"n-222222222222",name:"mini",aliases:[],host:"mini.local",enrolled:1795700000}' \
    >"$CHARTROOM_FLEET_DIR/devices/n-222222222222.json"
  jq -cn --rawfile p "$1" --argjson ls "${2:-$(date +%s)}" '{last_seen:$ls,caps:["dispatch","place"],probe:$p}' \
    >"$CHARTROOM_FLEET_DIR/devices/n-222222222222.seen.json"
  # the endpoint hearing it, as the app server leaves it (lib/fleet.sh asks ps that it is one)
  if [[ ! -f "$BATS_TEST_TMPDIR/ep.pid" ]]; then
    bash -c 'exec -a "python3 lib/app/server.py" sleep 300' 3>&- &
    echo $! >"$BATS_TEST_TMPDIR/ep.pid"
    echo "$! $(( $(date +%s) - 3600 ))" >"$CHARTROOM_FLEET_DIR/endpoint"
  fi
}

@test "a reading taken on a node reaches the brain with every flag intact for claude, codex and agy" {
  local ep7 node_usage="$XDG_STATE_HOME/chartroom/usage" a nv bv sv
  ep7="$(jq -rn '(now | floor) + 320000')"
  export CHARTROOM_NODES=none CHARTROOM_NODE_CONFIG="$BATS_TEST_TMPDIR/nodecfg/node"

  # The node "mini" reads its own agents from the real redacted samples:
  #  - claude: account-wide 7d 58%, Opus-only weekly bucket 99% (scoped: never locks the account)
  #  - codex:  app-server 26% used, but ordinaryUsageAllowed=false and rateLimitReachedType set
  #  - agy:    100% left on every bucket
  jq --argjson e "$ep7" '(.seven_day.resets_at, .seven_day_opus.resets_at) = ($e | todate) | .limits |= map(.resets_at = ($e | todate))' \
    "$REPO_ROOT/test/fixtures/usage/claude-oauth-api-real.json" >"$BATS_TEST_TMPDIR/claude-real.json"
  jq --argjson e "$ep7" '.ordinaryUsageAllowed = false
      | (.rateLimits, .rateLimitsByLimitId.codex) |= (.rateLimitReachedType = "rate_limit_reached" | .primary.resetsAt = $e)' \
    "$REPO_ROOT/test/fixtures/usage/codex-appserver-ratelimits.json" >"$BATS_TEST_TMPDIR/codex-as.json"
  cat >"$BIN/codex" <<EOF
#!/usr/bin/env bash
if [[ "\${1:-}" == "app-server" ]]; then
  while IFS= read -r line; do
    if [[ "\$line" == *"account/rateLimits/read"* ]]; then
      printf '{"jsonrpc":"2.0","id":2,"result":%s}\n' "\$(jq -c . "$BATS_TEST_TMPDIR/codex-as.json")"
      exit 0
    fi
  done
fi
exit 0
EOF
  cat >"$BIN/agy" <<EOF
#!/usr/bin/env bash
[[ "\$*" == *"-p=/usage"* ]] && cat "$REPO_ROOT/test/fixtures/usage/agy-usage.json"
exit 0
EOF
  chmod +x "$BIN/codex" "$BIN/agy"
  CHARTROOM_CLAUDE_USAGE_FILE="$BATS_TEST_TMPDIR/claude-real.json" CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" \
    run cr node usage-refresh
  [ "$status" -eq 0 ]
  # agy: a worker stopped at its limit two minutes ago with no reset time it could read (the
  # record a guest's `node usage-look` leaves: hit_limit with resets_at null, within the cooldown),
  # after the node's last reading of agy (one taken after it with room would clear it)
  jq --arg at "$(iso_offset -120)" --arg s "$(iso_offset -600)" \
    '.sampled_at = $s | .hit_limit = {at: $at, resets_at: null, resets_text: null, task: "t1", message: "limit"}' \
    "$node_usage/mini--agy.json" >"$BATS_TEST_TMPDIR/agy.json" && mv "$BATS_TEST_TMPDIR/agy.json" "$node_usage/mini--agy.json"

  # What the node itself makes of each reading.
  [ "$(local_verdict "$node_usage/mini--claude.json")" = '{"state":"ok","out":false,"limit_reached":false,"hit_active":false}' ]
  [ "$(local_verdict "$node_usage/mini--codex.json")" = '{"state":"out","out":true,"limit_reached":true,"hit_active":false}' ]
  [ "$(local_verdict "$node_usage/mini--agy.json")" = '{"state":"out","out":true,"limit_reached":false,"hit_active":true}' ]

  # Its heartbeat carries them as the brain will read them.
  CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" cr node probe >"$BATS_TEST_TMPDIR/probe.out"
  grep -q $'^usage\tclaude\tok\t.*7d opus:99:[0-9]*:s' "$BATS_TEST_TMPDIR/probe.out"
  grep -q $'^usage\tcodex\tok\t.*\t1\t-$' "$BATS_TEST_TMPDIR/probe.out"
  grep -qE $'^usage\tagy\tok\t.*\t-\t0\t[0-9]+$' "$BATS_TEST_TMPDIR/probe.out"
  heartbeat_from_mini "$BATS_TEST_TMPDIR/probe.out"

  # 1. Before any sync, `nodes` judges the heartbeat itself the same way.
  run cr nodes --json
  [ "$status" -eq 0 ]
  for a in claude codex agy; do
    nv="$(jq -c --arg a "$a" '.nodes[] | select(.machine == "mini") | .usage[$a]
      | {state, out, limit_reached, hit_active}' <<<"$output")"
    [ "$nv" = "$(local_verdict "$node_usage/mini--$a.json")" ]
  done
  [ "$(jq -r '.nodes[] | select(.machine == "mini") | .usage.claude.windows[] | select(.label == "7d opus") | .scoped' <<<"$output")" = true ]
  run cr nodes
  [[ "$output" == *"mini: codex reached usage limit"* ]]
  [[ "$output" == *"mini: agy hit usage limit"* ]]
  [[ "$output" != *"mini: claude"* ]]

  # 2. After the brain syncs the heartbeat, its own stored readings agree too.
  run cr usage --json
  [ "$status" -eq 0 ]
  for a in claude codex agy; do
    [ "$(local_verdict "$CHARTROOM_HOME/usage/mini--$a.json")" = "$(local_verdict "$node_usage/mini--$a.json")" ]
  done
  [ "$(jq -r '.windows[] | select(.label == "7d opus") | .scoped' "$CHARTROOM_HOME/usage/mini--claude.json")" = true ]
  [ "$(jq -r '.hit_limit.at' "$CHARTROOM_HOME/usage/mini--agy.json")" = "$(jq -r '.hit_limit.at' "$node_usage/mini--agy.json")" ]
  # and placing work on mini skips exactly the out agents
  run cr nodes --json
  [ "$(jq -r '.nodes[] | select(.machine == "mini") | [.usage.claude.out, .usage.codex.out, .usage.agy.out] | @csv' <<<"$output")" = 'false,true,true' ]

  # 3. A stop with no reset expires after the cooldown on the node and the brain alike.
  jq --arg at "$(iso_offset -7200)" '.hit_limit.at = $at' "$node_usage/mini--agy.json" >"$BATS_TEST_TMPDIR/agy.json" \
    && mv "$BATS_TEST_TMPDIR/agy.json" "$node_usage/mini--agy.json"
  CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" cr node probe >"$BATS_TEST_TMPDIR/probe.out"
  heartbeat_from_mini "$BATS_TEST_TMPDIR/probe.out"
  [ "$(local_verdict "$node_usage/mini--agy.json" | jq -r .out)" = false ]
  run cr nodes --json
  [ "$(jq -r '.nodes[] | select(.machine == "mini") | .usage.agy.out' <<<"$output")" = false ]
  cr usage --json >/dev/null
  [ "$(local_verdict "$CHARTROOM_HOME/usage/mini--agy.json" | jq -r .out)" = false ]

  # 4. A stop cleared on the node clears on the brain; one the brain heard after that heartbeat stays.
  jq 'del(.hit_limit)' "$node_usage/mini--agy.json" >"$BATS_TEST_TMPDIR/agy.json" && mv "$BATS_TEST_TMPDIR/agy.json" "$node_usage/mini--agy.json"
  CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" cr node probe >"$BATS_TEST_TMPDIR/probe.out"
  heartbeat_from_mini "$BATS_TEST_TMPDIR/probe.out"
  cr usage --json >/dev/null
  [ "$(jq -r '.hit_limit' "$CHARTROOM_HOME/usage/mini--agy.json")" = null ]
  heartbeat_from_mini "$BATS_TEST_TMPDIR/probe.out" "$(( $(date +%s) - 30 ))"
  cr usage record agy --machine mini --hit-limit --message "You've hit your usage limit"
  run cr nodes --json
  [ "$(jq -r '.nodes[] | select(.machine == "mini") | .usage.agy.out' <<<"$output")" = true ]
  cr usage --json >/dev/null
  [ "$(local_verdict "$CHARTROOM_HOME/usage/mini--agy.json" | jq -r .out)" = true ]

  # 5. A node still on the older nine-field line is read as before (no flags), never misread.
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_from_probe_line mini "$(printf "usage\tcodex\tok\tpro\tchatgpt\t2026-11-26T22:00:00Z\t7d:26:4100500000\t-\t-")"'
  [ "$status" -eq 0 ]
  [ "$(jq -c '{limit_reached, hit_limit, w: .windows[0] | [.label, .used_pct, (.scoped // false)]}' <<<"$output")" = '{"limit_reached":false,"hit_limit":null,"w":["7d",26,false]}' ]
}

@test "one out-of-usage wake per limit stop, raised again once the worker resumed and stopped anew" {
  use_fake hc
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc"
  mkdir -p "$FAKE_HC_DIR/terms"
  core_up
  local id fut1 fut2 n
  fut1="$(iso_offset 7200)"; fut2="$(iso_offset 9000)"
  id="$(new_task --backend hc:codex)"
  set_meta "$id" '.dispatched="2026-11-26T00:00:00Z" | .hc_terminal="t-w" | .hc_launched="1"'
  term() { # <state>
    jq -cn --arg id "$id" --arg l "$CHARTROOM_HOME/tasks/$id/launch.sh" --arg st "$1" \
      '{address:"t-w",name:$id,state:"live",argv:["bash",$l],status:{app:"codex",state:$st}}' >"$FAKE_HC_DIR/terms/t-w.json"
  }
  wakes() { events "$id" | grep -c 'agent: out-of-usage: codex' || true; }
  term idle
  printf "■ You've hit your usage limit. Try again at %s.\n› \n" "$fut1" >"$FAKE_HC_DIR/screen.t-w"
  # The same stop, seen on three looks: one wake.
  for n in 1 2 3; do cr watch --once --timeout 1 >/dev/null 2>&1 || true; done
  [ "$(wakes)" -eq 1 ]
  # Resumed without a steer (keys sent through hc), seen working, then stopped again: a second wake.
  term working
  printf "working...\n" >"$FAKE_HC_DIR/screen.t-w"
  cr watch --once --timeout 1 >/dev/null 2>&1 || true
  term idle
  printf "■ You've hit your usage limit. Try again at %s.\n› \n" "$fut1" >"$FAKE_HC_DIR/screen.t-w"
  cr watch --once --timeout 1 >/dev/null 2>&1 || true
  [ "$(wakes)" -eq 2 ]
  # A stop with another reset time, even unseen working between looks: a third.
  printf "■ You've hit your usage limit. Try again at %s.\n› \n" "$fut2" >"$FAKE_HC_DIR/screen.t-w"
  cr watch --once --timeout 1 >/dev/null 2>&1 || true
  [ "$(wakes)" -eq 3 ]
}

@test "the brain's background usage refresh never runs twice at once" {
  printf '#!/usr/bin/env bash\nsleep 30\n' >"$BATS_TEST_TMPDIR/slow-chartroom"
  chmod +x "$BATS_TEST_TMPDIR/slow-chartroom"
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    CR_HOME="'"$CHARTROOM_HOME"'" CR_BIN="'"$BATS_TEST_TMPDIR/slow-chartroom"'" CR_USAGE_REFRESH_MIN=5
    usage_watch_refresh; first="$(cat "$CR_HOME/usage/.watch-refresh.pid")"
    USAGE_WATCH_NEXT=0; usage_watch_refresh; second="$(cat "$CR_HOME/usage/.watch-refresh.pid")"
    kill "$first" 2>/dev/null; wait "$first" 2>/dev/null
    USAGE_WATCH_NEXT=0; usage_watch_refresh; third="$(cat "$CR_HOME/usage/.watch-refresh.pid")"
    kill "$third" 2>/dev/null
    [[ "$first" == "$second" && "$third" != "$first" ]] && echo guarded'
  [ "$status" -eq 0 ]
  [ "$output" = guarded ]
}

@test "a clock-only reset is read from when the stop can have happened, so a stop first seen hours late never locks a healthy agent out" {
  use_fake hc
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc" TZ=UTC
  mkdir -p "$FAKE_HC_DIR/terms"
  core_up
  local now clk today tomorrow late live
  now="$(date +%s)"
  # Codex prints a clock-only reset in local time ("try again at 3:05 AM"): one 8 hours ago, today.
  clk="$(jq -rn --argjson e "$((now - 28800))" '$e | strftime("%I:%M %p")')"
  today="$(jq -rn --argjson e "$((now - 28800))" '$e | strftime("%Y-%m-%dT%H:%M:00Z")')"
  tomorrow="$(jq -rn --argjson e "$((now - 28800 + 86400))" '$e | strftime("%Y-%m-%dT%H:%M:00Z")')"
  worker() { # <id> <address> <state>
    jq -cn --arg id "$1" --arg l "$CHARTROOM_HOME/tasks/$1/launch.sh" --arg a "$2" --arg st "$3" \
      '{address:$a,name:$id,state:"live",argv:["bash",$l],status:{app:"codex",state:$st}}' >"$FAKE_HC_DIR/terms/$2.json"
  }
  banner() { printf "■ You've hit your usage limit. Upgrade to Pro (https://chatgpt.com/explore/pro) or try again at %s.\n› \n" "$clk" >"$FAKE_HC_DIR/screen.$1"; }

  # 1. Dispatched 12 hours ago and not looked at since (the watch was closed, the machine asleep): the
  #    stop can have come before that reset, so it is not read as tomorrow's.
  late="$(new_task --backend hc:codex)"
  set_meta "$late" ".dispatched=\"$(jq -rn --argjson e "$((now - 43200))" '$e | todate')\" | .hc_terminal=\"t-late\" | .hc_launched=\"1\""
  worker "$late" t-late idle; banner t-late
  cr watch --once --timeout 1 >/dev/null 2>&1 || true
  events "$late" | grep -q 'agent: out-of-usage: codex'
  [ "$(jq -r '.hit_limit.resets_at' "$CHARTROOM_HOME/usage/desk--codex.json")" = "$today" ]
  [ "$(local_verdict "$CHARTROOM_HOME/usage/desk--codex.json" | jq -r .out)" = false ]
  cr close "$late" >/dev/null

  # 2. Seen working a minute ago and stopped since: that same time is tomorrow's, and codex is out.
  live="$(new_task --backend hc:codex)"
  set_meta "$live" ".dispatched=\"$(jq -rn --argjson e "$((now - 43200))" '$e | todate')\" | .hc_terminal=\"t-live\" | .hc_launched=\"1\""
  worker "$live" t-live working; printf 'working...\n' >"$FAKE_HC_DIR/screen.t-live"
  cr watch --once --timeout 1 >/dev/null 2>&1 || true
  worker "$live" t-live idle; banner t-live
  cr watch --once --timeout 1 >/dev/null 2>&1 || true
  events "$live" | grep -q 'agent: out-of-usage: codex'
  [ "$(jq -r '.hit_limit.resets_at' "$CHARTROOM_HOME/usage/desk--codex.json")" = "$tomorrow" ]
  [ "$(local_verdict "$CHARTROOM_HOME/usage/desk--codex.json" | jq -r .out)" = true ]

  # 3. A stop whose time is known (a Claude transcript entry) is read from that time exactly.
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    # 1795759200 = 23:00 Denver; read at 09:30 Denver the next day (1795797000)
    printf "%s|%s\n" "$(usage_parse_reset_iso "3am (America/Denver)" 1795797000 1795759200)" \
      "$(usage_parse_reset_iso "in 2 hours" 1795797000 1795759200)"'
  [ "$output" = "2026-11-27T10:00:00Z|2026-11-27T08:00:00Z" ]
}

@test "re-dispatching an automatic task placed on a node never goes back onto that node's exhausted agent" {
  export CHARTROOM_NODES=none CHARTROOM_NODE_CONFIG="$BATS_TEST_TMPDIR/nodecfg/node"
  local id fut a
  id="$(new_task)"
  cr homes add test "$CHARTROOM_HOME" >/dev/null
  printf 'runner\thc\tup\n' >"$BATS_TEST_TMPDIR/probe.out"
  for a in claude codex; do printf 'tool\t%s\tok\t1.0\nlogin\t%s\tok\t-\n' "$a" "$a" >>"$BATS_TEST_TMPDIR/probe.out"; done
  heartbeat_from_mini "$BATS_TEST_TMPDIR/probe.out"
  fut="$(iso_offset 7200)"
  # As placement leaves it (lib/place.sh): the node's agent marked explicit, the task's own choice kept.
  set_meta "$id" '.backend="node:claude" | .backend_source="explicit" | .node_source="auto" | .node_placed="1"
    | .node="n-222222222222" | .node_name="mini" | .node_backend="hc:claude" | .dispatched="2026-11-26T00:00:00Z"'
  cr usage record claude --machine mini --hit-limit --resets-at "$fut" --message "You've hit your usage limit"

  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"switching to node:codex"* ]]
  [[ "$output" != *"chosen explicitly"* ]]

  cr usage record codex --machine mini --hit-limit --resets-at "$fut" --message "You've hit your usage limit"
  run cr dispatch "$id" --dry-run
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot re-dispatch $id on node:claude (mini)"* ]]

  # A node backend the commander chose is still theirs: it warns and goes ahead.
  set_meta "$id" '.node_source="explicit"'
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"proceeding because --backend was chosen explicitly"* ]]
}

@test "an agent's own error text never keeps an email, and an older stop on a heartbeat never replaces a newer one the brain heard" {
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_unknown_record agy mini true agy-usage "Print mode: authenticated as someone@example.com" | jq -r .reason'
  [ "$output" = "Print mode: authenticated as <email>" ]

  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    CR_HOME="'"$CHARTROOM_HOME"'"; stamp_changed() { :; }
    now_s="$(date +%s)"; at() { jq -rn --argjson e "$1" "\$e | todate"; }
    # the brain heard a stop 10 s ago; the heartbeat (heard 30 s ago) still carries an expired one from yesterday
    usage_write_record codex mini "$(jq -cn --arg at "$(at "$((now_s - 10))")" "{agent:\"codex\",machine:\"mini\",status:\"ok\",windows:[],hit_limit:{at:\$at,resets_at:null}}")" 1
    usage_write_record codex mini "$(jq -cn --arg at "$(at "$((now_s - 86400))")" "{agent:\"codex\",machine:\"mini\",status:\"ok\",windows:[],hit_limit:{at:\$at,resets_at:null}}")" 1 "$((now_s - 90))"
    jq -r ".hit_limit.at" "$CR_HOME/usage/mini--codex.json"; at "$((now_s - 10))"'
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "${lines[1]}" ]
}

@test "grok unknown usage never locks it out; a real grok rate-limit banner marks it out until clear, shows in doctor/nodes, and move preserves review_required" {
  export CHARTROOM_MACHINE_NAME=desk CHARTROOM_NODES=none CHARTROOM_NODE_CONFIG="$BATS_TEST_TMPDIR/nodecfg/node"
  use_fake hc
  export FAKE_HC_DIR="$BATS_TEST_TMPDIR/hc"
  mkdir -p "$FAKE_HC_DIR"
  core_up
  # grok fake: signed in (grok models), shell-route unknown on grok usage --json.
  cat >"$BIN/grok" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --version|-v) echo "grok 1.0.92-fake (fake)" ;;
  models) printf 'Default model: grok-fake\n\nAvailable models:\n  * grok-fake (default)\n' ;;
  usage) echo 'Error: `grok usage` can'\''t show your plan'\''s usage here yet. Run /usage inside grok instead.' >&2; exit 1 ;;
  *) exit 0 ;;
esac
EOF
  printf '#!/usr/bin/env bash\necho '\''{"loggedIn":true}'\''\n' >"$BIN/claude"
  chmod +x "$BIN/grok" "$BIN/claude"

  # 1. Refresh grok usage -> unknown; must NOT lock grok out of automatic dispatch.
  run cr usage --agent grok --json --refresh
  [ "$status" -eq 0 ]
  [ "$(jq -r '.[0].state' <<<"$output")" = unknown ]
  [ "$(jq -r '.[0].out' <<<"$output")" = false ]
  new_task --backend hc:claude >/dev/null
  id="$(new_task)"
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"hc:grok"* ]]
  run cr doctor
  [[ "$output" == *"usage:    grok: unknown"* ]]
  [[ "$output" == *"agent:    grok: signed in=true, usable full session=true"* ]]

  # 2. Synthetic screen layout combining a real grok 1.0.92 binary rate-limit banner with the
  #    grok 1.0.92 composer-box footer observed via `hc peek` (live limit-stop layout unverified).
  #    Also verify the grok-only composer-box filter does not alter or hide limit detection for
  #    other agents.
  gid="$(new_task --backend hc:grok)"
  set_meta "$gid" '.dispatched="2026-11-27T00:00:00Z"'
  run bash -c '
    export CHARTROOM_HOME="'"$CHARTROOM_HOME"'" CHARTROOM_MACHINE_NAME=desk
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/agents.sh"'"
    source "'"$REPO_ROOT/lib/spread.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    load_config
    scr=$'\''Working on the task...\n\nYou’ve hit the rate limit for your plan. Upgrade your account or try again later.\n  ╭────────────────────╮\n  │ ❯                  │\n  ╰── Grok 4.7 · auto ─╯\n  Shift+Tab:mode  │  Ctrl+c:cancel  │  Ctrl+.:shortcuts\n'\''
    usage_limit_look "'"$gid"'" hc grok "$scr" idle desk
    # Other agents keep their original footer filter and still detect their real limit lines.
    usage_screen_limit claude "$(printf "%s\n%s\n" "You'\''ve hit your 5-hour limit · resets 3pm (America/Denver)" "❯ ")" screen >/dev/null
    usage_screen_limit codex "$(printf "%s\n%s\n" "■ You'\''ve hit your usage limit. Try again at 3:05 PM." "› ")" screen >/dev/null
  '
  [ "$status" -eq 0 ]
  events "$gid" | grep -q 'agent: out-of-usage: grok '
  run cr usage --agent grok --json
  [ "$(jq -r '.[0].state' <<<"$output")" = out ]
  [ "$(jq -r '.[0].out' <<<"$output")" = true ]

  # Automatic dispatch now skips grok and picks claude; doctor and nodes show grok out.
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"hc:claude"* ]]
  run cr doctor --json
  [ "$(jq -r '.agents.grok.usage_out' <<<"$output")" = true ]
  [ "$(jq -r '.agents.grok.usable' <<<"$output")" = false ]
  run cr nodes
  [[ "$output" == *"desk: grok hit usage limit"* ]]

  # Moving the grok ship task onto claude preserves review_required=1.
  cr worktree "$gid" >/dev/null
  run cr move "$gid" --agent claude --no-dispatch
  [ "$status" -eq 0 ]
  [ "$(meta_of "$gid" review_required)" = 1 ]

  # Clearing usage restores grok to automatic dispatch.
  cr usage clear grok >/dev/null
  run cr dispatch "$id" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"hc:grok"* ]]

  # Move must never fall back to a signed-out hc:grok via CR_BACKEND_ORDER.
  cid="$(new_task --backend hc:claude)"
  set_meta "$cid" '.dispatched="2026-11-27T00:00:00Z"'
  cat >"$BIN/grok" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  --version|-v) echo "grok 1.0.92-fake (fake)" ;;
  models) echo "You are not authenticated." ;;
  *) exit 0 ;;
esac
EOF
  chmod +x "$BIN/grok"
  run cr move "$cid" --dry-run
  [ "$status" -ne 0 ]
  [[ "$output" == *"no other signed-in agent"* ]]
  [[ "$output" != *"hc:grok"* ]]
}

# ---------------------------------------------------------------- a fresh reading clears a limit stop

# Record a Claude reading on <machine>: 5h 10% used and 7d <pct> used, as [account].
# The payload is the fixture Claude sends, which names no time. The stored reading is then dated
# at its record clock (undated cleared, and written again when a stop is already stored) so this
# helper means a dated reading sampled now. That second step is the test, not a field the payload
# carries. A statusline test that needs the real wire shape pipes the fixture itself.
claude_reading() { # <machine> <7d used pct> [account label]
  local e5 e7 acct=() f doc
  e5="$(jq -rn '(now | floor) + 7200')"; e7="$(jq -rn '(now | floor) + 300000')"
  [[ -z "${3:-}" ]] || acct=(--account "$3")
  jq --argjson e5 "$e5" --argjson e7 "$e7" --argjson u "$2" \
    'del(.timestamp, .sampled_at)
     | .rate_limits.five_hour.used_percentage = 10.0 | .rate_limits.five_hour.resets_at = $e5
     | .rate_limits.seven_day.used_percentage = $u | .rate_limits.seven_day.resets_at = $e7' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine "$1" --plan max "${acct[@]}" >/dev/null
  f="$CHARTROOM_HOME/usage/$1--claude.json"
  if jq -e '.hit_limit != null' "$f" >/dev/null 2>&1; then
    doc="$(jq -c 'del(.undated)' "$f")"
    bash -c '
      source "'"$REPO_ROOT/lib/core.sh"'"
      source "'"$REPO_ROOT/lib/usage.sh"'"
      load_config
      usage_write_record "$1" "$2" "$3" 0' _ claude "$1" "$doc"
  else
    usage_set "$1" claude 'del(.undated)'
  fi
}

# Change a stored reading with a jq filter: <machine> <agent> <filter> [jq args...].
usage_set() {
  local f="$CHARTROOM_HOME/usage/$1--$2.json" flt="$3"
  shift 3
  jq "$@" "$flt" "$f" >"$f.tmp" && mv "$f.tmp" "$f"
}

# The brain's verdict on <agent> <machine>, as dispatch reads it (usage_agent_out): "out" or "free".
dispatch_verdict() {
  bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    load_config
    if usage_agent_out "$1" "$2" >/dev/null; then echo out; else echo free; fi' _ "$1" "$2"
}

@test "a fresh reading with room clears a limit stop, keeps it as history, and a later failed reading never revives it" {
  local fut hit_at
  fut="$(iso_offset 300000)"; hit_at="$(iso_offset -300)"
  # A reading ten minutes old, then a stop five minutes old (a monthly spend limit, while 7d is 58%).
  claude_reading desk 58
  usage_set desk claude '.sampled_at = $t' --arg t "$(iso_offset -600)"
  cr usage record claude --hit-limit --resets-at "$fut" --message "You've hit your monthly spend limit" >/dev/null
  usage_set desk claude '.hit_limit.at = $t' --arg t "$hit_at"
  run cr usage --agent claude --json
  [ "$(jq -c '.[0] | {out, hit_active, hit_state}' <<<"$output")" = '{"out":true,"hit_active":true,"hit_state":"active"}' ]

  # A reading taken now, after the stop, with every account-wide window under the limit: it clears.
  claude_reading desk 58
  run cr usage --agent claude --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '.[0] | {state, out, hit_active, hit_state}' <<<"$output")" = '{"state":"ok","out":false,"hit_active":false,"hit_state":"cleared"}' ]
  [[ "$(jq -r '.[0].hit_note' <<<"$output")" == "limit stop at $hit_at cleared: a reading at "*" had room (5h 10% used, 7d 58% used)" ]]
  # The stop is kept as history with the reading that cleared it, and no longer binds the record.
  [ "$(jq -r '.hit_limit' "$CHARTROOM_HOME/usage/desk--claude.json")" = null ]
  [ "$(jq -c '.cleared_hit | {at, message, by: .cleared_by.machine, w: [.cleared_by.windows[] | .used_pct]}' "$CHARTROOM_HOME/usage/desk--claude.json")" \
    = "{\"at\":\"$hit_at\",\"message\":\"You've hit your monthly spend limit\",\"by\":\"desk\",\"w\":[10,58]}" ]
  [ "$(dispatch_verdict claude desk)" = free ]
  # `usage` says why the agent is not out.
  run cr usage --agent claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"claude on desk: limit stop at $hit_at cleared: a reading at "* ]]

  # A later reading that fails and replaces the record whole (claude is not found: no windows)
  # never brings the stop back.
  run cr usage --agent claude --refresh --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '.[0] | {status, reason, out, hit_active, hit_state}' <<<"$output")" \
    = '{"status":"unknown","reason":"claude not on PATH","out":false,"hit_active":false,"hit_state":"cleared"}' ]
  [ "$(jq -r '.cleared_hit.at' "$CHARTROOM_HOME/usage/desk--claude.json")" = "$hit_at" ]
  [ "$(dispatch_verdict claude desk)" = free ]
}

@test "a limit stop holds until its resets_at with no later reading, a failed one, or a fresh one still at the limit" {
  local fut
  fut="$(iso_offset 300000)"
  claude_reading desk 58
  usage_set desk claude '.sampled_at = $t' --arg t "$(iso_offset -600)"
  cr usage record claude --hit-limit --resets-at "$fut" --message "You've hit your weekly limit" >/dev/null
  usage_set desk claude '.hit_limit.at = $t' --arg t "$(iso_offset -300)"

  # 1. No reading after the stop: out until its reset.
  run cr usage --agent claude --json
  [ "$(jq -c '.[0] | {out, hit_active, hit_state, out_resets_at}' <<<"$output")" = "{\"out\":true,\"hit_active\":true,\"hit_state\":\"active\",\"out_resets_at\":\"$fut\"}" ]
  [ "$(dispatch_verdict claude desk)" = out ]

  # 2. A reading after the stop that failed (the endpoint errs: the last good one is kept): still out.
  printf '#!/usr/bin/env bash\n[[ "$1 $2" == "auth status" ]] && echo %s\nexit 0\n' "'{\"loggedIn\":true,\"authMethod\":\"claude.ai\"}'" >"$BIN/claude"
  chmod +x "$BIN/claude"
  printf '{"claudeAiOauth":{"accessToken":"test-token"}}' >"$CLAUDE_CONFIG_DIR/.credentials.json"
  CHARTROOM_CLAUDE_USAGE_URL="http://127.0.0.1:9/usage" run cr usage --agent claude --refresh --json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.last_error' "$CHARTROOM_HOME/usage/desk--claude.json")" = "Claude usage endpoint returned HTTP 000" ]
  [ "$(jq -c '.[0] | {out, hit_active}' <<<"$output")" = '{"out":true,"hit_active":true}' ]
  rm -f "$BIN/claude" "$CLAUDE_CONFIG_DIR/.credentials.json"

  # 3. A reading after the stop that is still at the limit: still out, the stop kept.
  claude_reading desk 97
  run cr usage --agent claude --json
  [ "$(jq -c '.[0] | {out, hit_active, hit_state}' <<<"$output")" = '{"out":true,"hit_active":true,"hit_state":"active"}' ]
  [ "$(jq -r '.hit_limit.message' "$CHARTROOM_HOME/usage/desk--claude.json")" = "You've hit your weekly limit" ]

  # 4. Once its resets_at passes it binds no more, as before.
  usage_set desk claude '.hit_limit.resets_at = $t | .windows |= map(.used_pct = 20)' --arg t "$(iso_offset -60)"
  run cr usage --agent claude --json
  [ "$(jq -c '.[0] | {out, hit_active, hit_state}' <<<"$output")" = '{"out":false,"hit_active":false,"hit_state":null}' ]
}

# mini's heartbeat: claude is signed in and installed, but mini cannot read its usage (the endpoint
# failed), and a worker there stopped at its limit at <stop epoch>. mini keeps that as its own record
# ([record JSON] is merged over it: a reading of its own, say), and its real probe (the heartbeat's
# producer) sends it to the brain.
mini_says() { # <account or -> <stop epoch> [record JSON]
  local node_usage="$XDG_STATE_HOME/chartroom/usage" probe="$BATS_TEST_TMPDIR/probe.out" more="${3:-}"
  [[ -n "$more" ]] || more='{}'
  export CHARTROOM_NODES=none CHARTROOM_NODE_CONFIG="$BATS_TEST_TMPDIR/nodecfg/node"
  mkdir -p "$node_usage"
  jq -cn --arg acct "$1" --arg s "$(iso_offset -30)" --argjson at "$2" --argjson re "$(( $(date +%s) + 300000 ))" \
    --argjson more "$more" \
    '{schema: 1, agent: "claude", machine: "mini", local: true, account: (if $acct == "-" then null else $acct end),
      plan: "max", status: "unknown", source: "claude-oauth-api", reason: "Claude usage endpoint returned HTTP 503",
      sampled_at: $s, recorded_at: $s, windows: [],
      hit_limit: {at: ($at | todate), resets_at: ($re | todate), resets_text: null, task: "t1", message: "You have hit your limit"}}
     + $more' >"$node_usage/mini--claude.json"
  printf 'runner\thc\tup\t0.9\ntool\tclaude\tok\t2.0\nlogin\tclaude\tok\t-\n' >"$probe"
  CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" cr node probe | grep $'^usage\tclaude\t' >>"$probe"
  heartbeat_from_mini "$probe"
}

# What usage, nodes and dispatch make of claude on mini; usage and nodes must agree.
mini_verdict() {
  local u n
  u="$(cr usage --json | jq -c '.[] | select(.agent == "claude" and (.machines | index("mini"))) | {state, out, hit_state}')"
  n="$(cr nodes --json | jq -c '.nodes[] | select(.machine == "mini") | .usage.claude | {state, out, hit_state}')"
  [ "$u" = "$n" ] || { echo "usage $u != nodes $n" >&2; return 1; }
  printf '%s %s\n' "$u" "$(dispatch_verdict claude mini)"
}

# A Claude reading of <account> on <machine>, 7d at <pct> used, sampled <offset> seconds from now.
# The offset is the test's sample time. The stored reading is dated then (undated cleared).
claude_reading_at() { # <machine> <7d used pct> <account label or -> <offset>
  if [[ "$3" == - ]]; then claude_reading "$1" "$2"; else claude_reading "$1" "$2" "$3"; fi
  usage_set "$1" claude 'del(.undated) | .sampled_at = $t' --arg t "$(iso_offset "$4")"
}

@test "a stop relayed from a node with no reading of its own clears on the same account's fresh reading, else shows unknown, never out until a far reset" {
  local hit_ep
  hit_ep=$(( $(date +%s) - 600 ))

  # 1. The brain's machine read the same account after mini's stop, with room: mini is cleared.
  claude_reading desk 20 "claude.ai #a1b2c3"
  mini_says "claude.ai #a1b2c3" "$hit_ep"
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"unknown","out":false,"hit_state":"cleared"} free' ]
  run cr usage --agent claude
  [[ "$output" == *"claude on mini: limit stop at $(jq -rn --argjson e "$hit_ep" '$e | todate') cleared: desk read the same account at "*" with room (5h 10% used, 7d 20% used)"* ]]
  run cr nodes
  [[ "$output" == *"claude:ok"* ]]

  # 2. A reading of another account says nothing of mini's: out until the stop's reset.
  claude_reading desk 20 "claude.ai #d4e5f6"
  run mini_verdict
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]

  # 3. mini names no account (it has never read one): any fresh reading of claude with room
  #    leaves its stop stale, shown unknown, not out until the far-off reset.
  mini_says "-" "$hit_ep"
  run mini_verdict
  [ "$output" = '{"state":"unknown","out":false,"hit_state":"stale"} free' ]
  run cr usage --agent claude
  [[ "$output" == *"claude on mini: limit stop at "*" not confirmed: desk read claude at "*"; mini has no reading of its own, so its account is not known"* ]]

  # 4. A reading taken before the stop clears nothing.
  usage_set desk claude '.sampled_at = $t' --arg t "$(jq -rn --argjson e "$((hit_ep - 300))" '$e | todate')"
  run mini_verdict
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]

  # 5. Nor does one still at the limit.
  claude_reading desk 97 "claude.ai #a1b2c3"
  mini_says "claude.ai #a1b2c3" "$hit_ep"
  run mini_verdict
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]
}

@test "rule 2 goes by each account's newest reading: a fresher one at the limit, or a newer stop there, keeps a relayed stop out" {
  local hit_ep
  hit_ep=$(( $(date +%s) - 600 ))
  mini_says "claude.ai #a1b2c3" "$hit_ep"

  # 1. Both readings of mini's account came after its stop; the newer one is at the limit.
  claude_reading_at laptop 50 "claude.ai #a1b2c3" -300
  claude_reading_at desk 97 "claude.ai #a1b2c3" -60
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]
  # ... and the other way round, the newer one has room: cleared.
  usage_set laptop claude '.sampled_at = $t' --arg t "$(iso_offset -30)"
  run mini_verdict
  [ "$output" = '{"state":"unknown","out":false,"hit_state":"cleared"} free' ]

  # 2. desk read the account with room after mini's stop, but a worker on desk stopped since: out.
  rm -f "$CHARTROOM_HOME/usage/laptop--claude.json"
  claude_reading_at desk 20 "claude.ai #a1b2c3" -300
  usage_set desk claude '.hit_limit = {at: $at, resets_at: $re, resets_text: null, task: null, message: "You have hit your limit"}' \
    --arg at "$(iso_offset -100)" --arg re "$(iso_offset 300000)"
  run mini_verdict
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]
  [ "$(dispatch_verdict claude desk)" = out ]

  # 3. mini names no account. Each account is judged by its own newest reading: #a1b2c3's newest is
  #    at the limit, whichever order they came in, so only another account with room leaves it stale.
  mini_says - "$hit_ep"
  usage_set desk claude 'del(.hit_limit)'
  claude_reading_at laptop 50 "claude.ai #a1b2c3" -300
  claude_reading_at desk 97 "claude.ai #a1b2c3" -60
  run mini_verdict
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]
  claude_reading_at attic 30 "claude.ai #d4e5f6" -200
  run mini_verdict
  [ "$output" = '{"state":"unknown","out":false,"hit_state":"stale"} free' ]
  usage_set attic claude '.sampled_at = $t' --arg t "$(iso_offset -20)"
  run mini_verdict
  [ "$output" = '{"state":"unknown","out":false,"hit_state":"stale"} free' ]
}

@test "a relayed stop on a known account is left unknown, not out, by a fresh reading whose account is not known" {
  local hit_ep
  hit_ep=$(( $(date +%s) - 600 ))
  mini_says "claude.ai #a1b2c3" "$hit_ep"

  # 1. desk's reading, from Claude's statusline with no account set, has room: not confirmed.
  claude_reading_at desk 20 - -60
  [ "$(jq -r .account "$CHARTROOM_HOME/usage/desk--claude.json")" = claude.ai ]
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"unknown","out":false,"hit_state":"stale"} free' ]
  run cr usage --agent claude
  [[ "$output" == *"claude on mini: limit stop at "*" not confirmed: desk read claude at "*" with room (5h 10% used, 7d 20% used), but that reading names no account to match claude.ai #a1b2c3"* ]]

  # 2. A reading of mini's own account after the stop decides instead: at the limit, out.
  claude_reading_at laptop 97 "claude.ai #a1b2c3" -120
  run mini_verdict
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]

  # 3. So does a newer stop on that account, with no reading of it since mini's stop.
  usage_set laptop claude '.sampled_at = $t | .hit_limit = {at: $at, resets_at: $re, resets_text: null, task: null, message: "x"}' \
    --arg t "$(jq -rn --argjson e "$((hit_ep - 300))" '$e | todate')" --arg at "$(iso_offset -30)" --arg re "$(iso_offset 300000)"
  run mini_verdict
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]

  # 4. A reading of a known, different account still clears nothing.
  rm -f "$CHARTROOM_HOME/usage/laptop--claude.json"
  claude_reading_at desk 20 "claude.ai #d4e5f6" -60
  run mini_verdict
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]
}

@test "peers judge only a machine that cannot read its own usage; any other waits for its own next reading" {
  local hit_ep before
  hit_ep=$(( $(date +%s) - 600 )); before="$(jq -rn --argjson e "$((hit_ep - 300))" '$e | todate')"
  # desk read its account (7d 40%) before a worker there stopped; laptop read the same account since.
  claude_reading desk 40 "claude.ai #a1b2c3"
  usage_set desk claude '.sampled_at = $s | .hit_limit = {at: $at, resets_at: $re, resets_text: null, task: null, message: "You have hit your limit"}' \
    --arg s "$before" --arg at "$(jq -rn --argjson e "$hit_ep" '$e | todate')" --arg re "$(iso_offset 300000)"
  claude_reading_at laptop 20 "claude.ai #a1b2c3" -60
  desk_verdict() {
    bash -c 'source "'"$REPO_ROOT/lib/core.sh"'"; source "'"$REPO_ROOT/lib/usage.sh"'"; load_config
      usage_all_json | jq -c ".[] | select(.machine == \"desk\" and .agent == \"claude\") | {state, out, hit_state}"'
    dispatch_verdict claude desk
  }

  # 1. desk has not tried to read since the stop: it waits for its own next reading, out.
  run desk_verdict
  [ "$output" = $'{"state":"out","out":true,"hit_state":"active"}\nout' ]
  #    So does a fresh stop weighed against a bare-label reading (agy's "google", say).
  claude_reading_at laptop 20 - -60
  run desk_verdict
  [ "$output" = $'{"state":"out","out":true,"hit_state":"active"}\nout' ]

  # 2. Every read since the stop has failed (the endpoint is down; desk keeps its old reading with the
  #    error): now the others judge it. The same account with room clears the stop...
  printf '#!/usr/bin/env bash\n[[ "$1 $2" == "auth status" ]] && echo %s\nexit 0\n' "'{\"loggedIn\":true,\"authMethod\":\"claude.ai\"}'" >"$BIN/claude"
  chmod +x "$BIN/claude"
  printf '{"claudeAiOauth":{"accessToken":"test-token"}}' >"$CLAUDE_CONFIG_DIR/.credentials.json"
  CHARTROOM_CLAUDE_USAGE_URL="http://127.0.0.1:9/usage" cr usage --agent claude --refresh >/dev/null
  rm -f "$BIN/claude" "$CLAUDE_CONFIG_DIR/.credentials.json"
  [ "$(jq -c '{status, sampled_at, last_error, hit: (.hit_limit != null)}' "$CHARTROOM_HOME/usage/desk--claude.json")" \
    = "{\"status\":\"ok\",\"sampled_at\":\"$before\",\"last_error\":\"Claude usage endpoint returned HTTP 000\",\"hit\":true}" ]
  claude_reading_at laptop 20 "claude.ai #a1b2c3" -60
  run desk_verdict
  [ "$output" = $'{"state":"ok","out":false,"hit_state":"cleared"}\nfree' ]
  # ... and a reading that names no account may only leave it unknown.
  claude_reading_at laptop 20 - -60
  run desk_verdict
  [ "$output" = $'{"state":"unknown","out":false,"hit_state":"stale"}\nfree' ]
  run bash -c 'source "'"$REPO_ROOT/lib/core.sh"'"; source "'"$REPO_ROOT/lib/usage.sh"'"; load_config; usage_all_json'
  [[ "$(jq -r '.[] | select(.machine == "desk" and .agent == "claude") | .hit_note' <<<"$output")" \
    == "limit stop at "*" not confirmed: laptop read claude at "*" with room (5h 10% used, 7d 20% used), but that reading names no account to match claude.ai #a1b2c3" ]]

  # 3. A node whose agent is not on PATH cannot read its own usage at all: judged by the others even
  #    when its last (failed) look came before the stop.
  claude_reading_at laptop 20 "claude.ai #a1b2c3" -60
  mini_says "claude.ai #a1b2c3" "$hit_ep" "$(jq -cn --arg s "$before" '{reason: "claude not on PATH", sampled_at: $s, recorded_at: $s}')"
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"unknown","out":false,"hit_state":"cleared"} free' ]
}

@test "a node that kept its last good reading reports the failed read, and peers judge only a failure after the stop" {
  local hit_ep before after err line
  hit_ep=$(( $(date +%s) - 600 ))
  before="$(jq -rn --argjson e "$((hit_ep - 300))" '$e | todate')"
  after="$(jq -rn --argjson e "$((hit_ep + 120))" '$e | todate')"
  err="Claude usage endpoint returned HTTP 503"
  # desk read the same account after mini's stop, with room. It must not count until mini's own
  # failed read is newer than the stop.
  claude_reading_at desk 20 "claude.ai #a1b2c3" -60
  kept() { # <when the failed read was recorded>
    jq -cn --arg s "$before" --arg r "$1" --arg err "$err" --arg re "$(iso_offset 300000)" \
      '{status: "ok", reason: null, sampled_at: $s, recorded_at: $r, last_error: $err,
        windows: [{id: "seven_day", label: "7d", used_pct: 40, left_pct: 60, resets_at: $re, active: true}]}'
  }

  # 1. The failure was recorded before the stop. The heartbeat carries it, and mini still waits.
  mini_says "claude.ai #a1b2c3" "$hit_ep" "$(kept "$before")"
  line="$(grep $'^usage\tclaude\t' "$BATS_TEST_TMPDIR/probe.out")"
  [ "$(printf '%s' "$line" | awk -F'\t' '{print NF}')" -eq 13 ]
  [ "$(printf '%s' "$line" | awk -F'\t' '{print $12}')" = "$err" ]
  [ "$(printf '%s' "$line" | awk -F'\t' '{print $13}')" = "$before" ]
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]
  [ "$(jq -r .last_error "$CHARTROOM_HOME/usage/mini--claude.json")" = "$err" ]
  [ "$(jq -r .recorded_at "$CHARTROOM_HOME/usage/mini--claude.json")" = "$before" ]

  # 2. The same reading, the failure recorded after the stop: the same account with room clears it.
  mini_says "claude.ai #a1b2c3" "$hit_ep" "$(kept "$after")"
  line="$(grep $'^usage\tclaude\t' "$BATS_TEST_TMPDIR/probe.out")"
  [ "$(printf '%s' "$line" | awk -F'\t' '{print $13}')" = "$after" ]
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"ok","out":false,"hit_state":"cleared"} free' ]
  [ "$(jq -r .last_error "$CHARTROOM_HOME/usage/mini--claude.json")" = "$err" ]
  [ "$(jq -r .recorded_at "$CHARTROOM_HOME/usage/mini--claude.json")" = "$after" ]
}

@test "a stop written where no reading exists yet is judged by other machines; a machine that already had a reading still waits" {
  local hit
  hit="$(iso_offset -300)"
  # No file yet: the stop is a placeholder (no windows, no account), sampled at the stop, not after it.
  cr usage record claude --machine mini --hit-limit --message "You have hit your limit" >/dev/null
  usage_set mini claude '.sampled_at = $t | .hit_limit.at = $t' --arg t "$hit"
  [ "$(jq -c '{source, n: (.windows | length), account, status}' "$CHARTROOM_HOME/usage/mini--claude.json")" \
    = '{"source":"worker-limit","n":0,"account":null,"status":"unknown"}' ]

  # 1. A reading from before the stop clears nothing.
  claude_reading_at desk 20 "claude.ai #a1b2c3" -600
  run cr usage --agent claude --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '.[] | select(.agent == "claude" and (.machines | index("mini"))) | {state, out, hit_state}' <<<"$output")" \
    = '{"state":"out","out":true,"hit_state":"active"}' ]
  [ "$(dispatch_verdict claude mini)" = out ]

  # 2. A later reading that names an account (mini names none) leaves the stop unknown, not out.
  usage_set desk claude '.sampled_at = $t' --arg t "$(iso_offset -60)"
  run cr usage --agent claude --json
  [ "$(jq -c '.[] | select(.agent == "claude" and (.machines | index("mini"))) | {state, out, hit_state}' <<<"$output")" \
    = '{"state":"unknown","out":false,"hit_state":"stale"}' ]
  [ "$(dispatch_verdict claude mini)" = free ]
  [[ "$(jq -r '.[] | select(.agent == "claude" and (.machines | index("mini"))) | .hit_note' <<<"$output")" \
    == *"mini has no reading of its own, so its account is not known"* ]]

  # 3. laptop already had a reading before its own stop. desk's room since does not judge it.
  claude_reading_at laptop 40 "claude.ai #a1b2c3" -600
  usage_set laptop claude '.hit_limit = {at: $at, resets_at: $re, resets_text: null, task: null, message: "You have hit your limit"}' \
    --arg at "$hit" --arg re "$(iso_offset 300000)"
  run cr usage --agent claude --json
  [ "$(jq -c '.[] | select(.agent == "claude" and (.machines | index("laptop"))) | {state, out, hit_state}' <<<"$output")" \
    = '{"state":"out","out":true,"hit_state":"active"}' ]
  [ "$(dispatch_verdict claude laptop)" = out ]
}

@test "a statusline reading clears a stop only when its own timestamp is after the stop" {
  local hit_at fut old_ep old_iso new_iso near_ep near_iso f old_clock
  fut="$(iso_offset 300000)"; hit_at="$(iso_offset -300)"
  f="$CHARTROOM_HOME/usage/desk--claude.json"
  claude_reading desk 58
  usage_set desk claude '.sampled_at = $t' --arg t "$(iso_offset -600)"
  cr usage record claude --hit-limit --resets-at "$fut" --message "You've hit your weekly limit" >/dev/null
  usage_set desk claude '.hit_limit.at = $t' --arg t "$hit_at"
  pipe_status() { # extra jq filter, then extra record args
    jq "$1" "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk "${@:2}" >/dev/null
  }

  # The fixture names no time. The record clock is stored for age, the reading is undated, and the
  # stop stays. With no peer, the machine stays out.
  pipe_status '.rate_limits.five_hour.used_percentage = 10 | .rate_limits.seven_day.used_percentage = 20'
  [ "$(jq -r .undated "$f")" = true ]
  [ "$(jq -r .sampled_at "$f")" != null ]
  [ "$(jq -r .sampled_at "$f")" = "$(jq -r .recorded_at "$f")" ]
  [ "$(jq -r .hit_limit.at "$f")" = "$hit_at" ]
  run cr usage --agent claude --json
  [ "$(jq -c '.[0] | {out, hit_active, hit_state, age: (.age_s != null)}' <<<"$output")" \
    = '{"out":true,"hit_active":true,"hit_state":"active","age":true}' ]

  # That clock ages. Two hours on, the reading is stale and the stop is still active.
  old_clock="$(iso_offset -7200)"
  usage_set desk claude '.sampled_at = $t | .recorded_at = $t' --arg t "$old_clock"
  run cr usage --agent claude --json
  [ "$(jq -c '.[0] | {out, hit_state, stale, old: (.age_s >= 7000)}' <<<"$output")" \
    = '{"out":true,"hit_state":"active","stale":true,"old":true}' ]

  # The same undated reading, named to an account a peer has read with room since the stop: the peer
  # clears it. The writer does not, because the clock is not a sample.
  pipe_status '.rate_limits.five_hour.used_percentage = 10 | .rate_limits.seven_day.used_percentage = 20' \
    --account "claude.ai #a1b2c3"
  [ "$(jq -r .undated "$f")" = true ]
  [ "$(dispatch_verdict claude desk)" = out ]
  claude_reading_at laptop 20 "claude.ai #a1b2c3" -60
  run cr usage --agent claude --json
  [ "$(jq -c '.[] | select(.agent == "claude" and (.machines | index("desk"))) | {state, out, hit_state}' <<<"$output")" \
    = '{"state":"ok","out":false,"hit_state":"cleared"}' ]
  [ "$(jq -c '{undated, hit: (.hit_limit != null)}' "$f")" = '{"undated":true,"hit":true}' ]
  [ "$(dispatch_verdict claude desk)" = free ]

  # A timestamp from before the stop is a real sample, so peers do not judge it, and it does not clear.
  old_ep="$(jq -rn --argjson off -600 '(now | floor) + $off')"
  old_iso="$(jq -rn --argjson e "$old_ep" '$e | todate')"
  jq --argjson ts "$old_ep" \
    '.timestamp = $ts | .rate_limits.five_hour.used_percentage = 10 | .rate_limits.seven_day.used_percentage = 20' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk --account "claude.ai #a1b2c3" >/dev/null
  [ "$(jq -r .sampled_at "$f")" = "$old_iso" ]
  [ "$(jq -r .undated "$f")" = null ]
  [ "$(jq -r .hit_limit.at "$f")" = "$hit_at" ]
  run cr usage --agent claude --json
  [ "$(jq -c '.[] | select(.agent == "claude" and (.machines | index("desk"))) | {out, hit_active, hit_state}' <<<"$output")" \
    = '{"out":true,"hit_active":true,"hit_state":"active"}' ]

  # A time a day ahead is not a sample. The reading is undated, and the stop stays.
  jq --argjson ts "$(( $(date +%s) + 86400 ))" \
    '.timestamp = $ts | .rate_limits.five_hour.used_percentage = 10 | .rate_limits.seven_day.used_percentage = 20' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk --account "claude.ai #a1b2c3" >/dev/null
  [ "$(jq -r .undated "$f")" = true ]
  [ "$(jq -r .sampled_at "$f")" = "$(jq -r .recorded_at "$f")" ]
  [ "$(jq -r .hit_limit.at "$f")" = "$hit_at" ]

  # Epoch milliseconds from before the stop are that time, not a date centuries ahead.
  jq --argjson ts $((old_ep * 1000)) \
    '.timestamp = $ts | .rate_limits.five_hour.used_percentage = 10 | .rate_limits.seven_day.used_percentage = 20' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk --account "claude.ai #a1b2c3" >/dev/null
  [ "$(jq -r .sampled_at "$f")" = "$old_iso" ]
  [ "$(jq -r .undated "$f")" = null ]
  [ "$(jq -r .hit_limit.at "$f")" = "$hit_at" ]

  # A time a few seconds ahead of this clock is still a sample. With room, it clears the stop.
  near_ep="$(( $(date +%s) + 30 ))"
  near_iso="$(jq -rn --argjson e "$near_ep" '$e | todate')"
  jq --argjson ts "$near_ep" \
    '.timestamp = $ts | .rate_limits.five_hour.used_percentage = 10 | .rate_limits.seven_day.used_percentage = 20' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk --account "claude.ai #a1b2c3" >/dev/null
  [ "$(jq -r .sampled_at "$f")" = "$near_iso" ]
  [ "$(jq -r .undated "$f")" = null ]
  [ "$(jq -r .hit_limit "$f")" = null ]

  # An ISO timestamp from after the stop, with room, clears it. The stop is planted again first.
  usage_set desk claude '.hit_limit = {at: $at, resets_at: $re, resets_text: null, task: null, message: "You have hit your limit"} | del(.cleared_hit)' \
    --arg at "$hit_at" --arg re "$fut"
  new_iso="$(iso_offset -30)"
  jq --arg ts "$new_iso" \
    '.timestamp = $ts | .rate_limits.five_hour.used_percentage = 10 | .rate_limits.seven_day.used_percentage = 20' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk >/dev/null
  [ "$(jq -r .sampled_at "$f")" = "$new_iso" ]
  [ "$(jq -r .undated "$f")" = null ]
  [ "$(jq -r .hit_limit "$f")" = null ]
  run cr usage --agent claude --json
  [ "$(jq -c '.[] | select(.agent == "claude" and (.machines | index("desk"))) | {state, out, hit_active, hit_state}' <<<"$output")" \
    = '{"state":"ok","out":false,"hit_active":false,"hit_state":"cleared"}' ]
}

@test "two machines on the same Codex account id match, and a different id does not" {
  local workspace other hit tag fdesk fmini flaptop fx
  workspace="22222222-2222-2222-2222-222222222222"
  other="33333333-3333-3333-3333-333333333333"
  hit="$(iso_offset -300)"
  fdesk="$CHARTROOM_HOME/usage/desk--codex.json"
  fmini="$CHARTROOM_HOME/usage/mini--codex.json"
  flaptop="$CHARTROOM_HOME/usage/laptop--codex.json"
  fx="$REPO_ROOT/test/fixtures/usage/codex-appserver-ratelimits.json"
  tag() { # <raw id> -> "chatgpt #<6 hex>", the same hash usage_account_label stores
    local h
    if command -v shasum >/dev/null 2>&1; then h="$(printf 'codex:%s' "$1" | shasum -a 256)"
    else h="$(printf 'codex:%s' "$1" | sha256sum)"; fi
    printf 'chatgpt #%s' "$(printf '%s' "$h" | cut -c1-6)"
  }
  desk_codex() {
    bash -c 'source "'"$REPO_ROOT/lib/core.sh"'"; source "'"$REPO_ROOT/lib/usage.sh"'"; load_config
      usage_all_json | jq -c ".[] | select(.machine == \"desk\" and .agent == \"codex\") | {state, out, hit_state}"'
    dispatch_verdict codex desk
  }
  # desk read this workspace before the stop, and a later read failed, so the other machines judge it.
  # A different account id does not clear it.
  jq --arg id "$workspace" '.accountId = $id' "$fx" | cr usage record codex --machine desk >/dev/null
  usage_set desk codex '.sampled_at = $t | .last_error = "codex app-server returned no rate limits" | .hit_limit = {at: $at, resets_at: $re, resets_text: null, task: null, message: "You have hit your limit"}' \
    --arg t "$(iso_offset -600)" --arg at "$hit" --arg re "$(iso_offset 300000)"
  jq --arg id "$other" '.accountId = $id' "$fx" | cr usage record codex --machine mini >/dev/null
  [ "$(jq -r .account "$fdesk")" = "$(tag "$workspace")" ]
  [ "$(jq -r .account "$fmini")" = "$(tag "$other")" ]
  [ "$(jq -r .account "$fdesk")" != "$(jq -r .account "$fmini")" ]
  run desk_codex
  [ "$output" = $'{"state":"out","out":true,"hit_state":"active"}\nout' ]
  # The same account id is the same workspace. mini read it with room after the stop, so desk is clear.
  jq --arg id "$workspace" '.accountId = $id' "$fx" | cr usage record codex --machine mini >/dev/null
  [ "$(jq -r .account "$fmini")" = "$(jq -r .account "$fdesk")" ]
  run desk_codex
  [ "$output" = $'{"state":"ok","out":false,"hit_state":"cleared"}\nfree' ]
  # The account id nested on the codex bucket is the same workspace.
  jq --arg id "$workspace" 'del(.accountId) | .rateLimitsByLimitId.codex.accountId = $id' \
    "$fx" | cr usage record codex --machine laptop >/dev/null
  [ "$(jq -r .account "$flaptop")" = "$(jq -r .account "$fdesk")" ]
  run grep -F -e "$workspace" -e "$other" "$fdesk" "$fmini" "$flaptop"
  [ "$status" -ne 0 ]
}

@test "a routine refresh reads the API while an undated statusline still holds a stop" {
  local fut hit_at f
  fut="$(iso_offset 300000)"; hit_at="$(iso_offset -300)"
  f="$CHARTROOM_HOME/usage/desk--claude.json"
  jq '.five_hour.utilization = 10 | .seven_day.utilization = 20' \
    "$REPO_ROOT/test/fixtures/usage/claude-oauth-api.json" >"$BATS_TEST_TMPDIR/claude-api.json"
  export CHARTROOM_CLAUDE_USAGE_FILE="$BATS_TEST_TMPDIR/claude-api.json"
  export CHARTROOM_CLAUDE_PLAN=max
  # The suite turns the interval off. A routine refresh is the five-minute one, not --refresh.
  export CHARTROOM_USAGE_REFRESH_MINUTES=5
  claude_reading desk 58
  usage_set desk claude '.sampled_at = $t' --arg t "$(iso_offset -600)"
  cr usage record claude --hit-limit --resets-at "$fut" --message "You have hit your limit" >/dev/null
  usage_set desk claude '.hit_limit.at = $t' --arg t "$hit_at"
  jq 'del(.timestamp, .sampled_at) | .rate_limits.five_hour.used_percentage = 10 | .rate_limits.seven_day.used_percentage = 20' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk >/dev/null
  [ "$(jq -c '{undated, source, hit: .hit_limit.at}' "$f")" \
    = "{\"undated\":true,\"source\":\"claude-statusline\",\"hit\":\"$hit_at\"}" ]
  [ "$(dispatch_verdict claude desk)" = out ]
  # recorded_at is this moment, inside the refresh interval. The API read still runs, and it clears.
  run cr usage --agent claude --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '{source, undated, hit: (.hit_limit == null)}' "$f")" \
    = '{"source":"claude-oauth-api","undated":null,"hit":true}' ]
  [ "$(jq -c '.[0] | {state, out, hit_state}' <<<"$output")" \
    = '{"state":"ok","out":false,"hit_state":"cleared"}' ]
  [ "$(dispatch_verdict claude desk)" = free ]
  # With no live stop, a fresh undated statusline does not force another API read.
  jq 'del(.timestamp, .sampled_at) | .rate_limits.five_hour.used_percentage = 10 | .rate_limits.seven_day.used_percentage = 20' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk >/dev/null
  [ "$(jq -r .source "$f")" = claude-statusline ]
  run cr usage --agent claude --json
  [ "$(jq -r .source "$f")" = claude-statusline ]
}

@test "a bare undated statusline leaves its stop standing when another account has room" {
  local hit_at fut f
  fut="$(iso_offset 300000)"; hit_at="$(iso_offset -300)"
  f="$CHARTROOM_HOME/usage/desk--claude.json"
  # A dated reading of one account, then a real stop, then the statusline Claude Code actually
  # sends: no sample time, no --account, so the stored label is the bare default.
  claude_reading desk 58 "claude.ai #a1b2c3"
  usage_set desk claude '.sampled_at = $t' --arg t "$(iso_offset -600)"
  cr usage record claude --hit-limit --resets-at "$fut" --message "You've hit your weekly limit" >/dev/null
  usage_set desk claude '.hit_limit.at = $t' --arg t "$hit_at"
  jq 'del(.timestamp, .sampled_at) | .rate_limits.five_hour.used_percentage = 10 | .rate_limits.seven_day.used_percentage = 20' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk >/dev/null
  [ "$(jq -r .account "$f")" = "claude.ai" ]
  [ "$(jq -r .undated "$f")" = true ]
  [ "$(jq -r .hit_limit.at "$f")" = "$hit_at" ]
  # A different account, with room, after the stop. It must not release this one.
  claude_reading_at laptop 20 "claude.ai #d4e5f6" -60
  desk_row() {
    bash -c 'source "'"$REPO_ROOT/lib/core.sh"'"; source "'"$REPO_ROOT/lib/usage.sh"'"; load_config
      usage_all_json | jq -c ".[] | select(.machine == \"desk\" and .agent == \"claude\") | {state, out, hit_state}"'
  }
  run desk_row
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"}' ]
  [ "$(dispatch_verdict claude desk)" = out ]
  [ "$(jq -r .hit_limit.at "$f")" = "$hit_at" ]
}

@test "a bare undated reading leaves its stop standing, and a dated one from before the stop names no account" {
  local hit
  hit="$(iso_offset -300)"
  claude_reading desk 40
  usage_set desk claude '.sampled_at = $t' --arg t "$(iso_offset -600)"
  cr usage record claude --machine desk --hit-limit --resets-at "$(iso_offset 300000)" --message "You have hit your limit" >/dev/null
  usage_set desk claude '.hit_limit.at = $t' --arg t "$hit"
  jq 'del(.timestamp, .sampled_at) | .rate_limits.five_hour.used_percentage = 10 | .rate_limits.seven_day.used_percentage = 20' \
    "$REPO_ROOT/test/fixtures/usage/claude-statusline.json" | cr usage record claude --machine desk >/dev/null
  claude_reading_at laptop 20 "claude.ai #a1b2c3" -60
  # Read the verdict without refreshing. A routine refresh would replace this undated stop.
  desk_note() {
    bash -c 'source "'"$REPO_ROOT/lib/core.sh"'"; source "'"$REPO_ROOT/lib/usage.sh"'"; load_config
      usage_all_json | jq -r ".[] | select(.machine == \"desk\" and .agent == \"claude\") | .hit_note // \"\""'
  }
  run desk_note
  [ "$output" = "" ]
  [ "$(dispatch_verdict claude desk)" = out ]
  # A dated reading from before the stop, kept after a later failed read, keeps the older note.
  usage_set desk claude 'del(.undated) | .sampled_at = $t | .recorded_at = $r | .last_error = "Claude usage endpoint returned HTTP 503"' \
    --arg t "$(iso_offset -600)" --arg r "$(iso_offset -60)"
  run desk_note
  [[ "$output" == *"the last reading of desk is from before the stop and names no account"* ]]
}

@test "an undated statusline stays undated on the brain, and a missing sample time is not the sync time" {
  local hit_ep hit_iso sampled fut node_rec line parsed
  hit_ep=$(( $(date +%s) - 600 ))
  hit_iso="$(jq -rn --argjson e "$hit_ep" '$e | todate')"
  sampled="$(iso_offset -60)"
  fut="$(jq -rn '(now | floor) + 300000')"
  node_rec="$XDG_STATE_HOME/chartroom/usage/mini--claude.json"
  export CHARTROOM_NODES=none CHARTROOM_NODE_CONFIG="$BATS_TEST_TMPDIR/nodecfg/node"
  mkdir -p "$(dirname "$node_rec")"

  # A line with no sample time. Windows have room and the stop is live, so a sync time in that
  # field would clear it. It stays missing, and the stop stays.
  printf 'runner\thc\tup\t0.9\nlogin\tclaude\tok\t-\nusage\tclaude\tok\tmax\tclaude.ai #a1b2c3\t-\t5h:10:%s,7d:20:%s\t-\t-\t0\t%s\n' \
    "$fut" "$fut" "$hit_ep" >"$BATS_TEST_TMPDIR/probe.out"
  heartbeat_from_mini "$BATS_TEST_TMPDIR/probe.out"
  run cr nodes --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '.nodes[] | select(.machine == "mini") | .usage.claude | {sampled_at, out, hit_state}' <<<"$output")" \
    = '{"sampled_at":null,"out":true,"hit_state":"active"}' ]
  cr usage --json >/dev/null
  [ "$(jq -r .sampled_at "$CHARTROOM_HOME/usage/mini--claude.json")" = null ]
  [ "$(jq -r .undated "$CHARTROOM_HOME/usage/mini--claude.json")" = null ]

  # The node recorded an undated statusline after its stop, with room. Its own clock is the sample
  # field, and the flag says that clock is not a sample. The brain keeps both, and holds the stop.
  jq -n --arg s "$sampled" --arg at "$hit_iso" --arg re "$(iso_offset 300000)" \
    '{schema: 1, agent: "claude", machine: "mini", local: true, account: "claude.ai #a1b2c3",
      plan: "max", status: "ok", source: "claude-statusline", reason: null,
      sampled_at: $s, recorded_at: $s, undated: true,
      windows: [{id: "five_hour", label: "5h", used_pct: 10, left_pct: 90, resets_at: $re, active: true},
                {id: "seven_day", label: "7d", used_pct: 20, left_pct: 80, resets_at: $re, active: true}],
      hit_limit: {at: $at, resets_at: $re, resets_text: null, task: null, message: "You have hit your limit"}}' \
    >"$node_rec"
  [ "$(local_verdict "$node_rec" | jq -c '{out, hit_active}')" = '{"out":true,"hit_active":true}' ]
  CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" cr node probe >"$BATS_TEST_TMPDIR/probe.out"
  line="$(grep $'^usage\tclaude\t' "$BATS_TEST_TMPDIR/probe.out")"
  [ "$(printf '%s' "$line" | awk -F'\t' '{print $6}')" = "$sampled" ]
  [ "$(printf '%s' "$line" | awk -F'\t' '{print $NF}')" = "~undated" ]
  heartbeat_from_mini "$BATS_TEST_TMPDIR/probe.out"
  run cr nodes --json
  [ "$(jq -c '.nodes[] | select(.machine == "mini") | .usage.claude | {sampled_at, out, hit_state}' <<<"$output")" \
    = "{\"sampled_at\":\"$sampled\",\"out\":true,\"hit_state\":\"active\"}" ]
  cr usage --json >/dev/null
  [ "$(jq -c '{sampled_at, undated, hit: .hit_limit.at}' "$CHARTROOM_HOME/usage/mini--claude.json")" \
    = "{\"sampled_at\":\"$sampled\",\"undated\":true,\"hit\":\"$hit_iso\"}" ]

  # A peer of the same account with room since the stop clears the live verdict. The stored stop
  # stays, because the reading is undated.
  claude_reading_at desk 20 "claude.ai #a1b2c3" -30
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"ok","out":false,"hit_state":"cleared"} free' ]
  [ "$(jq -r .hit_limit.at "$CHARTROOM_HOME/usage/mini--claude.json")" = "$hit_iso" ]
  [ "$(jq -r .undated "$CHARTROOM_HOME/usage/mini--claude.json")" = true ]

  # A flag after a failed-read pair is the flag, not the error.
  parsed="$(bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_from_probe_line mini "$1"' _ \
    "$(printf 'usage\tclaude\tok\tmax\tclaude.ai #a1b2c3\t%s\t5h:10:%s\t-\t-\t0\t%s\tendpoint down\t%s\t~undated' \
      "$sampled" "$fut" "$hit_ep" "$sampled")")"
  [ "$(jq -c '{undated, last_error, recorded_at, sampled_at}' <<<"$parsed")" \
    = "{\"undated\":true,\"last_error\":\"endpoint down\",\"recorded_at\":\"$sampled\",\"sampled_at\":\"$sampled\"}" ]
}

@test "an unknown heartbeat flag is not a failed read, and a failure with no recorded time does not count" {
  local hit_ep hit_iso sampled fut failed_at
  hit_ep=$(( $(date +%s) - 600 ))
  hit_iso="$(jq -rn --argjson e "$hit_ep" '$e | todate')"
  sampled="$(iso_offset -900)"
  fut="$(jq -rn '(now | floor) + 300000')"
  export CHARTROOM_NODES=none CHARTROOM_NODE_CONFIG="$BATS_TEST_TMPDIR/nodecfg/node"
  # A peer of the same account, with room, sampled after the stop. A failed read dated
  # after the stop would let this peer release it.
  claude_reading_at desk 20 "claude.ai #a1b2c3" -30

  probe_line() { # <extra fields, leading tab included>
    printf 'runner\thc\tup\t0.9\nlogin\tclaude\tok\t-\nusage\tclaude\tok\tmax\tclaude.ai #a1b2c3\t%s\t5h:10:%s,7d:20:%s\t-\t-\t0\t%s%s\n' \
      "$sampled" "$fut" "$fut" "$hit_ep" "$1" >"$BATS_TEST_TMPDIR/probe.out"
    heartbeat_from_mini "$BATS_TEST_TMPDIR/probe.out"
    cr usage --json >/dev/null
  }

  # ~stale is not a known flag. It is not a failed read recorded just now.
  probe_line $'\t~stale'
  [ "$(jq -c '{last_error, undated}' "$CHARTROOM_HOME/usage/mini--claude.json")" = '{"last_error":null,"undated":null}' ]
  ! grep -q 'stale' "$CHARTROOM_HOME/usage/mini--claude.json"
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]
  [ "$(jq -r .hit_limit.at "$CHARTROOM_HOME/usage/mini--claude.json")" = "$hit_iso" ]

  # ~undated,quota keeps the known name and drops the unknown one. The same account
  # still clears the live verdict. The stored stop stays. quota is not the error.
  probe_line $'\t~undated,quota'
  [ "$(jq -c '{undated, last_error}' "$CHARTROOM_HOME/usage/mini--claude.json")" = '{"undated":true,"last_error":null}' ]
  ! grep -q 'quota' "$CHARTROOM_HOME/usage/mini--claude.json"
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"ok","out":false,"hit_state":"cleared"} free' ]
  [ "$(jq -r .hit_limit.at "$CHARTROOM_HOME/usage/mini--claude.json")" = "$hit_iso" ]

  # LAST-ERROR with no RECORDED-AT. The failure time is unknown, so it is not after the stop.
  probe_line $'\tendpoint down'
  [ "$(jq -c '{last_error, recorded_at, undated}' "$CHARTROOM_HOME/usage/mini--claude.json")" \
    = '{"last_error":"endpoint down","recorded_at":null,"undated":null}' ]
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]

  # The same error with a recorded time after the stop does count.
  failed_at="$(iso_offset -30)"
  probe_line "$(printf '\tendpoint down\t%s' "$failed_at")"
  [ "$(jq -r .last_error "$CHARTROOM_HOME/usage/mini--claude.json")" = "endpoint down" ]
  [ "$(jq -r .recorded_at "$CHARTROOM_HOME/usage/mini--claude.json")" = "$failed_at" ]
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"ok","out":false,"hit_state":"cleared"} free' ]
}

@test "two Claude seats of one organization share a label, and another organization does not" {
  stub_auth() { # <org> <email> <seat>
    cat >"$BIN/claude" <<EOF
#!/usr/bin/env bash
if [[ "\$1 \$2" == "auth status" ]]; then
  printf '%s\n' '{"loggedIn":true,"authMethod":"claude.ai","orgId":"$1","email":"$2","accountUuid":"$3"}'
fi
exit 0
EOF
    chmod +x "$BIN/claude"
  }
  read_as() { # <machine> <org> <email> <seat>
    stub_auth "$2" "$3" "$4"
    CHARTROOM_MACHINE_NAME="$1" run cr usage --agent claude --refresh --json
    [ "$status" -eq 0 ]
    [[ "$(jq -r .reason "$CHARTROOM_HOME/usage/$1--claude.json")" == *"no matching Claude OAuth credential"* ]]
  }
  read_as desk org-seat-1111 one@example.test seat-one
  read_as mini org-seat-1111 two@example.test seat-two
  read_as laptop org-seat-2222 three@example.test seat-three
  local a1 a2 a3
  a1="$(jq -r .account "$CHARTROOM_HOME/usage/desk--claude.json")"
  a2="$(jq -r .account "$CHARTROOM_HOME/usage/mini--claude.json")"
  a3="$(jq -r .account "$CHARTROOM_HOME/usage/laptop--claude.json")"
  [[ "$a1" =~ ^claude\.ai\ #[0-9a-f]{6}$ ]]
  [[ "$a3" =~ ^claude\.ai\ #[0-9a-f]{6}$ ]]
  [ "$a1" = "$a2" ]
  [ "$a1" != "$a3" ]
  ! grep -qE 'org-seat-1111|org-seat-2222|one@example|two@example|three@example|seat-one|seat-two|seat-three' \
    "$CHARTROOM_HOME/usage/desk--claude.json" \
    "$CHARTROOM_HOME/usage/mini--claude.json" \
    "$CHARTROOM_HOME/usage/laptop--claude.json"
}

@test "a placeholder a node writes itself is judged on the brain; a failed read with no windows is not" {
  local hit node_rec line
  hit="$(iso_offset -300)"
  node_rec="$XDG_STATE_HOME/chartroom/usage/mini--claude.json"
  export CHARTROOM_NODES=none CHARTROOM_NODE_CONFIG="$BATS_TEST_TMPDIR/nodecfg/node"
  mkdir -p "$(dirname "$node_rec")"
  claude_reading_at desk 20 "claude.ai #a1b2c3" -60

  # A failed read from before the stop has no windows and no account, and it is not a placeholder.
  # The peer's room does not judge it.
  jq -n --arg t "$hit" --arg re "$(iso_offset 300000)" \
    '{schema: 1, agent: "claude", machine: "mini", local: true, account: null, plan: null,
      status: "unknown", source: "claude-oauth-api", reason: "Claude usage endpoint returned HTTP 503",
      sampled_at: $t, recorded_at: $t, windows: [],
      hit_limit: {at: $t, resets_at: $re, resets_text: null, task: null, message: "You have hit your limit"}}' \
    >"$node_rec"
  CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" cr node probe >"$BATS_TEST_TMPDIR/probe.out"
  line="$(grep $'^usage\tclaude\t' "$BATS_TEST_TMPDIR/probe.out")"
  [[ "$line" != *"~placeholder"* ]]
  heartbeat_from_mini "$BATS_TEST_TMPDIR/probe.out"
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"out","out":true,"hit_state":"active"} out' ]

  # The same shape, written as the placeholder a stop leaves where no reading exists yet. The
  # heartbeat marks it, and the brain judges it the way it judges one it wrote itself.
  jq -n --arg t "$hit" \
    '{schema: 1, agent: "claude", machine: "mini", local: true, account: null, plan: null,
      status: "unknown", source: "worker-limit", reason: "worker hit usage limit",
      sampled_at: $t, recorded_at: $t, windows: [],
      hit_limit: {at: $t, resets_at: null, resets_text: null, task: null, message: "worker hit usage limit"}}' \
    >"$node_rec"
  CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" cr node probe >"$BATS_TEST_TMPDIR/probe.out"
  line="$(grep $'^usage\tclaude\t' "$BATS_TEST_TMPDIR/probe.out")"
  [ "$(printf '%s' "$line" | awk -F'\t' '{print $NF}')" = "~placeholder" ]
  heartbeat_from_mini "$BATS_TEST_TMPDIR/probe.out"
  cr usage record claude --machine laptop --hit-limit --message "worker hit usage limit" >/dev/null
  usage_set laptop claude '.sampled_at = $t | .hit_limit.at = $t' --arg t "$hit"
  run cr usage --json
  [ "$(jq -r '.source' "$CHARTROOM_HOME/usage/mini--claude.json")" = worker-limit ]
  [ "$(jq -c '.[] | select(.agent == "claude" and (.machines | index("mini"))) | {state, out, hit_state}' <<<"$output")" \
    = '{"state":"unknown","out":false,"hit_state":"stale"}' ]
  [ "$(jq -c '.[] | select(.agent == "claude" and (.machines | index("laptop"))) | {state, out, hit_state}' <<<"$output")" \
    = '{"state":"unknown","out":false,"hit_state":"stale"}' ]
  [ "$(dispatch_verdict claude mini)" = free ]
}

@test "an unreadable usage file drops only itself: dispatch still sees an exhausted agent out, and the other readings still count" {
  local hit_ep
  hit_ep=$(( $(date +%s) - 600 ))
  claude_reading desk 99
  printf '{"agent":"claude","machine":"old", tru' >"$CHARTROOM_HOME/usage/old--claude.json"
  : >"$CHARTROOM_HOME/usage/gone--claude.json"
  [ "$(dispatch_verdict claude desk)" = out ]
  run cr usage --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '[.[] | select(.agent == "claude") | {machines, state}]' <<<"$output")" = '[{"machines":["desk"],"state":"out"}]' ]

  # ... and the readings of the other machines still judge a relayed stop.
  claude_reading_at desk 20 "claude.ai #a1b2c3" -60
  mini_says "claude.ai #a1b2c3" "$hit_ep"
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"unknown","out":false,"hit_state":"cleared"} free' ]
}

@test "a cleared stop's note never outranks the row: none on a row that is out, and an unknown row keeps its reason" {
  claude_reading desk 58
  usage_set desk claude '.hit_limit = {at: $at, resets_at: $re, resets_text: null, task: null, message: "You have hit your limit"} | .sampled_at = $s' \
    --arg at "$(iso_offset -300)" --arg re "$(iso_offset 300000)" --arg s "$(iso_offset -600)"
  claude_reading desk 50
  [ "$(jq -c '{hit_limit, cleared: (.cleared_hit != null)}' "$CHARTROOM_HOME/usage/desk--claude.json")" = '{"hit_limit":null,"cleared":true}' ]

  # A later reading at the limit: out, with no word of the cleared stop.
  claude_reading desk 97
  run cr usage --json
  [ "$(jq -c '.[0] | {state, out, hit_note}' <<<"$output")" = '{"state":"out","out":true,"hit_note":null}' ]
  run cr usage --agent claude
  [[ "$output" != *"cleared"* ]]
  run bash -c 'source "'"$REPO_ROOT/lib/core.sh"'"; source "'"$REPO_ROOT/lib/usage.sh"'"; load_config; usage_doctor_lines'
  [[ "$output" == *"claude: OUT — "* ]]
  [[ "$output" != *"cleared"* ]]

  # A failed reading after that: unknown, with its reason first and the cleared stop after it.
  run cr usage --agent claude --refresh --json
  [ "$(jq -r '.[0].reason' <<<"$output")" = "claude not on PATH" ]
  run bash -c 'source "'"$REPO_ROOT/lib/core.sh"'"; source "'"$REPO_ROOT/lib/usage.sh"'"; load_config; usage_doctor_lines'
  [[ "$output" == *"claude: unknown (claude not on PATH)"*" — limit stop at "*" cleared: "* ]]
}

@test "a stop a node cleared itself stays on the brain as cleared_hit, so the brain's usage says why it went" {
  local hit_ep hit_iso node_rec="$XDG_STATE_HOME/chartroom/usage/mini--claude.json" ep7
  hit_ep=$(( $(date +%s) - 600 )); hit_iso="$(jq -rn --argjson e "$hit_ep" '$e | todate')"
  # Heartbeat 1: a worker on mini stopped ten minutes ago, and mini's last reading of its own is from
  # before that. The brain's sync (usage_sync_nodes: usage_from_probe_line, usage_write_record)
  # stores the stop.
  mini_says "claude.ai #a1b2c3" "$hit_ep" "$(jq -cn --arg s "$(jq -rn --argjson e "$((hit_ep - 300))" '$e | todate')" --arg re "$(iso_offset 300000)" \
    '{status: "ok", reason: null, sampled_at: $s, recorded_at: $s, windows: [{id: "seven_day", label: "7d", used_pct: 40, left_pct: 60, resets_at: $re}]}')"
  cr usage --json >/dev/null
  [ "$(jq -c '{at: .hit_limit.at, cleared: .cleared_hit}' "$CHARTROOM_HOME/usage/mini--claude.json")" = "{\"at\":\"$hit_iso\",\"cleared\":null}" ]

  # Heartbeat 2: mini reads its account now (7d 58%, with room), and its own writer clears the stop,
  # so the line carries no stop.
  ep7="$(jq -rn '(now | floor) + 320000')"
  jq --argjson e "$ep7" '(.seven_day.resets_at, .seven_day_opus.resets_at) = ($e | todate) | .limits |= map(.resets_at = ($e | todate))' \
    "$REPO_ROOT/test/fixtures/usage/claude-oauth-api-real.json" >"$BATS_TEST_TMPDIR/claude-real.json"
  CHARTROOM_CLAUDE_USAGE_FILE="$BATS_TEST_TMPDIR/claude-real.json" CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" \
    cr node usage-refresh >/dev/null 2>&1 || true
  [ "$(jq -c '{hit: .hit_limit, cleared: .cleared_hit.at}' "$node_rec")" = "{\"hit\":null,\"cleared\":\"$hit_iso\"}" ]
  CHARTROOM_MACHINE_NAME=mini CHARTROOM_HOME="" cr node probe | grep $'^usage\tclaude\t' >"$BATS_TEST_TMPDIR/line"
  printf 'runner\thc\tup\t0.9\ntool\tclaude\tok\t2.0\nlogin\tclaude\tok\t-\n' | cat - "$BATS_TEST_TMPDIR/line" >"$BATS_TEST_TMPDIR/probe.out"
  heartbeat_from_mini "$BATS_TEST_TMPDIR/probe.out"

  # The brain drops the stop and keeps it as cleared_hit (the stop as the brain heard it: a heartbeat
  # carries no message), with mini's reading that cleared it.
  run cr usage --json
  [ "$status" -eq 0 ]
  [ "$(jq -c '{hit: .hit_limit, at: .cleared_hit.at, msg: .cleared_hit.message, by: .cleared_hit.cleared_by.machine}' "$CHARTROOM_HOME/usage/mini--claude.json")" \
    = "{\"hit\":null,\"at\":\"$hit_iso\",\"msg\":\"worker hit usage limit on mini\",\"by\":\"mini\"}" ]
  [ "$(jq -c '.[] | select(.agent == "claude" and (.machines | index("mini"))) | {state, out, hit_state}' <<<"$output")" = '{"state":"ok","out":false,"hit_state":"cleared"}' ]
  [[ "$(jq -r '.[] | select(.agent == "claude" and (.machines | index("mini"))) | .hit_note' <<<"$output")" == "limit stop at $hit_iso cleared: a reading at "*" had room ("* ]]
  run cr usage --agent claude
  [[ "$output" == *"claude on mini: limit stop at $hit_iso cleared: a reading at "* ]]
  # nodes says the same of mini's row, though the heartbeat itself carries no cleared stop.
  run mini_verdict
  [ "$status" -eq 0 ]
  [ "$output" = '{"state":"ok","out":false,"hit_state":"cleared"} free' ]
  [ "$(cr nodes --json | jq -r '.nodes[] | select(.machine == "mini") | .usage.claude.hit_note')" \
    = "$(cr usage --json | jq -r '.[] | select(.agent == "claude" and (.machines | index("mini"))) | .hit_note')" ]

  # Heartbeat 3: mini's next read fails; the line carries no cleared stop, and the brain keeps its own.
  sed $'s/\tok\t/\tunknown\t/' "$BATS_TEST_TMPDIR/probe.out" >"$BATS_TEST_TMPDIR/probe3.out"
  grep -q $'^usage\tclaude\tunknown\t' "$BATS_TEST_TMPDIR/probe3.out"
  heartbeat_from_mini "$BATS_TEST_TMPDIR/probe3.out"
  cr usage --json >/dev/null
  [ "$(jq -c '{hit: .hit_limit, at: .cleared_hit.at}' "$CHARTROOM_HOME/usage/mini--claude.json")" = "{\"hit\":null,\"at\":\"$hit_iso\"}" ]
}

@test "a monthly spend limit banner is recorded as a limit stop, and cleared like any other by a fresh reading with room" {
  local tid scr day
  tid="$(new_task --backend hc:claude)"
  set_meta "$tid" '.dispatched="2026-11-26T00:00:00Z"'
  # the banner names its reset as a day a few days ahead ("Mon D at 4am (zone)")
  day="$(jq -rn '(now + 259200) | strftime("%b ") + (strftime("%d") | tonumber | tostring)')"
  scr="You've hit your monthly spend limit · raise it at https://claude.ai/settings/usage · your weekly limit resets $day at 4am (America/Denver)"$'\n❯ '
  run bash -c '
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    usage_screen_limit claude "$1"' _ "$scr"
  [ "$status" -eq 0 ]
  [ "${output#*$'\t'}" = "$day at 4am (America/Denver)" ]
  claude_reading desk 58
  usage_set desk claude '.sampled_at = $t' --arg t "$(iso_offset -600)"
  run bash -c '
    export CHARTROOM_HOME="'"$CHARTROOM_HOME"'"
    source "'"$REPO_ROOT/lib/core.sh"'"
    source "'"$REPO_ROOT/lib/store.sh"'"
    source "'"$REPO_ROOT/lib/usage.sh"'"
    load_config
    usage_limit_look "$1" hc claude "$2" idle desk' _ "$tid" "$scr"
  [ "$status" -eq 0 ]
  events "$tid" | grep -q 'agent: out-of-usage: claude resets '
  [[ "$(jq -r '.hit_limit.message' "$CHARTROOM_HOME/usage/desk--claude.json")" == "You've hit your monthly spend limit · raise it at "* ]]
  [ "$(jq -r '.hit_limit.resets_text' "$CHARTROOM_HOME/usage/desk--claude.json")" = "$day at 4am (America/Denver)" ]
  [ "$(dispatch_verdict claude desk)" = out ]

  # The account has room again (the weekly window was reset early): a reading after the stop clears it.
  usage_set desk claude '.hit_limit.at = $t' --arg t "$(iso_offset -300)"
  claude_reading desk 1
  run cr usage --agent claude --json
  [ "$(jq -c '.[0] | {state, out, hit_state}' <<<"$output")" = '{"state":"ok","out":false,"hit_state":"cleared"}' ]
  [[ "$(jq -r '.cleared_hit.message' "$CHARTROOM_HOME/usage/desk--claude.json")" == "You've hit your monthly spend limit"* ]]
  [ "$(dispatch_verdict claude desk)" = free ]
}
