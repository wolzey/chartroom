#!/usr/bin/env bats
# Devices (lib/fleet.sh, lib/device.sh, the device routes in lib/app/server.py): a device enrols
# with a one-time code and pushes heartbeats; the brain never reaches it. These run the real app
# server on 127.0.0.1 and a device in a second HOME. No real keychain, launchd or hardware id
# (test_helper: the token goes to a 0600 file, the test runs the agent itself). Needs python3, curl.

load test_helper

setup() {
  common_setup
  PY="$(type -P python3 || true)"
  [[ -n "$PY" ]] || skip "python3 not available"
  link_tool "$PY" python3
  export CHARTROOM="$REPO_ROOT/bin/chartroom"
  export CHARTROOM_TAILSCALE=none CHARTROOM_MACHINE_NAME=studio CHARTROOM_NODES=none
  printf 'CHARTROOM_APP_USER=owner@example.com\n' >"$CHARTROOM_CONFIG"
  cr init >/dev/null; cr homes add acme "$CHARTROOM_HOME" >/dev/null
  FLEET="$BATS_TEST_TMPDIR/fleet" # beside the config file, as the app server's own state
  DEV="$BATS_TEST_TMPDIR/dev"; mkdir -p "$DEV/home"; : >"$DEV/config"
  # three machines whose use the tests set: this one, and the two devices
  use_fake sysctl vm_stat
  fake_use "$BATS_TEST_TMPDIR/fake-brain" "$XDG_STATE_HOME" 20 30; export FAKE_NODE_DIR="$BATS_TEST_TMPDIR/fake-brain"
  fake_use "$BATS_TEST_TMPDIR/fake-dev" "$DEV/state" 5 10
  fake_use "$BATS_TEST_TMPDIR/fake-dev2" "$BATS_TEST_TMPDIR/dev2/state" 5 10
  DEV2="$BATS_TEST_TMPDIR/dev2"; mkdir -p "$DEV2/home"; : >"$DEV2/config"
}

# A process and everything under it (an agent, its long-poll loop, the launchd stand-in's loop):
# nothing a test starts may outlive it (another suite's sweep would count it).
kill_tree_of() {
  local c
  for c in $(ps -A -o pid=,ppid= | awk -v p="$1" '$2 == p {print $1}'); do kill_tree_of "$c"; done
  kill "$1" 2>/dev/null || true
}
teardown() {
  local p
  for p in ${AGENTS:-} \
    "$(jq -r '.pid // empty' "$DEV/state/chartroom/device/agent.json" 2>/dev/null || true)" \
    "$(jq -r '.pid // empty' "$DEV2/state/chartroom/device/agent.json" 2>/dev/null || true)"; do
    [[ -z "$p" ]] || kill_tree_of "$p"
  done
  cr app stop >/dev/null 2>&1 || true
}

start() {
  run cr app serve --daemon --port 0
  [ "$status" -eq 0 ]
  PORT="$(awk '{print $2}' "$BATS_TEST_TMPDIR/app.pid")"
  URL="http://127.0.0.1:$PORT"
}
# the device: its own HOME, config and state; same chartroom
dev() { HOME="$DEV/home" XDG_STATE_HOME="$DEV/state" CHARTROOM_CONFIG="$DEV/config" CHARTROOM_NODE_CONFIG="$DEV/node" \
  CHARTROOM_HOME="$DEV/nohome" CHARTROOM_MACHINE_NAME=m3 FAKE_NODE_DIR="$BATS_TEST_TMPDIR/fake-dev" "${DEVBIN:-$CHARTROOM}" "$@" 3>&-; }
# a second device (its own hardware)
dev2() { HOME="$DEV2/home" XDG_STATE_HOME="$DEV2/state" CHARTROOM_CONFIG="$DEV2/config" CHARTROOM_NODE_CONFIG="$DEV2/node" \
  CHARTROOM_HOME="$DEV2/nohome" CHARTROOM_MACHINE_NAME=m5 FAKE_NODE_DIR="$BATS_TEST_TMPDIR/fake-dev2" CHARTROOM_HW_UUID=test-hw-0002 "$CHARTROOM" "$@" 3>&-; }
agent() { # the device's agent in the background, a heartbeat a second (as launchd would run it)
  ( CHARTROOM_DEVICE_HEARTBEAT=1 dev device run >/dev/null 2>&1 ) 3>&- &
  AGENTS="${AGENTS:-} $!"
}
until_true() { local i; for i in $(seq 1 "${2:-120}"); do eval "$1" && return 0; sleep 0.25; done; return 1; }
code_of() { sed -n 's/^enrolment code[^:]*: \([A-Z0-9]\{5\}-[A-Z0-9]\{5\}\) .*/\1/p' <<<"$1"; }
new_code() { local out; out="$(cr node add "$@")"; code_of "$out"; }
dev_id() { sed -n 's/^CHARTROOM_DEVICE_ID=//p' "$DEV/home/.config/chartroom/device"; }
token() { cat "$DEV/state/chartroom/device/token"; }
beat() { # <token> <id> [extra json] -> HTTP code; body in $BATS_TEST_TMPDIR/body
  local x="${3:-}"; [[ -n "$x" ]] || x='{}'
  curl -s -o "$BATS_TEST_TMPDIR/body" -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
    ${1:+-H "Authorization: Bearer $1"} -d "$(jq -cn --arg id "$2" --argjson x "$x" '{id: $id, protocol: 1, probe: ""} + $x')" "$URL/api/v1/device/heartbeat"
}
sha() { if command -v sha256sum >/dev/null; then sha256sum | awk '{print $1}'; else shasum -a 256 | awk '{print $1}'; fi; }
joined() { # enrols the device as m3 and answers one heartbeat
  start
  run dev device join "$URL" "$(new_code --name m3)"
  echo "$output"
  [ "$status" -eq 0 ]
  dev device run --once
}

