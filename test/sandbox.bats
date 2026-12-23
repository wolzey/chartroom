#!/usr/bin/env bats
# Claude Code's own OS sandbox, as chartroom writes it into a worker's settings
# (lib/agents.sh: claude_sandbox_gate, claude_sandbox_object, claude_settings_file):
# CHARTROOM_CLAUDE_SANDBOX=auto|on|off, what the block allows and denies, and what a
# launch does when the machine has no sandbox or the machine's own settings widen it.

load test_helper

setup() {
  common_setup
}

@test "settings: the sandbox block is written only when the launch is sandboxed" {
  id="$(new_task --backend headless:claude)"
  mkdir -p "$BATS_TEST_TMPDIR/empty-claude"
  # Keep this test off the machine's own Claude settings. An exclusion there would
  # widen the sandbox, the block would not be written, and this assertion would fail.
  export CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/empty-claude"
  f="$CHARTROOM_HOME/tasks/$id/claude-settings.json"
  meta="$CHARTROOM_HOME/tasks/$id/meta.json"
  set_meta "$id" '.sandboxed = "1"'
  CHARTROOM_CLAUDE_SANDBOX=off bash -c "source '$REPO_ROOT/lib/core.sh'; source '$REPO_ROOT/lib/agents.sh'; CR_BIN='$CHARTROOM'; load_config; claude_settings_file '$id' headless" >/dev/null
  jq -e 'has("sandbox") | not' "$f"
  [ "$(jq -r '.sandboxed // empty' "$meta")" = "" ]
  mkdir -p "$BATS_TEST_TMPDIR/other-home" "$CHARTROOM_HOME/nested-other"
  # parent is this home's parent: denyRead of it would block the current home.
  # nested sits under this home and is still denied.
  printf 'other=%s\nparent=%s\nnested=%s\n' \
    "$BATS_TEST_TMPDIR/other-home" "$BATS_TEST_TMPDIR" "$CHARTROOM_HOME/nested-other" >"$BATS_TEST_TMPDIR/homes"
  extra="$BATS_TEST_TMPDIR/extra-write"
  # Launch writes the block after the worktree exists (dispatch creates it first).
  wt="$(cr worktree "$id")"
  CHARTROOM_CLAUDE_SANDBOX=on CHARTROOM_CLAUDE_SANDBOX_CHECKED=1 CHARTROOM_SANDBOX_ALLOW_WRITE="$extra" \
    bash -c "source '$REPO_ROOT/lib/core.sh'; source '$REPO_ROOT/lib/agents.sh'; CR_BIN='$CHARTROOM'; load_config; claude_settings_file '$id' headless" >/dev/null
  jq -e --arg bin "$CHARTROOM" --arg cargo "$HOME/.cargo" --arg reg "$HOME/.cargo/registry" --arg cgit "$HOME/.cargo/git" '
    def excl:
      ["chartroom event *", "chartroom artifact add *", "chartroom attachment add *",
       "git push *", "git fetch *", "git pull *", "git ls-remote *", "gh *"]
      + ["\($bin) event *", "\($bin) artifact add *", "\($bin) attachment add *"];
    .sandbox.enabled == true and .sandbox.autoAllowBashIfSandboxed == true
    and .sandbox.allowUnsandboxedCommands == false and .sandbox.failIfUnavailable == true
    and (.sandbox.excludedCommands == excl) and .sandbox.network.allowLocalBinding == true
    and .sandbox.network.allowedDomains ==
      ["registry.npmjs.org", "registry.yarnpkg.com", "pypi.org", "files.pythonhosted.org",
       "proxy.golang.org", "sum.golang.org", "static.crates.io", "index.crates.io",
       "objects.githubusercontent.com", "raw.githubusercontent.com"]
    and (.sandbox.filesystem.allowWrite | index($reg)) != null
    and (.sandbox.filesystem.allowWrite | index($cgit)) != null
    and (.sandbox.filesystem.allowWrite | index($cargo)) == null' "$f"
  common="$(git -C "$wt" rev-parse --git-common-dir)"
  [[ "$common" == /* ]] || common="$(cd "$wt" && cd "$common" && pwd -P)"
  own="$(git -C "$wt" rev-parse --path-format=absolute --git-dir 2>/dev/null || git -C "$wt" rev-parse --git-dir)"
  [[ "$own" == /* ]] || own="$(cd "$wt" && cd "$own" && pwd -P)"
  [ -f "$wt/.git" ]
  [ "$own" != "$common" ]
  branch="$(git -C "$wt" symbolic-ref --short HEAD)"
  [[ "$branch" == */* && "$branch" != "main" && "$branch" != "master" ]]
  jq -e --arg w "$wt" --arg c "$common" --arg own "$own" --arg e "$extra" --arg br "$branch" --arg ssh "$HOME/.ssh" --arg gh "$HOME/.config/gh" --arg netrc "$HOME/.netrc" --arg gcred "$HOME/.git-credentials" --arg gcred2 "$HOME/.config/git/credentials" --arg gnupg "$HOME/.gnupg" --arg vault "$HOME/.vault-token" --arg ccred "$HOME/.claude/.credentials.json" --arg op "$HOME/.config/op" --arg cargocred "$HOME/.cargo/credentials" --arg cargotoml "$HOME/.cargo/credentials.toml" --arg gemcred "$HOME/.gem/credentials" --arg yarnrc "$HOME/.yarnrc.yml" --arg oh "$BATS_TEST_TMPDIR/other-home" --arg parent "$BATS_TEST_TMPDIR" --arg nested "$CHARTROOM_HOME/nested-other" --arg hooks "$common/hooks" --arg cfg "$common/config" --arg td "$CHARTROOM_HOME/tasks/$id" '
    (.sandbox.filesystem.allowWrite | index($w)) != null
    and (.sandbox.filesystem.allowWrite | index($c)) == null
    and (.sandbox.filesystem.allowWrite | index($c + "/objects")) != null
    and (.sandbox.filesystem.allowWrite | index($own)) != null
    and (.sandbox.filesystem.allowWrite | index($c + "/refs/heads/" + $br)) != null
    and (.sandbox.filesystem.allowWrite | index($c + "/refs/heads/" + $br + ".lock")) != null
    and (.sandbox.filesystem.allowWrite | index($c + "/logs/refs/heads/" + $br)) != null
    and (.sandbox.filesystem.allowWrite | index($c + "/logs/refs/heads/" + $br + ".lock")) != null
    and (.sandbox.filesystem.allowWrite | index($c + "/refs/heads/" + ($br | split("/")[0]))) == null
    and (.sandbox.filesystem.allowWrite | index($c + "/refs/heads/main")) == null
    and (.sandbox.filesystem.allowWrite | index($c + "/refs/heads")) == null
    and (.sandbox.filesystem.allowWrite | index($c + "/packed-refs")) == null
    and (.sandbox.filesystem.allowWrite | index($c + "/packed-refs.lock")) == null
    and (.sandbox.filesystem.allowWrite | index($c + "/worktrees")) == null
    and (.sandbox.filesystem.allowWrite | index($e)) != null
    and (.sandbox.filesystem.denyWrite | index($hooks)) != null
    and (.sandbox.filesystem.denyWrite | index($cfg)) != null
    and (.sandbox.filesystem.denyWrite | index($w + "/.git")) != null
    and (.sandbox.filesystem.denyWrite | index($own + "/commondir")) != null
    and (.sandbox.filesystem.denyWrite | index($own + "/gitdir")) != null
    and (.sandbox.filesystem.denyWrite | index($own + "/config.worktree")) != null
    and (.sandbox.filesystem.denyWrite | index($c + "/commondir")) != null
    and (.sandbox.filesystem.denyWrite | index($c + "/config.worktree")) != null
    and (.sandbox.filesystem.denyWrite | index($w + "/.claude")) != null
    and (.sandbox.filesystem.denyWrite | index($w + "/.mcp.json")) != null
    and (.sandbox.filesystem.denyRead | index($ssh)) != null
    and (.sandbox.filesystem.denyRead | index($gh)) != null
    and (.sandbox.filesystem.denyRead | index($netrc)) != null
    and (.sandbox.filesystem.denyRead | index($gcred)) != null
    and (.sandbox.filesystem.denyRead | index($gcred2)) != null
    and (.sandbox.filesystem.denyRead | index($gnupg)) != null
    and (.sandbox.filesystem.denyRead | index($vault)) != null
    and (.sandbox.filesystem.denyRead | index($ccred)) != null
    and (.sandbox.filesystem.denyRead | index($op)) != null
    and (.sandbox.filesystem.denyRead | index($cargocred)) != null
    and (.sandbox.filesystem.denyRead | index($cargotoml)) != null
    and (.sandbox.filesystem.denyRead | index($gemcred)) != null
    and (.sandbox.filesystem.denyRead | index($yarnrc)) != null
    and (.sandbox.filesystem.denyRead | index($oh)) != null
    and (.sandbox.filesystem.denyRead | index($parent)) == null
    and (.sandbox.filesystem.denyRead | index($nested)) != null
    and (.sandbox.filesystem.denyWrite | index($td + "/second-mate-state.json")) != null
    and (.sandbox.filesystem.denyWrite | index($td + "/second-mate.md")) != null
    and (.sandbox.filesystem.denyWrite | index($td + "/.sm-lock")) != null' "$f"
  [ "$(jq -r '.sandboxed' "$meta")" = 1 ]
  CHARTROOM_CLAUDE_SANDBOX=on CHARTROOM_CLAUDE_SANDBOX_CHECKED=1 \
    CHARTROOM_SANDBOX_ALLOW_DOMAINS='registry.npmjs.org, example.test' \
    bash -c "source '$REPO_ROOT/lib/core.sh'; source '$REPO_ROOT/lib/agents.sh'; CR_BIN='$CHARTROOM'; load_config; claude_settings_file '$id' headless" >/dev/null
  jq -e '.sandbox.network.allowedDomains[0] == "registry.npmjs.org"
    and (.sandbox.network.allowedDomains | index("example.test")) != null
    and ([.sandbox.network.allowedDomains[] | select(. == "registry.npmjs.org")] | length) == 1' "$f"
  CHARTROOM_CLAUDE_SANDBOX=on CHARTROOM_CLAUDE_SANDBOX_CHECKED=1 CHARTROOM_SANDBOX_ALLOW_DOMAINS=none \
    bash -c "source '$REPO_ROOT/lib/core.sh'; source '$REPO_ROOT/lib/agents.sh'; CR_BIN='$CHARTROOM'; load_config; claude_settings_file '$id' headless" >/dev/null
  jq -e '.sandbox.network.allowLocalBinding == true and (.sandbox.network | has("allowedDomains") | not)' "$f"
  run env CHARTROOM_CLAUDE_SANDBOX=on CHARTROOM_CLAUDE_SANDBOX_CHECKED=1 CHARTROOM_SANDBOX_ALLOW_DOMAINS='not a host' \
    bash -c "source '$REPO_ROOT/lib/core.sh'; source '$REPO_ROOT/lib/agents.sh'; CR_BIN='$CHARTROOM'; load_config; claude_settings_file '$id' headless"
  [ "$status" -ne 0 ]
  [[ "$output" == *"comma-separated hostnames, or none"* ]]
  CHARTROOM_CLAUDE_SANDBOX=on CHARTROOM_CLAUDE_SANDBOX_CHECKED=1 \
    bash -c "source '$REPO_ROOT/lib/core.sh'; source '$REPO_ROOT/lib/agents.sh'; CR_BIN='$CHARTROOM'; load_config; claude_settings_file '$id' headless" >/dev/null
  # Cache dirs for npm, cargo, and go are created only when that tool is on PATH.
  # The assertion follows PATH: a runner image can ship /usr/bin/go while this home is empty.
  if command -v npm >/dev/null 2>&1; then [ -d "$HOME/.npm" ]; else [ ! -d "$HOME/.npm" ]; fi
  if command -v cargo >/dev/null 2>&1; then
    [ -d "$HOME/.cargo/registry" ]
    [ -d "$HOME/.cargo/git" ]
  else
    [ ! -d "$HOME/.cargo" ]
  fi
  if command -v go >/dev/null 2>&1; then
    [ -d "$HOME/go/pkg/mod" ]
  else
    [ ! -d "$HOME/go" ]
  fi
  [ -d "$HOME/.cache" ]
  if [[ "$(uname -s)" == Darwin ]]; then [ -d "$HOME/Library/Caches" ]; fi
  rm -f "$f"
  set_meta "$id" '.sandboxed = "1"'
  run env CR_SANDBOX_OS=Linux CR_BWRAP="$BATS_TEST_TMPDIR/no-bwrap" CR_SOCAT=/usr/bin/true CHARTROOM_CLAUDE_SANDBOX=on \
    bash -c "source '$REPO_ROOT/lib/core.sh'; source '$REPO_ROOT/lib/agents.sh'; CR_BIN='$CHARTROOM'; load_config; claude_settings_file '$id' headless"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no OS sandbox"* ]]
  [ ! -f "$f" ]
  [ "$(jq -r '.sandboxed // empty' "$meta")" = "" ]
}

