#!/usr/bin/env bats
# The installable app and Web Push (slice 6): the service worker and the manifest at the root;
# push off unless the config turns it on; subscriptions checked like any write and kept 0600; a new
# Needs me item pushed once, encrypted, to a fake push service on this machine (test/js/push-sink.js,
# which decrypts it as a browser would), and nothing pushed for what was open at start.

load test_helper
load app_fixture

setup() {
  NODE="$(node -p process.execPath 2>/dev/null || true)"
  common_setup
  export CHARTROOM="$REPO_ROOT/bin/chartroom" CHARTROOM_TAILSCALE=none
  app_fixture "$BATS_TEST_TMPDIR/h" "$PROJECT"
  export CHARTROOM_HOME="$BATS_TEST_TMPDIR/h/acme"
}

teardown() {
  cr app stop >/dev/null 2>&1 || true
  [[ -n "${SINK:-}" ]] && kill "$SINK" 2>/dev/null || true
}

serve() {
  run cr app serve --daemon --port 0 --no-auth
  [ "$status" -eq 0 ]
  PORT="$(awk '{print $2}' "$BATS_TEST_TMPDIR/app.pid")"
  for _ in $(seq 1 100); do curl -s "http://127.0.0.1:$PORT/api/v1/state" | jq -e '[.homes[] | select(.snapshot)] | length == 2' >/dev/null && break; sleep 0.2; done
}
post() { # <path> <json> [curl args...]
  local p="$1" d="$2"; shift 2
  curl -s -o "$BATS_TEST_TMPDIR/out" -w '%{http_code}' -X POST -H 'Content-Type: application/json' "$@" -d "$d" "http://127.0.0.1:$PORT$p"
}
pushinfo() { curl -s "http://127.0.0.1:$PORT/api/v1/push"; }