@test "join: a code works once; used, wrong or expired it is refused; the device then reports" {
  start
  c="$(new_code --name m3)"
  [[ "$c" =~ ^[A-Z0-9]{5}-[A-Z0-9]{5}$ ]]
  # the code itself is never stored, only its hash
  ! grep -rq "${c//-/}" "$FLEET"
  run dev device join "$URL" "$c"
  [ "$status" -eq 0 ]
  [[ "$output" == *"joined $URL as m3 (n-"* ]]
  [ -n "$(find "$DEV/state/chartroom/device/token" -perm 600)" ]
  # the brain keeps the token's hash only
  id="$(dev_id)"
  [ "$(jq -r .token_sha256 "$FLEET/devices/$id.json")" = "$(printf '%s' "$(token)" | sha)" ]
  ! grep -rq "$(token)" "$FLEET"
  run dev device join "$URL" "$c"
  [ "$status" -ne 0 ]
  [[ "$output" == *"used already, expired, or never issued"* ]]
  run dev device join "$URL" "AAAAA-BBBBB"
  [ "$status" -ne 0 ]
  c="$(new_code)"; f="$(ls "$FLEET"/codes/*.json)"
  jq '.expires = 1' "$f" >"$f.x" && mv "$f.x" "$f"
  run curl -s -X POST -H 'Content-Type: application/json' \
    -d "$(jq -cn --arg c "$c" '{code: $c, id: "n-0123456789ab", host: "other", hw_uuid: "hw-2", protocol: 1}')" "$URL/api/v1/device/join"
  [[ "$output" == *"expired"* ]]
  run dev device run --once
  [ "$status" -eq 0 ]
  run cr nodes --json
  jq -e '.nodes[] | select(.machine == "m3") | .via == "heartbeat" and .contact == "ok" and .device.status == "online" and (.cores != null)' <<<"$output"
  run dev device status
  [[ "$output" == *"joined $URL as m3"* ]]
  [[ "$output" == *"last: ok at"* ]]
  # the code can come on stdin instead, off the command line
  run dev device join "$URL" - <<<"$(new_code --replace m3)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"as m3 (n-"* ]]
}

@test "token scope: device routes open by the token alone; it opens nothing else" {
  joined
  id="$(dev_id)"; t="$(token)"
  [ "$(beat "$t" "$id")" = 200 ]
  jq -e '.ok and .name == "m3" and .rotate == false' "$BATS_TEST_TMPDIR/body"
  [ "$(beat "" "$id")" = 401 ]
  [ "$(beat "$(printf '%064d' 0)" "$id")" = 401 ]
  # another device's id with this token
  [ "$(beat "$t" "n-0123456789ab")" = 401 ]
  # the owner's Tailscale login does not stand in for a token on a device route
  run curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -H 'Tailscale-User-Login: owner@example.com' \
    -d "{\"id\":\"$id\",\"protocol\":1}" "$URL/api/v1/device/heartbeat"
  [ "$output" = 401 ]
  # and a device token does not open the app
  run curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $t" "$URL/api/v1/state"
  [ "$output" = 403 ]
  run curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -H 'X-Chartroom-App: 1' -H "Authorization: Bearer $t" \
    -d '{"text":"hi"}' "$URL/api/v1/homes/acme/tell"
  [ "$output" = 403 ]
  # a device on another protocol is told to update
  [ "$(beat "$t" "$id" '{"protocol": 2}')" = 409 ]
  [ "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{}' "$URL/api/v1/device/nope")" = 404 ]
}

@test "revoke: the next heartbeat gets 401, the agent stops, nothing on the device is touched" {
  joined
  before="$(cat "$DEV/node")"
  run cr node revoke m3
  [ "$status" -eq 0 ]
  [[ "$output" == *"revoked m3"* ]]
  run dev device run --once
  [ "$status" -eq 1 ]
  jq -e '.state == "revoked"' "$DEV/state/chartroom/device/agent.json"
  grep -q 'the brain revoked this device' "$DEV/state/chartroom/device/agent.log"
  [ "$(cat "$DEV/node")" = "$before" ]
  [ -f "$DEV/state/chartroom/device/token" ]
  run cr nodes --json
  jq -e '.nodes[] | select(.machine == "m3") | .contact == "revoked"' <<<"$output"
  # the agent's own exit is 0 under launchd, so KeepAlive (SuccessfulExit=false) leaves it stopped
  grep -q 'return $(( once ? 1 : 0 ))' "$REPO_ROOT/lib/device.sh"
}

@test "rotate: a new token on the next heartbeat; the old one keeps working 10 minutes" {
  joined
  old="$(token)"; id="$(dev_id)"
  cr node rotate m3
  [ "$(beat "$old" "$id")" = 200 ]
  jq -e '.rotate == true' "$BATS_TEST_TMPDIR/body"
  dev device run --once
  new="$(token)"
  [ "$new" != "$old" ]
  [[ "$new" =~ ^[0-9a-f]{64}$ ]]
  jq -e '.rotate == false' "$FLEET/devices/$id.json"
  [ "$(beat "$new" "$id")" = 200 ]
  [ "$(beat "$old" "$id")" = 200 ]
  # once its 10 minutes are up, the old one is refused
  jq '.prev_until = 1' "$FLEET/devices/$id.json" >"$BATS_TEST_TMPDIR/d" && mv "$BATS_TEST_TMPDIR/d" "$FLEET/devices/$id.json"
  [ "$(beat "$old" "$id")" = 401 ]
  [ "$(beat "$new" "$id")" = 200 ]
}

@test "status: online, stale, lost; the brain's own downtime is never held against a device" {
  joined
  id="$(dev_id)"; s="$FLEET/devices/$id.seen.json"; now="$(date +%s)"; read -r pid _ <"$FLEET/endpoint"
  st() { cr fleet devices --json | jq -r '.[0].status'; }
  [ "$(st)" = online ]
  seen() { jq --argjson t "$1" '.last_seen = $t' "$s" >"$s.x" && mv "$s.x" "$s"; }
  up() { echo "$pid $1" >"$FLEET/endpoint"; }
  up $((now - 7200))
  seen $((now - 60)); [ "$(st)" = stale ]
  seen $((now - 700)); [ "$(st)" = lost ]
  # the endpoint came back a minute ago after 40 minutes down: the device last spoke before that
  seen $((now - 2460)); up $((now - 60)); [ "$(st)" = stale ]
  # ... and has not spoken in the 11 minutes the endpoint has been up since
  up $((now - 660)); [ "$(st)" = lost ]
  # the endpoint is not running: nothing can be heard, so nothing is called lost
  echo "999999 $now" >"$FLEET/endpoint"; [ "$(st)" = unknown ]
  run cr nodes --json
  jq -e '.nodes[] | select(.machine == "m3") | .contact == "unknown"' <<<"$output"
  run cr doctor
  [[ "$output" == *"fleet:    1 device(s): m3 unknown"* ]]
  [[ "$output" == *"the app server is not running"* ]]
  CHARTROOM_NODE_LOST_MINUTES=0 run cr fleet devices --json
  [ "$status" -ne 0 ]
}

@test "enrolment: one entry per machine; a second is refused naming the first, unless it replaces it" {
  joined
  id="$(dev_id)"
  # the same machine again (a new node id, the same hardware)
  sed -i.bak '/CHARTROOM_NODE_ID/d' "$DEV/node"
  run dev device join "$URL" "$(new_code --name m3b)"
  [ "$status" -ne 0 ]
  [[ "$output" == *"already enrolled as m3 ($id)"* ]]
  [[ "$output" == *"node add --replace $id"* ]]
  run dev device join "$URL" "$(new_code --replace m3)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"as m3 (n-"* ]]
  [ "$(dev_id)" != "$id" ]
  jq -e --arg n "$(dev_id)" '.revoked != null and .replaced_by == $n' "$FLEET/devices/$id.json"
  # a name is one device's
  run cr node add --name m3
  [ "$status" -ne 0 ]
  [[ "$output" == *"already called 'm3'"* ]]
  run cr node add --name 'no spaces'
  [ "$status" -ne 0 ]
}

@test "rename keeps the old name as an alias, and an ssh row of either name is not probed too" {
  use_fake ssh
  joined
  run cr node rename m3 m3-mini
  [ "$status" -eq 0 ]
  dev device run --once
  grep -q '^CHARTROOM_DEVICE_NAME=m3-mini$' "$DEV/home/.config/chartroom/device"
  export CHARTROOM_NODES="m3 other" FAKE_SSH_DIR="$BATS_TEST_TMPDIR/ssh"; mkdir -p "$FAKE_SSH_DIR"
  run cr nodes --json
  jq -e '[.nodes[].machine] == ["studio", "other", "m3-mini"]' <<<"$output"
  ! grep -q '^m3 ' "$FAKE_SSH_DIR/calls.log"
  run cr nodes --ssh --json
  jq -e '[.nodes[].machine] == ["studio", "m3", "other"] and all(.nodes[]; .via != "heartbeat")' <<<"$output"
  run cr nodes
  [[ "$output" == *"m3-mini"*"online "* ]]
}

@test "app fleet: a device's row comes from its heartbeat, with its status and age" {
  joined
  run cr app fleet --json
  [ "$status" -eq 0 ]
  jq -e '.machines[] | select(.name == "m3") | .source == "heartbeat" and .device.status == "online" and .state != "down" and (.load | length) == 3' <<<"$output"
  id="$(dev_id)"; s="$FLEET/devices/$id.seen.json"
  jq '.last_seen -= 120' "$s" >"$s.x" && mv "$s.x" "$s"
  run cr app fleet --json
  jq -e '.machines[] | select(.name == "m3") | .state == "degraded" and (.failing[0] | startswith("no heartbeat for 1"))' <<<"$output"
}

@test "joins: ten wrong codes in a minute, then the route refuses for the rest of it" {
  start
  for i in $(seq 1 10); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
      -d '{"code":"AAAAABBBBB","id":"n-0123456789ab","host":"x","hw_uuid":"h","protocol":1}' "$URL/api/v1/device/join")" = 401 ]
  done
  [ "$(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
    -d "$(jq -cn --arg c "$(new_code)" '{code: $c, id: "n-0123456789ab", host: "x", hw_uuid: "h", protocol: 1}')" "$URL/api/v1/device/join")" = 429 ]
}

@test "node init: a node id minted once and kept across --force; device join adds one to an old node file" {
  export CHARTROOM_NODE_CONFIG="$BATS_TEST_TMPDIR/n/node"
  cr node init >/dev/null
  id="$(sed -n 's/^CHARTROOM_NODE_ID=//p' "$CHARTROOM_NODE_CONFIG")"
  [[ "$id" =~ ^n-[0-9a-f]{12}$ ]]
  cr node init --force --cpu 33 >/dev/null
  [ "$(sed -n 's/^CHARTROOM_NODE_ID=//p' "$CHARTROOM_NODE_CONFIG")" = "$id" ]
  grep -q '^CHARTROOM_NODE_CPU_BUDGET=33$' "$CHARTROOM_NODE_CONFIG"
  # a node file from before ids: join appends one and changes nothing else
  start
  printf 'CHARTROOM_NODE_MAX_WORKERS=6\nCHARTROOM_NODE_ACCEPT=on\n' >"$DEV/node"
  dev device join "$URL" "$(new_code)" >/dev/null
  [ "$(head -2 "$DEV/node")" = "$(printf 'CHARTROOM_NODE_MAX_WORKERS=6\nCHARTROOM_NODE_ACCEPT=on')" ]
  grep -q "^CHARTROOM_NODE_ID=$(dev_id)\$" "$DEV/node"
}

@test "device join refuses a brain it cannot reach or a URL that is not https; leave forgets the token" {
  run dev device join "http://example.com" "AAAAA-BBBBB"
  [ "$status" -ne 0 ]
  [[ "$output" == *"https://"* ]]
  run dev device join "http://127.0.0.1:9" "AAAAA-BBBBB"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot reach the brain"* ]]
  joined
  run dev device leave
  [ "$status" -eq 0 ]
  [[ "$output" == *"chartroom node revoke m3"* ]]
  [ ! -e "$DEV/state/chartroom/device/token" ]
  [ ! -e "$DEV/home/.config/chartroom/device" ]
  run dev device status
  [[ "$output" == *"not joined"* ]]
}

@test "keychain: the token goes in through stdin, is read back, survives a rotate, and leave deletes it" {
  use_fake security
  export CHARTROOM_KEYCHAIN="$BIN/security" FAKE_KEYCHAIN_DIR="$BATS_TEST_TMPDIR/kc"
  joined
  id="$(dev_id)"
  grep -q '^CHARTROOM_DEVICE_TOKEN_STORE=keychain$' "$DEV/home/.config/chartroom/device"
  t="$(cat "$FAKE_KEYCHAIN_DIR/chartroom-device/$id")"
  [[ "$t" =~ ^[0-9a-f]{64}$ ]]
  [ ! -e "$DEV/state/chartroom/device/token" ]
  ! grep -q "$t" "$FAKE_LOG" "$DEV/state/chartroom/device/agent.log"
  cr node rotate m3
  dev device run --once
  [ "$(cat "$FAKE_KEYCHAIN_DIR/chartroom-device/$id")" != "$t" ]
  [ ! -e "$FAKE_KEYCHAIN_DIR/chartroom-device/$id.next" ]
  dev device run --once
  run dev device leave
  [ "$status" -eq 0 ]
  [[ "$output" == *"left: the agent is stopped"* ]]
  [ ! -e "$FAKE_KEYCHAIN_DIR/chartroom-device/$id" ]
}

@test "keychain: one that refuses (an ssh session's) leaves the token in a 0600 file, and says so" {
  use_fake security
  export CHARTROOM_KEYCHAIN="$BIN/security" FAKE_KEYCHAIN_DIR="$BATS_TEST_TMPDIR/kc"
  mkdir -p "$FAKE_KEYCHAIN_DIR"; touch "$FAKE_KEYCHAIN_DIR/refuse"
  joined
  grep -q '^CHARTROOM_DEVICE_TOKEN_STORE=file$' "$DEV/home/.config/chartroom/device"
  [ -n "$(find "$DEV/state/chartroom/device/token" -perm 600)" ]
  grep -q 'the keychain refused the token (security: SecKeychainItemCreateFromContent: User interaction is not allowed.)' "$DEV/state/chartroom/device/agent.log"
}

@test "commands: a round trip by long-poll; expired and unknown ones; only a device's own to answer" {
  joined
  agent
  run cr node ping m3
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == "pong from m3 at "* ]]
  id="$(dev_id)"; q="$FLEET/queue/$id"
  # an unknown command is answered, not run
  c="c-$(date +%s)000-aaaaaa"; echo '{"type":"frobnicate","payload":{}}' >"$q/$c.json"
  until_true '[ -f "$FLEET/results/$c.json" ]'
  jq -e '.rc == 2 and (.err | contains("does not know the command"))' "$FLEET/results/$c.json"
  # a command whose ttl ran out before the device took it is answered "expired" and never runs
  c="c-$(date +%s)001-bbbbbb"; echo '{"type":"ping","payload":{},"expires":1}' >"$q/$c.json"
  until_true '[ -f "$FLEET/results/$c.json" ]'
  jq -e '.rc == 124 and (.err | contains("expired"))' "$FLEET/results/$c.json"
  ! grep -q "command ping ($c)" "$DEV/state/chartroom/device/agent.log"
  # another device cannot answer this device's command
  dev2 device join "$URL" "$(new_code --name m5)" >/dev/null
  t2="$(cat "$DEV2/state/chartroom/device/token")"; id2="$(sed -n 's/^CHARTROOM_DEVICE_ID=//p' "$DEV2/home/.config/chartroom/device")"
  c="c-$(date +%s)002-cccccc"; mkdir -p "$BATS_TEST_TMPDIR/hold"; echo '{"type":"ping","payload":{}}' >"$BATS_TEST_TMPDIR/hold/$c.json"
  mv "$BATS_TEST_TMPDIR/hold/$c.json" "$q/"
  run curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -H "Authorization: Bearer $t2" \
    -d "{\"id\":\"$id2\",\"protocol\":1,\"cmd\":\"$c\",\"rc\":0,\"out\":\"forged\"}" "$URL/api/v1/device/result"
  [ "$output" = 404 ]
  until_true '[ -f "$FLEET/results/$c.json" ]'
  ! grep -q forged "$FLEET/results/$c.json"
  # and its long-poll never hands it another device's commands
  run curl -s -X POST -H 'Content-Type: application/json' -H "Authorization: Bearer $t2" -d "{\"id\":\"$id2\",\"protocol\":1,\"wait\":0}" "$URL/api/v1/device/commands"
  [ "$(jq '.commands | length' <<<"$output")" = 0 ]
}