@test "sandbox: on with no OS sandbox dies in the launcher shell before argv" {
  id="$(new_task --backend hc:claude)"
  set_meta "$id" '.session_id = "s-1"'
  f="$CHARTROOM_HOME/tasks/$id/claude-settings.json"
  run env CR_SANDBOX_OS=Linux CR_BWRAP="$BATS_TEST_TMPDIR/no-bwrap" CR_SOCAT=/usr/bin/true CHARTROOM_CLAUDE_SANDBOX=on \
    bash -c 'source "$1/lib/core.sh"; source "$1/lib/agents.sh"; CR_BIN="$2"; load_config; id="$3"; claude_sandbox_gate "$id" || exit 1; mapfile -t argv < <(interactive_argv "$id" claude prompt session); printf "argv:%s\n" "${argv[*]}"' bash "$REPO_ROOT" "$CHARTROOM" "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no OS sandbox"* ]]
  [[ "$output" != *"argv:"* ]]
  [ ! -f "$f" ]
  [ "$(grep -c claude_sandbox_gate "$REPO_ROOT/lib/backends/hc.sh")" -ge 2 ]
  grep -q claude_sandbox_gate "$REPO_ROOT/lib/backends/herdr.sh"
  grep -q claude_sandbox_gate "$REPO_ROOT/lib/backends/headless.sh"
  grep -q claude_sandbox_gate "$REPO_ROOT/lib/session.sh"
  [ "$(awk '/second_mate_clear_env/,/spawn_detached/' "$REPO_ROOT/lib/backends/headless.sh" | grep -c 'export CHARTROOM_HOME=')" -eq 2 ]
}