@test "installable: the service worker and the manifest are served at the root, with their types" {
  serve
  [ "$(curl -s -o /dev/null -w '%{content_type}' "http://127.0.0.1:$PORT/sw.js")" = "text/javascript; charset=utf-8" ]
  [ "$(curl -s -o /dev/null -w '%{content_type}' "http://127.0.0.1:$PORT/manifest.webmanifest")" = "application/manifest+json" ]
  [ "$(curl -s "http://127.0.0.1:$PORT/manifest.webmanifest" | jq -r '"\(.start_url) \(.scope) \(.display) \(.icons | length)"')" = "/ / standalone 3" ]
  [ "$(curl -s -o /dev/null -w '%{content_type}' "http://127.0.0.1:$PORT/app/icons/icon-512.png")" = "image/png" ]
  # never another file from the root
  [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/index.js")" = 404 ]
}

@test "push is off unless the config turns it on: no keys, and a subscription is refused" {
  serve
  [ "$(pushinfo | jq -r '"\(.available) \(.on)"')" = "false false" ]
  [[ "$(pushinfo | jq -r .reason)" == "off: CHARTROOM_APP_PUSH=on"* ]]
  [ "$(post /api/v1/push/subscribe '{"endpoint":"https://push.example.net/x","keys":{"p256dh":"x","auth":"y"}}' -H 'X-Chartroom-App: 1')" = 409 ]
  [ ! -e "$BATS_TEST_TMPDIR/app-push-keys.json" ]
}

@test "push on: a subscription is a write (the app's header, same origin), an https endpoint, kept 0600" {
  [[ -n "$NODE" ]] || skip "node not available"
  PATH="${NODE%/*}:$PATH"
  export CHARTROOM_APP_PUSH=on
  serve
  for _ in $(seq 1 50); do [ "$(pushinfo | jq -r .available)" = true ] && break; sleep 0.2; done
  [ "$(pushinfo | jq -r '.key | length')" -eq 87 ]
  [ "$(stat -c %a "$BATS_TEST_TMPDIR/app-push-keys.json" 2>/dev/null || stat -f %Lp "$BATS_TEST_TMPDIR/app-push-keys.json")" = 600 ]
  k='"keys":{"p256dh":"BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4","auth":"BTBZMqHH6r4Tts7J_aSIgg"}'
  [ "$(post /api/v1/push/subscribe "{\"endpoint\":\"https://push.example.net/a\",$k}")" = 403 ]
  [ "$(post /api/v1/push/subscribe "{\"endpoint\":\"https://push.example.net/a\",$k}" -H 'X-Chartroom-App: 1' -H 'Sec-Fetch-Site: cross-site')" = 403 ]
  [ "$(post /api/v1/push/subscribe "{\"endpoint\":\"http://push.example.net/a\",$k}" -H 'X-Chartroom-App: 1')" = 400 ]
  [ "$(post /api/v1/push/subscribe '{"endpoint":"https://push.example.net/a","keys":{"p256dh":"x","auth":"y"}}' -H 'X-Chartroom-App: 1')" = 400 ]
  [ "$(post /api/v1/push/subscribe "{\"endpoint\":\"https://push.example.net/a\",$k}" -H 'X-Chartroom-App: 1')" = 200 ]
  [ "$(post /api/v1/push/subscribe "{\"endpoint\":\"https://push.example.net/a\",$k}" -H 'X-Chartroom-App: 1')" = 200 ]
  [ "$(pushinfo | jq -r .devices)" -eq 1 ]
  [ "$(stat -c %a "$BATS_TEST_TMPDIR/app-push-subs.json" 2>/dev/null || stat -f %Lp "$BATS_TEST_TMPDIR/app-push-subs.json")" = 600 ]
  [ "$(post /api/v1/push/unsubscribe '{"endpoint":"https://push.example.net/a"}' -H 'X-Chartroom-App: 1')" = 200 ]
  [ "$(pushinfo | jq -r .devices)" -eq 0 ]
}

@test "push on: a new item is pushed once, encrypted, to the device; what was open at start is not" {
  [[ -n "$NODE" ]] || skip "node not available"
  PATH="${NODE%/*}:$PATH"
  export CHARTROOM_APP_PUSH=on CHARTROOM_APP_PUSH_ALLOW_HTTP=1
  "$NODE" "$REPO_ROOT/test/js/push-sink.js" "$BATS_TEST_TMPDIR/sub.json" "$BATS_TEST_TMPDIR/got" &
  SINK=$!
  for _ in $(seq 1 50); do [[ -s "$BATS_TEST_TMPDIR/sub.json" ]] && break; sleep 0.1; done
  serve
  for _ in $(seq 1 50); do [ "$(pushinfo | jq -r .available)" = true ] && break; sleep 0.2; done
  [ "$(post /api/v1/push/subscribe "$(cat "$BATS_TEST_TMPDIR/sub.json")" -H 'X-Chartroom-App: 1')" = 200 ]
  # a restart with the device still subscribed: what is open when it starts is only remembered
  cr app stop >/dev/null
  serve
  for _ in $(seq 1 50); do [ "$(pushinfo | jq -r .available)" = true ] && break; sleep 0.2; done
  [ "$(pushinfo | jq -r .devices)" -eq 1 ]
  sleep 2
  [ ! -s "$BATS_TEST_TMPDIR/got" ]
  id="$(cr ask --title "Ship the gift-card refunds on Friday?" --option Yes --option "Wait a week")"
  for _ in $(seq 1 100); do [[ -s "$BATS_TEST_TMPDIR/got" ]] && break; sleep 0.2; done
  sleep 1
  [ "$(wc -l <"$BATS_TEST_TMPDIR/got" | tr -d ' ')" -eq 1 ]
  [ "$(jq -r '"\(.title)|\(.tag)|\(.url)"' "$BATS_TEST_TMPDIR/got")" = "Ship the gift-card refunds on Friday?|acme:$id|/#/n/acme%3A$id" ]
  [[ "$(jq -r .body "$BATS_TEST_TMPDIR/got")" == "acme · To decide"* ]]
  [ "$(pushinfo | jq -r .sent)" -eq 1 ]
  # answered elsewhere: never pushed again, and the notification it left is withdrawn
  cr ask answer "$id" --pick 1 >/dev/null
  for _ in $(seq 1 50); do [ "$(wc -l <"$BATS_TEST_TMPDIR/got" | tr -d ' ')" -ge 2 ] && break; sleep 0.2; done
  sleep 1
  [ "$(wc -l <"$BATS_TEST_TMPDIR/got" | tr -d ' ')" -eq 2 ]
  [ "$(sed -n 2p "$BATS_TEST_TMPDIR/got" | jq -c .)" = "{\"type\":\"close\",\"tag\":\"acme:$id\"}" ]
  [ "$(pushinfo | jq -r '"\(.sent) \(.withdrawn)"')" = "1 1" ]
}

sink_up() {
  "$NODE" "$REPO_ROOT/test/js/push-sink.js" "$BATS_TEST_TMPDIR/sub.json" "$BATS_TEST_TMPDIR/got" &
  SINK=$!
  for _ in $(seq 1 50); do [[ -s "$BATS_TEST_TMPDIR/sub.json" ]] && break; sleep 0.1; done
  serve
  for _ in $(seq 1 50); do [ "$(pushinfo | jq -r .available)" = true ] && break; sleep 0.2; done
  [ "$(post /api/v1/push/subscribe "$(cat "$BATS_TEST_TMPDIR/sub.json")" -H 'X-Chartroom-App: 1')" = 200 ]
}
lines() { if [[ -s "$BATS_TEST_TMPDIR/got" ]]; then wc -l <"$BATS_TEST_TMPDIR/got" | tr -d ' '; else echo 0; fi; }
until_lines() { for _ in $(seq 1 "$((${2:-10} * 5))"); do [ "$(lines)" -ge "$1" ] && return 0; sleep 0.2; done; return 1; }

# until_held <n>: the server holds exactly n items; as long as a slow machine needs to read the home
until_held() { for _ in $(seq 1 300); do [ "$(pushinfo | jq -r .holding)" -eq "$1" ] && return 0; sleep 0.2; done; return 1; }

@test "the XO answers first: a worker's decision answered within the hold is never pushed; one still open after it is; a breaking one, at once" {
  [[ -n "$NODE" ]] || skip "node not available"
  PATH="${NODE%/*}:$PATH"
  export CHARTROOM_APP_PUSH=on CHARTROOM_APP_PUSH_ALLOW_HTTP=1 CHARTROOM_APP_PUSH_HOLD=6
  sink_up
  [ "$(pushinfo | jq -r .hold)" -eq 6 ]
  t="$(cr status --json | jq -r '.[] | select(.title | test("sitemap"; "i")) | .id')"
  # asked, and answered by the XO (the worker carries on) within the hold: nothing reaches the commander
  cr event "$t" decision "Run the sitemap at 02:00 or 04:00 UTC?" >/dev/null
  until_held 1
  # the XO's answer reaching the worker (what `chartroom steer` records), in a home the server has not
  # read again when the hold is over (a slow home, or nobody looking; here, its change stamp is not
  # moved): it reads the home before it pushes, however long that read takes
  printf '%s steered: The XO: 02:00 UTC\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$t")"
  until_held 0
  sleep 2
  [ "$(lines)" -eq 0 ]
  # asked, and left open: pushed once the hold is over, not before
  cr event "$t" decision "Purge the CDN before the run?" >/dev/null
  sleep 3
  [ "$(lines)" -eq 0 ]
  until_lines 1 60
  [ "$(lines)" -eq 1 ]
  [[ "$(jq -r .tag "$BATS_TEST_TMPDIR/got")" == "acme:ev-$t-"* ]]
  # breaking: no hold
  u="$(cr status --json | jq -r '.[] | select(.title | test("gift"; "i")) | .id')"
  cr event "$u" decision --breaking "Refunds are failing in production: roll back the payments change?" >/dev/null
  for _ in $(seq 1 300); do # never held on the way, however long the read takes
    [ "$(pushinfo | jq -r .holding)" -eq 0 ]
    [ "$(lines)" -ge 2 ] && break
    sleep 0.2
  done
  [ "$(lines)" -eq 2 ]
}

@test "push hold: a desk item waits for the hold and a fresh read, and below or FYI never goes" {
  local now=1700000000 snap out
  snap="$(jq -n --argjson now "$now" '
    {home: "/h/acme", home_name: "acme", machine: "m", version: "x", now: $now, hold: 120,
     inbox: {waiting: [], approvals: [{date: "2026-01-02", text: "ok to ship the patch"}]},
     artifacts: [{ref: "t-decide/note", owner_type: "task", owner: "t-decide", slug: "note", title: "Folded note",
                  kind: "message", project: "shop", created: "2026-01-02T00:00:00Z", updated: "2026-01-02T00:00:00Z", path: "/x/note.md"}],
     cards: [], answers: {}, tells: [], snoozes: {}, focus: null, requests: [], initiatives: [],
     rows: [
       {id: "t-decide", short_id: "t-decide", title: "Pick a cache", project: "shop", state: "decision",
        live: "working", created: "2026-01-01T00:00:00Z", last: "decision: LRU or Redis?", last_at: "2026-01-02T00:00:00Z",
        prs: [], files: [], has_report: false, breaking: false},
       {id: "r-cold", short_id: "r-cold", title: "Cold review", project: "shop", state: "decision",
        live: "working", review_of: "t-decide", created: "2026-01-01T00:00:00Z", last: "decision: allow?",
        last_at: "2026-01-02T01:00:00Z", prs: [], breaking: false},
       {id: "t-work", short_id: "t-work", title: "Indexing", project: "shop", state: "working", live: "working", prs: []},
       {id: "t-ship", short_id: "t-ship", title: "Landed", project: "shop", kind: "ship", state: "review",
        landed: true, breaking: false, has_open_ask: false, live: "working",
        created: "2026-01-01T00:00:00Z", last: "done: merged to main, tests green",
        last_at: "2026-01-02T02:00:00Z", prs: [], files: [], has_report: true}
     ]}' | jq -c -f "$REPO_ROOT/lib/app/snapshot.jq")"
  [ "$(jq -c '[.needs[] | .id] | sort' <<<"$snap")" = '["t-decide"]' ]
  [ "$(jq -c '[.fyi[] | select(.id == "t-ship") | [.route, .rule]]' <<<"$snap")" = '[["fyi","A13"]]' ]
  jq -e 'has("holding") | not' <<<"$snap"
  [ "$(jq -r '.needs[] | select(.id == "t-decide") | .route' <<<"$snap")" = desk ]
  [ "$(jq '[.needs[] | select(.id == "r-cold" or .id == "t-decide/note")] | length' <<<"$snap")" -eq 0 ]
  printf '%s\n' "$snap" >"$BATS_TEST_TMPDIR/routed.json"
  out="$(python3 - "$REPO_ROOT/lib/app" "$BATS_TEST_TMPDIR/routed.json" "$now" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1])
import server
snap = json.load(open(sys.argv[2]))
now = float(sys.argv[3])

class Home:
    def __init__(self):
        self.snapshot = {"needs": []}
        self.read_from = 0

class Hub:
    def __init__(self, home):
        self.order = ["acme"]
        self.homes = {"acme": home}
        self.refreshed = []
    def refresh(self, name):
        self.refreshed.append(name)

class Fleet:
    def __init__(self):
        self.value = {"needs": []}

home, fleet = Home(), Fleet()
hub = Hub(home)
p = server.Pusher.__new__(server.Pusher)
p.hold = 120
p.hub, p.fleet = hub, fleet
p.first, p.pushed, p.cur = {}, {}, {}
p.asked = {}
p.subs = [{"endpoint": "https://push.example/x"}]
p.seen, p.ready = set(), set()
p.sent = 0
sent = []
p.send = lambda payload, only=None, count=True: sent.append(payload["tag"]) or ["https://push.example/x"]

p.step(now)
assert sent == [], sent
assert p.ready == {"acme", "fleet"}, p.ready

leaks = [
    {"id": "fyi-1", "route": "fyi", "type": "task", "kind": "decide", "title": "Shipped", "held": False},
    {"id": "below-1", "route": "below", "type": "task", "kind": "decide", "title": "Cold", "held": False},
    {"id": "fold-1", "route": "fold", "type": "artifact", "kind": "message", "title": "Draft", "held": False},
]
fleet.value = {"needs": [{"id": "login-desk-gh", "kind": "login", "group": "unblock", "title": "Sign in", "held": False}]}
home.snapshot = {"needs": list(snap["needs"]) + leaks}
p.step(now)
assert sorted(sent) == ["fleet:login-desk-gh"], sent

p.step(now + 119)
assert sorted(sent) == ["fleet:login-desk-gh"], sent
assert "acme:t-decide" in p.first
assert hub.refreshed == [], hub.refreshed

p.step(now + 120)
assert "acme:t-decide" in p.first
assert hub.refreshed == ["acme"], hub.refreshed
assert sorted(sent) == ["fleet:login-desk-gh"], sent

home.read_from = now + 120
p.step(now + 121)
assert sorted(sent) == ["acme:t-decide", "fleet:login-desk-gh"], sent
banned = ("fyi-1", "below-1", "fold-1", "r-cold", "t-decide/note", "t-ship")
for tag in sent:
    for b in banned:
        if b in tag:
            raise SystemExit("pushed " + tag)
print("ok")
PY
)"
  [ "$out" = ok ]
}