@test "node update: a device fast-forwards to the brain's commit over the connection and restarts onto it" {
  type -P rsync >/dev/null || skip "rsync not available"
  T="$BATS_TEST_TMPDIR"
  rsync -a --exclude .git "$REPO_ROOT/" "$T/src/"
  git -C "$T/src" init -q; git -C "$T/src" add -A; git -C "$T/src" commit -qm c1
  git clone -q --bare "$T/src" "$T/origin.git"
  git clone -q "$T/origin.git" "$T/devroot"; git clone -q "$T/origin.git" "$T/brainroot"
  git -C "$T/brainroot" commit -q --allow-empty -m c2; git -C "$T/brainroot" push -q origin HEAD:main
  export CHARTROOM="$T/brainroot/bin/chartroom" DEVBIN="$T/devroot/bin/chartroom"
  joined
  # launchd's part: an agent that exits 75 is started again
  ( while :; do rc=0; CHARTROOM_DEVICE_HEARTBEAT=1 dev device run >/dev/null 2>&1 || rc=$?; [ "$rc" -eq 75 ] || break; done ) 3>&- &
  AGENTS="$!"
  c1="$(git -C "$T/devroot" rev-parse HEAD)"; c2="$(git -C "$T/brainroot" rev-parse HEAD)"
  until_true '[ "$(cr fleet devices --json | jq -r ".[0].rev")" = "$c1" ]'
  run cr node update m3
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"m3: updated ${c1:0:7} -> ${c2:0:7}"* ]]
  [[ "$output" == *"m3: its agent restarted and reports ${c2:0:7}"* ]]
  [ "$(git -C "$T/devroot" rev-parse HEAD)" = "$c2" ]
  grep -q "restarting onto chartroom ${c2:0:7}" "$DEV/state/chartroom/device/agent.log"
  run cr node update m3
  [[ "$output" == "m3: already at ${c2:0:7}" ]]
  # a commit the device's origin does not have is refused, and the device stays where it is
  git -C "$T/brainroot" commit -q --allow-empty -m c3
  run cr node update m3
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not on this machine's origin/main"* ]]
  [ "$(git -C "$T/devroot" rev-parse HEAD)" = "$c2" ]
}

# A pinned task end to end, the device's worker the stub agent on the command runner (the suite
# has no real hc): the device's checkout is a clone of the brain's at another path.
pinned_setup() {
  export CHARTROOM_NODE_BACKENDS='hc:claude|hc:codex|command' CHARTROOM_COMMAND="$STUB {id}" CHARTROOM_PROJECT_ROOTS="$BATS_TEST_TMPDIR"
  git clone -q "$PROJECT" "$BATS_TEST_TMPDIR/devproj"
  export CHARTROOM_GUEST_PROJECT_MAP="$PROJECT:$BATS_TEST_TMPDIR/devproj"
  joined
  agent
  until_true 'cr fleet devices --json | jq -e ".[0].caps | index(\"dispatch\")" >/dev/null'
  ID="$(new_task --backend command --node m3 2>/dev/null)"
  jq -e '.node != null and .backend == "node:command" and .node_backend == "command"' "$CHARTROOM_HOME/tasks/$ID/meta.json"
}
ev_has() { grep -q -- "$1" "$CHARTROOM_HOME/tasks/$ID/events.log"; }

@test "pinned: dispatch runs it on the device; its events come back; a steer reaches it; close brings the record home" {
  export STUB_MODE=decision
  pinned_setup
  run cr dispatch "$ID"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"the worker runs on m3 (attempt 1)"* ]]
  # (no worktree here: it is made on the device)
  [ -z "$(jq -r '.worktree // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
  [ -n "$(jq -r '.worktree // ""' "$DEV/state/chartroom/node/guests/acme/tasks/$ID/meta.json")" ]
  until_true 'ev_has " decision: pick A or B"'
  ev_has " note: dispatched via command"
  # the brain reads its liveness from the device's heartbeat, and shows where it runs
  until_true '[ "$(cr status --json | jq -r --arg i "$ID" ".[] | select(.id == \$i) | .live")" != unknown ]'
  cr status --json | jq -c --arg i "$ID" '.[] | select(.id == $i) | {machine, state, live}'
  cr status --json | jq -e --arg i "$ID" '.[] | select(.id == $i) | (.machine == "m3") and (.state | test("decision|needs|blocked"))'
  run cr steer "$ID" "A, please"
  echo "$output"
  [ "$status" -eq 0 ]
  until_true 'ev_has " done: finished after steer: A, please"'
  ev_has " steered: A, please"
  until_true '[ -f "$CHARTROOM_HOME/tasks/$ID/report.md" ]'
  grep -q 'steer: A, please' "$CHARTROOM_HOME/tasks/$ID/report.md"
  # each line once, however often it was pushed
  [ "$(grep -c ' done: finished after steer' "$CHARTROOM_HOME/tasks/$ID/events.log")" = 1 ]
  run cr peek "$ID"
  [[ "$output" == *"== on m3: online"* ]]
  # the brain's own loops take a remote task in their stride
  run cr watch --once --timeout 3
  echo "watch: $status $output"
  [[ "$status" -eq 0 || "$status" -eq 124 ]]
  [[ "$output" != *"command not found"* ]]
  run cr sweep --json
  [ "$status" -eq 0 ]
  run cr board
  [ "$status" -eq 0 ]
  run cr close "$ID"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"m3: "*"closed $ID"* ]]
  [[ "$output" == *"closed $ID" ]]
  [ -n "$(jq -r '.closed // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
  [ ! -e "$FLEET/tasks/acme/$ID.json" ]
  [ -n "$(jq -r '.closed // ""' "$DEV/state/chartroom/node/guests/acme/tasks/$ID/meta.json")" ]
}

@test "pinned close: the branch comes home by bundle first, and the device's copy goes only once the brain holds it" {
  export STUB_MODE=done STUB_COMMIT=1
  pinned_setup
  cr dispatch "$ID" >/dev/null
  until_true 'ev_has " done: stub finished"'
  b="$(jq -r .branch "$CHARTROOM_HOME/tasks/$ID/meta.json")"
  tip="$(git -C "$BATS_TEST_TMPDIR/devproj" rev-parse "refs/heads/$b")"
  ! git -C "$PROJECT" rev-parse --verify --quiet "refs/heads/$b"
  run cr close "$ID"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"branch $b is on this machine at ${tip:0:12} (from m3)"* ]]
  # (here the device's origin is the brain's checkout, so its own landed rule already finds it
  # there; on a real device its origin is the forge and the copy goes because the brain holds it)
  [[ "$output" == *"m3: branch $b deleted"* ]]
  [ "$(git -C "$PROJECT" rev-parse "refs/heads/$b")" = "$tip" ]
  ! git -C "$BATS_TEST_TMPDIR/devproj" rev-parse --verify --quiet "refs/heads/$b"
  # here it is unlanded work, so it is kept
  [[ "$output" == *"branch $b kept"* ]]
  ev_has " note: branch $b fetched from m3 at ${tip:0:12}"
}

@test "pinned: a push for a task not this device's, or a line only the brain writes, is refused" {
  export STUB_MODE=silent
  pinned_setup
  cr dispatch "$ID" >/dev/null
  t2() { curl -s -o "$BATS_TEST_TMPDIR/body" -w '%{http_code}' -X POST -H 'Content-Type: application/json' -H "Authorization: Bearer $1" -d "$2" "$URL/api/v1/device/$3"; }
  id="$(dev_id)"; t="$(token)"
  dev2 device join "$URL" "$(new_code --name m5)" >/dev/null
  tok2="$(cat "$DEV2/state/chartroom/device/token")"; id2="$(sed -n 's/^CHARTROOM_DEVICE_ID=//p' "$DEV2/home/.config/chartroom/device")"
  body() { jq -cn --arg d "$1" --arg t "$ID" --argjson a "$2" --argjson l "$3" '{id: $d, protocol: 1, home: "acme", task: $t, attempt: $a, offset: 9999, lines: $l}'; }
  # another device, and this device at another attempt
  [ "$(t2 "$tok2" "$(body "$id2" 1 '[]')" events)" = 403 ]
  [ "$(t2 "$t" "$(body "$id" 2 '[]')" events)" = 403 ]
  # a file other than report.md / plan.md
  [ "$(t2 "$t" "$(jq -cn --arg d "$id" --arg t "$ID" '{id: $d, protocol: 1, home: "acme", task: $t, attempt: 1, name: "meta.json", content: "{}"}')" files)" = 400 ]
  # an accept or a close in a pushed line is dropped; a worker's line is kept
  off="$(jq -r '.node_off' "$CHARTROOM_HOME/tasks/$ID/meta.json")"
  l="$(jq -cn '["2026-01-01T00:00:00Z note: accepted", "2026-01-01T00:00:01Z note: closed", "2026-01-01T00:00:02Z progress: real line"]')"
  [ "$(t2 "$t" "$(jq -cn --arg d "$id" --arg t "$ID" --argjson o "$off" --argjson l "$l" '{id: $d, protocol: 1, home: "acme", task: $t, attempt: 1, offset: $o, lines: $l}')" events)" = 200 ]
  ev_has "progress: real line"
  ! ev_has "2026-01-01T00:00:00Z note: accepted"
  ! ev_has "2026-01-01T00:00:01Z note: closed"
  # a device older than the brain still pushes permission cards: taken (200) and dropped, nothing written
  [ "$(t2 "$t" "$(jq -cn --arg d "$id" --arg t "$ID" '{id: $d, protocol: 1, home: "acme", task: $t, attempt: 1, cards: {"p-1234.answer": {"answer": "once"}, "../x": {}}}')" permits)" = 200 ]
  [ ! -e "$CHARTROOM_HOME/permits" ]
  ! ev_has "permit:"
}

@test "pinned: a card file left on the device by the retired broker is never sent to the brain" {
  export STUB_MODE=silent
  pinned_setup
  cr dispatch "$ID" >/dev/null
  g="$DEV/state/chartroom/node/guests/acme/permits/$ID"; mkdir -p "$g"
  now="$(date +%s)"
  jq -cn --arg t "$ID" --argjson now "$now" '{id: "p-abcd", task: $t, created: ($now | todate), created_epoch: $now, expires_epoch: ($now + 900),
    event: "permission", blocking: true, tool: "Bash", input: {command: "make deploy"}, sig: "0123456789ab", desc: "run make deploy",
    cwd: "", why: "", rule: "ask", reason: "a deploy", pattern: "Bash(make deploy)"}' >"$g/p-abcd.json"
  # the device goes on pushing the task's events; the card stays where it lies
  printf '%s progress: still at work\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$DEV/state/chartroom/node/guests/acme/tasks/$ID/events.log"
  until_true 'ev_has "progress: still at work"' 40
  [ ! -e "$CHARTROOM_HOME/permits" ]
  ! ev_has "permit:"
  [ "$(cr status --json | jq -r --arg id "$ID" '.[] | select(.id == $id) | .state')" != decision ]
  [ ! -e "$g/p-abcd.answer.json" ]
}