@test "sandbox: a bad domain list dies in the gate before argv" {
  local id meta
  id="$(new_task --backend hc:claude)"
  meta="$CHARTROOM_HOME/tasks/$id/meta.json"
  mkdir -p "$BATS_TEST_TMPDIR/empty-claude"
  run env CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/empty-claude" CHARTROOM_CLAUDE_SANDBOX=auto CHARTROOM_SANDBOX_ALLOW_DOMAINS='not a host' \
    bash -c '
      source "$1/lib/core.sh"
      source "$1/lib/agents.sh"
      CR_BIN="$2"
      load_config
      id="$3"
      sandbox_probe_line() { printf ok; }
      claude_sandbox_gate "$id" || exit 1
      mapfile -t argv < <(interactive_argv "$id" claude prompt)
      printf "argv:%s\n" "${argv[*]}"
    ' bash "$REPO_ROOT" "$CHARTROOM" "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"comma-separated hostnames, or none"* ]]
  [[ "$output" != *"argv:"* ]]
  [ "$(jq -r '.sandboxed // empty' "$meta")" = "" ]
  [ ! -f "$CHARTROOM_HOME/tasks/$id/claude-settings.json" ]
}

@test "sandbox: the settings file reuses the gate probe for the same task" {
  id="$(new_task --backend hc:claude)"
  id2="$(new_task --backend hc:claude)"
  run bash -c '
    source "$1/lib/core.sh"
    source "$1/lib/agents.sh"
    CR_BIN="$2"
    load_config
    id="$3"
    id2="$4"
    # claude_sandbox_mode reads the probe inside a substitution, so a variable increment stays there.
    # A function sees its own positional parameters, so the path lives in a name.
    probe_count="$5"
    : > "$probe_count"
    mkdir -p "$probe_count.empty"
    export CLAUDE_CONFIG_DIR="$probe_count.empty"
    sandbox_probe_line() { printf x >> "$probe_count"; printf ok; }
    claude_sandbox_gate "$id" || exit 1
    claude_settings_file "$id" headless >/dev/null
    claude_settings_file "$id2" headless >/dev/null
    printf "probes=%s mode=%s\n" "$(wc -c < "$probe_count" | tr -d "[:space:]")" "$CLAUDE_SANDBOX_MODE"
  ' bash "$REPO_ROOT" "$CHARTROOM" "$id" "$id2" "$BATS_TEST_TMPDIR/probes"
  [ "$status" -eq 0 ]
  [[ "$output" == *"probes=2"* ]]
  [[ "$output" == *"mode=emit"* ]]
  jq -e '.sandbox.enabled == true and (.sandbox.network.allowedDomains | length) == 10' "$CHARTROOM_HOME/tasks/$id/claude-settings.json"
}

@test "sandbox: external Claude settings that widen the sandbox launch without the block" {
  local id wt f meta log
  id="$(new_task --backend headless:claude)"
  wt="$(cr worktree "$id")"
  mkdir -p "$wt/.claude" "$BATS_TEST_TMPDIR/empty-claude"
  printf '%s\n' '{"sandbox":{"excludedCommands":["docker *"]}}' >"$wt/.claude/settings.json"
  f="$CHARTROOM_HOME/tasks/$id/claude-settings.json"
  meta="$CHARTROOM_HOME/tasks/$id/meta.json"
  log="$CHARTROOM_HOME/tasks/$id/events.log"
  run env CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/empty-claude" bash -c '
    source "$1/lib/core.sh"
    source "$1/lib/agents.sh"
    CR_BIN="$2"
    load_config
    id="$3"
    sandbox_probe_line() { printf ok; }
    export CHARTROOM_CLAUDE_SANDBOX=auto
    claude_sandbox_gate "$id" || exit 1
    claude_settings_file "$id" headless >/dev/null
  ' bash "$REPO_ROOT" "$CHARTROOM" "$id"
  [ "$status" -eq 0 ]
  jq -e 'has("sandbox") | not' "$f"
  [ "$(jq -r '.sandboxed // empty' "$meta")" = "" ]
  grep -F "note: Claude settings widen the sandbox ($wt/.claude/settings.json)" "$log"
  [ "$(grep -c 'widen the sandbox' "$log")" -eq 1 ]
  rm -f "$f"
  run env CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/empty-claude" CHARTROOM_CLAUDE_SANDBOX=on CHARTROOM_CLAUDE_SANDBOX_CHECKED=1 \
    bash -c 'source "$1/lib/core.sh"; source "$1/lib/agents.sh"; CR_BIN="$2"; load_config; id="$3"; claude_sandbox_gate "$id" || exit 1; mapfile -t argv < <(interactive_argv "$id" claude prompt); printf "argv:%s\n" "${argv[*]}"' bash "$REPO_ROOT" "$CHARTROOM" "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"widen the sandbox"* ]]
  [[ "$output" == *"$wt/.claude/settings.json"* ]]
  [[ "$output" != *"argv:"* ]]
  [ "$(jq -r '.sandboxed // empty' "$meta")" = "" ]
  [ "$(grep -c 'widen the sandbox' "$log")" -eq 1 ]
  printf '%s\n' '{"sandbox":{"excludedCommands":[],"filesystem":{"allowWrite":[]},"network":{"allowedDomains":[]}},"permissions":{"allow":["Bash(npm test)"]}}' >"$wt/.claude/settings.json"
  rm -f "$f"
  run env CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/empty-claude" CHARTROOM_CLAUDE_SANDBOX=on CHARTROOM_CLAUDE_SANDBOX_CHECKED=1 \
    bash -c 'source "$1/lib/core.sh"; source "$1/lib/agents.sh"; CR_BIN="$2"; load_config; claude_settings_file "$3" headless >/dev/null' bash "$REPO_ROOT" "$CHARTROOM" "$id"
  [ "$status" -eq 0 ]
  jq -e '.sandbox.enabled == true' "$f"
  [ "$(jq -r '.sandboxed' "$meta")" = 1 ]
  printf '%s\n' '{' >"$wt/.claude/settings.json"
  rm -f "$f"
  run env CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/empty-claude" bash -c '
    source "$1/lib/core.sh"
    source "$1/lib/agents.sh"
    CR_BIN="$2"
    load_config
    id="$3"
    sandbox_probe_line() { printf ok; }
    export CHARTROOM_CLAUDE_SANDBOX=auto
    claude_sandbox_gate "$id" || exit 1
    claude_settings_file "$id" headless >/dev/null
  ' bash "$REPO_ROOT" "$CHARTROOM" "$id"
  [ "$status" -eq 0 ]
  jq -e 'has("sandbox") | not' "$f"
  [ "$(jq -r '.sandboxed // empty' "$meta")" = "" ]
  grep -F "malformed:$wt/.claude/settings.json" "$log"
  printf '%s\n' '{"permissions":{"allow":["Edit(/tmp/x)"]}}' >"$wt/.claude/settings.json"
  rm -f "$f"
  run env CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/empty-claude" CHARTROOM_CLAUDE_SANDBOX=on CHARTROOM_CLAUDE_SANDBOX_CHECKED=1 \
    bash -c 'source "$1/lib/core.sh"; source "$1/lib/agents.sh"; CR_BIN="$2"; load_config; claude_settings_file "$3" headless >/dev/null' bash "$REPO_ROOT" "$CHARTROOM" "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"widen the sandbox"* ]]
  [ "$(jq -r '.sandboxed // empty' "$meta")" = "" ]
  printf '%s\n' '{}' >"$wt/.claude/settings.json"
  chmod 000 "$wt/.claude/settings.json"
  rm -f "$f"
  run env CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/empty-claude" bash -c '
    source "$1/lib/core.sh"
    source "$1/lib/agents.sh"
    CR_BIN="$2"
    load_config
    id="$3"
    sandbox_probe_line() { printf ok; }
    export CHARTROOM_CLAUDE_SANDBOX=auto
    claude_sandbox_gate "$id" || exit 1
    claude_settings_file "$id" headless >/dev/null
  ' bash "$REPO_ROOT" "$CHARTROOM" "$id"
  chmod 644 "$wt/.claude/settings.json" || true
  [ "$status" -eq 0 ]
  jq -e 'has("sandbox") | not' "$f"
  grep -F "unreadable:$wt/.claude/settings.json" "$log"
}