@test "pinned: a dispatch the device refuses is a failed event; the task still closes; a revoked device's task closes here" {
  export STUB_MODE=silent
  pinned_setup
  # a project outside the device's roots (read from its node file at each dispatch)
  sed -i.bak "s|^CHARTROOM_NODE_PROJECT_ROOTS=.*|CHARTROOM_NODE_PROJECT_ROOTS=$BATS_TEST_TMPDIR/elsewhere|" "$DEV/node"; mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  run cr dispatch "$ID"
  echo "$output"
  [ "$status" -ne 0 ]
  [[ "$output" == *"did not start a worker"* || "$output" == *"failed"* ]]
  ev_has " failed: the dispatch on m3 did not start a worker: "
  run cr close "$ID"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"m3 has nothing of $ID"* ]]
  [[ "$(grep ' failed: ' "$CHARTROOM_HOME/tasks/$ID/events.log")" == *"outside this node's project roots"* ]]
  # a task on a device that is then revoked
  mv "$DEV/node.bak" "$DEV/node"
  id2="$(new_task --backend command --node m3 2>/dev/null)"
  cr dispatch "$id2" >/dev/null
  cr node revoke m3 >/dev/null
  run cr close "$id2"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"m3 is revoked: the record closes here"* ]]
}

# A project with a remote both machines have a checkout of (its URL stands for a local bare).
placed_setup() { # [agent heartbeat seconds]
  export CHARTROOM_NODE_BACKENDS='hc:claude|hc:codex|command' CHARTROOM_COMMAND="$STUB {id}" CHARTROOM_PROJECT_ROOTS="$BATS_TEST_TMPDIR"
  git clone -q --bare "$PROJECT" "$BATS_TEST_TMPDIR/origin.git"
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$BATS_TEST_TMPDIR/origin.git.insteadOf" GIT_CONFIG_VALUE_0=https://git.example/acme/proj
  git -C "$PROJECT" remote add origin https://git.example/acme/proj; git -C "$PROJECT" fetch -q origin; git -C "$PROJECT" remote set-head origin main
  git clone -q https://git.example/acme/proj "$BATS_TEST_TMPDIR/devproj"
  export CHARTROOM_GUEST_PROJECT_MAP="$PROJECT:$BATS_TEST_TMPDIR/devproj"
  cr node init --cpu 80 --mem 75 --battery allow --project-roots "$BATS_TEST_TMPDIR" >/dev/null
  joined
  ( CHARTROOM_DEVICE_HEARTBEAT="${1:-1}" dev device run >/dev/null 2>&1 ) 3>&- &
  AGENTS="${AGENTS:-} $!"
  until_true 'cr fleet devices --json | jq -e ".[0].caps | index(\"place\")" >/dev/null'
  # (the agent's own first heartbeat, after the one join made)
  until_true '[ "$(grep -c "heartbeat ok" "$DEV/state/chartroom/device/agent.log")" -ge 2 ]'
}

@test "placed: a ship task nobody pinned runs on the device with room, its files with it, and its branch comes home at close" {
  export STUB_COMMIT=1
  placed_setup
  mkdir -p "$CHARTROOM_HOME/drafts"; echo "the plan" >"$CHARTROOM_HOME/drafts/plan.md"
  ID="$(new_task --backend command 2>/dev/null)"
  perl -0pi -e "s|Please do the thing\\.|Read $CHARTROOM_HOME/drafts/plan.md first.|" "$CHARTROOM_HOME/tasks/$ID/brief.md"
  run cr dispatch "$ID"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"placed on m3: studio: cpu 20% of 80%, memory 30% of 75%; m3: cpu 5% of 50%"* || "$output" == *"placed on m3: studio: cpu 20% of 80%, memory 30% of 75%; m3: cpu 5% of 80%"* ]]
  [[ "$output" == *"the worker runs on m3 (attempt 1)"* ]]
  G="$DEV/state/chartroom/node/guests/acme/tasks/$ID"
  grep -q "Read $G/brain/drafts/plan.md first." "$G/brief.md"
  [ "$(cat "$G/brain/drafts/plan.md")" = "the plan" ]
  [ ! -w "$G/brain/drafts/plan.md" ]; grep -q "## Files of the brain's home" "$G/brief.md"
  until_true 'ev_has " done: stub finished"'
  cr status --json | jq -e --arg i "$ID" '.[] | select(.id == $i) | .machine == "m3"'
  # its branch is read there before it comes home, read-only
  run cr git "$ID" log --oneline -1
  echo "$output"
  [[ "$output" == *"feat: stub change"* ]]
  run cr git "$ID" commit -m x
  [ "$status" -ne 0 ]
  [[ "$output" == *"read-only"* ]]
  run cr close "$ID"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"is on this machine at"*"(from m3)"* ]]
  git -C "$PROJECT" show "refs/heads/$(jq -r .branch "$CHARTROOM_HOME/tasks/$ID/meta.json"):stub.txt"
}

@test "placed: the home's files a brief names are brought up to date on the device with each steer" {
  export STUB_MODE=decision
  placed_setup
  mkdir -p "$CHARTROOM_HOME/tasks/lane-1234"; echo "first" >"$CHARTROOM_HOME/tasks/lane-1234/report.md"
  ID="$(new_task --backend command 2>/dev/null)"
  perl -0pi -e "s|Please do the thing\\.|Read tasks/lane-1234/report.md.|" "$CHARTROOM_HOME/tasks/$ID/brief.md"
  cr dispatch "$ID" >/dev/null
  G="$DEV/state/chartroom/node/guests/acme/tasks/$ID"
  until_true 'ev_has " decision: pick A or B"'
  [ "$(cat "$G/brain/tasks/lane-1234/report.md")" = first ]
  echo "second" >"$CHARTROOM_HOME/tasks/lane-1234/report.md"
  run cr steer "$ID" "A, please"; echo "$output"; [ "$status" -eq 0 ]
  [ "$(cat "$G/brain/tasks/lane-1234/report.md")" = second ]
}

@test "placed: the device checks its own limits when it takes the work, with what it uses then, and the next node takes it" {
  export CHARTROOM_NODE_STALE_SECONDS=300
  placed_setup 200
  # it cannot read its own memory any more: it does not guess
  mv "$BATS_TEST_TMPDIR/fake-dev/vm_stat" "$BATS_TEST_TMPDIR/vm_stat.off"
  ID="$(new_task --backend command 2>/dev/null)"
  run cr dispatch "$ID"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"m3 did not take it: its CPU or memory use could not be read"* ]]
  mv "$BATS_TEST_TMPDIR/vm_stat.off" "$BATS_TEST_TMPDIR/fake-dev/vm_stat"
  # it has filled up since its last heartbeat
  fake_use "$BATS_TEST_TMPDIR/fake-dev" "$DEV/state" 97 10
  ID="$(new_task --backend command 2>/dev/null)"
  run cr dispatch "$ID"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"placed on m3"*"m3 did not take it: cpu 97% in use, its limit is"* ]]
  [ -z "$(jq -r '.node // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
  [ -d "$(jq -r .worktree "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
  [ ! -e "$DEV/state/chartroom/node/guests/acme/tasks/$ID" ]
  until_true 'ev_has " done: stub finished"'
  [ "$(grep -c ' done: stub finished' "$CHARTROOM_HOME/tasks/$ID/events.log")" = 1 ]
}

@test "queue: with every machine full the task waits; the device's next heartbeat with room starts it there, with nobody dispatching" {
  export CHARTROOM_NODE_STALE_SECONDS=300
  fake_use "$BATS_TEST_TMPDIR/fake-brain" "$XDG_STATE_HOME" 97 30
  placed_setup 1
  fake_use "$BATS_TEST_TMPDIR/fake-dev" "$DEV/state" 97 10
  until_true 'jq -r .probe "$FLEET/devices/$(dev_id).seen.json" | grep -q "^cpu_use.97"'
  ID="$(new_task --backend command 2>/dev/null)"
  run cr dispatch "$ID"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "queued: $ID waits for a machine (first in line): no machine has room."* ]]
  [ -f "$FLEET/queued/acme.$ID.json" ]
  # heartbeats keep coming, with no room in them: it waits, and its record stays as it is
  sleep 4
  [ -z "$(jq -r '.dispatched // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
  [ "$(grep -c ' note: queued: ' "$CHARTROOM_HOME/tasks/$ID/events.log")" = 1 ]
  # the device has room: its heartbeat brings a pass, and the pass starts the worker there
  fake_use "$BATS_TEST_TMPDIR/fake-dev" "$DEV/state" 5 10
  until_true 'ev_has " done: stub finished"' 240
  [ "$(jq -r .node "$CHARTROOM_HOME/tasks/$ID/meta.json")" = "$(dev_id)" ]
  ev_has " note: left the queue after" && ev_has " note: placed on m3"
  [ ! -e "$FLEET/queued/acme.$ID.json" ] && [ -z "$(jq -r '.queued // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
  [ "$(grep -c ' done: stub finished' "$CHARTROOM_HOME/tasks/$ID/events.log")" = 1 ]
}

@test "queue: a pinned task its device refuses for room, as it takes the work, waits for that device and starts there on a later pass" {
  export CHARTROOM_NODE_STALE_SECONDS=300
  placed_setup 200
  # it has filled up since its last heartbeat, which still says it has room
  fake_use "$BATS_TEST_TMPDIR/fake-dev" "$DEV/state" 97 10
  ID="$(new_task --backend command --node m3 2>/dev/null)"
  run cr dispatch "$ID"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"queued: $ID waits for a machine (first in line): m3 has no room (pinned). m3: cpu 97% in use, its limit is"* ]]
  [ -z "$(jq -r '.dispatched // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ] && [ -f "$FLEET/queued/acme.$ID.json" ]
  [ "$(cr status --json | jq -r --arg i "$ID" '.[] | select(.id == $i) | .state')" = queued ]
  ! ev_has " failed: "
  [ ! -e "$DEV/state/chartroom/node/guests/acme/tasks/$ID" ]
  # refused again on the next pass: it keeps its place and nothing is made there
  cr queue drain --force
  [ -f "$FLEET/queued/acme.$ID.json" ] && [ "$(grep -c ' note: queued: ' "$CHARTROOM_HOME/tasks/$ID/events.log")" = 1 ]
  fake_use "$BATS_TEST_TMPDIR/fake-dev" "$DEV/state" 5 10
  cr queue drain --force
  until_true 'ev_has " done: stub finished"' 240
  [ "$(jq -r .node "$CHARTROOM_HOME/tasks/$ID/meta.json")" = "$(dev_id)" ]
  [ ! -e "$FLEET/queued/acme.$ID.json" ] && ev_has " note: left the queue after"
  [ "$(grep -c ' done: stub finished' "$CHARTROOM_HOME/tasks/$ID/events.log")" = 1 ]
}