@test "sandbox: a sandboxed launcher drops npm publish tokens" {
  local id wt
  id="$(new_task --backend hc:claude)"
  wt="$(cr worktree "$id")"
  run bash -c '
    source "$1/lib/core.sh"
    source "$1/lib/session.sh"
    load_config
    id="$2"
    wt="$3"
    meta_set "$id" sandboxed 1
    f="$(write_launcher "$id" "$wt" echo hi)"
    grep -q "unset NPM_TOKEN NODE_AUTH_TOKEN" "$f" || { echo "missing unset in $f"; exit 1; }
    meta_set_json "$id" sandboxed ""
    f2="$(write_launcher "$id" "$wt" echo hi)"
    if grep -q "unset NPM_TOKEN NODE_AUTH_TOKEN" "$f2"; then echo "unset present when not sandboxed"; exit 1; fi
    grep -q "unset NPM_TOKEN NODE_AUTH_TOKEN" "$1/lib/backends/headless.sh"
    grep -q "unset NPM_TOKEN NODE_AUTH_TOKEN" "$1/lib/backends/herdr.sh"
    n="$(awk "/second_mate_clear_env/,/spawn_detached/" "$1/lib/backends/headless.sh" | grep -c "export CHARTROOM_HOME=")"
    [ "$n" -eq 2 ]
  ' bash "$REPO_ROOT" "$id" "$wt"
  [ "$status" -eq 0 ]
}