# A project on GitHub (a local bare stands for it) that the device has no checkout of, and a device
# that may clone: its roots are its own, and it has a gh that is signed in.
clone_setup() {
  export CHARTROOM_NODE_BACKENDS='hc:claude|hc:codex|command' CHARTROOM_COMMAND="$STUB {id}" CHARTROOM_PROJECT_ROOTS="$BATS_TEST_TMPDIR/brain-roots"
  export CHARTROOM_NODE_STALE_SECONDS=300 CHARTROOM_NODE_PREP_WAIT="${1:-60}"
  git clone -q --bare "$PROJECT" "$BATS_TEST_TMPDIR/origin.git"
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.$BATS_TEST_TMPDIR/origin.git.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/acme/proj.git
  git -C "$PROJECT" remote add origin git@github.com:Acme/Proj.git
  git -C "$PROJECT" config remote.origin.pushurl https://github.com/acme/proj.git
  git -C "$PROJECT" fetch -q https://github.com/acme/proj.git '+refs/heads/*:refs/remotes/origin/*'; git -C "$PROJECT" remote set-head origin main
  printf '#!/usr/bin/env bash\nexit 0\n' >"$BIN/gh"; chmod +x "$BIN/gh"
  cr node init --cpu 80 --mem 75 --battery allow --project-roots "$BATS_TEST_TMPDIR/brain-roots" >/dev/null
  ROOT="$DEV/roots"; mkdir -p "$ROOT"; ROOT="$(cd "$ROOT" && pwd -P)"
  dev node init --cpu 80 --mem 75 --battery allow --project-roots "$ROOT" >/dev/null
  joined; agent
  until_true 'cr fleet devices --json | jq -e ".[0].caps | index(\"clone\")" >/dev/null'
  PN="$(basename "$PROJECT")"; CLONE="$ROOT/acme/proj"; G="$DEV/state/chartroom/node/guests/acme"
}
clones() { cr node limits m3 --clone "$1" >/dev/null; until_true "[ \"\$(cr nodes --json | jq -r '.nodes[] | select(.machine == \"m3\") | .budgets.clone // \"off\"')\" = $1 ]"; }
setup_is() { sed -i.bak "/^- $PN:/d" "$CHARTROOM_HOME/projects.md"; printf -- '- %s: base=main; setup=%s; notes=x\n' "$PN" "$1" >>"$CHARTROOM_HOME/projects.md"; }

# a setup that goes on until the test says, then exits <rc> (a script: ; parts the fields of projects.md)
slow_setup() {
  printf 'touch %s/started\nwhile [ ! -e %s/go ]; do sleep 0.2; done\nexit %s\n' "$BATS_TEST_TMPDIR" "$BATS_TEST_TMPDIR" "$1" >"$BATS_TEST_TMPDIR/slow.sh"
  setup_is "bash $BATS_TEST_TMPDIR/slow.sh"
}

@test "setup: the repo's own way when the brain names none; never a symlink, never a server; none for a person's checkout" {
  d="$BATS_TEST_TMPDIR/repo"; git init -q "$d"
  setup_of() { bash -c 'CR_ROOT="$1"; source "$1/lib/core.sh" >/dev/null 2>&1 || true; login_path() { printf %s "$BIN"; }; eval "$(sed -n "/^guest_login_path() {/p;/^guest_setup_command() {/,/^}/p" "$1/lib/guest.sh")"; guest_setup_command "$2" "${3:-}"' _ "$REPO_ROOT" "$d" "${1:-}"; }
  [ "$(setup_of)" = "" ]
  [ "$(setup_of "make ready")" = "make ready" ]
  echo '{}' >"$d/package.json"; : >"$d/pnpm-lock.yaml"; : >"$d/go.mod"
  [ "$(setup_of)" = "pnpm install --frozen-lockfile && go mod download" ]
  printf '#!/bin/sh\n' >"$BIN/corepack"; chmod +x "$BIN/corepack"; [ "$(setup_of)" = "corepack pnpm install --frozen-lockfile && go mod download" ]
  # pinned tools, where there is mise: they first, and everything under them
  echo 'nodejs 24' >"$d/.tool-versions"; printf '#!/bin/sh\n' >"$BIN/mise"; chmod +x "$BIN/mise"
  [ "$(setup_of)" = "mise install && mise exec -- pnpm install --frozen-lockfile && mise exec -- go mod download" ]
  # bin/setup stands for all of it, but not one that is another program by that name
  mkdir "$d/bin"; printf '#!/bin/sh\n' >"$d/bin/rails-command"; chmod +x "$d/bin/rails-command"; ln -s rails-command "$d/bin/setup"
  [[ "$(setup_of)" == *"pnpm install"* ]]
  rm "$d/bin/setup"; printf '#!/bin/sh\n# --skip-server: no server\n' >"$d/bin/setup"; chmod +x "$d/bin/setup"
  [ "$(setup_of)" = "mise install && mise exec -- bin/setup --skip-server" ]
}

@test "clone: a device that may clones the project, runs its setup once, and the worker starts there with its paths" {
  clone_setup
  ID="$(new_task --backend command 2>/dev/null)"
  # off at first: no checkout, no work
  run cr dispatch "$ID" --dry-run
  echo "$output"; [[ "$output" == "$ID would run here"*"m3: "*"(no checkout of github.com/acme/proj)"* ]]
  run cr node limits m3 --clone on
  echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *"; clones a project it has no checkout of" ]]
  grep -qx CHARTROOM_NODE_CLONE=on "$DEV/node"
  clones on; [[ "$(cr node limits | grep '^m3')" == *"yes (clones)" ]]
  setup_is "echo \$CHARTROOM_HOME:\$PWD >>$BATS_TEST_TMPDIR/setups"
  run cr dispatch "$ID" --dry-run
  echo "$output"; [[ "$output" == "$ID would run on m3."*"(it would clone github.com/acme/proj)"* ]]
  perl -0pi -e "s|Please do the thing\\.|Look in $PROJECT/README.md and $PROJECT-else, then $CHARTROOM is the helper.|" "$CHARTROOM_HOME/tasks/$ID/brief.md"
  sed -i.bak "s|$CHARTROOM|/elsewhere/bin/chartroom|" "$CHARTROOM_HOME/tasks/$ID/brief.md"
  run cr dispatch "$ID"
  echo "$output"; [ "$status" -eq 0 ]
  [[ "$output" == *"placed on m3"*"the worker runs on m3 (attempt 1)"* ]]
  ev_has " note: m3 clones github.com/acme/proj and sets it up first"
  until_true 'ev_has " done: stub finished"'
  [ "$(git -C "$CLONE" config chartroom.cloned)" = true ]
  [ "$(git -C "$CLONE" config remote.origin.url)" = https://github.com/acme/proj.git ]
  [ "$(git -C "$CLONE" config --get-all credential.https://github.com.helper | tail -1)" = "!$BIN/gh auth git-credential" ]
  [ ! -e "$ROOT/.chartroom-clone" ]
  # the setup ran there, as the repo's own program: with none of chartroom's settings
  [ "$(cat "$BATS_TEST_TMPDIR/setups")" = ":$CLONE" ]
  # the worktree is the clone's, and the brief's paths are this machine's
  [ "$(git -C "$(jq -r .worktree "$G/tasks/$ID/meta.json")" rev-parse --git-common-dir)" = "$CLONE/.git" ]
  grep -q "Look in $CLONE/README.md and $PROJECT-else, then" "$G/tasks/$ID/brief.md"
  grep -q '^## This machine' "$G/tasks/$ID/brief.md"; grep -q 'no `.env` file' "$G/tasks/$ID/brief.md"
  # the hold counts as any other once the worker is there
  [ "$(jq -r '.until // "none"' "$FLEET/placed/acme.$ID.json")" = none ]
  # the next task: the same clone, its setup not again; a changed command, again
  ID2="$(new_task --backend command --node m3 2>/dev/null)"; run cr dispatch "$ID2"; echo "$output"; [ "$status" -eq 0 ]
  until_true '[ -n "$(jq -r ".worktree // \"\"" "$G/tasks/$ID2/meta.json" 2>/dev/null)" ]'
  [ "$(wc -l <"$BATS_TEST_TMPDIR/setups" | tr -d ' ')" = 1 ]
  setup_is "echo again >>$BATS_TEST_TMPDIR/setups"
  ID3="$(new_task --backend command --node m3 2>/dev/null)"; run cr dispatch "$ID3"; [ "$status" -eq 0 ]
  until_true '[ "$(tail -1 "$BATS_TEST_TMPDIR/setups")" = again ]'
  # the same dispatch again (its answer lost) finds the worker before it looks at a setup, even one that
  # would fail now: a refusal here would have the brain start a second worker elsewhere
  setup_is false
  p="$(jq -c --argjson r "$(jq -cn --arg p "$PROJECT" '[{remote: "github.com/acme/proj", path: $p, tilde: "", there: ""}]')" --arg id "$ID" --arg h "$CHARTROOM_HOME" \
    '{home: "acme", id: $id, kind: .kind, backend: "command", base: .base_sha, branch: .branch, attempt: 1, brain_home: $h, repos: $r, prefix: "", setup: "false", brief: "x"}' "$CHARTROOM_HOME/tasks/$ID/meta.json")"
  cid="c-1700000000000-abcdef"; mkdir -p "$FLEET/queue/$(dev_id)"
  jq -cn --arg c "$cid" --argjson p "$p" '{id: $c, type: "dispatch", payload: $p, at: "x", expires: null}' >"$FLEET/queue/$(dev_id)/$cid.json"
  until_true '[ -f "$FLEET/results/$cid.json" ]'
  jq -c . "$FLEET/results/$cid.json"; [ "$(jq -r '"\(.rc) \(.out)"' "$FLEET/results/$cid.json" | tr -d '\n')" = "0 already dispatched here (attempt 1)" ]
  # its branch comes home from the clone as from any checkout
  run cr close "$ID"; echo "$output"; [ "$status" -eq 0 ]
}

@test "clone: a setup that fails refuses the task, which goes to the next machine; not tried there again for a while, but for a pin" {
  clone_setup
  clones on
  setup_is "echo no database here >&2 && exit 3"
  ID="$(new_task --backend command 2>/dev/null)"
  run cr dispatch "$ID"
  echo "$output"; [ "$status" -eq 0 ]
  [[ "$output" == *"m3 did not take it: the setup of github.com/acme/proj (echo no database here >&2 && exit 3) failed (exit 3): no database here"* ]]
  [ -z "$(jq -r '.node // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
  [ ! -e "$G/tasks/$ID" ]
  until_true 'ev_has " done: stub finished"'
}

@test "clone: a clone or a setup under way holds up no other command, and a late failure places the task again by itself" {
  clone_setup 1
  clones on
  slow_setup 1
  ID="$(new_task --backend command 2>/dev/null)"
  run cr dispatch "$ID"
  echo "$output"; [ "$status" -eq 0 ]
  [[ "$output" == *"m3 clones github.com/acme/proj and sets it up first; the worker starts after that"* ]]
  until_true '[ -e "$BATS_TEST_TMPDIR/started" ]'
  run cr node ping m3
  echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *"pong from m3"* ]]
  # it counts on m3 until it starts, however long that takes
  [ "$(jq -r '.node + " " + ((.until - .at) | tostring)' "$FLEET/placed/acme.$ID.json")" = "$(dev_id) 2700" ]
  touch "$BATS_TEST_TMPDIR/go"
  until_true '[ -n "$(ls "$FLEET/results" 2>/dev/null)" ]'
  cr watch --once --timeout 2 >/dev/null 2>&1 || true
  until_true 'ev_has " done: stub finished"'
  ev_has " note: m3 did not take it: the setup of github.com/acme/proj ("
  ev_has "it is placed again"
  [ -z "$(jq -r '.node // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
  ! ev_has " failed: "
  # not tried there again for a while, and the reason is said; a pin is the commander's word
  ID="$(new_task --backend command 2>/dev/null)"
  run cr dispatch "$ID" --dry-run
  echo "$output"; [[ "$output" == "$ID would run here"*"m3: "*"the setup of github.com/acme/proj ("*"min ago)"* ]]
  run env CHARTROOM_PREP_RETRY_SECONDS=0 "$CHARTROOM" dispatch "$ID" --dry-run
  [[ "$output" == "$ID would run on m3."* ]]
  setup_is true
  ID="$(new_task --backend command --node m3 2>/dev/null)"
  cr dispatch "$ID" >/dev/null
  until_true 'ev_has " done: stub finished"'
}

@test "clone: a close while the project is being prepared cancels it; nothing is started" {
  clone_setup 1
  clones on
  slow_setup 0
  ID="$(new_task --backend command 2>/dev/null)"
  cr dispatch "$ID" >/dev/null
  until_true '[ -e "$BATS_TEST_TMPDIR/started" ]'
  run cr close "$ID"
  echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *"m3 has nothing of $ID"* ]]
  touch "$BATS_TEST_TMPDIR/go"
  until_true '[ ! -e "$G/.prep/$ID" ]'
  sleep 2
  [ ! -e "$G/tasks/$ID" ]; [ ! -e "$FLEET/placed/acme.$ID.json" ]
  [ -z "$(ls "$FLEET/results" "$FLEET/queue/$(dev_id)" 2>/dev/null | grep json || true)" ]
}

@test "clone: only github.com, only where nothing is in the way, never over a person's checkout; a failure leaves nothing" {
  clone_setup
  clones on
  # something else is where the clone would go
  mkdir -p "$CLONE"; echo mine >"$CLONE/mine"
  ID="$(new_task --backend command 2>/dev/null)"
  run cr dispatch "$ID"
  echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *"m3 did not take it: $CLONE is there, and is not a checkout of github.com/acme/proj"* ]]
  [ "$(ls "$CLONE")" = mine ]
  rm -r "$CLONE" "$FLEET/prep"
  # GitHub does not give it
  mv "$BATS_TEST_TMPDIR/origin.git" "$BATS_TEST_TMPDIR/away.git"
  ID="$(new_task --backend command 2>/dev/null)"
  run cr dispatch "$ID"
  echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *"m3 did not take it: could not clone github.com/acme/proj: "* ]]
  [ ! -e "$CLONE" ]; [ ! -e "$ROOT/.chartroom-clone" ]
  mv "$BATS_TEST_TMPDIR/away.git" "$BATS_TEST_TMPDIR/origin.git"; rm -r "$FLEET/prep"
  # what is asked of it is checked there too, whatever the brain says
  for r in gitlab.com/acme/proj github.com/acme/.. github.com/-x/proj github.com/acme/proj/../../x --upload-pack=x/y/z; do
    run bash -c 'eval "$(sed -n "/^CR_CLONE_RE=/p;/^guest_clone() {/,/^}/p" "$1")"; guest_clone "$2"' _ "$REPO_ROOT/lib/guest.sh" "$r"
    echo "$r: $output"; [ "$status" -eq 7 ]; [[ "$output" == *"clones from github.com only"* ]]
  done
  # a person's own checkout there is used as it is: not marked, not pulled, its setup not run
  git clone -q https://github.com/acme/proj.git "$ROOT/mine"; head="$(git -C "$ROOT/mine" rev-parse HEAD)"
  setup_is "touch $BATS_TEST_TMPDIR/setup-ran"
  git -C "$PROJECT" commit -q --allow-empty -m newer; git -C "$PROJECT" push -q https://github.com/acme/proj.git HEAD:main
  git -C "$PROJECT" fetch -q https://github.com/acme/proj.git '+refs/heads/*:refs/remotes/origin/*'
  until_true 'jq -r .probe "$FLEET/devices/$(dev_id).seen.json" | grep -q "/roots/mine"' || { jq -r .probe "$FLEET/devices/$(dev_id).seen.json" | grep -E "checkout|budget"; tail -5 "$DEV/state/chartroom/device/agent.log"; false; }
  ID="$(new_task --backend command 2>/dev/null)"
  run cr dispatch "$ID"
  echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *"the worker runs on m3"* ]]
  until_true 'ev_has " done: stub finished"'
  [ "$(git -C "$(jq -r .worktree "$G/tasks/$ID/meta.json")" rev-parse --git-common-dir)" = "$ROOT/mine/.git" ]
  [ -z "$(git -C "$ROOT/mine" config chartroom.cloned)" ]; [ "$(git -C "$ROOT/mine" rev-parse HEAD)" = "$head" ]
  [ ! -e "$BATS_TEST_TMPDIR/setup-ran" ]; [ ! -e "$CLONE" ]
  ! grep -q '^## This machine' "$G/tasks/$ID/brief.md"
}

@test "node prepare: a repo is cloned there and set up now, ahead of any task; a failure says why, and a success clears the pause" {
  clone_setup
  run cr node prepare m3 acme/proj; [ "$status" -ne 0 ]; [[ "$output" == *"does not clone"* ]]
  clones on
  setup_is "echo no database here >&2 && exit 3"
  run cr node prepare m3 acme/proj; echo "$output"; [ "$status" -ne 0 ]
  [[ "$output" == *"m3: github.com/acme/proj is not ready: the setup of github.com/acme/proj (echo no database here >&2 && exit 3) failed (exit 3): no database here"* ]]
  [ -n "$(ls "$FLEET/prep" 2>/dev/null)" ]
  setup_is "touch $BATS_TEST_TMPDIR/prepared"
  run cr node prepare m3 acme/proj; echo "$output"; [ "$status" -eq 0 ]
  [[ "$output" == *"m3: github.com/acme/proj: ready at $CLONE, set up (touch $BATS_TEST_TMPDIR/prepared)"* ]]
  [ -e "$BATS_TEST_TMPDIR/prepared" ]; [ -z "$(ls "$FLEET/prep" 2>/dev/null)" ]
  # the next task goes straight to it, and its setup is not run again
  rm "$BATS_TEST_TMPDIR/prepared"
  ID="$(new_task --backend command 2>/dev/null)"; run cr dispatch "$ID"; echo "$output"; [ "$status" -eq 0 ]
  [[ "$output" == *"the worker runs on m3"* ]]; until_true 'ev_has " done: stub finished"'
  [ ! -e "$BATS_TEST_TMPDIR/prepared" ]
  # a person's own checkout is reported, never set up
  git clone -q https://github.com/acme/proj.git "$ROOT/acme2" && git -C "$ROOT/acme2" remote set-url origin https://github.com/acme/other.git
  run cr node prepare m3 acme/other; echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *"ready at $ROOT/acme2 (a checkout of a person's own"* ]]
}