@test "guest: a resolved sandbox mode is prefixed only onto the dispatch" {
  source "$REPO_ROOT/lib/guest.sh"
  # shellcheck disable=SC2317
  guest_run() { printf 'mode=%s checked=%s brain=%s domains=%s cmd=%s\n' "${CHARTROOM_CLAUDE_SANDBOX-}" "${CHARTROOM_CLAUDE_SANDBOX_CHECKED-}" "${CHARTROOM_SANDBOX_ALLOW_DOMAINS_FROM_BRAIN-<unset>}" "${CHARTROOM_SANDBOX_ALLOW_DOMAINS-<unset>}" "$*"; }
  [ "$(guest_apply_sandbox '{"claude_sandbox":"on"}' demo t1)" = "mode=on checked=1 brain=<unset> domains=<unset> cmd=demo dispatch t1" ]
  [ "$(guest_apply_sandbox '{"claude_sandbox":"off","sandbox_allow_domains":"none"}' demo t1)" = "mode=off checked=1 brain=1 domains=none cmd=demo dispatch t1" ]
  [ "$(guest_apply_sandbox '{"sandbox_allow_domains":""}' demo t1)" = "mode= checked= brain=1 domains= cmd=demo dispatch t1" ]
  [ "$(guest_apply_sandbox '{}' demo t1)" = "mode= checked= brain=<unset> domains=<unset> cmd=demo dispatch t1" ]
  [ -z "${CHARTROOM_CLAUDE_SANDBOX-}" ]
  [ -z "${CHARTROOM_SANDBOX_ALLOW_DOMAINS-}" ]
  [ -z "${CHARTROOM_SANDBOX_ALLOW_DOMAINS_FROM_BRAIN-}" ]
}