@test "recall: a task placed on a device comes back with its record and branch, and runs here pinned; stop during a clone cancels it" {
  export STUB_MODE=decision
  placed_setup
  ID="$(new_task --backend command 2>/dev/null)"
  cr dispatch "$ID" >/dev/null
  until_true 'ev_has " decision: pick A or B"'
  # a commit of its own there, which comes home with it
  wt="$(jq -r .worktree "$DEV/state/chartroom/node/guests/acme/tasks/$ID/meta.json")"
  echo x >"$wt/recalled.txt"; git -C "$wt" add recalled.txt; git -C "$wt" -c user.name=t -c user.email=t@t commit -qm "feat: made there"
  run cr recall "$ID"; echo "$output"; [ "$status" -eq 0 ]
  [[ "$output" == *"recalled $ID from m3: it is not dispatched now"* ]]
  [[ "$output" == *"is on this machine at"*"(from m3)"* ]]
  [ -z "$(jq -r '.dispatched // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]; [ -z "$(jq -r '.node // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
  [ -z "$(jq -r '.closed // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
  [ "$(jq -r .closed "$DEV/state/chartroom/node/guests/acme/tasks/$ID/meta.json")" != null ]
  [ ! -e "$FLEET/tasks/acme/$ID.json" ]
  ev_has " note: recalled from m3"
  # this machine's own name is here; then it runs here, from its own branch
  run cr set "$ID" node=studio; echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *"runs on this machine"* ]]
  run cr dispatch "$ID"; echo "$output"; [ "$status" -eq 0 ]
  [ -d "$(jq -r .worktree "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
  git -C "$(jq -r .worktree "$CHARTROOM_HOME/tasks/$ID/meta.json")" log --oneline | grep -q 'made there'
  run cr recall "$ID"; [ "$status" -ne 0 ]; [[ "$output" == *"runs on this machine"* ]]
  ID2="$(new_task --backend command 2>/dev/null)"; run cr set "$ID2" node=nosuch; echo "$output"; [ "$status" -ne 0 ]; [[ "$output" == *"no enrolled device is called 'nosuch'"* ]]
}

@test "close: a close the device refuses (its worker still running) leaves the record open here too" {
  export STUB_MODE=silent STUB_SLEEP=40
  placed_setup
  ID="$(new_task --backend command 2>/dev/null)"
  cr dispatch "$ID" >/dev/null
  until_true '[ -n "$(jq -r ".pid // \"\"" "$DEV/state/chartroom/node/guests/acme/tasks/$ID/meta.json" 2>/dev/null)" ]'
  run cr close "$ID"; echo "$output"
  [ "$status" -ne 0 ]; [[ "$output" == *"not closed: on m3"*"still running"* ]]
  [ -z "$(jq -r '.closed // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
  [ "$(jq -r '.closed // ""' "$DEV/state/chartroom/node/guests/acme/tasks/$ID/meta.json")" = "" ]
  cr stop "$ID" >/dev/null; until_true '( cr close "$ID" >/dev/null 2>&1 )' 60
  [ -n "$(jq -r '.closed // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]
}

@test "recall: stop or recall while the device still clones or sets up the project cancels it; nothing starts there" {
  clone_setup 1
  clones on
  slow_setup 0
  ID="$(new_task --backend command 2>/dev/null)"
  cr dispatch "$ID" >/dev/null
  until_true '[ -e "$BATS_TEST_TMPDIR/started" ]'
  run cr stop "$ID"; echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *"cancelled, and nothing was started"* ]]
  # (the setup it was running finishes: its result serves the next worker of the repo)
  touch "$BATS_TEST_TMPDIR/go"
  until_true '[ ! -e "$G/.prep/$ID" ]'
  until_true '[ -n "$(ls "$FLEET/results" 2>/dev/null)" ]'
  cr watch --once --timeout 2 >/dev/null 2>&1 || true
  until_true 'ev_has "stopped on m3 before its worker started"'
  [ -z "$(jq -r '.dispatched // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]; [ ! -e "$G/tasks/$ID" ]
  # and recall, the same
  rm -f "$BATS_TEST_TMPDIR/started" "$BATS_TEST_TMPDIR/go"; rm -rf "$FLEET/prep"
  setup_is "bash $BATS_TEST_TMPDIR/slow.sh # again"
  ID="$(new_task --backend command 2>/dev/null)"
  cr dispatch "$ID" >/dev/null
  until_true '[ -e "$BATS_TEST_TMPDIR/started" ]'
  run cr recall "$ID"; echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *"recalled $ID from m3"* ]]
  touch "$BATS_TEST_TMPDIR/go"; sleep 3
  [ -z "$(jq -r '.dispatched // ""' "$CHARTROOM_HOME/tasks/$ID/meta.json")" ]; [ ! -e "$G/tasks/$ID" ]
  # the clone stays, for later work
  [ -d "$CLONE/.git" ]
}

@test "env: a file is read line by line; production and remote databases are left out on its own machine" {
  parse() { bash -c 'eval "$(sed -n "/^env_parse() {/,/^}/p" "$1")"; env_parse "$2" "$3" "$4"' _ "$REPO_ROOT/lib/env.sh" "$@"; }
  f=$'# dev\nexport API_KEY="dev-1"\nDATABASE_URL=postgres://localhost:5432/app\nREPLICA_URL=postgres://db.example.com/app\nREDIS_URL=redis://redis:6379\nSTRIPE_KEY=sk_live_abc\nPROD_TOKEN=x\nPRODUCT_ID=7\nNODE_ENV=development\nMULTI="a\nb"\nDB_HOST=10.1.2.3\nEMPTY=\n'
  run parse keys "" "" <<<"$f"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' 'API_KEY -' 'DATABASE_URL -' 'REPLICA_URL remote database' 'REDIS_URL -' 'STRIPE_KEY production' 'PROD_TOKEN production' 'PRODUCT_ID -' 'NODE_ENV -' 'MULTI -' 'DB_HOST remote database' 'EMPTY -')" ]
  run parse file "API_KEY" "REPLICA_URL" <<<"$f"
  [[ "$output" == *"# API_KEY is left out by chartroom (dropped)"* && "$output" == *"REPLICA_URL=postgres://db.example.com/app"* ]]
  [[ "$output" == *"# STRIPE_KEY is left out by chartroom (production)"* && "$output" != *sk_live* && "$output" == *$'MULTI="a\nb"'* ]]
  run parse keys "" "" <<<$'not an assignment\n'; [ "$status" -eq 3 ]
}

# The brain owns a repo's env file, and a device clones it: the store, the trip, the copies.
env_setup() {
  clone_setup
  clones on
  cr node init --force --cpu 80 --mem 75 --battery allow --project-roots "$BATS_TEST_TMPDIR" >/dev/null
  printf '.env\n.env.*\n!.env.example\n' >"$PROJECT/.gitignore"; git -C "$PROJECT" add .gitignore; git -C "$PROJECT" commit -qm ignore
  git -C "$PROJECT" push -q https://github.com/acme/proj.git HEAD:main
  printf 'API_KEY=dev-secret-123\nDATABASE_URL=postgres://localhost/app\nLIVE_KEY=live-secret-456\n' >"$PROJECT/.env"
  chmod 644 "$PROJECT/.env" # (as a Mac's umask leaves it; the log says the mode it had)
  echo 'API_KEY=' >"$PROJECT/.env.example"; git -C "$PROJECT" add -f .env.example; git -C "$PROJECT" commit -qm ex
  printf 'X=1\n' >"$PROJECT/.env.production"
}
# the commander's own process, outside the tree of the worker that may be running this suite
cmdr() {
  local o="$BATS_TEST_TMPDIR/cmdr.$RANDOM" i
  ( ( "$CHARTROOM" "$@" >"$o.out" 2>&1; echo $? >"$o.rc" ) 3>&- & )
  for i in $(seq 1 600); do [[ -f "$o.rc" ]] && break; sleep 0.1; done
  cat "$o.out"; return "$(cat "$o.rc" 2>/dev/null || echo 1)"
}
values_nowhere() { ! grep -rqE 'dev-secret-123|live-secret-456' "$1"; }

@test "env: listed and taken only where the machine shares; the store holds no value in the clear, the log no value at all" {
  env_setup
  run cmdr env scan; echo "$output"
  [[ "$output" == *"studio: it does not share its env files"* || "$output" == *"studio: "*"does not share"* ]]
  run cmdr device share-env on; [ "$status" -eq 0 ]
  # a worker may not: there, or here
  run env CHARTROOM_TASK=x "$CHARTROOM" env scan; [ "$status" -ne 0 ]; [[ "$output" == *"a worker may not use chartroom env"* ]]
  run env CHARTROOM_TASK=x "$CHARTROOM" device share-env on; [ "$status" -ne 0 ]
  run cmdr env scan; echo "$output"
  [[ "$output" == *"github.com/acme/proj"*"studio: .env"* ]]; [[ "$output" != *".env.example"* && "$output" != *".env.production"* ]]
  run cmdr env scan acme/proj; echo "$output"
  [[ "$output" == *"studio: mode 644, changed "*", 3 keys; left out: LIVE_KEY (production)"* ]]
  values_nowhere <(printf '%s' "$output")
  run cmdr env collect acme/proj; [ "$status" -ne 0 ]; [[ "$output" == *"no owner yet"* ]]
  run cmdr env owner acme/proj here; echo "$output"; [ "$status" -eq 0 ]
  run cmdr env collect acme/proj; echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == "github.com/acme/proj: .env from studio" ]]
  values_nowhere "$FLEET"
  [ -f "$FLEET/env/.metadata_never_index" ]; [ "$(stat -c %a "$FLEET/env" 2>/dev/null || stat -f %Lp "$FLEET/env")" = 700 ]
  jq -e '.act == "collect" and .files == [{"rel": ".env", "mode": "644"}] and .from == "studio"' "$FLEET/env/log.ndjson"
  run cmdr env ls; echo "$output"; [[ "$output" == "github.com/acme/proj: owner studio, taken "*": .env" ]]
  # a device that does not share is not a source
  run cmdr env owner acme/proj m3; [ "$status" -eq 0 ]
  run cmdr env collect acme/proj; [ "$status" -ne 0 ]; [[ "$output" == *"m3: "*"does not share"* ]]
}

@test "env: a node that clones gets the files with its next worker, production left out, 0600, only into its clone; refresh, forget, revoke" {
  env_setup
  cmdr device share-env on >/dev/null; cmdr env owner acme/proj here >/dev/null; cmdr env collect acme/proj >/dev/null
  ID="$(new_task --backend command --needs env 2>/dev/null)"
  run cr dispatch "$ID" --dry-run; echo "$output"; [[ "$output" == "$ID would run on m3."* ]]
  run cr dispatch "$ID"; echo "$output"; [ "$status" -eq 0 ]
  until_true 'ev_has " done: stub finished"'
  [ "$(stat -c %a "$CLONE/.env" 2>/dev/null || stat -f %Lp "$CLONE/.env")" = 600 ]
  grep -qx 'API_KEY=dev-secret-123' "$CLONE/.env"; grep -qx '# LIVE_KEY is left out by chartroom (production)' "$CLONE/.env"; ! grep -q live-secret "$CLONE/.env"
  [ ! -e "$CLONE/.env.production" ]
  grep -q 'Its development env files are in that clone (.env)' "$G/tasks/$ID/brief.md"
  values_nowhere "$FLEET"; values_nowhere "$CHARTROOM_HOME"; values_nowhere "$DEV/state/chartroom/device"
  jq -se 'map(select(.act == "give")) | .[0].to == "m3"' "$FLEET/env/log.ndjson"
  # a changed file at its owner reaches the node on refresh
  sed -i.bak 's/dev-secret-123/dev-secret-789/' "$PROJECT/.env"; rm "$PROJECT/.env.bak"; touch -t 203001010000 "$PROJECT/.env"
  run cmdr env refresh acme/proj; echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *"given to m3"* ]]
  grep -qx 'API_KEY=dev-secret-789' "$CLONE/.env"
  # a file there that chartroom did not write is never written over
  echo 'MINE=1' >"$CLONE/.env.local"
  printf 'B=2\n' >"$PROJECT/.env.local"; touch -t 203001010001 "$PROJECT/.env.local"
  run cmdr env refresh acme/proj; echo "$output"
  grep -qx 'MINE=1' "$CLONE/.env.local"
  # forget: gone from the node and the store
  run cmdr env forget acme/proj; echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *"m3: deleted"* ]]
  [ ! -e "$CLONE/.env" ]; [ -e "$CLONE/.env.local" ]; [ ! -d "$FLEET/env/github.com+acme+proj" ]
  # revoke: told first, while its token still works
  cmdr env collect acme/proj >/dev/null; cmdr env refresh acme/proj >/dev/null || true
  ID="$(new_task --backend command --node m3 2>/dev/null)"; cr dispatch "$ID" >/dev/null; until_true '[ -f "$CLONE/.env" ]'
  run cr node revoke m3; echo "$output"; [[ "$output" == *"its env files are deleted there"* ]]
  [ ! -e "$CLONE/.env" ]
}

@test "env: a repo's registry login goes too, from the owner's npm config, only its registries' lines; the node's own ~/.npmrc is never touched" {
  env_setup
  printf '@acme:registry=https://npm.example.com/\n' >"$PROJECT/.npmrc"; git -C "$PROJECT" add .npmrc; git -C "$PROJECT" commit -qm npmrc
  git -C "$PROJECT" push -q https://github.com/acme/proj.git HEAD:main
  # the owner's (this machine's) npm user config: the registry's login, and lines of others that never go
  printf '//npm.example.com/:_authToken=npm-secret-321\n//registry.npmjs.org/:_authToken=npmjs-secret-654\ncolor=false\n' >"$HOME/.npmrc"
  # the node's own, which is never read or written
  printf 'mine=1\n' >"$DEV/home/.npmrc"
  setup_is "cp \$NPM_CONFIG_USERCONFIG $BATS_TEST_TMPDIR/npm-setup"
  cmdr device share-env on >/dev/null; cmdr env owner acme/proj here >/dev/null
  run cmdr env scan acme/proj; echo "$output"
  [[ "$output" == *"npm-login"*"studio: mode "*"1 keys"* ]]; ! grep -qE 'npm-secret|npmjs-secret' <<<"$output"
  run cmdr env scan --json; [[ "$output" == *'"npm-login"'* ]]
  run cmdr env collect acme/proj; echo "$output"; [ "$status" -eq 0 ]; [[ "$output" == *".env npm-login from studio"* || "$output" == *"npm-login .env from studio"* ]]
  ID="$(new_task --backend command 2>/dev/null)"
  run cr dispatch "$ID"; echo "$output"; [ "$status" -eq 0 ]
  until_true 'ev_has " done: stub finished"'
  [ "$(cat "$BATS_TEST_TMPDIR/npm-setup")" = "//npm.example.com/:_authToken=npm-secret-321" ]
  f="$CLONE/.git/chartroom/npmrc"
  [ "$(cat "$f")" = "//npm.example.com/:_authToken=npm-secret-321" ]
  [ "$(stat -c %a "$f" 2>/dev/null || stat -f %Lp "$f")" = 600 ]
  [ "$(cat "$DEV/home/.npmrc")" = "mine=1" ]; [ -z "$(git -C "$CLONE" status --porcelain)" ]
  grep -q "NPM_CONFIG_USERCONFIG=$f" "$G/tasks/$ID/brief.md"
  ! grep -rqE 'npm-secret|npmjs-secret' "$FLEET" "$CHARTROOM_HOME" "$DEV/state/chartroom/device"
  run cmdr env forget acme/proj; [ "$status" -eq 0 ]; [ ! -e "$f" ]; [ "$(cat "$DEV/home/.npmrc")" = "mine=1" ]
}