@test "guest: auto falls back when Claude settings widen the sandbox" {
  local id wt meta log f empty
  id="$(new_task --backend hc:claude)"
  wt="$(cr worktree "$id")"
  empty="$BATS_TEST_TMPDIR/empty-claude"
  mkdir -p "$wt/.claude" "$empty"
  printf '%s\n' '{"permissions":{"allow":["WebFetch(domain:docs.example.com)"]}}' >"$wt/.claude/settings.json"
  meta="$CHARTROOM_HOME/tasks/$id/meta.json"
  log="$CHARTROOM_HOME/tasks/$id/events.log"
  f="$CHARTROOM_HOME/tasks/$id/claude-settings.json"
  run env CLAUDE_CONFIG_DIR="$empty" bash -c '
    source "$1/lib/core.sh"
    source "$1/lib/agents.sh"
    source "$1/lib/guest.sh"
    CR_BIN="$2"
    load_config
    id="$3"
    guest_run() {
      load_config
      claude_sandbox_gate "$3" || return 1
      claude_settings_file "$3" headless >/dev/null || return 1
      printf "argv:wrote\n"
    }
    guest_apply_sandbox "{\"claude_sandbox\":\"on\",\"claude_sandbox_requested\":\"auto\",\"sandbox_allow_domains\":\"\"}" home "$id"
  ' bash "$REPO_ROOT" "$CHARTROOM" "$id"
  [ "$status" -eq 0 ]
  [[ "$output" == *"argv:wrote"* ]]
  jq -e 'has("sandbox") | not' "$f"
  [ "$(jq -r '.sandboxed // empty' "$meta")" = "" ]
  grep -F "note: Claude settings widen the sandbox ($wt/.claude/settings.json)" "$log"
  [ "$(grep -c 'widen the sandbox' "$log")" -eq 1 ]
  [ -z "${CHARTROOM_CLAUDE_SANDBOX_PROBE-}" ]
  rm -f "$f"
  run env CLAUDE_CONFIG_DIR="$empty" bash -c '
    source "$1/lib/core.sh"
    source "$1/lib/agents.sh"
    source "$1/lib/guest.sh"
    CR_BIN="$2"
    load_config
    id="$3"
    guest_run() {
      load_config
      claude_sandbox_gate "$3" || return 1
      claude_settings_file "$3" headless >/dev/null || return 1
      printf "argv:wrote\n"
    }
    guest_apply_sandbox "{\"claude_sandbox\":\"on\",\"claude_sandbox_requested\":\"on\",\"sandbox_allow_domains\":\"\"}" home "$id"
  ' bash "$REPO_ROOT" "$CHARTROOM" "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"widen the sandbox"* ]]
  [[ "$output" != *"argv:wrote"* ]]
  [ "$(jq -r '.sandboxed // empty' "$meta")" = "" ]
  [ "$(grep -c 'widen the sandbox' "$log")" -eq 1 ]
}