@test "env: a registry login that names a variable gets its value from the owner's login shell; one not set there is left out and said so" {
  env_setup
  printf '@acme:registry=https://npm.example.com/\n@other:registry=https://npm.other.example/\n' >"$PROJECT/.npmrc"; git -C "$PROJECT" add .npmrc; git -C "$PROJECT" commit -qm npmrc
  git -C "$PROJECT" push -q https://github.com/acme/proj.git HEAD:main
  printf '//npm.example.com/:_authToken=${NPM_TEST_TOKEN}\n//npm.other.example/:_authToken=${NOT_SET_TOKEN}\n' >"$HOME/.npmrc"
  # this user's login shell, where npm finds the value
  printf '#!/usr/bin/env bash\nexport NPM_TEST_TOKEN=npm-secret-999\nexec bash -c "${@: -1}"\n' >"$BATS_TEST_TMPDIR/loginsh"; chmod +x "$BATS_TEST_TMPDIR/loginsh"
  export CHARTROOM_LOGIN_SHELL="$BATS_TEST_TMPDIR/loginsh"
  setup_is "cp \$NPM_CONFIG_USERCONFIG $BATS_TEST_TMPDIR/npm-setup"
  cmdr device share-env on >/dev/null; cmdr env owner acme/proj here >/dev/null
  run cmdr env scan acme/proj; echo "$output"
  [[ "$output" == *"//npm.example.com/:_authToken from \$NPM_TEST_TOKEN"* ]]
  [[ "$output" == *"left out: //npm.other.example/:_authToken (its variable NOT_SET_TOKEN is not set in the login shell)"* ]]
  ! grep -q npm-secret <<<"$output"
  cmdr env collect acme/proj >/dev/null
  ID="$(new_task --backend command 2>/dev/null)"; cr dispatch "$ID" >/dev/null
  until_true 'ev_has " done: stub finished"'
  [ "$(cat "$BATS_TEST_TMPDIR/npm-setup")" = "//npm.example.com/:_authToken=npm-secret-999" ]
  [ "$(cat "$CLONE/.git/chartroom/npmrc")" = "//npm.example.com/:_authToken=npm-secret-999" ]
  ! grep -rq npm-secret "$FLEET" "$CHARTROOM_HOME" "$DEV/state/chartroom/device"
}

@test "env: a node revoked while it was away deletes what it was given when the brain answers it 401" {
  env_setup
  cmdr device share-env on >/dev/null; cmdr env owner acme/proj here >/dev/null; cmdr env collect acme/proj >/dev/null
  ID="$(new_task --backend command --node m3 2>/dev/null)"; cr dispatch "$ID" >/dev/null; until_true '[ -f "$CLONE/.env" ]'
  for p in $AGENTS; do kill_tree_of "$p"; done; AGENTS=""
  echo 'MINE=1' >"$CLONE/.env.local"
  run cr node revoke m3; echo "$output"; [[ "$output" == *"could not be told to delete its env files"*"rotate what it had (github.com/acme/proj)"* ]]
  [ -f "$CLONE/.env" ]
  run dev device run --once; echo "$output"
  [ ! -e "$CLONE/.env" ]; [ -e "$CLONE/.env.local" ]
  grep -q 'deletes the env files it was given' "$DEV/state/chartroom/device/agent.log"
}

@test "node limits: a device takes its limits from the brain, in its own node file, and reports them; one away takes them when back" {
  joined; agent
  until_true 'cr fleet devices --json | jq -e ".[0].caps | index(\"limits\")" >/dev/null'
  before="$(grep -vE '_(CPU|MEM)_BUDGET=' "$DEV/node")"
  run cr node limits m3 85/65
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == "m3: takes new work under cpu 85% and memory 65% in use" ]]
  grep -qx CHARTROOM_NODE_CPU_BUDGET=85 "$DEV/node"; grep -qx CHARTROOM_NODE_MEM_BUDGET=65 "$DEV/node"
  [ "$(grep -vE '_(CPU|MEM)_BUDGET=' "$DEV/node")" = "$before" ]
  until_true '[ "$(cr node limits | grep "^m3" | tr -s " ")" = "m3 5% 85% 10% 65% yes" ]'
  cr node limits m3 off; until_true 'cr node limits | grep "^m3" | grep -q "no: paused: not accepting"'; cr node limits m3 on
  run cr node limits m3 0/65
  [ "$status" -ne 0 ]
  for p in $AGENTS; do kill_tree_of "$p"; done; AGENTS=""
  until_true '[ "$(CHARTROOM_NODE_STALE_SECONDS=2 cr fleet devices --json | jq -r ".[0].status")" = stale ]'
  run env CHARTROOM_NODE_STALE_SECONDS=2 "$CHARTROOM" node limits m3 --cpu 70
  [[ "$output" == *"m3 is stale: its limits are set when it is back"* ]]
  agent
  until_true 'grep -qx CHARTROOM_NODE_CPU_BUDGET=70 "$DEV/node"'
  grep -qx CHARTROOM_NODE_MEM_BUDGET=65 "$DEV/node"
}

# ---- the automatic sweep of a device's guest homes (lib/guest.sh)
# guest <home> <verb...>: chartroom in one of the device's guest homes, as the agent runs it
guest() { local g="$DEV/state/chartroom/node/guests/$1"; shift
  HOME="$DEV/home" XDG_STATE_HOME="$DEV/state" CHARTROOM_CONFIG="$DEV/config" CHARTROOM_NODE_CONFIG="$DEV/node" \
    CHARTROOM_HOME="$g" CHARTROOM_GUEST=1 CHARTROOM_STORE=files "$CHARTROOM" "$@" 3>&-; }
# guest_task <home> <last event line>: a task there with a worktree, untouched since 2025; prints "<id> <worktree>"
guest_task() {
  local g="$DEV/state/chartroom/node/guests/$1" id old="2025-01-01T00:00:00Z"
  id="$(sed -n 's/^id=//p' <<<"$(guest "$1" new --project "$PROJECT" --title "guest work" --backend command --command true)")"
  guest "$1" worktree "$id" >/dev/null
  jq --arg t "$old" '.dispatched = $t | .updated = $t | .created = $t' "$g/tasks/$id/meta.json" >"$g/tasks/$id/meta.json.t" && mv "$g/tasks/$id/meta.json.t" "$g/tasks/$id/meta.json"
  printf '%s %s\n' "$old" "$2" >"$g/tasks/$id/events.log"
  printf '%s %s' "$id" "$(jq -r .worktree "$g/tasks/$id/meta.json")"
}

@test "auto sweep: the agent sweeps its guest homes on the timer, 0 turns it off; work in flight, a worktree with changes and the project's own checkout are never touched" {
  export CHARTROOM_SWEEP_ONLY_UNDER="$BATS_TEST_TMPDIR"
  joined
  G="$DEV/state/chartroom/node/guests"; N="$DEV/state/chartroom/node"
  guest acme init >/dev/null; guest globex init >/dev/null
  read -r stale stale_wt <<<"$(guest_task acme 'done: waiting in review')"
  read -r dirty dirty_wt <<<"$(guest_task acme 'done: waiting, with work not committed')"
  read -r flight flight_wt <<<"$(guest_task acme 'decision: A or B?')"
  read -r other other_wt <<<"$(guest_task globex 'done: waiting in review')"
  echo 'work not committed' >"$dirty_wt/wip.txt"
  mkdir -p "$dirty_wt/node_modules/pkg" "$flight_wt/node_modules/pkg" "$PROJECT/node_modules/pkg"
  stale_br="$(jq -r .branch "$G/acme/tasks/$stale/meta.json")"
  # off: the agent runs and reports, and sweeps nothing
  ( CHARTROOM_AUTO_SWEEP_HOURS=0 CHARTROOM_DEVICE_HEARTBEAT=1 dev device run >/dev/null 2>&1 ) 3>&- &
  off=$!; AGENTS="${AGENTS:-} $off"
  until_true 'grep -q "agent started" "$DEV/state/chartroom/device/agent.log" && [ "$(jq -r .state "$DEV/state/chartroom/device/agent.json")" = ok ]'
  sleep 3
  [ -d "$stale_wt" ] && [ ! -e "$N/auto-sweep" ] && [ ! -e "$G/acme/sweep.log" ]
  run env CHARTROOM_AUTO_SWEEP_HOURS=0 HOME="$DEV/home" XDG_STATE_HOME="$DEV/state" CHARTROOM_CONFIG="$DEV/config" CHARTROOM_HOME="$DEV/nohome" "$CHARTROOM" doctor
  [[ "$output" == *"sweep:    automatic sweep off (CHARTROOM_AUTO_SWEEP_HOURS=0)"* ]]
  kill_tree_of "$off"
  # on: the first pass comes an interval after the agent first ran, then every guest home is swept
  ( CHARTROOM_AUTO_SWEEP_SECONDS=1 CHARTROOM_DEVICE_HEARTBEAT=1 dev device run >/dev/null 2>&1 ) 3>&- &
  AGENTS="${AGENTS:-} $!"
  until_true '[ ! -d "$stale_wt" ] && [ ! -d "$other_wt" ] && [ ! -d "$dirty_wt/node_modules" ]'
  until_true 'grep -q "guest home(s)" "$N/auto-sweep"'
  cat "$DEV/state/chartroom/device/agent.log" "$N/auto-sweep"
  # a clean worktree idle past its time is released, its branch and record kept
  git -C "$PROJECT" rev-parse -q --verify "refs/heads/$stale_br" >/dev/null
  [ -z "$(jq -r '.worktree // ""' "$G/acme/tasks/$stale/meta.json")" ]
  grep -q "released worktree: $stale " "$G/acme/sweep.log"
  grep -q "released worktree: $other " "$G/globex/sweep.log"
  # a worktree with changes in it stays, changes and all: only what can be built again went
  [ "$(cat "$dirty_wt/wip.txt")" = 'work not committed' ]
  # a task still in flight is not touched at all, nor is the project's own checkout
  [ -d "$flight_wt/node_modules/pkg" ] && [ -d "$PROJECT/node_modules/pkg" ]
  ! grep -q "$flight" "$G/acme/sweep.log"
  # the agent's log has a line only for a home where something was freed; the pass is on record
  grep -q "auto-sweep acme: freed 1 stale worktree(s) released, 1 idle worktree(s) deps pruned; needs a human: " "$DEV/state/chartroom/device/agent.log"
  grep -q "auto-sweep globex: freed 1 stale worktree(s) released; needs a human: " "$DEV/state/chartroom/device/agent.log"
  [[ "$(sed -n 2p "$N/auto-sweep")" =~ :\ 2\ guest\ home\(s\),\ [0-2]\ with\ something\ freed,\ 0\ failed$ ]]
  # later passes find nothing, say nothing, and the heartbeats never stopped
  n="$(grep -c 'auto-sweep ' "$DEV/state/chartroom/device/agent.log")"
  first="$(sed -n 1p "$N/auto-sweep")"
  until_true '[ "$(sed -n 1p "$N/auto-sweep")" -gt "$first" ] && grep -q "0 with something freed" "$N/auto-sweep"'
  [ "$(grep -c 'auto-sweep ' "$DEV/state/chartroom/device/agent.log")" -eq "$n" ]
  [ "$(jq -r .state "$DEV/state/chartroom/device/agent.json")" = ok ]
  [ ! -d "$N/locks/auto-sweep" ] || until_true '[ ! -d "$N/locks/auto-sweep" ]'
  run env CHARTROOM_AUTO_SWEEP_SECONDS=1 HOME="$DEV/home" XDG_STATE_HOME="$DEV/state" CHARTROOM_CONFIG="$DEV/config" CHARTROOM_HOME="$DEV/nohome" "$CHARTROOM" doctor
  echo "$output"
  [[ "$output" == *"sweep:    automatic every 1s by this device's agent, in its guest homes (CHARTROOM_AUTO_SWEEP_HOURS; 0 turns it off); last pass "*" guest home(s), "* ]]
}