@test "node payload: claude_sandbox is on, off or null, and on refuses a probe that is not ok" {
  id="$(new_task --backend node:claude)"
  printf 'home=%s\n' "$CHARTROOM_HOME" >"$BATS_TEST_TMPDIR/homes"
  did=n-aaaaaaaaaaaa
  export CHARTROOM_FLEET_DIR="$BATS_TEST_TMPDIR/fleet"
  mkdir -p "$CHARTROOM_FLEET_DIR/devices"
  jq -n --arg id "$did" '{id:$id, name:"box", aliases:[], host:"box", enrolled:"2026-01-01T00:00:00Z"}' >"$CHARTROOM_FLEET_DIR/devices/$did.json"
  printf '%s\n' '{"last_seen":1,"version":"0","protocol":1,"caps":["dispatch"],"probe":"probe_schema\t1\nsandbox\tok\n"}' >"$CHARTROOM_FLEET_DIR/devices/$did.seen.json"
  set_meta "$id" '.node = "n-aaaaaaaaaaaa" | .node_backend = "hc:claude"'
  run bash -c '
    set -euo pipefail
    CR_ROOT="$1"; CR_BIN="$2"; id="$3"; did="$4"
    source "$CR_ROOT/lib/core.sh"
    source "$CR_ROOT/lib/agents.sh"
    source "$CR_ROOT/lib/homes.sh"
    source "$CR_ROOT/lib/nodes.sh"
    source "$CR_ROOT/lib/fleet.sh"
    source "$CR_ROOT/lib/place.sh"
    source "$CR_ROOT/lib/guest.sh"
    source "$CR_ROOT/lib/env.sh"
    source "$CR_ROOT/lib/backends/node.sh"
    export CHARTROOM_SANDBOX_ALLOW_DOMAINS=extra.example
    load_config
    on="$(node_payload "$id" 1 0 "{\"repos\":[],\"prefix\":\"\"}" on | jq -r .claude_sandbox)"
    domains="$(node_payload "$id" 1 0 "{\"repos\":[],\"prefix\":\"\"}" on | jq -r .sandbox_allow_domains)"
    off="$(node_payload "$id" 1 0 "{\"repos\":[],\"prefix\":\"\"}" off | jq -r .claude_sandbox)"
    empty="$(node_payload "$id" 1 0 "{\"repos\":[],\"prefix\":\"\"}" | jq -r .claude_sandbox)"
    reqempty="$(node_payload "$id" 1 0 "{\"repos\":[],\"prefix\":\"\"}" on | jq -r .claude_sandbox_requested)"
    reqauto="$(node_payload "$id" 1 0 "{\"repos\":[],\"prefix\":\"\"}" on auto | jq -c "{cs:.claude_sandbox, req:.claude_sandbox_requested}")"
    resolved="$(claude_sandbox_resolved "$did")"
    printf "on=%s off=%s empty=%s resolved=%s domains=%s\n" "$on" "$off" "$empty" "$resolved" "$domains"
    printf "reqempty=%s reqauto=%s\n" "$reqempty" "$reqauto"
    export CHARTROOM_CLAUDE_SANDBOX=on
    load_config
    jq -n "{last_seen:1, version:\"0\", protocol:1, caps:[\"dispatch\"], probe:\"probe_schema\\t1\\nsandbox\\tno\\tmissing\\n\"}" >"$CHARTROOM_FLEET_DIR/devices/$did.seen.json"
    NODE_REFUSED=""
    node_launch "$id" "" claude
    printf "refused=%s attempt=%s\n" "$NODE_REFUSED" "$(meta "$id" node_attempt)"
  ' bash "$REPO_ROOT" "$CHARTROOM" "$id" "$did"
  [ "$status" -eq 0 ]
  [[ "$output" == *"on=on off=off empty=null resolved=on domains=extra.example"* ]]
  [[ "$output" == *"reqempty=null"* ]]
  [[ "$output" == *'reqauto={"cs":"on","req":"auto"}'* ]]
  [[ "$output" == *"refused=Claude's OS sandbox is required"* ]]
  [[ "$output" == *"attempt="* ]]
  [[ "$output" != *"attempt=1"* ]]
}

@test "sandbox: on a node, a worker may write its own task folder under ~/.local, and no other task's" {
  # where lib/guest.sh keeps a brain's tasks on a device: a home of its own under the state folder
  export XDG_STATE_HOME="$HOME/.local/state" CHARTROOM_HOME="$HOME/.local/state/chartroom/node/guests/demo"
  export CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/empty-claude"; mkdir -p "$CLAUDE_CONFIG_DIR"
  cr init >/dev/null
  id="$(new_task --backend headless:claude)"; other="$(new_task --backend headless:claude)"
  cr worktree "$id" >/dev/null
  CHARTROOM_GUEST=1 CHARTROOM_CLAUDE_SANDBOX=on CHARTROOM_CLAUDE_SANDBOX_CHECKED=1 \
    bash -c "source '$REPO_ROOT/lib/core.sh'; source '$REPO_ROOT/lib/agents.sh'; CR_BIN='$CHARTROOM'; load_config; claude_settings_file '$id' headless" >/dev/null
  jq -e --arg td "$CHARTROOM_HOME/tasks/$id" --arg other "$CHARTROOM_HOME/tasks/$other" --arg tasks "$CHARTROOM_HOME/tasks" --arg home "$CHARTROOM_HOME" '
    def covers($f): any(.[]; . as $p | $f == $p or ($f | startswith($p + "/")));
    .sandbox.filesystem
    | (.allowWrite | index($td)) != null
    and (.denyWrite | covers($td + "/pr-body.md") | not) and (.denyWrite | covers($td + "/report.md") | not)
    and (.denyRead | covers($td + "/pr-body.md") | not)
    and (.denyWrite | covers($td + "/meta.json"))
    and (.allowWrite | index($other)) == null and (.allowWrite | index($tasks)) == null and (.allowWrite | index($home)) == null' \
    "$CHARTROOM_HOME/tasks/$id/claude-settings.json"
}
