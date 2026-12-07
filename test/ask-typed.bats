#!/usr/bin/env bats
# Typed asks (a type on a question card) and the event flags that ride in the text.
# Invented fixtures only.

load test_helper

setup() { common_setup; }

# A reader from before the flags: timestamp, kind, the rest of the line. It strips a leading
# [breaking] and nothing else. A line that carries a flag token must still parse.
old_read() {
  awk '
    $2 ~ /^[a-z]+:$/ {
      kind = $2; sub(/:$/, "", kind)
      text = $0; sub(/^[^ ]+ [a-z-]+: /, "", text)
      sub(/^\[breaking\] /, "", text)
      print kind
      print text
      exit
    }
    { print "BAD"; exit 1 }'
}

dispatch_mark() { # <id>
  set_meta "$1" ".dispatched = \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\" | .worktree_created = \"1\""
}

@test "typed ask: each type posts a card, options recommended first, returns and a note" {
  id="$(new_task --backend command --command true)"
  doid="$(cr ask "$id" do "Plug the lead back in")"
  [[ "$doid" =~ ^q-[0-9a-f]{4}$ ]]
  card="$(cr ask show "$doid" --json)"
  [ "$(jq -r '.type' <<<"$card")" = do ]
  [ "$(jq -r '.questions[0].type' <<<"$card")" = do ]
  [ "$(jq -r '.asked_by' <<<"$card")" = xo ]
  [ "$(jq -r '.task' <<<"$card")" = "$id" ]
  cid="$(cr ask "$id" choose "Which bin?" --option "Far bin" --option "Near bin" --recommended --note)"
  opts="$(cr ask show "$cid" --json | jq -c '[.questions[0].options[] | {label, rec} + (if .note then {note} else {} end)]')"
  [ "$opts" = '[{"label":"Far bin","rec":false},{"label":"Near bin","rec":true,"note":true}]' ]
  printf '12\n' | cr artifact add "$id" --kind note --title "Reading" - >/dev/null
  rid="$(cr ask "$id" do "Paste the reading" --returns output --attach "$id/reading")"
  [ "$(cr ask show "$rid" --json | jq -c '[.returns, .attach]')" = '["output",["'"$id"'/reading"]]' ]
  aid="$(cr ask "$id" approve "Ship the draft?")"
  [ "$(cr ask show "$aid" --json | jq -r .type)" = approve ]
  gid="$(cr ask --inbox read "The window moved to Thursday")"
  [ "$(cr ask show "$gid" --json | jq -c '[.type, .inbox, .task]')" = '["read",true,null]' ]
  oid="$(cr ask --inbox open "What should the label say?" --why "the words are not known yet")"
  [ "$(cr ask show "$oid" --json | jq -r '.questions[0].why')" = "the words are not known yet" ]
}

@test "typed ask: the title form and an answer still work" {
  qid="$(cr ask --title "Ship on Friday?" --option yes --option no --recommend 1)"
  [ "$(cr ask show "$qid" --json | jq -r '.type // "none"')" = none ]
  run cr ask answer "$qid" --pick 1
  [ "$status" -eq 0 ]
  [ "$(cr ask show "$qid" --json | jq -r '.answer.answers[0].choice')" = yes ]
}

@test "typed ask: a JSON card can carry a type" {
  qid="$(cr ask - <<'JSON'
{"title":"Keep it","questions":[{"text":"Keep the old form?","type":"approve"}]}
JSON
)"
  [ "$(cr ask show "$qid" --json | jq -r .type)" = approve ]
}

@test "typed ask: refuses a short choose, an open question with no why, and a stray flag" {
  id="$(new_task --backend command --command true)"
  run cr ask "$id" choose "Which bin?"
  [ "$status" -ne 0 ]
  [[ "$output" == *"choose needs at least two options"* ]]
  run cr ask "$id" choose "Which bin?" --option "Only one"
  [ "$status" -ne 0 ]
  [[ "$output" == *"choose needs at least two options"* ]]
  run cr ask "$id" open "What should the label say?"
  [ "$status" -ne 0 ]
  [[ "$output" == *"open needs --why"* ]]
  run cr ask "$id" do "Plug the lead back in" --option "nope"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--option is for choose"* ]]
  run cr ask "$id" choose "Which bin?" --recommended --option A --option B
  [ "$status" -ne 0 ]
  [[ "$output" == *"--recommended follows an --option"* ]]
  run cr ask "$id" do "Plug the lead back in" --returns paste
  [ "$status" -ne 0 ]
  [[ "$output" == *"--returns output"* ]]
  run cr ask "$id" choose "Which bin?" --option A --recommended --option B --recommended
  [ "$status" -ne 0 ]
  [[ "$output" == *"only one option is --recommended"* ]]
}

@test "typed ask: a worker posts only on its own task" {
  own="$(new_task --backend command --command true)"
  other="$(new_task --backend command --command true)"
  export CHARTROOM_TASK="$own"
  run cr ask "$other" do "Plug the lead back in"
  [ "$status" -ne 0 ]
  [[ "$output" == *"only on its own task"* ]]
  run cr ask --inbox do "Plug the lead back in"
  [ "$status" -ne 0 ]
  [[ "$output" == *"may not post --inbox"* ]]
  qid="$(cr ask "$own" do "Plug the lead back in")"
  [ "$(cr ask show "$qid" --json | jq -r .asked_by)" = worker ]
  unset CHARTROOM_TASK
  run cr ask --inbox do "Plug the lead back in"
  [ "$status" -eq 0 ]
}

@test "event flags: the line format is unchanged, and an old reader still parses it" {
  id="$(new_task --backend command --command true)"
  cr event "$id" decision --class plan "Ready for a look."
  cr event "$id" blocked --breaking --needs human "Prod is down."
  cr event "$id" waiting --on ci "CI on PR 12 until 2099-01-01T10:30:00Z"
  cr event "$id" progress --phase verifying "Live checks after the deploy."
  log="$(events "$id")"
  # Quoted: inside [[ == ]] an unquoted [class:plan] is a character class, not the token.
  grep -F -q ' decision: [class:plan] Ready for a look.' <<<"$log"
  grep -F -q ' blocked: [breaking] [needs:human] Prod is down.' <<<"$log"
  grep -F -q ' waiting: [on:ci] CI on PR 12 until 2099-01-01T10:30:00Z' <<<"$log"
  grep -F -q ' progress: [phase:verifying] Live checks after the deploy.' <<<"$log"
  while IFS= read -r line; do
    [[ "$line" =~ ^[0-9T:Z-]{20}\ [a-z]+:\  ]] || { echo "not an event line: $line"; return 1; }
  done <<<"$log"
  got="$(old_read <<<"$(grep ' decision: ' <<<"$log")")"
  [ "$(sed -n 1p <<<"$got")" = decision ]
  [[ "$(sed -n 2p <<<"$got")" == *'[class:plan] Ready for a look.' ]]
  got="$(old_read <<<"$(grep ' blocked: ' <<<"$log")")"
  [ "$(sed -n 1p <<<"$got")" = blocked ]
  [[ "$(sed -n 2p <<<"$got")" == '[needs:human] Prod is down.' ]]
  run cr event "$id" progress --class plan "no"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--class goes with decision"* ]]
  run cr event "$id" decision --needs human "no"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--needs goes with blocked or failed"* ]]
  run cr event "$id" waiting --on vendor "no"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--on is ci, review, release, outside or crew"* ]]
  run cr event "$id" progress --phase shipping "no"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--phase is shaping"* ]]
  run cr event "$id" failed --needs human "The script stopped."
  [ "$status" -eq 0 ]
  grep -F -q ' failed: [needs:human] The script stopped.' <<<"$(events "$id" | tail -1)"
}

@test "waiting --on keeps the human sentence in status" {
  id="$(new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" waiting --on ci "CI on PR 12 until 2099-01-01T10:30:00Z"
  run cr status --json
  [ "$status" -eq 0 ]
  [ "$(jq -r --arg id "$id" '.[] | select(.id == $id) | .waiting_on' <<<"$output")" = "CI on PR 12 until 2099-01-01T10:30:00Z" ]
}

@test "snapshot: a folded row keeps its kind and takes its controls from the type" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  # The worker's own card links when the blocked ask is logged. A later card from outside
  # the worker stamps onto that ask, which is already open.
  export CHARTROOM_TASK="$id"
  doq="$(cr ask "$id" do "Plug the lead back in" --returns output)"
  sleep 1
  retq="$(cr ask "$id" do "Paste the reading" --returns output)"
  sleep 1
  chq="$(cr ask "$id" choose "Which bin?" --option west --option east --recommended)"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  s="$(cr app snapshot --json)"
  items="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$items")" -eq 1 ]
  [ "$(jq -r '.[0].kind' <<<"$items")" = blocked ]
  [ "$(jq -r '.[0].group' <<<"$items")" = unblock ]
  [ "$(jq -c '.[0].answer | {type, returns, guessed, controls}' <<<"$items")" = '{"type":"do","returns":"output","guessed":false,"controls":["Done it","Couldn'"'"'t do it"]}' ]
  [ "$(jq -r '.[0].card' <<<"$items")" = "$doq" ]
  extra="$(cr ask "$id" read "The spare is labeled")"
  # Both open cards on this ask are questions on the one row. The later one is not its own item.
  pair="$(cr app snapshot --json | jq -c --arg tid "$id" '[.needs[] | select(.sent == null and .task == $tid)]')"
  [ "$(jq 'length' <<<"$pair")" -eq 1 ]
  [ "$(jq -c --arg q "$doq" '[.[] | select(.type == "task") | {type, kind, card, questions: (.questions | length), text: .questions[0].text}]' <<<"$pair")" = "$(jq -nc --arg q "$doq" '[{type:"task", kind:"blocked", card:$q, questions:4, text:"Plug the lead back in"}]')" ]
  [ "$(jq --arg q "$extra" '[.[] | select(.id == $q)] | length' <<<"$pair")" -eq 0 ]
  [ "$(jq --arg q "$retq" '[.[] | select(.id == $q)] | length' <<<"$pair")" -eq 0 ]
  [ "$(jq --arg q "$chq" '[.[] | select(.id == $q)] | length' <<<"$pair")" -eq 0 ]
  [ "$(jq -c --arg q "$extra" '.[0].questions[] | select(.card == $q) | .controls' <<<"$pair")" = '["Got it"]' ]
  [ "$(jq -r --arg q "$extra" '.[0].questions[] | select(.card == $q) | .returns' <<<"$pair")" = false ]
  [ "$(jq -r --arg q "$retq" '.[0].questions[] | select(.card == $q) | .returns' <<<"$pair")" = output ]
  [ "$(jq -c --arg q "$chq" '.[0].questions[] | select(.card == $q) | .options' <<<"$pair")" = '[{"label":"east","rec":true,"note":false},{"label":"west","rec":false,"note":false}]' ]
  [ "$(jq -c --arg q "$chq" '.[0].questions[] | select(.card == $q) | .controls' <<<"$pair")" = '["east","west"]' ]

  cid="$(TITLE="Pick a bin" new_task --backend command --command true)"
  dispatch_mark "$cid"
  cr event "$cid" decision "Which bin?"
  qid="$(cr ask "$cid" choose "Which bin?" --option "Far bin" --option "Near bin" --recommended --note)"
  one="$(jq -c --arg id "$cid" '.needs[] | select(.task == $id and .sent == null)' <<<"$(cr app snapshot --json)")"
  [ "$(jq -c --arg q "$qid" '{type, kind, group, card}' <<<"$one")" = "$(jq -nc --arg q "$qid" '{type:"task", kind:"decide", group:"decide", card:$q}')" ]
  [ "$(jq -c '.answer.options' <<<"$one")" = '[{"label":"Near bin","rec":true,"note":true},{"label":"Far bin","rec":false,"note":false}]' ]
  [ "$(jq -c '.questions[0].options' <<<"$one")" = '[{"label":"Near bin","rec":true,"note":true},{"label":"Far bin","rec":false,"note":false}]' ]
  [ "$(jq -c '.answer.controls' <<<"$one")" = '["Near bin","Far bin"]' ]
  [ "$(jq -r '.answer.guessed' <<<"$one")" = false ]

  aid="$(cr ask --inbox approve "Ship the draft?")"
  [ "$(cr app snapshot --json | jq -r --arg id "$aid" '.needs[] | select(.id == $id) | "\(.kind) \(.answer.controls | join("/"))"')" = "approve Yes/No" ]
  rid="$(cr ask --inbox read "The window moved to Thursday")"
  [ "$(cr app snapshot --json | jq -r --arg id "$rid" '.needs[] | select(.id == $id) | "\(.kind) \(.group) \(.answer.controls[0])"')" = "decide read Got it" ]
  oid="$(cr ask --inbox open "What should the label say?" --why "the words are not known yet")"
  [ "$(cr app snapshot --json | jq -c --arg id "$oid" '.needs[] | select(.id == $id) | {kind, why: .answer.why, controls: .answer.controls}' )" = '{"kind":"decide","why":"the words are not known yet","controls":[]}' ]
}

@test "snapshot: an old Options line is a guessed choose, and the other fallbacks are not a text box" {
  id="$(TITLE="Which bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" decision "Which bin? Options: (1) the far bin. (2) RECOMMENDED: the near bin. Need: your pick."
  it="$(cr app snapshot --json | jq -c --arg id "$id" '.needs[] | select(.task == $id)')"
  [ "$(jq -r .kind <<<"$it")" = decide ]
  [ "$(jq -c '.answer | {type, guessed, controls}' <<<"$it")" = '{"type":"choose","guessed":true,"controls":["the near bin","the far bin"]}' ]
  [ "$(jq -r '.answer.options[0].rec' <<<"$it")" = true ]

  bid="$(TITLE="Lead out" new_task --backend command --command true)"
  dispatch_mark "$bid"
  cr event "$bid" blocked "the lead is out. Need: plug it back in"
  bit="$(cr app snapshot --json | jq -c --arg id "$bid" '.needs[] | select(.task == $id)')"
  [ "$(jq -r '.kind' <<<"$bit")" = blocked ]
  [ "$(jq -c '.answer | {type, guessed, controls}' <<<"$bit")" = '{"type":"do","guessed":true,"controls":["Done it","Couldn'"'"'t do it"]}' ]

  pid="$(TITLE="Plan the bins" new_task --backend command --command true)"
  dispatch_mark "$pid"
  cr event "$pid" decision "plan ready for approval: two steps"
  [ "$(cr app snapshot --json | jq -r --arg id "$pid" '.needs[] | select(.task == $id) | "\(.kind) \(.answer.type) \(.answer.guessed)"')" = "approve approve true" ]

  cid="$(TITLE="Class plan" new_task --backend command --command true)"
  dispatch_mark "$cid"
  cr event "$cid" decision --class plan "Ready for a look."
  [ "$(cr app snapshot --json | jq -r --arg id "$cid" '.needs[] | select(.task == $id) | "\(.kind) \(.answer.type) \(.answer.guessed)"')" = "approve approve false" ]

  nid="$(TITLE="Flag day" new_task --backend command --command true)"
  dispatch_mark "$nid"
  cr event "$nid" done "shipped the bins. Need: turn the flag on"
  printf '# Report\n\nShipped.\n' >"$CHARTROOM_HOME/tasks/$nid/report.md"
  [ "$(cr app snapshot --json | jq -r --arg id "$nid" '.needs[] | select(.task == $id) | "\(.kind) \(.answer.type) \(.answer.guessed)"')" = "review do true" ]

  xid="$(TITLE="No type" new_task --backend command --command true)"
  dispatch_mark "$xid"
  cr event "$xid" decision "Which region should hold the spare?"
  [ "$(cr app snapshot --json | jq -c --arg id "$xid" '.needs[] | select(.task == $id) | {kind, type: .answer.type, controls: .answer.controls}')" = '{"kind":"decide","type":null,"controls":[]}' ]
}

@test "answering a folded typed card keeps that row sent" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  run cr ask answer "$q" --note "Done it"
  [ "$status" -eq 0 ]
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 0 ]
  row="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id)]' <<<"$s")"
  [ "$(jq 'length' <<<"$row")" -eq 1 ]
  [ "$(jq -r '.[0].kind' <<<"$row")" = blocked ]
  [ "$(jq -r '.[0].answer.type' <<<"$row")" = do ]
  [ "$(jq -r '.[0].card' <<<"$row")" = "$q" ]
  [ "$(jq -r '.[0].sent' <<<"$row")" != null ]
}

@test "a typed card on a store task links to the ask the store kept" {
  command -v python3 >/dev/null && python3 -c 'import sqlite3' 2>/dev/null || skip "no python3 with sqlite3"
  export CHARTROOM_DB="$BATS_TEST_TMPDIR/state/chartroom/chartroom.db"
  cr init >/dev/null
  printf 'CHARTROOM_STORE=sqlite\n' >>"$CHARTROOM_HOME/config"
  id="$(TITLE="Spare bin" new_task --backend command --command true)"
  [ ! -e "$CHARTROOM_HOME/tasks/$id/meta.json" ]
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  card="$(cr ask show "$q" --json)"
  [[ "$(jq -r .for <<<"$card")" == ev-"$id"-* ]]
  run cr ask answer "$q" --note "Done it"
  [ "$status" -eq 0 ]
  s="$(cr app snapshot --json)"
  [ "$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)] | length' <<<"$s")" -eq 0 ]
  [ "$(jq -r --arg id "$id" '.needs[] | select(.task == $id) | .card' <<<"$s")" = "$q" ]
}

@test "a typed card does not answer a later ask" {
  id="$(TITLE="Which region" new_task --backend command --command true)"
  dispatch_mark "$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  cr event "$id" blocked --needs human "The lead is out."
  # Posted from outside the worker while no ask was open, so the blocked ask does not take it.
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  run cr steer "$id" "use the near bin"
  [ "$status" -eq 0 ]
  wait_event "$id" ' exited: '
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  cr event "$id" decision "Which region? Options: (1) RECOMMENDED: east (2) west"
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 2 ]
  [ "$(jq -c '[.[] | select(.type == "task") | {kind, controls: .answer.controls}]' <<<"$open")" = '[{"kind":"decide","controls":["east","west"]}]' ]
  [[ "$(jq -r '[.[] | select(.type == "task") | .card] | .[0]' <<<"$open")" == ev-* ]]
  [ "$(jq -r --arg q "$q" '[.[] | select(.type == "task") | .card] | .[0]' <<<"$open")" != "$q" ]
  [ "$(jq -c --arg q "$q" '[.[] | select(.type == "card" and .id == $q) | .answer.controls]' <<<"$open")" = '[["Done it","Couldn'"'"'t do it"]]' ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
}

@test "approving a typed approve card records the approval" {
  qid="$(cr ask --inbox approve "Ship the draft?")"
  run cr ask answer "$qid" --via app - <<<'{"action":"approve"}'
  [ "$status" -eq 0 ]
  words="$(cr ask show "$qid" --json | jq -r .answer.words)"
  [[ "$words" == *"Approved"* ]]
  [[ "$words" == *"Ship the draft?"* ]]
  cid="$(cr ask --inbox approve "Hold the other draft?")"
  run cr ask answer "$cid" --via app - <<<'{"action":"changes","note":"hold the label"}'
  [ "$status" -eq 0 ]
  [[ "$(cr ask show "$cid" --json | jq -r .answer.words)" == *"Requested changes: hold the label"* ]]
  id="$(TITLE="Ship the draft" new_task --backend command --command true)"
  dispatch_mark "$id"
  tid="$(cr ask "$id" approve "Ship the draft?")"
  cr event "$id" decision --class plan "Ready for a look."
  run cr ask answer "$tid" --via app - <<<'{"action":"approve"}'
  [ "$status" -eq 0 ]
  [[ "$(cr ask show "$tid" --json | jq -r .answer.words)" == *"Approved Ship the draft?"* ]]
}

@test "a worker cannot post a typed card as JSON on another task or the inbox" {
  own="$(new_task --backend command --command true)"
  other="$(new_task --backend command --command true)"
  export CHARTROOM_TASK="$own"
  run cr ask - <<<"$(jq -nc --arg t "$other" '{title:"Keep it", task:$t, asked_by:"xo", questions:[{text:"Plug the lead back in", type:"do"}]}')"
  [ "$status" -ne 0 ]
  [[ "$output" == *"only on its own task"* ]]
  run cr ask - <<<'{"title":"Inbox","inbox":true,"questions":[{"text":"Plug the lead back in","type":"do"}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"may not post --inbox"* ]]
  [ "$(cr ask list --all --json | jq '[.[] | select(.title == "Keep it" or .title == "Inbox")] | length')" -eq 0 ]
  qid="$(cr ask - <<<"$(jq -nc --arg t "$own" '{title:"Own lead", task:$t, asked_by:"xo", questions:[{text:"Plug the lead back in", type:"do"}]}')")"
  [ "$(cr ask show "$qid" --json | jq -r .asked_by)" = worker ]
  unset CHARTROOM_TASK
  spoof="$(cr ask - <<<'{"title":"Spoofed","asked_by":"worker","questions":[{"text":"Keep the old form?","type":"approve"}]}')"
  [ "$(cr ask show "$spoof" --json | jq -r .asked_by)" = xo ]
}

@test "a word in parentheses stays inside the option" {
  id="$(TITLE="Which call" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" decision "Which call? Options: (1) RECOMMENDED: call the API (v2) directly (2) keep the old call"
  [ "$(cr app snapshot --json | jq -c --arg id "$id" '.needs[] | select(.task == $id) | .answer.controls')" = '["call the API (v2) directly","keep the old call"]' ]
  fid="$(TITLE="How fast" new_task --backend command --command true)"
  dispatch_mark "$fid"
  cr event "$fid" decision "Which pace? Options: (1) keep the old call (fast) (2) call the API"
  [ "$(cr app snapshot --json | jq -c --arg id "$fid" '.needs[] | select(.task == $id) | .answer.controls')" = '["keep the old call (fast)","call the API"]' ]
}

@test "an explicit class other than plan is not a plan approval" {
  id="$(TITLE="Spare bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" decision --class product "Approve the plan for the spare bin"
  [ "$(cr app snapshot --json | jq -c --arg id "$id" '.needs[] | select(.task == $id) | {kind, type: .answer.type, guessed: .answer.guessed}')" = '{"kind":"decide","type":null,"guessed":true}' ]
}

@test "a finished task keeps its review row" {
  id="$(TITLE="Read the note" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" read "Read the note")"
  unset CHARTROOM_TASK
  cr event "$id" done "The note is written. Need: read it"
  printf '# Report\n\nThe note.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  # The read stays its own item. The review row does not carry it, and Accept records Got it.
  [ "$(jq 'length' <<<"$open")" -eq 2 ]
  [ "$(jq -c --arg q "$q" '[.[] | select(.type == "task") | {kind, card, pending}]' <<<"$open")" = "$(jq -nc --arg q "$q" '[{kind:"review", card:null, pending:{id:$q, type:"read"}}]')" ]
  [ "$(jq -c --arg q "$q" '[.[] | select(.type == "card" and .id == $q) | .answer.controls]' <<<"$open")" = '[["Got it"]]' ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  cr accept "$id" >/dev/null
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = accept ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.answers[0].choice')" = "Got it" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn // false')" = false ]
  ! grep -q 'steered:' "$CHARTROOM_HOME/tasks/$id/events.log"

  # Posted after done, which is the order once the finish line is already on the desk.
  id2="$(TITLE="Turn the flag" new_task --backend command --command true)"
  dispatch_mark "$id2"
  cr event "$id2" done "Shipped the bins. Need: turn the flag on"
  printf '# Report\n\nShipped.\n' >"$CHARTROOM_HOME/tasks/$id2/report.md"
  q2="$(cr ask "$id2" do "Turn the flag on in the console")"
  s2="$(cr app snapshot --json)"
  one="$(jq -c --arg id "$id2" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s2")"
  # Linked to the done, so it is its own item. Accept of a do still refuses and names it.
  [ "$(jq 'length' <<<"$one")" -eq 2 ]
  [ "$(jq -c --arg q "$q2" '[.[] | select(.type == "task") | {kind, card, pending}]' <<<"$one")" = "$(jq -nc --arg q "$q2" '[{kind:"review", card:null, pending:{id:$q, type:"do"}}]')" ]
  [ "$(jq -c --arg q "$q2" '[.[] | select(.type == "card" and .id == $q) | .answer.controls]' <<<"$one")" = '[["Done it","Couldn'"'"'t do it"]]' ]
  [[ "$(cr ask show "$q2" --json | jq -r .for)" == ev-"$id2"-* ]]
  run cr accept "$id2"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$q2 (do) still needs an answer: Turn the flag on in the console"* ]]
  [ "$(cr ask show "$q2" --json | jq -r '.answer')" = null ]
}

@test "a read linked to a done stays its own item and accept records Got it" {
  id="$(TITLE="Read the flag" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" read "The flag is on in staging")"
  unset CHARTROOM_TASK
  cr event "$id" done "The flag is on in staging. Need: a look"
  printf '# Report\n\nThe flag.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 2 ]
  [ "$(jq -c --arg q "$q" '[.[] | select(.type == "task") | {kind, card, pending}]' <<<"$open")" = "$(jq -nc --arg q "$q" '[{kind:"review", card:null, pending:{id:$q, type:"read"}}]')" ]
  [ "$(jq -c --arg q "$q" '[.[] | select(.type == "card" and .id == $q) | .answer.controls]' <<<"$open")" = '[["Got it"]]' ]
  cr accept "$id" >/dev/null
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = accept ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.answers[0].choice')" = "Got it" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn // false')" = false ]
  [ "$(cr ask show "$q" --json | jq -c '.answer.answers')" != '[]' ]
  ! grep -q 'steered:' "$CHARTROOM_HOME/tasks/$id/events.log"
}

@test "a progress line never drops the card and accept refuses the do" {
  # R4, real clock, no sleep: the card is posted, then progress, then done.
  id="$(TITLE="Ship the bins" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Turn the flag on in the console")"
  unset CHARTROOM_TASK
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  cr event "$id" progress --phase report-ready "Report written."
  run cr event "$id" done "Shipped the bins."
  [ "$status" -eq 0 ]
  [[ "$output" != *"superseded"* ]]
  printf '# Report\n\nShipped.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  loff="$(cr ask show "$q" --json | jq -r .log_off)"
  [[ "$loff" =~ ^[0-9]+$ ]]
  poff="$(awk '{ if ($2 == "progress:") { print pos; exit } pos += length($0) + 1 }' "$CHARTROOM_HOME/tasks/$id/events.log")"
  [ -n "$poff" ]
  [ "$loff" -le "$poff" ]
  [ "$loff" -le "${forid##*-}" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  run cr accept "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$q (do) still needs an answer: Turn the flag on in the console"* ]]

  # Posted after the progress line, in the same second. The done still binds it.
  id2="$(TITLE="Ship the spare" new_task --backend command --command true)"
  dispatch_mark "$id2"
  cr event "$id2" progress "Got past it myself"
  export CHARTROOM_TASK="$id2"
  q2="$(cr ask "$id2" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  [ "$(cr ask show "$q2" --json | jq -r '.for // "none"')" = none ]
  cr event "$id2" done "Shipped the bins."
  printf '# Report\n\nShipped.\n' >"$CHARTROOM_HOME/tasks/$id2/report.md"
  [[ "$(cr ask show "$q2" --json | jq -r .for)" == ev-"$id2"-* ]]
  [ "$(cr ask show "$q2" --json | jq -r '.answer')" = null ]
  run cr accept "$id2"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$q2 (do) still needs an answer: Plug the lead back in"* ]]
}

@test "a card posted in the same second as progress still binds to the done" {
  # R5, real clock, no sleep. A read linked to the done is answered with Got it, so
  # the read half proves the card stayed. The do half is what makes Accept refuse.
  id="$(TITLE="Read the flag" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  cr event "$id" progress --phase report-ready "Report written."
  q="$(cr ask "$id" read "The flag is on in staging")"
  cr event "$id" done "The flag is on in staging."
  unset CHARTROOM_TASK
  printf '# Report\n\nThe flag.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  loff="$(cr ask show "$q" --json | jq -r .log_off)"
  poff="$(awk '{ if ($2 == "progress:") { print pos; exit } pos += length($0) + 1 }' "$CHARTROOM_HOME/tasks/$id/events.log")"
  [ "$loff" -gt "$poff" ]
  [ "$loff" -le "${forid##*-}" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  cr accept "$id" >/dev/null
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = accept ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.answers[0].choice')" = "Got it" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn // false')" = false ]

  id2="$(TITLE="Turn the flag" new_task --backend command --command true)"
  dispatch_mark "$id2"
  export CHARTROOM_TASK="$id2"
  cr event "$id2" progress --phase report-ready "Report written."
  q2="$(cr ask "$id2" do "Turn the flag on in the console")"
  cr event "$id2" done "Shipped the bins."
  unset CHARTROOM_TASK
  printf '# Report\n\nShipped.\n' >"$CHARTROOM_HOME/tasks/$id2/report.md"
  [[ "$(cr ask show "$q2" --json | jq -r .for)" == ev-"$id2"-* ]]
  [ "$(cr ask show "$q2" --json | jq -r '.answer')" = null ]
  run cr accept "$id2"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$q2 (do) still needs an answer: Turn the flag on in the console"* ]]
}

@test "a card already tied to an earlier ask stays open when done lands" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  q="$(cr ask "$id" do "Plug the lead back in")"
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  cr event "$id" done "Shipped the bins. Need: turn the flag on"
  printf '# Report\n\nShipped.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  donefor="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$donefor" == ev-"$id"-* ]]
  [ "$donefor" = "$forid" ]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 2 ]
  [ "$(jq -c '[.[] | select(.type == "task") | {kind, type: .answer.type, guessed: .answer.guessed, card}]' <<<"$open")" = '[{"kind":"review","type":"do","guessed":true,"card":null}]' ]
  [ "$(jq -c --arg q "$q" '[.[] | select(.type == "card" and .id == $q) | .answer.controls]' <<<"$open")" = '[["Done it","Couldn'"'"'t do it"]]' ]
}

@test "a typed ask posted after its event stays on that ask" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  q="$(cr ask "$id" do "Plug the lead back in")"
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c '.[0] | {kind, type: .answer.type, guessed: .answer.guessed, controls: .answer.controls, card}' <<<"$open")" = "$(jq -nc --arg q "$q" '{kind:"blocked", type:"do", guessed:false, controls:["Done it","Couldn'"'"'t do it"], card:$q}')" ]
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  cr event "$id" progress "Carrying on."
  cr event "$id" decision "Which region? Options: (1) RECOMMENDED: east (2) west"
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$forid" ]
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 2 ]
  [ "$(jq -c '[.[] | select(.type == "task") | {kind, type: .answer.type, guessed: .answer.guessed, controls: .answer.controls}]' <<<"$open")" = '[{"kind":"decide","type":"choose","guessed":true,"controls":["east","west"]}]' ]
  [[ "$(jq -r '[.[] | select(.type == "task") | .card] | .[0]' <<<"$open")" == ev-* ]]
  [ "$(jq -r --arg q "$q" '[.[] | select(.type == "task") | .card] | .[0]' <<<"$open")" != "$q" ]
  [ "$(jq -c --arg q "$q" '[.[] | select(.type == "card" and .id == $q) | .answer.controls]' <<<"$open")" = '[["Done it","Couldn'"'"'t do it"]]' ]
}

@test "a typed card older than the previous ask does not bind to a newer one" {
  id="$(TITLE="Old lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  printf '%s decision: The lead is out.\n' "2099-01-01T00:00:00Z" >>"$CHARTROOM_HOME/tasks/$id/events.log"
  cr event "$id" decision "Which region? Options: (1) RECOMMENDED: east (2) west"
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  s="$(cr app snapshot --json)"
  dec="$(jq -c --arg id "$id" --arg q "$q" '.needs[] | select(.task == $id and .sent == null and .card != $q)' <<<"$s")"
  [ "$(jq -r .kind <<<"$dec")" = decide ]
  [ "$(jq -c '.answer.controls' <<<"$dec")" = '["east","west"]' ]
  [[ "$(jq -r .card <<<"$dec")" == ev-* ]]
}

@test "a dispatch settles the previous ask, so the next card waits for the next one" {
  id="$(TITLE="Spare bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  printf '%s note: dispatched via command\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$CHARTROOM_HOME/tasks/$id/events.log"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Turn the flag on in the console")"
  unset CHARTROOM_TASK
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  cr event "$id" decision "Which region? Options: (1) RECOMMENDED: east (2) west"
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c '.[0] | {kind, group, type: .answer.type, controls: .answer.controls}' <<<"$open")" = '{"kind":"decide","group":"unblock","type":"do","controls":["Done it","Couldn'"'"'t do it"]}' ]
}

@test "a folded typed decision keeps kind decide" {
  id="$(TITLE="Which region" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" choose "Which region?" --option east --option west --recommended)"
  unset CHARTROOM_TASK
  cr event "$id" decision "Which region?"
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c '.[0] | {type, kind, group, atype: .answer.type, card}' <<<"$open")" = "$(jq -nc --arg q "$q" '{type:"task", kind:"decide", group:"decide", atype:"choose", card:$q}')" ]
  [ "$(jq -c '.[0].answer.controls' <<<"$open")" = '["west","east"]' ]

  # A declared approve on a decision takes the kind and group the app keys on.
  ida="$(TITLE="Ship the draft" new_task --backend command --command true)"
  dispatch_mark "$ida"
  export CHARTROOM_TASK="$ida"
  qa="$(cr ask "$ida" approve "Ship the draft?")"
  unset CHARTROOM_TASK
  cr event "$ida" decision "Ship the draft?"
  opena="$(cr app snapshot --json | jq -c --arg id "$ida" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$opena")" -eq 1 ]
  [ "$(jq -c --arg q "$qa" '.[0] | {type, kind, group, atype: .answer.type, card}' <<<"$opena")" = "$(jq -nc --arg q "$qa" '{type:"task", kind:"approve", group:"approve", atype:"approve", card:$q}')" ]
}

@test "a worker JSON card may carry more than one answer type" {
  own="$(TITLE="Plug the lead" new_task --backend command --command true)"
  other="$(new_task --backend command --command true)"
  dispatch_mark "$own"
  cr event "$own" blocked --needs human "The lead is out."
  export CHARTROOM_TASK="$own"
  run cr ask - <<<"$(jq -nc --arg t "$other" '{title:"Mixed", task:$t, questions:[{text:"Plug the lead back in", type:"do"},{text:"Read the note", type:"read"}]}')"
  [ "$status" -ne 0 ]
  [[ "$output" == *"only on its own task"* ]]
  run cr ask - <<<'{"title":"Inbox mix","inbox":true,"questions":[{"text":"Plug the lead back in","type":"do"},{"text":"Read the note","type":"read"}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"may not post --inbox"* ]]
  run cr ask - <<<'{"title":"Inbox plain","inbox":true,"questions":[{"text":"Keep the old form?"}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"may not post --inbox"* ]]
  q="$(cr ask - <<<"$(jq -nc --arg t "$own" '{title:"Own mix", task:$t, questions:[{text:"Plug the lead back in", type:"do"},{text:"Which bin?", type:"choose", options:["east","west"]}]}')")"
  card="$(cr ask show "$q" --json)"
  [ "$(jq -r '.type // "none"' <<<"$card")" = none ]
  [ "$(jq -c '[.questions[].type]' <<<"$card")" = '["do","choose"]' ]
  [ "$(jq -r .asked_by <<<"$card")" = worker ]
  [ "$(jq -r .task <<<"$card")" = "$own" ]
  [ "$(cr ask list --all --json | jq '[.[] | select(.title == "Mixed" or .title == "Inbox mix" or .title == "Inbox plain")] | length')" -eq 0 ]
  run cr ask --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"each with its own type"* ]]
  [[ "$output" != *"post one card per type"* ]]
  unset CHARTROOM_TASK
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$own"-* ]]
  open="$(cr app snapshot --json | jq -c --arg id "$own" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r --arg q "$q" '.[0].card' <<<"$open")" = "$q" ]
  [ "$(jq -r '.[0].answer.type' <<<"$open")" = do ]
  [ "$(jq -c '.[0].answer.controls' <<<"$open")" = '["Done it","Couldn'"'"'t do it"]' ]
  [ "$(jq -c '.[0].questions | map({type, controls})' <<<"$open")" = '[{"type":"do","controls":["Done it","Couldn'"'"'t do it"]},{"type":"choose","controls":["east","west"]}]' ]
  export CHARTROOM_TASK="$own"
  q2="$(cr ask - <<<"$(jq -nc --arg t "$own" '{title:"Typed mix", type:"do", task:$t, questions:[{text:"Plug the lead back in", type:"do"},{text:"Read the note", type:"read"}]}')")"
  unset CHARTROOM_TASK
  [ "$(cr ask show "$q2" --json | jq -r '.type // "none"')" = none ]
  [ "$(cr ask show "$q2" --json | jq -c '[.questions[].type]')" = '["do","read"]' ]

  idd="$(TITLE="Spare bin" new_task --backend command --command true)"
  dispatch_mark "$idd"
  pin_device "$idd"
  blocked="2026-01-02T00:00:00Z blocked: The lead is out."
  run cr fleet ingest events <<<"$(jq -nc --arg id "$idd" --arg line "$blocked" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab", offset:0, lines:[$line]}')"
  [ "$status" -eq 0 ]
  run cr fleet ingest asks <<<"$(jq -nc --arg id "$idd" --arg line "$blocked" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:"q-0b43", task:$id, asked_by:"worker", asked_at:"2026-01-02T00:00:01Z",
            title:"Two answers", spare:"bin",
            questions:[{text:"Plug the lead back in", type:"do"},{text:"Which bin?", type:"choose", options:["east","west"]}]},
      for_line:$line}')"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = true ]
  got="$(cr ask show q-0b43 --json)"
  [ "$(jq -r '.type // "none"' <<<"$got")" = none ]
  [ "$(jq -c '[.questions[].type]' <<<"$got")" = '["do","choose"]' ]
  [ "$(jq -r .asked_by <<<"$got")" = worker ]
  [ "$(jq -r '.spare // "none"' <<<"$got")" = none ]
  [[ "$(jq -r .for <<<"$got")" == ev-"$idd"-* ]]
  one="$(cr app snapshot --json | jq -c --arg id "$idd" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$one")" -eq 1 ]
  [ "$(jq -c '.[0].questions | map({type, controls})' <<<"$one")" = '[{"type":"do","controls":["Done it","Couldn'"'"'t do it"]},{"type":"choose","controls":["east","west"]}]' ]
}

@test "a JSON card whose questions share one type gets that type and the typed lifecycle" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask - <<<"$(jq -nc --arg t "$id" '{title:"Two steps", task:$t, questions:[{text:"Plug the lead back in", type:"do"},{text:"Seat the spare", type:"do"}]}')")"
  card="$(cr ask show "$q" --json)"
  [ "$(jq -r .type <<<"$card")" = do ]
  [ "$(jq -c '[.questions[].type]' <<<"$card")" = '["do","do"]' ]
  [ "$(jq -r .asked_by <<<"$card")" = worker ]
  idb="$(TITLE="Seat the spare" new_task --backend command --command true)"
  export CHARTROOM_TASK="$idb"
  qb="$(cr ask - <<<"$(jq -nc --arg t "$idb" '{title:"Shared", type:"read", task:$t, questions:[{text:"Plug the lead back in", type:"do"},{text:"Seat the spare", type:"do"}]}')")"
  [ "$(cr ask show "$qb" --json | jq -r .type)" = do ]
  [ "$(cr ask show "$qb" --json | jq -c '[.questions[].type]')" = '["do","do"]' ]
  qu="$(cr ask - <<<"$(jq -nc --arg t "$idb" '{title:"Half", task:$t, questions:[{text:"Plug the lead back in", type:"do"},{text:"Read the note"}]}')")"
  [ "$(cr ask show "$qu" --json | jq -r .type)" = do ]
  [ "$(cr ask show "$qu" --json | jq -r '.questions[0].type')" = do ]
  [ "$(cr ask show "$qu" --json | jq -r '.questions[1].type // "none"')" = none ]
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r --arg q "$q" '.[0].card' <<<"$open")" = "$q" ]
  [ "$(jq -r '.[0].kind' <<<"$open")" = blocked ]
  run cr steer "$id" "Plugged it in, carry on"
  [ "$status" -eq 0 ]
  wait_event "$id" ' exited: '
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$q" --json | jq -c '.answer.answers')" = '[]' ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = steer ]
  [[ "$(cr ask show "$q" --json | jq -r '.answer.note')" == "superseded by the steer ev-$id-"* ]]
}

@test "option markers accept a comma form and a trailing recommendation" {
  id="$(TITLE="Which side" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" decision "Which side? Options: (1, recommended) east (2) west"
  [ "$(cr app snapshot --json | jq -c --arg id "$id" '.needs[] | select(.task == $id) | .answer | {controls, rec: .options[0].rec, label: .options[0].label}')" = '{"controls":["east","west"],"rec":true,"label":"east"}' ]
  fid="$(TITLE="Which end" new_task --backend command --command true)"
  dispatch_mark "$fid"
  cr event "$fid" decision "Which end? Options: (1) east (2) west (RECOMMENDED)"
  [ "$(cr app snapshot --json | jq -c --arg id "$fid" '.needs[] | select(.task == $id) | .answer | {controls, label: .options[0].label, rec: .options[0].rec}')" = '{"controls":["west","east"],"label":"west","rec":true}' ]
  mid="$(TITLE="Which mark" new_task --backend command --command true)"
  dispatch_mark "$mid"
  cr event "$mid" decision "Which mark? Options: (1) east RECOMMENDED (2) west"
  [ "$(cr app snapshot --json | jq -c --arg id "$mid" '.needs[] | select(.task == $id) | .answer | {controls, label: .options[0].label}')" = '{"controls":["east","west"],"label":"east"}' ]
  cid="$(TITLE="Which launch" new_task --backend command --command true)"
  dispatch_mark "$cid"
  cr event "$cid" decision "Which launch? Options: (1) east, RECOMMENDED. (2) west."
  [ "$(cr app snapshot --json | jq -r --arg id "$cid" '.needs[] | select(.task == $id) | .answer.options[0].label')" = east ]
}

@test "a needs row with no last line still snapshots" {
  s="$(jq -n -c '{home:"/h", home_name:"h", machine:"m", version:"x", inbox:{waiting:[], approvals:[]},
    artifacts:[], cards:[], answers:{}, tells:[], snoozes:{}, focus:null, requests:[],
    rows:[{id:"t-rev", short_id:"abcd", title:"Read the note", state:"review", live:"idle", prs:[], has_report:true, last_event:null, last:null},
          {id:"t-blk", short_id:"efgh", title:"The lead is out", state:"blocked", live:"idle", prs:[], last_event:null, last:null}]}' |
    jq -c -f "$REPO_ROOT/lib/app/snapshot.jq")"
  [ "$(jq -c '[.needs[] | {task, kind, summary}] | sort_by(.task)' <<<"$s")" = '[{"task":"t-blk","kind":"blocked","summary":null},{"task":"t-rev","kind":"review","summary":null}]' ]
}

@test "flag tokens stay in the log and leave the status text" {
  id="$(TITLE="Wire the parser" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" progress --phase building "Wiring the parser."
  cr event "$id" blocked --needs human "The lead is out."
  log="$(events "$id")"
  grep -F -q ' progress: [phase:building] Wiring the parser.' <<<"$log"
  grep -F -q ' blocked: [needs:human] The lead is out.' <<<"$log"
  last="$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .last')"
  [[ "$last" != *'[needs:'* ]]
  [[ "$last" != *'[phase:'* ]]
  [[ "$last" == *'The lead is out.'* ]]
  lev="$(cr app snapshot --json | jq -r --arg id "$id" '.tasks[] | select(.id == $id) | .last_event')"
  [[ "$lev" != *'[needs:'* ]]
  [[ "$lev" != *'[phase:'* ]]
  [[ "$lev" == *'The lead is out.'* ]]
  bev="$(cr board --json | jq -r --arg id "$id" '.lanes.needs_you[] | select(.id == $id) | .last_event')"
  [[ "$bev" != *'[needs:'* ]]
  [[ "$bev" == *'The lead is out.'* ]]
}

@test "typed ask and event flags refuse a bad form" {
  id="$(new_task --backend command --command true)"
  run cr ask no-such-task-zz do "Plug the lead back in"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not a task"* ]]
  run cr ask "$id" do
  [ "$status" -ne 0 ]
  [[ "$output" == *"needs its text"* ]]
  run cr ask "$id" choose "Which bin?" --option
  [ "$status" -ne 0 ]
  [[ "$output" == *"--option needs a label"* ]]
  run cr ask "$id" open "What should the label say?" --why
  [ "$status" -ne 0 ]
  [[ "$output" == *"--why needs its reason"* ]]
  run cr ask "$id" choose "Which bin?" --note --option A --option B
  [ "$status" -ne 0 ]
  [[ "$output" == *"--note follows an --option"* ]]
  run cr ask "$id" do "Plug the lead back in" --attach noslash
  [ "$status" -ne 0 ]
  [[ "$output" == *"--attach takes an artifact ref"* ]]
  run cr ask "$id" do "Paste the reading" --attach "$id/missing-note"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no artifact 'missing-note'"* ]]
  run cr ask "$id" do "Plug the lead back in" --nope
  [ "$status" -ne 0 ]
  [[ "$output" == *"unknown flag"* ]]
  run cr ask "$id" do "Plug the lead back in" leftover
  [ "$status" -ne 0 ]
  [[ "$output" == *"unexpected argument"* ]]
  run cr ask - <<<'{"title":"Bad","questions":[{"text":"Keep it?","type":"shrug"}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"type is do, choose, approve, read or open"* ]]
  run cr ask - <<<'{"title":"One","questions":[{"text":"Which bin?","type":"choose","options":["Only one"]}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"choose needs at least two options"* ]]
  run cr ask - <<<'{"title":"Open","questions":[{"text":"What should the label say?","type":"open"}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"open needs why"* ]]
  run cr ask - <<<'{"title":"Back","returns":"paste","questions":[{"text":"Plug the lead back in","type":"do"}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"returns is output"* ]]
  run cr ask - <<<'{"title":"Clip","attach":["noslash"],"questions":[{"text":"Plug the lead back in","type":"do"}]}'
  [ "$status" -ne 0 ]
  [[ "$output" == *"attach is a list of artifact refs"* ]]
  run cr event "$id" decision --on ci "no"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--on goes with waiting"* ]]
  run cr event "$id" blocked --phase building "no"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--phase goes with progress"* ]]
  run cr event "$id" decision --class finance "no"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--class is plan"* ]]
  run cr event "$id" blocked --needs vendor "no"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--needs is human or crew"* ]]
  run cr event "$id" decision --class plan --class product "no"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--class given twice"* ]]
  run cr event "$id" blocked --needs human --needs crew "no"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--needs given twice"* ]]
  run cr event "$id" waiting --on ci --on review "no"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--on given twice"* ]]
  run cr event "$id" progress --phase building --phase ci "no"
  [ "$status" -ne 0 ]
  [[ "$output" == *"--phase given twice"* ]]
}

@test "a typed card posted while a task is working stays its own item" {
  id="$(TITLE="Ship the flag" new_task --backend command --command true)"
  dispatch_mark "$id"
  q="$(cr ask "$id" read "The deploy window moved to Thursday")"
  [ "$(cr ask show "$q" --json | jq -r '.asked_by')" = xo ]
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  cr event "$id" done "Shipped the flag. Need: turn the flag on in the console"
  printf '# Report\n\nShipped.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 2 ]
  [ "$(jq -c '[.[] | select(.type == "task") | {kind, type: .answer.type, guessed: .answer.guessed, card}]' <<<"$open")" = '[{"kind":"review","type":"do","guessed":true,"card":null}]' ]
  [ "$(jq -c --arg q "$q" '[.[] | select(.type == "card" and .id == $q) | .answer.controls]' <<<"$open")" = '[["Got it"]]' ]
}

@test "an approve card posted while a task is working stays its own item" {
  id="$(TITLE="Which region" new_task --backend command --command true)"
  dispatch_mark "$id"
  q="$(cr ask "$id" approve "May the worker push to the shared staging branch?")"
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  cr event "$id" decision "Which region holds the spare? Options: (1) RECOMMENDED: east (2) west"
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 2 ]
  [ "$(jq -c '[.[] | select(.type == "task") | {kind, type: .answer.type, guessed: .answer.guessed, controls: .answer.controls}]' <<<"$open")" = '[{"kind":"decide","type":"choose","guessed":true,"controls":["east","west"]}]' ]
  [ "$(jq -c --arg q "$q" '[.[] | select(.id == $q) | {type, controls: .answer.controls}]' <<<"$open")" = '[{"type":"card","controls":["Yes","No"]}]' ]
}

@test "a declared ask is not withdrawn because an older ask was never steered" {
  id="$(TITLE="Which region" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked "CI is red on an unrelated flake."
  cr event "$id" progress "Reran it myself; green now."
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" choose "Which region holds the spare?" --option east --recommended --option west)"
  unset CHARTROOM_TASK
  [ "$(cr ask show "$q" --json | jq -r '.asked_by')" = worker ]
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  cr event "$id" decision --class product "Which region holds the spare?"
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c '.[0] | {kind, type: .answer.type, guessed: .answer.guessed, controls: .answer.controls, card}' <<<"$open")" = "$(jq -nc --arg q "$q" '{kind:"decide", type:"choose", guessed:false, controls:["east","west"], card:$q}')" ]
  [ "$(jq -r '.[0].id' <<<"$open")" = "$forid" ]
}

@test "a newer ask keeps the worker card posted on the earlier one" {
  id="$(TITLE="Spare lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Replug the lead")"
  unset CHARTROOM_TASK
  first="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$first" == ev-"$id"-* ]]
  run cr event "$id" blocked --needs human "The spare lead is out."
  [ "$status" -eq 0 ]
  [[ "$output" != *"superseded"* ]]
  newfor="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$newfor" == ev-"$id"-* ]]
  [ "$newfor" != "$first" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  s="$(cr app snapshot --json)"
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 1 ]
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c --arg q "$q" '.[0] | {kind, type: .answer.type, guessed: .answer.guessed, card}' <<<"$open")" = "$(jq -nc --arg q "$q" '{kind:"blocked", type:"do", guessed:false, card:$q}')" ]
}

@test "a card posted before its ask is withdrawn when a newer ask arrives" {
  id="$(TITLE="Spare lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Replug the lead")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  [ "$(cr ask show "$q" --json | jq -r .log_off)" = "${forid##*-}" ]
  export CHARTROOM_TASK="$id"
  run cr event "$id" blocked --needs human "The spare lead is out."
  unset CHARTROOM_TASK
  [ "$status" -eq 0 ]
  [[ "$output" == *"chartroom: $q was superseded by the ask ev-$id-"* ]]
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$forid" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = ask ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$q" --json | jq -c '.answer.answers')" = '[]' ]
  note="$(cr ask show "$q" --json | jq -r '.answer.note')"
  [[ "$note" == "superseded by the ask ev-$id-"* ]]
  [ "$note" != "superseded by the ask $forid" ]
}

@test "a refused accept leaves a done-linked read unanswered" {
  id="$(TITLE="Read the flag" new_task --kind ship --backend hc:codex)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" read "The flag is on in staging")"
  unset CHARTROOM_TASK
  cr event "$id" done "The flag is on in staging."
  printf '# Report\n\nThe flag.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  run cr accept "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cold review for $id has not started"* ]]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = review ]
  ! grep -q 'note: accepted' <<<"$(events "$id")"
  s="$(cr app snapshot --json)"
  [ "$(jq -r --arg q "$q" '.needs[] | select(.id == $q) | .sent' <<<"$s")" = null ]
}

@test "a newer decision keeps both worker cards posted on the blocked ask" {
  id="$(TITLE="Which bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  export CHARTROOM_TASK="$id"
  qd="$(cr ask "$id" do "Plug the lead back in")"
  sleep 1
  qc="$(cr ask "$id" choose "Which bin?" --option east --option west)"
  unset CHARTROOM_TASK
  blocked="$(cr ask show "$qd" --json | jq -r .for)"
  [[ "$blocked" == ev-"$id"-* ]]
  [ "$(cr ask show "$qc" --json | jq -r .for)" = "$blocked" ]
  run cr event "$id" decision "Which bin?"
  [ "$status" -eq 0 ]
  [[ "$output" != *"superseded"* ]]
  newfor="$(cr ask show "$qd" --json | jq -r .for)"
  [[ "$newfor" == ev-"$id"-* ]]
  [ "$newfor" != "$blocked" ]
  [ "$(cr ask show "$qc" --json | jq -r .for)" = "$newfor" ]
  [ "$(cr ask show "$qd" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$qc" --json | jq -r '.answer')" = null ]
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c --arg q "$qd" '[.[] | select(.type == "task") | {kind, type: .answer.type, guessed: .answer.guessed, card, controls: .answer.controls}]' <<<"$open")" = "$(jq -nc --arg q "$qd" '[{kind:"decide", type:"do", guessed:false, card:$q, controls:["Done it","Couldn'"'"'t do it"]}]')" ]
  [ "$(jq '.[0].questions | length' <<<"$open")" -eq 2 ]
  [ "$(jq -c --arg q "$qc" '.[0].questions[] | select(.card == $q) | .controls' <<<"$open")" = '["east","west"]' ]
  [ "$(jq --arg q "$qc" '[.[] | select(.id == $q)] | length' <<<"$open")" -eq 0 ]
}

@test "a choose declared on an open blocked ask stays when the decision is logged" {
  id="$(TITLE="Which region" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  cr event "$id" blocked --needs crew "The lead is out."
  q="$(cr ask "$id" choose "Which region holds the spare?" --option east --recommended --option west)"
  unset CHARTROOM_TASK
  first="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$first" == ev-"$id"-* ]]
  run cr event "$id" decision --class product "Which region holds the spare?"
  [ "$status" -eq 0 ]
  [[ "$output" != *"superseded"* ]]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  newfor="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$newfor" == ev-"$id"-* ]]
  [ "$newfor" != "$first" ]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c --arg q "$q" '.[0] | {kind, type: .answer.type, guessed: .answer.guessed, controls: .answer.controls, card}' <<<"$open")" = "$(jq -nc --arg q "$q" '{kind:"decide", type:"choose", guessed:false, controls:["east","west"], card:$q}')" ]
}

@test "a worker card posted onto a blocked ask stays when done arrives with nothing between" {
  id="$(TITLE="Ship the bins" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  loff="$(cr ask show "$q" --json | jq -r .log_off)"
  [[ "$loff" =~ ^[0-9]+$ ]]
  [ "$loff" -gt "${forid##*-}" ]
  run cr event "$id" done "Shipped the bins. Need: turn the flag on in the console"
  [ "$status" -eq 0 ]
  [[ "$output" != *"superseded"* ]]
  printf '# Report\n\nShipped.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  newfor="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$newfor" == ev-"$id"-* ]]
  [ "$newfor" != "$forid" ]
  [[ "$(tail -c +"$(( ${newfor##*-} + 1 ))" "$(log_of "$id")" | head -n 1)" == *"done:"* ]]
  [ "$(cr ask show "$q" --json | jq -r .log_off)" = "$loff" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  s="$(cr app snapshot --json)"
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 1 ]
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 2 ]
  [ "$(jq -c '[.[] | select(.type == "task") | {kind, type: .answer.type, guessed: .answer.guessed, card}]' <<<"$open")" = '[{"kind":"review","type":"do","guessed":false,"card":null}]' ]
  [ "$(jq -c --arg q "$q" '[.[] | select(.type == "card" and .id == $q) | {type: .answer.type, guessed: .answer.guessed, controls: .answer.controls}]' <<<"$open")" = '[{"type":"do","guessed":false,"controls":["Done it","Couldn'"'"'t do it"]}]' ]
  run cr accept "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"$q (do) still needs an answer: Plug the lead back in"* ]]
}

@test "a flag token stays out of the ask text" {
  id="$(TITLE="Which region" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" decision --class product "Which region holds the spare?"
  ev="$(cr app snapshot --json | jq -r --arg id "$id" '.needs[] | select(.task == $id) | .id')"
  [[ "$ev" == ev-"$id"-* ]]
  [ "$(cr ask show "$ev" --json | jq -r .text)" = "Which region holds the spare?" ]
  [[ "$(cr ask show "$ev" --json | jq -r .line)" == *"[class:product] Which region holds the spare?"* ]]

  id2="$(TITLE="Spare bin" new_task --backend command --command true)"
  dispatch_mark "$id2"
  cr event "$id2" decision "The spare sits in [class:plan] the east bin."
  ev2="$(cr app snapshot --json | jq -r --arg id "$id2" '.needs[] | select(.task == $id) | .id')"
  [[ "$(cr ask show "$ev2" --json | jq -r .text)" == *"in [class:plan] the east bin."* ]]
  [[ "$(cr ask show "$ev2" --json | jq -r .line)" == *"[class:plan]"* ]]
}

@test "answering a folded typed card from the app steers the worker" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  run cr ask answer "$q" --via app --note "Done it"
  [ "$status" -eq 0 ]
  [[ "$output" == *"(steered to the worker)"* ]]
  grep -F -q "steered: The commander answered your ask from the app." <<<"$(events "$id")"
  [[ "$(cr tell list --json | jq -r '.[-1].text')" == *"$id"* ]]
  [ "$(cr ask show "$q" --json | jq -r '.answer.steered')" = true ]

  inbox="$(cr ask --inbox approve "Ship the draft?")"
  run cr ask answer "$inbox" --via app - <<<'{"action":"approve"}'
  [ "$status" -eq 0 ]
  [[ "$output" != *"steered"* ]]
}

@test "waiting --on keeps the human sentence on a store home" {
  command -v python3 >/dev/null && python3 -c 'import sqlite3' 2>/dev/null || skip "no python3 with sqlite3"
  export CHARTROOM_DB="$BATS_TEST_TMPDIR/state/chartroom/chartroom.db"
  cr init >/dev/null
  printf 'CHARTROOM_STORE=sqlite\n' >>"$CHARTROOM_HOME/config"
  id="$(TITLE="Wait on CI" new_task --backend command --command true)"
  [ ! -e "$CHARTROOM_HOME/tasks/$id/meta.json" ]
  dispatch_mark "$id"
  cr event "$id" waiting --on ci "CI on PR 12 until 2099-01-01T10:30:00Z"
  run cr status --json
  [ "$status" -eq 0 ]
  [ "$(jq -r --arg id "$id" '.[] | select(.id == $id) | .waiting_on' <<<"$output")" = "CI on PR 12 until 2099-01-01T10:30:00Z" ]
  [ "$(jq -r --arg id "$id" '.[] | select(.id == $id) | .waiting_until' <<<"$output")" = "2099-01-01T10:30:00Z" ]
  [ "$(cr app snapshot --json | jq -r --arg id "$id" '.tasks[] | select(.id == $id) | .waiting_on')" = "CI on PR 12 until 2099-01-01T10:30:00Z" ]
}

@test "an awaiting-input line after a blocked ask keeps the typed card on that row" {
  id="$(TITLE="The lead is out" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  q="$(cr ask "$id" do "Plug the lead back in")"
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  printf '%s agent: awaiting-input: hc: agent is waiting on an approval or question prompt\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$CHARTROOM_HOME/tasks/$id/events.log"
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c --arg q "$q" '.[0] | {kind, type: .answer.type, card}' <<<"$open")" = "$(jq -nc --arg q "$q" '{kind:"blocked", type:"do", card:$q}')" ]
}

@test "the brief teaches the typed ask and still shows the Options form" {
  id="$(new_task --backend command --command true)"
  b="$CHARTROOM_HOME/tasks/$id/brief.md"
  grep -q 'Options: (1) ... (2) ...' "$b"
  grep -q 'Replug the sensor straight into the Mac' "$b"
  grep -q -- '--needs human' "$b"
  grep -q -- '--phase' "$b"
  block="$(awk '/declare how it is answered/,/For example/' "$b")"
  aska="$(printf '%s\n' "$block" | grep -n -F "ask $id do|choose|approve|read|open" | head -1 | cut -d: -f1)"
  eva="$(printf '%s\n' "$block" | grep -n -F "event $id <kind>" | head -1 | cut -d: -f1)"
  [ -n "$aska" ] && [ -n "$eva" ] && [ "$aska" -lt "$eva" ]
  pid="$(new_task --plan-gate --backend command --command true)"
  pb="$CHARTROOM_HOME/tasks/$pid/brief.md"
  grep -q "event $pid decision \"plan ready for approval\"" "$pb"
  ! grep -q "event $pid decision --class plan" "$pb"
}

@test "a steer does not close a typed card, and answering one does not cancel another" {
  id="$(TITLE="Ship the draft" new_task --backend command --command true)"
  dispatch_mark "$id"
  q="$(cr ask "$id" approve "Ship the draft?")"
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  run cr steer "$id" "carry on with the east bin"
  [ "$status" -eq 0 ]
  wait_event "$id" ' exited: '
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  run cr ask withdraw "$q" "no longer needed"
  [ "$status" -eq 0 ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.note')" = "no longer needed" ]

  id2="$(TITLE="Which region" new_task --backend command --command true)"
  dispatch_mark "$id2"
  cr event "$id2" blocked --needs human "The lead is out."
  qd="$(cr ask "$id2" do "Plug the lead back in")"
  qc="$(cr ask "$id2" choose "Which region?" --option east --recommended --option west)"
  forid="$(cr ask show "$qd" --json | jq -r .for)"
  [[ "$forid" == ev-"$id2"-* ]]
  [ "$(cr ask show "$qc" --json | jq -r .for)" = "$forid" ]
  # A terminal answer records the do and leaves the task blocked. The row keeps the still-open
  # choose. The answered do is not a question on that row.
  run cr ask answer "$qd" --note "Done it"
  [ "$status" -eq 0 ]
  [ "$(events "$id2" | grep -c ' steered: ')" -eq 0 ]
  [ "$(cr status --json | jq -r --arg id "$id2" '.[] | select(.id == $id) | .state')" = blocked ]
  [ "$(cr ask show "$qc" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$qd" --json | jq -r '.answer.withdrawn // false')" = false ]
  open="$(cr app snapshot --json | jq -c --arg id "$id2" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r '.[0].type' <<<"$open")" = task ]
  [ "$(jq -r '.[0].kind' <<<"$open")" = blocked ]
  [ "$(jq -r '.[0].card' <<<"$open")" = "$qc" ]
  [ "$(jq '.[0].questions | length' <<<"$open")" -eq 1 ]
  [ "$(jq -r '.[0].questions[0].card' <<<"$open")" = "$qc" ]
  [ "$(jq -r '.[0].questions[0].answered_at // "open"' <<<"$open")" = open ]
  [ "$(jq --arg q "$qd" '[.[0].questions[] | select(.card == $q)] | length' <<<"$open")" -eq 0 ]
  [ "$(jq -c '.[0].answer.controls' <<<"$open")" = '["east","west"]' ]
}

@test "a steer before the event does not withdraw the card, and the event binds it" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  [ "$(cr ask show "$q" --json | jq -r '.asked_by')" = worker ]
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  run cr steer "$id" "carry on with the east bin"
  [ "$status" -eq 0 ]
  wait_event "$id" ' exited: '
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  cr event "$id" blocked --needs human "The lead is out."
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c --arg q "$q" '.[0] | {kind, type: .answer.type, card}' <<<"$open")" = "$(jq -nc --arg q "$q" '{kind:"blocked", type:"do", card:$q}')" ]
}

@test "a progress report after a blocked ask keeps the question and the card" {
  id="$(TITLE="The lead is out" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  cr event "$id" progress "Got past it myself."
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = blocked ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$forid" ]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c --arg q "$q" '.[0] | {kind, type: .answer.type, card}' <<<"$open")" = "$(jq -nc --arg q "$q" '{kind:"blocked", type:"do", card:$q}')" ]
  [ "$(jq -r '.[0].questions[0].text' <<<"$open")" = "Plug the lead back in" ]
  [[ "$(jq -r '.[0].text' <<<"$open")" == *"The lead is out."* ]]
  [[ "$(jq -r '.[0].summary' <<<"$open")" != *"Got past it myself"* ]]
  [[ "$(cr app task "$id" --json | jq -r .ask.line)" == *"The lead is out."* ]]
  run cr ask answer "$q" --note "Done it"
  [ "$status" -eq 0 ]
}

@test "answering a card on a finished task records it and does not steer" {
  id="$(TITLE="Read the note" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" read "Read the note")"
  unset CHARTROOM_TASK
  cr event "$id" done "The note is written."
  printf '# Report\n\nThe note.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = review ]
  run cr ask answer "$q" --via app --note "Got it"
  [ "$status" -eq 0 ]
  [[ "$output" != *steered* ]]
  [[ "$output" == *told* ]]
  ! grep -q 'steered:' "$CHARTROOM_HOME/tasks/$id/events.log"
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = review ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn // false')" = false ]
  [[ "$(cr ask show "$q" --json | jq -r '.answer.words')" == *"Got it"* ]]
  [ "$(cr tell list --json | jq -r '.[-1].re')" = "$id" ]
  [[ "$(cr tell list --json | jq -r '.[-1].text')" == *"Got it"* ]]
}

@test "a declared type beats plan wording" {
  id="$(TITLE="Which region" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" choose "Which region?" --option east --recommended --option west)"
  unset CHARTROOM_TASK
  cr event "$id" decision "The plan is ready for approval: pick the region first."
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c --arg q "$q" '.[0] | {kind, type: .answer.type, guessed: .answer.guessed, controls: .answer.controls, card}' <<<"$open")" = "$(jq -nc --arg q "$q" '{kind:"decide", type:"choose", guessed:false, controls:["east","west"], card:$q}')" ]

  id2="$(TITLE="Ship the draft" new_task --backend command --command true)"
  dispatch_mark "$id2"
  cr event "$id2" decision --class plan "The bins are packed."
  [ "$(cr app snapshot --json | jq -c --arg id "$id2" '.needs[] | select(.task == $id) | {kind, type: .answer.type, guessed: .answer.guessed, controls: .answer.controls}')" = '{"kind":"approve","type":"approve","guessed":false,"controls":["Yes","No"]}' ]
}

@test "a worker card on a blocked ask survives progress and the next decision keeps it" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked "The lead is out."
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Replug the lead")"
  unset CHARTROOM_TASK
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  [ "$(cr ask show "$q" --json | jq -r '.asked_by')" = worker ]
  cr event "$id" progress "Carrying on."
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$forid" ]
  s="$(cr app snapshot --json)"
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 1 ]
  run cr event "$id" decision "Which region? Options: (1) RECOMMENDED: east (2) west"
  [ "$status" -eq 0 ]
  [[ "$output" != *"superseded"* ]]
  newfor="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$newfor" == ev-"$id"-* ]]
  [ "$newfor" != "$forid" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  s="$(cr app snapshot --json)"
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 1 ]
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c --arg q "$q" '[.[] | select(.type == "task") | {kind, type: .answer.type, guessed: .answer.guessed, card, controls: .answer.controls}]' <<<"$open")" = "$(jq -nc --arg q "$q" '[{kind:"decide", type:"do", guessed:false, card:$q, controls:["Done it","Couldn'"'"'t do it"]}]')" ]
}

@test "only a flag token right after the kind counts" {
  id="$(TITLE="Which region" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" decision "The spare sits in [class:plan] the east bin. Options: (1) RECOMMENDED: east (2) west"
  [ "$(cr app snapshot --json | jq -c --arg id "$id" '.needs[] | select(.task == $id) | {kind, type: .answer.type, guessed: .answer.guessed, controls: .answer.controls}')" = '{"kind":"decide","type":"choose","guessed":true,"controls":["east","west"]}' ]

  id2="$(TITLE="Ship the draft" new_task --backend command --command true)"
  dispatch_mark "$id2"
  cr event "$id2" decision --class plan "Ready for a look."
  [ "$(cr app snapshot --json | jq -c --arg id "$id2" '.needs[] | select(.task == $id) | {kind, type: .answer.type, guessed: .answer.guessed}')" = '{"kind":"approve","type":"approve","guessed":false}' ]
}

@test "accepting finished tasks on a store home records Got it on a read linked to the done" {
  command -v python3 >/dev/null && python3 -c 'import sqlite3' 2>/dev/null || skip "no python3 with sqlite3"
  export CHARTROOM_DB="$BATS_TEST_TMPDIR/state/chartroom/chartroom.db"
  cr init >/dev/null
  printf 'CHARTROOM_STORE=sqlite\n' >>"$CHARTROOM_HOME/config"
  finish() {
    local id q
    id="$(TITLE="$1" new_task --backend command --command true)"
    [ ! -e "$CHARTROOM_HOME/tasks/$id/meta.json" ]
    dispatch_mark "$id"
    export CHARTROOM_TASK="$id"
    q="$(cr ask "$id" read "Read the note")"
    unset CHARTROOM_TASK
    cr event "$id" done "The note is written."
    printf '# Report\n\nThe note.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
    printf '%s\n' "$id $q"
  }
  read -r id1 q1 <<<"$(finish "Read the east note")"
  read -r id2 q2 <<<"$(finish "Read the west note")"
  [[ "$(cr ask show "$q1" --json | jq -r .for)" == ev-"$id1"-* ]]
  [[ "$(cr ask show "$q2" --json | jq -r .for)" == ev-"$id2"-* ]]
  run cr accept "$id1" "$id2"
  [ "$status" -eq 0 ]
  [ "$(cr ask show "$q1" --json | jq -r '.answer.via')" = accept ]
  [ "$(cr ask show "$q1" --json | jq -r '.answer.answers[0].choice')" = "Got it" ]
  [ "$(cr ask show "$q1" --json | jq -r '.answer.withdrawn // false')" = false ]
  [ "$(cr ask show "$q2" --json | jq -r '.answer.via')" = accept ]
  [ "$(cr ask show "$q2" --json | jq -r '.answer.answers[0].choice')" = "Got it" ]
  [ "$(cr ask show "$q2" --json | jq -r '.answer.withdrawn // false')" = false ]
}

@test "the skill answers one card with steer --answers and leaves a plain steer open" {
  grep -q 'chartroom ask withdraw' "$REPO_ROOT/skills/chartroom/SKILL.md"
  grep -q 'steer <id> --answers <q-id>' "$REPO_ROOT/skills/chartroom/SKILL.md"
  [ "$(grep -c 'superseded by the newer ask' "$REPO_ROOT/skills/chartroom/SKILL.md")" -eq 1 ]
  grep -q 'Only an answer settles a card' "$REPO_ROOT/docs/app.md"
  ! grep -q 'Only an answer settles a card' "$REPO_ROOT/skills/chartroom/SKILL.md"
  ! grep -q 'records the cards already linked' "$REPO_ROOT/skills/chartroom/SKILL.md"
  ! grep -q 'Do not withdraw a card because a steer landed' "$REPO_ROOT/skills/chartroom/SKILL.md"
  ! grep -q 'withdraw that card' "$REPO_ROOT/skills/chartroom/SKILL.md"
  run cr ask --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"mark one --recommended"* ]]
  [[ "$output" != *"one of them --recommended"* ]]
}

@test "logging the event before the ask is one desk item" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  [ -z "${CHARTROOM_TASK:-}" ]
  cr event "$id" blocked --needs human "The lead is out."
  q="$(cr ask "$id" do "Plug the lead back in")"
  [ "$(cr ask show "$q" --json | jq -r '.asked_by')" = xo ]
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c --arg q "$q" '.[0] | {type, kind, card}' <<<"$open")" = "$(jq -nc --arg q "$q" '{type:"task", kind:"blocked", card:$q}')" ]
  askline="$(grep -n 'chartroom ask <id> do' "$REPO_ROOT/skills/join/SKILL.md" | head -1 | cut -d: -f1)"
  evline="$(grep -n 'chartroom event <id> blocked --needs human' "$REPO_ROOT/skills/join/SKILL.md" | head -1 | cut -d: -f1)"
  [ -n "$askline" ] && [ -n "$evline" ] && [ "$askline" -lt "$evline" ]
}

@test "answering the do card from the app leaves the choose card on the same ask" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  export CHARTROOM_TASK="$id"
  qd="$(cr ask "$id" do "Plug the lead back in")"
  qc="$(cr ask "$id" choose "Which bin?" --option east --recommended --option west)"
  unset CHARTROOM_TASK
  forid="$(cr ask show "$qd" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  [ "$(cr ask show "$qc" --json | jq -r .for)" = "$forid" ]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq '.[0].questions | length' <<<"$open")" -eq 2 ]
  run cr ask answer "$qd" --via app --note "Done it"
  [ "$status" -eq 0 ]
  [[ "$output" == *"(steered to the worker)"* ]]
  [ "$(cr ask show "$qd" --json | jq -r '.answer.via')" = app ]
  [ "$(cr ask show "$qd" --json | jq -r '.answer.withdrawn // false')" = false ]
  [ "$(cr ask show "$qc" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$qc" --json | jq -r '.answer.withdrawn // false')" = false ]
  [ "$(events "$id" | grep -c ' steered: ')" -eq 1 ]
  grep -F -q "steered: The commander answered your ask from the app." <<<"$(events "$id")"
  ! grep -q "has moved on" <<<"$(events "$id")"
  # The steer answers the do and leaves the choose on the same ask. It stays on the desk.
  s="$(cr app snapshot --json)"
  [ "$(jq 'length' <<<"$(card_hits "$s" "$qc")")" -eq 1 ]
  [ "$(cr app task "$id" --json | jq -r --arg q "$qc" '[.cards[] | select(.id == $q)] | length')" -eq 1 ]
}

@test "a comment and a dispatch close no typed card" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  loose="$(cr ask "$id" read "Read the loose note")"
  cr event "$id" note "dispatched via command"
  [ "$(cr ask show "$loose" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$loose" --json | jq -r '.for // "none"')" = none ]
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  forq="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forq" == ev-"$id"-* ]]
  [ "$(cr ask show "$loose" --json | jq -r '.for // "none"')" = none ]
  run cr steer "$id" "The commander: which lead do you mean?"
  [ "$status" -eq 0 ]
  wait_event "$id" ' exited: '
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = steer ]
  [ "$(cr ask show "$q" --json | jq -c '.answer.answers')" = '[]' ]
  [[ "$(cr ask show "$q" --json | jq -r '.answer.note')" == "superseded by the steer ev-$id-"* ]]
  [ "$(cr ask show "$loose" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$loose" --json | jq -r '.for // "none"')" = none ]
  cr event "$id" note "dispatched via command"
  cr event "$id" progress "Got past it myself."
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$loose" --json | jq -r '.answer')" = null ]
  # The steer withdrew the worker card. The dispatch did not withdraw the other card.
  s="$(cr app snapshot --json)"
  [ "$(jq --arg id "$id" '[.needs[], .holding[] | select(.task == $id and .type == "task")] | length' <<<"$s")" -eq 0 ]
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 0 ]
  [ "$(jq -c --arg q "$loose" '.needs[] | select(.id == $q) | .answer.controls' <<<"$s")" = '["Got it"]' ]
  [ "$(cr app task "$id" --json | jq -r --arg q "$q" --arg loose "$loose" '[.cards[].id] | index($q) == null and index($loose) != null')" = true ]
}

@test "a second-mate steer withdraws the worker card and a later answer is refused" {
  id="$(TITLE="Which bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" decision "Which bin? Options: (1) RECOMMENDED: east (2) west"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" choose "Which bin?" --option east --recommended --option west)"
  unset CHARTROOM_TASK
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  export CHARTROOM_SECOND_MATE=on
  run cr steer "$id" --by second-mate "Take the east bin; it is within spec."
  unset CHARTROOM_SECOND_MATE
  [ "$status" -eq 0 ]
  wait_event "$id" ' exited: '
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = steer ]
  [ "$(cr ask show "$q" --json | jq -c '.answer.answers')" = '[]' ]
  [ -n "$(cr ask show "$q" --json | jq -r '.answer.at')" ]
  [[ "$(cr ask show "$q" --json | jq -r '.answer.note')" == "superseded by the steer ev-$id-"* ]]
  [[ "$(events "$id")" == *"steered: [second-mate] Take the east bin; it is within spec."* ]]
  run cr ask answer "$q" --pick 1
  [ "$status" -ne 0 ]
  [[ "$output" == *"already answered"* ]]
  [[ "$output" == *"withdrawn"* ]]
}

@test "steer --answers records only the named card via the sender" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  export CHARTROOM_TASK="$id"
  qd="$(cr ask "$id" do "Plug the lead back in")"
  qc="$(cr ask "$id" choose "Which bin?" --option east --recommended --option west)"
  unset CHARTROOM_TASK
  run cr steer "$id" --answers q-abcd "Plug the east lead."
  [ "$status" -ne 0 ]
  [[ "$output" == *"no card q-abcd"* ]]
  ! grep -q ' steered: ' <<<"$(events "$id")"
  run cr steer "$id" --answers "$qd" "Plug the east lead."
  [ "$status" -eq 0 ]
  wait_event "$id" ' exited: '
  [ "$(cr ask show "$qd" --json | jq -r '.answer.via')" = xo ]
  [ "$(cr ask show "$qd" --json | jq -r '.answer.words')" = "Plug the east lead." ]
  [ "$(cr ask show "$qd" --json | jq -r '.answer.withdrawn // false')" = false ]
  [ "$(cr app task "$id" --json | jq -c --arg q "$qd" '[.decisions[] | select(.card == $q) | .questions]')" = '[[{"text":"Plug the lead back in","choice":"Plug the east lead.","note":null}]]' ]
  [ "$(cr ask show "$qc" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$qc" --json | jq -r '.answer.withdrawn // false')" = false ]
  run cr steer "$id" --answers "$qd" "A later line."
  [ "$status" -eq 0 ]
  [ "$(cr ask show "$qd" --json | jq -r '.answer.words')" = "Plug the east lead." ]
  [ "$(cr ask show "$qc" --json | jq -r '.answer')" = null ]
  [ "$(events "$id" | grep -c ' steered: ')" -eq 2 ]
}

@test "a late answer on a posted card is delivered as a steer" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  # Posted from outside the worker, so the newer decision leaves it on the earlier ask.
  q="$(cr ask "$id" do "Plug the lead back in")"
  [ "$(cr ask show "$q" --json | jq -r .asked_by)" = xo ]
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  cr event "$id" decision "Which region? Options: (1) RECOMMENDED: east (2) west"
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$forid" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  run cr ask answer "$q" --via app --note "Done it"
  [ "$status" -eq 0 ]
  [[ "$output" != *"nothing was sent"* ]]
  [[ "$output" == *"(steered to the worker)"* ]]
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = app ]
  grep -F -q "steered: this may be late; the task has moved on. The commander answered your ask from the app." <<<"$(events "$id")"
}

@test "a worker binds an ask posted before the event and one posted after" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  [ "$(cr ask show "$q" --json | jq -r .asked_by)" = worker ]
  cr event "$id" blocked --needs human "The lead is out."
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r '.[0].card' <<<"$open")" = "$q" ]

  id2="$(TITLE="The spare lead" new_task --backend command --command true)"
  dispatch_mark "$id2"
  cr event "$id2" blocked --needs human "The spare is out."
  export CHARTROOM_TASK="$id2"
  q2="$(cr ask "$id2" do "Plug the spare back in")"
  unset CHARTROOM_TASK
  [ "$(cr ask show "$q2" --json | jq -r .asked_by)" = worker ]
  [[ "$(cr ask show "$q2" --json | jq -r .for)" == ev-"$id2"-* ]]
  open="$(cr app snapshot --json | jq -c --arg id "$id2" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r '.[0].card' <<<"$open")" = "$q2" ]
}

@test "a joined session binds an ask posted before the event and one posted after" {
  cr init >/dev/null
  export CLAUDECODE=1 CLAUDE_PID=$$ CLAUDE_CODE_SESSION_ID=sess-join-ask1
  [ -z "${CHARTROOM_TASK:-}" ]
  id="$(cd "$PROJECT" && cr join --title "Plug the lead" | sed -n 's/^id=//p')"
  [ -n "$id" ]
  [[ "$(cd "$PROJECT" && cr join --title "Plug the lead")" == *"CHARTROOM_TASK=$id"* ]]
  [ -z "${CHARTROOM_TASK:-}" ]
  q="$(cr ask "$id" do "Plug the lead back in")"
  [ "$(cr ask show "$q" --json | jq -r .asked_by)" = worker ]
  cr event "$id" blocked --needs human "The lead is out."
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r '.[0].card' <<<"$open")" = "$q" ]

  export CLAUDE_CODE_SESSION_ID=sess-join-ask2
  id2="$(cd "$PROJECT" && cr join --title "The spare lead" | sed -n 's/^id=//p')"
  [ -n "$id2" ] && [ "$id2" != "$id" ]
  cr event "$id2" blocked --needs human "The spare is out."
  q2="$(cr ask "$id2" do "Plug the spare back in")"
  [ "$(cr ask show "$q2" --json | jq -r .asked_by)" = worker ]
  [[ "$(cr ask show "$q2" --json | jq -r .for)" == ev-"$id2"-* ]]
  open="$(cr app snapshot --json | jq -c --arg id "$id2" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r '.[0].card' <<<"$open")" = "$q2" ]
}

# A typed card pushed the way a device pushes events: fleet ingest, no live device.
pin_device() { # <id>
  mkdir -p "$BATS_TEST_TMPDIR/fleet/tasks/acme"
  jq -nc --arg h "$CHARTROOM_HOME" '{device:"n-0123456789ab", attempt:1, home_path:$h}' \
    >"$BATS_TEST_TMPDIR/fleet/tasks/acme/$1.json"
}

@test "a typed ask from another machine reaches the desk with its event" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  pin_device "$id"
  miss="$(jq -nc --arg id "$id" --arg line "2026-01-01T00:00:00Z blocked: The spare is out." \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:"q-0ff1", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-01T00:00:00Z",
            title:"Plug the lead back in", questions:[{id:1, text:"Plug the lead back in", type:"do"}]},
      for_line:$line}')"
  run cr fleet ingest asks <<<"$miss"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not here yet"* ]]
  [ ! -e "$CHARTROOM_HOME/questions/q-0ff1.json" ]

  early="$(jq -nc --arg id "$id" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:"q-0aa1", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-01T00:00:00Z",
            log_off:0, title:"Plug the lead back in", questions:[{id:1, text:"Plug the lead back in", type:"do"}]},
      for_line:""}')"
  run cr fleet ingest asks <<<"$early"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = true ]
  run cr fleet ingest asks <<<"$early"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = false ]
  [ "$(cr ask show q-0aa1 --json | jq -r '.for // "none"')" = none ]
  [ "$(cr ask show q-0aa1 --json | jq -r '.log_off // "none"')" = none ]
  [ "$(cr ask show q-0aa1 --json | jq -r .asked_by)" = worker ]
  run cr fleet ingest asks <<<"$(jq -nc --arg id "$id" --arg line "2026-01-01T00:00:00Z blocked: The spare is out." \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:"q-0aa1", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-01T00:00:00Z",
            title:"Plug the lead back in", questions:[{id:1, text:"Plug the lead back in", type:"do"}]},
      for_line:$line}')"
  [ "$status" -ne 0 ]
  [[ "$output" == *"not here yet"* ]]
  [ "$(cr ask show q-0aa1 --json | jq -r '.for // "none"')" = none ]
  blocked="2026-01-02T00:00:00Z blocked: The lead is out."
  run cr fleet ingest events <<<"$(jq -nc --arg id "$id" --arg line "$blocked" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab", offset:0, lines:[$line]}')"
  [ "$status" -eq 0 ]
  # No log_off on this home, so the clock does not bind it when the line arrives.
  [ "$(cr ask show q-0aa1 --json | jq -r '.for // "none"')" = none ]
  [ "$(cr ask show q-0aa1 --json | jq -r '.answer')" = null ]
  decision="2026-01-03T00:00:00Z decision: Which region? Options: (1) RECOMMENDED: east (2) west"
  run cr fleet ingest events <<<"$(jq -nc --arg id "$id" --arg line "$decision" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab", offset:1, lines:[$line]}')"
  [ "$status" -eq 0 ]
  [ "$(cr ask show q-0aa1 --json | jq -r '.for // "none"')" = none ]
  [ "$(cr ask show q-0aa1 --json | jq -r '.answer')" = null ]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 2 ]
  [ "$(jq -c '[.[] | select(.type == "task") | {kind, controls: .answer.controls}]' <<<"$open")" = '[{"kind":"decide","controls":["east","west"]}]' ]
  [ "$(jq -r '[.[] | select(.type == "task") | .card] | .[0]' <<<"$open")" != q-0aa1 ]
  [ "$(jq -c '[.[] | select(.type == "card" and .id == "q-0aa1") | .answer.controls]' <<<"$open")" = '[["Done it","Couldn'"'"'t do it"]]' ]

  relink="$(jq -nc --arg id "$id" --arg line "$decision" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:"q-0aa1", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-01T00:00:00Z",
            title:"Plug the lead back in", questions:[{id:1, text:"Plug the lead back in", type:"do"}]},
      for_line:$line}')"
  run cr fleet ingest asks <<<"$relink"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = false ]
  linked="$(cr ask show q-0aa1 --json | jq -r .for)"
  [[ "$linked" == ev-"$id"-* ]]
  off="${linked##*-}"
  [[ "$(tail -c +"$((off + 1))" "$(log_of "$id")" | head -n 1)" == *"decision:"* ]]
  one="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$one")" -eq 1 ]
  [ "$(jq -c '.[0] | {kind, type: .answer.type, guessed: .answer.guessed, card, controls: .answer.controls}' <<<"$one")" = '{"kind":"decide","type":"do","guessed":false,"card":"q-0aa1","controls":["Done it","Couldn'"'"'t do it"]}' ]
  run cr fleet ingest asks <<<"$early"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = false ]
  [ "$(cr ask show q-0aa1 --json | jq -r .for)" = "$linked" ]

  id2="$(TITLE="Spare lead" new_task --backend command --command true)"
  dispatch_mark "$id2"
  pin_device "$id2"
  line2="2026-01-02T00:00:00Z blocked: The lead is out."
  run cr fleet ingest events <<<"$(jq -nc --arg id "$id2" --arg line "$line2" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab", offset:0, lines:[$line]}')"
  [ "$status" -eq 0 ]
  run cr fleet ingest asks <<<"$(jq -nc --arg id "$id2" --arg line "$line2" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:"q-0bb2", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-02T00:00:01Z",
            title:"Plug the lead back in", questions:[{id:1, text:"Plug the lead back in", type:"do"}]},
      for_line:$line}')"
  [ "$status" -eq 0 ]
  [[ "$(cr ask show q-0bb2 --json | jq -r .for)" == ev-"$id2"-* ]]
  one="$(cr app snapshot --json | jq -c --arg id "$id2" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$one")" -eq 1 ]
  [ "$(jq -c '.[0] | {kind, type: .answer.type, card, controls: .answer.controls}' <<<"$one")" = '{"kind":"blocked","type":"do","card":"q-0bb2","controls":["Done it","Couldn'"'"'t do it"]}' ]
}

@test "a device card withdrawn by a newer ask is open again when its link moves" {
  id="$(TITLE="Spare bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  pin_device "$id"
  blocked="2026-01-02T00:00:00Z blocked: The lead is out."
  run cr fleet ingest events <<<"$(jq -nc --arg id "$id" --arg line "$blocked" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab", offset:0, lines:[$line]}')"
  [ "$status" -eq 0 ]
  card() { # <for-line>
    jq -nc --arg id "$id" --arg line "$1" \
      '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
        card:{id:"q-0cc3", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-02T00:00:01Z",
              title:"Plug the lead back in", questions:[{id:1, text:"Plug the lead back in", type:"do"}]},
        for_line:$line}'
  }
  run cr fleet ingest asks <<<"$(card "$blocked")"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = true ]
  first="$(cr ask show q-0cc3 --json | jq -r .for)"
  [[ "$first" == ev-"$id"-* ]]
  [ "$(cr ask show q-0cc3 --json | jq -r '.log_off // "none"')" = none ]
  [ "$(cr ask show q-0cc3 --json | jq -r '.answer')" = null ]
  decision="2026-01-03T00:00:00Z decision: Which region? Options: (1) RECOMMENDED: east (2) west"
  run cr fleet ingest events <<<"$(jq -nc --arg id "$id" --arg line "$decision" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab", offset:1, lines:[$line]}')"
  [ "$status" -eq 0 ]
  [[ "$output" == *"chartroom: q-0cc3 was superseded by the ask ev-$id-"* ]]
  [ "$(cr ask show q-0cc3 --json | jq -r .for)" = "$first" ]
  [ "$(cr ask show q-0cc3 --json | jq -r '.answer.via')" = ask ]
  [ "$(cr ask show q-0cc3 --json | jq -r '.answer.withdrawn')" = true ]
  run cr fleet ingest asks <<<"$(card "")"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = false ]
  [ "$(cr ask show q-0cc3 --json | jq -r .for)" = "$first" ]
  [ "$(cr ask show q-0cc3 --json | jq -r '.answer.via')" = ask ]
  run cr fleet ingest asks <<<"$(card "$blocked")"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = false ]
  [ "$(cr ask show q-0cc3 --json | jq -r .for)" = "$first" ]
  [ "$(cr ask show q-0cc3 --json | jq -r '.answer.withdrawn')" = true ]
  run cr fleet ingest asks <<<"$(card "$decision")"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = false ]
  linked="$(cr ask show q-0cc3 --json | jq -r .for)"
  [[ "$linked" == ev-"$id"-* ]]
  [ "$linked" != "$first" ]
  [[ "$(tail -c +"$(( ${linked##*-} + 1 ))" "$(log_of "$id")" | head -n 1)" == *"decision:"* ]]
  [ "$(cr ask show q-0cc3 --json | jq -r '.answer')" = null ]
  [ "$(cr ask show q-0cc3 --json | jq -r '.log_off // "none"')" = none ]
  one="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$one")" -eq 1 ]
  [ "$(jq -c '.[0] | {kind, type: .answer.type, guessed: .answer.guessed, card, controls: .answer.controls}' <<<"$one")" = '{"kind":"decide","type":"do","guessed":false,"card":"q-0cc3","controls":["Done it","Couldn'"'"'t do it"]}' ]
  cr ask withdraw q-0cc3 "no longer needed" >/dev/null
  [ "$(cr ask show q-0cc3 --json | jq -r '.answer.via')" = xo ]
  failed="2026-01-04T00:00:00Z failed: The spare is out."
  run cr fleet ingest events <<<"$(jq -nc --arg id "$id" --arg line "$failed" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab", offset:2, lines:[$line]}')"
  [ "$status" -eq 0 ]
  run cr fleet ingest asks <<<"$(card "$failed")"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = false ]
  moved="$(cr ask show q-0cc3 --json | jq -r .for)"
  [[ "$moved" == ev-"$id"-* ]]
  [ "$moved" != "$linked" ]
  [[ "$(tail -c +"$(( ${moved##*-} + 1 ))" "$(log_of "$id")" | head -n 1)" == *"failed:"* ]]
  [ "$(cr ask show q-0cc3 --json | jq -r '.answer.via')" = xo ]
  [ "$(cr ask show q-0cc3 --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show q-0cc3 --json | jq -r '.answer.note')" = "no longer needed" ]
}

@test "a store home clears a via-ask withdraw when a device card's link moves" {
  command -v python3 >/dev/null && python3 -c 'import sqlite3' 2>/dev/null || skip "no python3 with sqlite3"
  export CHARTROOM_DB="$BATS_TEST_TMPDIR/state/chartroom/chartroom.db"
  cr init >/dev/null
  printf 'CHARTROOM_STORE=sqlite\n' >>"$CHARTROOM_HOME/config"
  id="$(TITLE="Spare bin" new_task --backend command --command true)"
  [ ! -e "$CHARTROOM_HOME/tasks/$id/meta.json" ]
  dispatch_mark "$id"
  pin_device "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  [ ! -e "$CHARTROOM_HOME/questions/$q.json" ]
  cr event "$id" blocked --needs human "The lead is out."
  first="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$first" == ev-"$id"-* ]]
  export CHARTROOM_TASK="$id"
  run cr event "$id" decision "Which bin? Options: (1) RECOMMENDED: east (2) west"
  unset CHARTROOM_TASK
  [ "$status" -eq 0 ]
  [[ "$output" == *"superseded by the ask"* ]]
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$first" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = ask ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ ! -e "$CHARTROOM_HOME/questions/$q.answer.json" ]
  decision="$(cr store events "$id" | grep 'decision:')"
  at="$(cr ask show "$q" --json | jq -r .asked_at)"
  run cr fleet ingest asks <<<"$(jq -nc --arg id "$id" --arg q "$q" --arg line "$decision" --arg at "$at" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:$q, task:$id, type:"do", asked_by:"worker", asked_at:$at,
            title:"Plug the lead back in", questions:[{id:1, text:"Plug the lead back in", type:"do"}]},
      for_line:$line}')"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = false ]
  linked="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$linked" == ev-"$id"-* ]]
  [ "$linked" != "$first" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  [ ! -e "$CHARTROOM_HOME/questions/$q.answer.json" ]
  one="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$one")" -eq 1 ]
  [ "$(jq -c --arg q "$q" '.[0] | {kind, type: .answer.type, guessed: .answer.guessed, card}' <<<"$one")" = "$(jq -nc --arg q "$q" '{kind:"decide", type:"do", guessed:false, card:$q}')" ]
}

@test "a device card posted before its done stays open when the link moves onto that done" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  pin_device "$id"
  progress="2026-01-02T00:00:00Z progress: Carrying on."
  run cr fleet ingest events <<<"$(jq -nc --arg id "$id" --arg line "$progress" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab", offset:0, lines:[$line]}')"
  [ "$status" -eq 0 ]
  early="$(jq -nc --arg id "$id" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:"q-0b41", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-02T00:00:01Z",
            title:"Plug the lead back in", questions:[{id:1, text:"Plug the lead back in", type:"do"}]},
      for_line:""}')"
  run cr fleet ingest asks <<<"$early"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = true ]
  [ "$(cr ask show q-0b41 --json | jq -r '.for // "none"')" = none ]
  [ "$(cr ask show q-0b41 --json | jq -r '.log_off // "none"')" = none ]
  [ "$(cr ask show q-0b41 --json | jq -r '.answer')" = null ]
  done="2026-01-03T00:00:00Z done: The lead is back in."
  run cr fleet ingest events <<<"$(jq -nc --arg id "$id" --arg line "$done" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab", offset:1, lines:[$line]}')"
  [ "$status" -eq 0 ]
  [[ "$output" == *"superseded by the done"* ]]
  [ "$(cr ask show q-0b41 --json | jq -r '.answer.via')" = done ]
  [ "$(cr ask show q-0b41 --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show q-0b41 --json | jq -r '.for // "none"')" = none ]
  run cr fleet ingest asks <<<"$early"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = false ]
  [ "$(cr ask show q-0b41 --json | jq -r '.answer.via')" = done ]
  [ "$(cr ask show q-0b41 --json | jq -r '.for // "none"')" = none ]
  run cr fleet ingest asks <<<"$(jq -nc --arg id "$id" --arg line "$done" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:"q-0b41", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-02T00:00:01Z",
            title:"Plug the lead back in", questions:[{id:1, text:"Plug the lead back in", type:"do"}]},
      for_line:$line}')"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = false ]
  linked="$(cr ask show q-0b41 --json | jq -r .for)"
  [[ "$linked" == ev-"$id"-* ]]
  [[ "$(tail -c +"$(( ${linked##*-} + 1 ))" "$(log_of "$id")" | head -n 1)" == *"done:"* ]]
  [ "$(cr ask show q-0b41 --json | jq -r '.answer')" = null ]
  run cr accept "$id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"q-0b41 (do) still needs an answer: Plug the lead back in"* ]]
  cr ask withdraw q-0b41 --via done "superseded by the done ev-$id-0" >/dev/null
  failed="2026-01-04T00:00:00Z failed: The spare is out."
  run cr fleet ingest events <<<"$(jq -nc --arg id "$id" --arg line "$failed" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab", offset:2, lines:[$line]}')"
  [ "$status" -eq 0 ]
  run cr fleet ingest asks <<<"$(jq -nc --arg id "$id" --arg line "$failed" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:"q-0b41", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-02T00:00:01Z",
            title:"Plug the lead back in", questions:[{id:1, text:"Plug the lead back in", type:"do"}]},
      for_line:$line}')"
  [ "$status" -eq 0 ]
  moved="$(cr ask show q-0b41 --json | jq -r .for)"
  [[ "$moved" == ev-"$id"-* ]]
  [ "$moved" != "$linked" ]
  [[ "$(tail -c +"$(( ${moved##*-} + 1 ))" "$(log_of "$id")" | head -n 1)" == *"failed:"* ]]
  [ "$(cr ask show q-0b41 --json | jq -r '.answer.via')" = done ]
  [ "$(cr ask show q-0b41 --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show q-0b41 --json | jq -r '.answer.note')" = "superseded by the done ev-$id-0" ]
}

@test "answering a card on a review row leaves Accept on the desk" {
  id="$(TITLE="Read the note" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" read "Read the note")"
  unset CHARTROOM_TASK
  cr event "$id" done "The note is written."
  printf '# Report\n\nWritten.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  run cr ask answer "$q" --via app --note "Got it"
  [ "$status" -eq 0 ]
  [[ "$output" != *"steered"* ]]
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = review ]
  s="$(cr app snapshot --json)"
  # The answered card is its own item. The review row stays, with Accept, and is not marked sent.
  [ "$(jq -r --arg id "$id" '[.needs[] | select(.task == $id)] | length' <<<"$s")" -eq 2 ]
  [ "$(jq -c --arg id "$id" '.needs[] | select(.task == $id and .type == "task") | {kind, card, sent}' <<<"$s")" = '{"kind":"review","card":null,"sent":null}' ]
  [ "$(jq -c --arg q "$q" '.needs[] | select(.id == $q) | {controls: (.answer.controls | length), as: .answer.sent}' <<<"$s")" = '{"controls":0,"as":true}' ]
  [ "$(jq -r --arg q "$q" '.needs[] | select(.id == $q) | .answer.answered_at' <<<"$s")" != null ]
}

@test "a decision that says Need: is not a do" {
  id="$(TITLE="Which region" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" decision "Which region should hold the spare? Need: your call between east and west."
  [ "$(cr app snapshot --json | jq -c --arg id "$id" '.needs[] | select(.task == $id) | {kind, type: .answer.type, guessed: .answer.guessed, controls: .answer.controls}')" = '{"kind":"decide","type":null,"guessed":true,"controls":[]}' ]
}

# Row text, card, ask answer and the item count, after a later progress or waiting line.
open_row() { # <task id>
  cr app snapshot --json | jq -c --arg id "$1" '[.needs[] | select(.task == $id and .sent == null)]'
}

@test "a decision followed by waiting keeps its question and its card" {
  id="$(TITLE="Which bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" decision "Which bin? Options: (1) the far bin. (2) RECOMMENDED: the near bin."
  cr event "$id" waiting "Waiting on the commander to name the bin"
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = decision ]
  open="$(open_row "$id")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r '.[0].kind' <<<"$open")" = decide ]
  [[ "$(jq -r '.[0].card' <<<"$open")" == ev-"$id"-* ]]
  [[ "$(jq -r '.[0].text' <<<"$open")" == *"Which bin?"* ]]
  [[ "$(jq -r '.[0].text' <<<"$open")" != *"Waiting on the commander"* ]]
  [ "$(jq -c '.[0].answer | {type, guessed}' <<<"$open")" = '{"type":"choose","guessed":true}' ]
  [[ "$(cr app task "$id" --json | jq -r .ask.line)" == *"Which bin?"* ]]
  run cr ask answer "$(jq -r '.[0].card' <<<"$open")" --note "the near bin"
  [ "$status" -eq 0 ]
}

@test "a decision followed by progress keeps its question and its card" {
  id="$(TITLE="Which bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" decision "Which bin? Options: (1) the far bin. (2) RECOMMENDED: the near bin."
  cr event "$id" progress "Meanwhile tidying the docs"
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = decision ]
  open="$(open_row "$id")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r '.[0].kind' <<<"$open")" = decide ]
  [[ "$(jq -r '.[0].card' <<<"$open")" == ev-"$id"-* ]]
  [[ "$(jq -r '.[0].text' <<<"$open")" == *"Which bin?"* ]]
  [[ "$(jq -r '.[0].summary' <<<"$open")" != *"tidying the docs"* ]]
  [ "$(jq -c '.[0].answer | {type, guessed}' <<<"$open")" = '{"type":"choose","guessed":true}' ]
  [[ "$(cr app task "$id" --json | jq -r .ask.line)" == *"Which bin?"* ]]
  run cr ask answer "$(jq -r '.[0].card' <<<"$open")" --note "the near bin"
  [ "$status" -eq 0 ]
}

@test "a blocked ask followed by waiting keeps its question and its card" {
  id="$(TITLE="Lead out" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked "The lead is out. Need: plug it back in"
  cr event "$id" waiting "Waiting on the commander to plug the lead back in"
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = blocked ]
  open="$(open_row "$id")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r '.[0].kind' <<<"$open")" = blocked ]
  [[ "$(jq -r '.[0].card' <<<"$open")" == ev-"$id"-* ]]
  [[ "$(jq -r '.[0].text' <<<"$open")" == *"The lead is out."* ]]
  [[ "$(jq -r '.[0].text' <<<"$open")" != *"Waiting on the commander"* ]]
  [ "$(jq -c '.[0].answer | {type, guessed}' <<<"$open")" = '{"type":"do","guessed":true}' ]
  [[ "$(cr app task "$id" --json | jq -r .ask.line)" == *"The lead is out."* ]]
  run cr ask answer "$(jq -r '.[0].card' <<<"$open")" --note "plugged in"
  [ "$status" -eq 0 ]
}

@test "a typed do then a blocked ask then progress is one desk item" {
  id="$(TITLE="The lead is out" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  cr event "$id" progress "Meanwhile checking the spare"
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = blocked ]
  open="$(open_row "$id")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c --arg q "$q" '.[0] | {type, kind, card, atype: .answer.type, guessed: .answer.guessed}' <<<"$open")" = "$(jq -nc --arg q "$q" '{type:"task", kind:"blocked", card:$q, atype:"do", guessed:false}')" ]
  [ "$(jq -r '.[0].questions[0].text' <<<"$open")" = "Plug the lead back in" ]
  [[ "$(jq -r '.[0].summary' <<<"$open")" != *"checking the spare"* ]]
  [[ "$(cr app task "$id" --json | jq -r .ask.line)" == *"The lead is out."* ]]
  run cr ask answer "$q" --note "Done it"
  [ "$status" -eq 0 ]
}

@test "plan wording on a blocked line is a do, and an explicit human needs flag stays a guess" {
  id="$(TITLE="Plan the bins" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked "the plan is ready for approval but the lead is out"
  [ "$(cr app snapshot --json | jq -c --arg id "$id" '.needs[] | select(.task == $id) | {kind, type: .answer.type, guessed: .answer.guessed}')" = '{"kind":"blocked","type":"do","guessed":true}' ]

  hid="$(TITLE="Approve the plan" new_task --backend command --command true)"
  dispatch_mark "$hid"
  cr event "$hid" blocked --needs human "approve the plan first"
  [ "$(cr app snapshot --json | jq -c --arg id "$hid" '.needs[] | select(.task == $id) | {kind, type: .answer.type, guessed: .answer.guessed}')" = '{"kind":"blocked","type":"do","guessed":true}' ]
}

# Items in needs or holding that are this card, or that fold it.
card_hits() { # <snapshot json> <q-id>
  jq -c --arg q "$2" '[.needs[], .holding[] | select(.id == $q or .card == $q or (.questions[]?.card == $q))]' <<<"$1"
}

@test "a second-mate steer moves the typed card off the desk and a later answer says it may be late" {
  id="$(TITLE="Which bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" choose "Which bin?" --option east --recommended --option west)"
  unset CHARTROOM_TASK
  cr event "$id" decision --class technical "Which bin?"
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c --arg q "$q" '.[0] | {type, kind, card}' <<<"$open")" = "$(jq -nc --arg q "$q" '{type:"task", kind:"decide", card:$q}')" ]
  [ "$(jq --arg q "$q" '[.needs[] | select(.type == "card" and .id == $q)] | length' <<<"$s")" -eq 0 ]
  export CHARTROOM_SECOND_MATE=on
  run cr steer "$id" --by second-mate "Take the east bin"
  unset CHARTROOM_SECOND_MATE
  [ "$status" -eq 0 ]
  wait_event "$id" ' exited: '
  cr event "$id" progress "Taking the east bin"
  # A command worker's process has exited, so the row is stopped-silent. A live worker
  # stays working. Either way the decision is no longer the open ask, and the row is below.
  st="$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')"
  [[ "$st" == working || "$st" == stopped-silent ]]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = steer ]
  [ "$(cr ask show "$q" --json | jq -c '.answer.answers')" = '[]' ]
  [ -n "$(cr ask show "$q" --json | jq -r '.answer.at')" ]
  [[ "$(cr ask show "$q" --json | jq -r '.answer.note')" == "superseded by the steer ev-$id-"* ]]
  s="$(cr app snapshot --json)"
  [ "$(jq --arg id "$id" '[.needs[], .holding[] | select(.task == $id)] | length' <<<"$s")" -eq 0 ]
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 0 ]
  [ "$(cr app task "$id" --json | jq -r --arg q "$q" '[.cards[] | select(.id == $q)] | length')" -eq 0 ]
  run cr ask answer "$q" --via app --pick 1
  [ "$status" -ne 0 ]
  [[ "$output" == *"already answered"* ]]
  [[ "$output" == *"withdrawn"* ]]
  ! grep -q "has moved on" <<<"$(events "$id")"
}

@test "an XO steer withdraws the worker card and the next decision stands alone" {
  id="$(TITLE="The lead is out" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  run cr steer "$id" "Plugged it in, carry on"
  [ "$status" -eq 0 ]
  wait_event "$id" ' exited: '
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$forid" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = steer ]
  [ "$(cr ask show "$q" --json | jq -c '.answer.answers')" = '[]' ]
  [ -n "$(cr ask show "$q" --json | jq -r '.answer.at')" ]
  [[ "$(cr ask show "$q" --json | jq -r '.answer.note')" == "superseded by the steer ev-$id-"* ]]
  cr event "$id" decision "Which bin holds the spare?"
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$forid" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r '.[0].type' <<<"$open")" = task ]
  [ "$(jq -r '.[0].kind' <<<"$open")" = decide ]
  [ "$(jq -r '.[0].card' <<<"$open")" != "$q" ]
  [[ "$(jq -r '.[0].card' <<<"$open")" == ev-"$id"-* ]]
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 0 ]
  [ "$(cr app task "$id" --json | jq -r --arg q "$q" '[.cards[] | select(.id == $q)] | length')" -eq 0 ]
}

@test "a cold review's typed card stays off the desk and a current answer is not marked late" {
  parent="$(TITLE="Ship the bins" new_task --backend command --command true)"
  dispatch_mark "$parent"
  id="$(TITLE="Read the east bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  set_meta "$id" ".review_of = \"$parent\""
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  s="$(cr app snapshot --json)"
  [ "$(jq --arg id "$id" '[.needs[], .holding[] | select(.task == $id)] | length' <<<"$s")" -eq 0 ]
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 0 ]
  bare="$(TITLE="Read the west bin" new_task --backend command --command true)"
  dispatch_mark "$bare"
  set_meta "$bare" ".review_of = \"$parent\""
  cr event "$bare" blocked --needs human "The lead is out."
  [ "$(cr app snapshot --json | jq --arg id "$bare" '[.needs[], .holding[] | select(.task == $id)] | length')" -eq 0 ]
  [ "$(cr app task "$id" --json | jq -r --arg q "$q" '.cards[] | select(.id == $q) | .text')" = "Plug the lead back in" ]
  run cr ask answer "$q" --via app --note "Done it"
  [ "$status" -eq 0 ]
  grep -F -q "steered: The commander answered your ask from the app." <<<"$(events "$id")"
  ! grep -q "has moved on" <<<"$(events "$id")"
}

@test "a cold review's hidden card does not block the parent's accept" {
  parent="$(TITLE="Ship the bins" new_task --backend command --command true)"
  dispatch_mark "$parent"
  cr event "$parent" done "The bins are shipped."
  printf '# Report\n\nShipped.\n' >"$CHARTROOM_HOME/tasks/$parent/report.md"
  id="$(TITLE="Read the east bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  set_meta "$id" ".review_of = \"$parent\""
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" read "Read the east note")"
  unset CHARTROOM_TASK
  cr event "$id" done "The note is read."
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  s="$(cr app snapshot --json)"
  [ "$(jq --arg id "$id" '[.needs[], .holding[] | select(.task == $id)] | length' <<<"$s")" -eq 0 ]
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 0 ]
  run cr accept "$parent"
  [ "$status" -eq 0 ]
  [[ "$output" == *"accepted $parent"* ]]
  [[ "$output" != *"cannot accept"* ]]

  parent2="$(TITLE="Ship the spare" new_task --backend command --command true)"
  dispatch_mark "$parent2"
  cr event "$parent2" done "The spare is shipped."
  printf '# Report\n\nShipped.\n' >"$CHARTROOM_HOME/tasks/$parent2/report.md"
  id2="$(TITLE="Read the west bin" new_task --backend command --command true)"
  dispatch_mark "$id2"
  set_meta "$id2" ".review_of = \"$parent2\""
  cr event "$id2" blocked --needs human "The lead is out."
  q2="$(cr ask "$id2" do "Plug the lead back in")"
  [ "$(cr ask show "$q2" --json | jq -r .asked_by)" = xo ]
  for2="$(cr ask show "$q2" --json | jq -r .for)"
  [[ "$for2" == ev-"$id2"-* ]]
  cr event "$id2" progress "Carrying on."
  cr event "$id2" done "The west note is read."
  [ "$(cr ask show "$q2" --json | jq -r .for)" = "$for2" ]
  [ "$(cr ask show "$q2" --json | jq -r '.answer')" = null ]
  s2="$(cr app snapshot --json)"
  [ "$(jq 'length' <<<"$(card_hits "$s2" "$q2")")" -eq 1 ]
  run cr accept "$parent2"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cold review"* ]]
  [[ "$output" == *"open question card ($q2)"* ]]
}

@test "a listed permission card carries the typed card and a holding card does not" {
  now="$(date +%s)"
  s="$(jq -n --argjson now "$now" '
    def row($id; $title; $state):
      {id: $id, short_id: $id, title: $title, project: "shop", state: $state, live: "working", prs: [],
       ask: {id: ("ev-" + $id + "-0"), kind: "decision", line: "2026-01-01T00:00:00Z decision: Which bin?"}};
    def permit($id; $task; $state; $exp; $esc):
      {id: $id, task: $task, created: "2026-01-01T00:00:00Z", created_epoch: $now, expires_epoch: ($now + $exp),
       blocking: true, tool: "Bash", input: {command: "echo east"}, desc: "Bash \"echo east\"", cwd: "/w", why: "Ship it",
       rule: "commander:outward", reason: "echo", pattern: "echo:*", reason_denied: null, state: $state, answer: null, late: null,
       escalated: $esc};
    def typed($id; $task; $type; $text; $at):
      {id: $id, task: $task, type: $type, asked_by: "worker", asked_at: "2026-01-01T00:00:01Z", title: $text,
       for: ("ev-" + $task + "-0"), questions: [{id: 1, text: $text, type: $type}], answer: $at};
    {home: "/h/acme", home_name: "acme", machine: "m", version: "x", now: $now, hold: 120,
     inbox: {}, artifacts: [], tells: [], snoozes: {}, focus: null, requests: [], initiatives: [],
     answers: {"q-east": {at: "2026-01-01T00:00:02Z", via: "app", words: "Approved", told: null}},
     rows: [row("t-east"; "Ship the east bin"; "decision"),
            row("t-hold"; "Plug the lead"; "decision"),
            (row("t-cold"; "Read the cold bin"; "decision") + {review_of: "t-parent"})],
     permits: [permit("p-east"; "t-east"; "open"; 600; {"at": "2026-01-01T00:00:05Z", "note": "needs you"}),
               permit("p-hold"; "t-hold"; "open"; 600; null),
               permit("p-miss"; "t-cold"; "expired"; -60; null)],
     cards: [typed("q-east"; "t-east"; "approve"; "Ship the east bin?"; {at: "2026-01-01T00:00:02Z", via: "app"}),
             typed("q-hold"; "t-hold"; "do"; "Plug the lead back in"; null),
             typed("q-cold"; "t-cold"; "do"; "Read the cold note"; null),
             {id: "q-xold", task: "t-cold", type: "choose", asked_by: "xo", asked_at: "2026-01-01T00:00:09Z",
              title: "Which bin?", for: "ev-t-cold-0",
              questions: [{id: 1, text: "Which bin?", type: "choose",
                options: [{label: "east", rec: true}, {label: "west", rec: false}]}], answer: null},
             (typed("q-past"; "t-hold"; "do"; "The old lead"; null) | .for = "ev-t-hold-9"),
             {id: "q-xo", task: "t-hold", type: "read", asked_by: "xo", asked_at: "2026-01-01T00:00:04Z",
              title: "Read the loose note", for: "ev-t-hold-9",
              questions: [{id: 1, text: "Read the loose note", type: "read"}], answer: null},
             {id: "q-title", task: "t-hold", asked_by: "xo", asked_at: "2026-01-01T00:00:05Z",
              title: "Ship on Friday?",
              questions: [{id: 1, text: "Ship on Friday?", options: [{label: "yes", rec: true}, {label: "no", rec: false}]}],
              answer: null},
             {id: "q-free", task: "t-work", type: "choose", asked_by: "worker", asked_at: "2026-01-01T00:00:06Z",
              title: "Which bin?",
              questions: [{id: 1, text: "Which bin?", type: "choose",
                options: [{label: "east", rec: true}, {label: "west", rec: false}]}], answer: null},
             {id: "q-other", task: "t-hold", type: "choose", asked_by: "worker", asked_at: "2026-01-01T00:00:08Z",
              title: "Which spare?", returns: "output", for: "ev-t-hold-0",
              questions: [{id: 1, text: "Which spare?", type: "choose",
                options: [{label: "west", rec: false}, {label: "east", rec: true}]}], answer: null},
             {id: "q-gone", task: "t-hold", type: "do", asked_by: "xo", asked_at: "2026-01-01T00:00:07Z",
              title: "Withdrawn", for: "ev-t-hold-9",
              questions: [{id: 1, text: "Withdrawn", type: "do"}],
              answer: {at: ($now | todate), withdrawn: true}},
             {id: "q-in", inbox: true, task: "t-east", type: "read", asked_by: "xo",
              asked_at: "2026-01-01T00:00:03Z", title: "The window moved",
              questions: [{id: 1, text: "The window moved", type: "read"}], answer: null}]}' \
    | jq -c -f "$REPO_ROOT/lib/app/snapshot.jq")"
  east="$(jq -c '.needs[] | select(.permit == "p-east") | {type, kind, card, sent, q: .questions[0].text}' <<<"$s")"
  [ "$east" = '{"type":"permit","kind":"permission","card":"q-east","sent":null,"q":"Ship the east bin?"}' ]
  [ "$(jq '[.needs[] | select(.type == "task" and .task == "t-east")] | length' <<<"$s")" -eq 0 ]
  [ "$(jq '[.needs[] | select(.type == "card" and .id == "q-east")] | length' <<<"$s")" -eq 0 ]
  [ "$(jq '[.holding[] | select(.task == "t-east")] | length' <<<"$s")" -eq 0 ]
  [ "$(jq -c '.needs[] | select(.type == "task" and .task == "t-hold") | {type, card, q: .questions[0].text}' <<<"$s")" = '{"type":"task","card":"q-hold","q":"Plug the lead back in"}' ]
  [ "$(jq '[.needs[] | select(.type == "permit" and .task == "t-hold")] | length' <<<"$s")" -eq 0 ]
  [ "$(jq -c '.holding[] | select(.permit == "p-hold") | {card, questions}' <<<"$s")" = '{"card":null,"questions":null}' ]
  [ "$(jq '[.needs[] | select(.type == "card" and .id == "q-hold")] | length' <<<"$s")" -eq 0 ]
  [ "$(jq '[.needs[] | select(.type == "task" and .task == "t-cold")] | length' <<<"$s")" -eq 0 ]
  [ "$(jq -c '.needs[] | select(.permit == "p-miss") | {card, questions, missed}' <<<"$s")" = '{"card":null,"questions":null,"missed":true}' ]
  [ "$(jq '[.needs[] | select(.type == "card" and .id == "q-cold")] | length' <<<"$s")" -eq 0 ]
  [ "$(jq -r '.needs[] | select(.id == "q-in") | .type' <<<"$s")" = card ]
  # Every open card linked to the current ask is on that row. A card linked to another
  # ask is its own item. A worker's card on a cold review's current ask stays off with
  # that row. A card posted from outside the worker on that ask stays on the desk. A
  # withdrawn card stays off.
  [ "$(jq -c '
      def hits($id): [.needs[] | select(.id == $id or .card == $id or (.questions[]?.card == $id))] | length;
      {east: hits("q-east"), hold: hits("q-hold"), cold: hits("q-cold"), xold: hits("q-xold"), inbox: hits("q-in"),
       past: hits("q-past"), xo: hits("q-xo"), title: hits("q-title"), free: hits("q-free"),
       other: hits("q-other"), gone: hits("q-gone")}
    ' <<<"$s")" = '{"east":1,"hold":1,"cold":0,"xold":1,"inbox":1,"past":1,"xo":1,"title":1,"free":1,"other":1,"gone":0}' ]
  [ "$(jq -c '.needs[] | select(.id == "q-xo") | .answer.controls' <<<"$s")" = '["Got it"]' ]
  [ "$(jq -c '.needs[] | select(.id == "q-title") | {type, kind, answer}' <<<"$s")" = '{"type":"card","kind":"decide","answer":null}' ]
  [ "$(jq -c '.needs[] | select(.id == "q-free") | .answer.controls' <<<"$s")" = '["east","west"]' ]
  [ "$(jq -c '.needs[] | select(.type == "task" and .task == "t-hold") | .questions | length' <<<"$s")" -eq 2 ]
  [ "$(jq -c '.needs[] | select(.type == "task" and .task == "t-hold") | .questions[] | select(.card == "q-other") | .controls' <<<"$s")" = '["east","west"]' ]
  [ "$(jq '[.needs[] | select(.id == "q-other")] | length' <<<"$s")" -eq 0 ]
}

@test "a worker card is its own desk item until its event exists" {
  id="$(TITLE="Which bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" choose "Which bin?" --option east --recommended --option west)"
  unset CHARTROOM_TASK
  [ "$(cr ask show "$q" --json | jq -r .asked_by)" = worker ]
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  s="$(cr app snapshot --json)"
  [ "$(jq --arg id "$id" '[.needs[], .holding[] | select(.task == $id and .type == "task")] | length' <<<"$s")" -eq 0 ]
  [ "$(jq -c --arg q "$q" '.needs[] | select(.id == $q) | {asked_by, for, controls: .answer.controls}' <<<"$s")" = '{"asked_by":"worker","for":null,"controls":["east","west"]}' ]
  cr event "$id" decision "Which bin? Options: (1) RECOMMENDED: east (2) west"
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -c --arg q "$q" '.[0] | {type, kind, card}' <<<"$open")" = "$(jq -nc --arg q "$q" '{type:"task", kind:"decide", card:$q}')" ]
  [ "$(jq --arg q "$q" '[.needs[] | select(.type == "card" and .id == $q)] | length' <<<"$(cr app snapshot --json)")" -eq 0 ]
}

@test "a join with no session id prints the ask prefix and one prefixed command posts as the worker" {
  cr init >/dev/null
  [ -z "${CLAUDE_CODE_SESSION_ID:-}" ]
  [ -z "${CHARTROOM_TASK:-}" ]
  out="$(cd "$PROJECT" && cr join --agent grok --title "Plug the lead")"
  id="$(sed -n 's/^id=//p' <<<"$out")"
  [ -n "$id" ]
  [[ "$out" == *"CHARTROOM_TASK=$id chartroom ask $id ..."* ]]
  [ -z "${CHARTROOM_TASK:-}" ]
  grep -q 'CHARTROOM_TASK=<id> chartroom ask <id>' "$REPO_ROOT/skills/join/SKILL.md"
  q="$(CHARTROOM_TASK="$id" cr ask "$id" do "Plug the lead back in")"
  [ -z "${CHARTROOM_TASK:-}" ]
  [ "$(cr ask show "$q" --json | jq -r .asked_by)" = worker ]
  cr event "$id" blocked --needs human "The lead is out."
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
}

@test "an inbox card stays its own desk item when it also names a task" {
  id="$(TITLE="Ship the east bin" new_task --backend command --command true)"
  q="$(cr ask - <<<"$(jq -nc --arg id "$id" '{title:"Ship the east bin?", inbox:true, task:$id, type:"approve", questions:[{text:"Ship the east bin?", type:"approve"}]}')")"
  [ "$(cr ask show "$q" --json | jq -r .asked_by)" = xo ]
  [ "$(cr ask show "$q" --json | jq -r .inbox)" = true ]
  [ "$(cr ask show "$q" --json | jq -r .task)" = "$id" ]
  [ "$(cr app snapshot --json | jq -r --arg q "$q" '.needs[] | select(.id == $q) | .type')" = card ]
}

@test "XO typed ask on a working task reaches the desk" {
  id="$(new_task --backend command --command true)"; dispatch_mark "$id"
  cr event "$id" progress "Building the thing."
  qid="$(cr ask "$id" do "Plug the lead back in")"
  [ "$(cr ask show "$qid" --json | jq -r '.for // "none"')" = none ]
  [ "$(cr app snapshot --json | jq -e --arg q "$qid" '[.needs[] | select(tostring | contains($q))] | length > 0')" = true ]
  [ "$(cr app snapshot --json | jq -c --arg q "$qid" '.needs[] | select(.id == $q) | .answer.controls')" = '["Done it","Couldn'"'"'t do it"]' ]
}

@test "title card with --task on a working task reaches the desk" {
  id="$(new_task --backend command --command true)"; dispatch_mark "$id"
  cr event "$id" progress "Building the thing."
  qid="$(cr ask --title "Ship on Friday?" --option yes --option no --recommend 1 --task "$id")"
  [ "$(cr app snapshot --json | jq -e --arg q "$qid" '[.needs[] | select(.card == $q or .id == $q)] | length > 0')" = true ]
  id2="$(TITLE="Which bin" new_task --backend command --command true)"; dispatch_mark "$id2"
  cr event "$id2" decision "Which bin?"
  q2="$(cr ask --title "Ship on Friday?" --option yes --option no --recommend 1 --task "$id2")"
  s="$(cr app snapshot --json)"
  [ "$(jq --arg q "$q2" '[.needs[] | select(.card == $q or .id == $q)] | length' <<<"$s")" -eq 1 ]
  [ "$(jq --arg id "$id2" '[.needs[] | select(.task == $id and .type == "task")] | length' <<<"$s")" -eq 1 ]
}

@test "JSON round with a task reaches the desk" {
  id="$(new_task --backend command --command true)"; dispatch_mark "$id"
  qid="$(jq -nc --arg t "$id" '{title:"Round 1",task:$t,questions:[{text:"A?"},{text:"B?"}]}' | cr ask -)"
  [ "$(cr app snapshot --json | jq -e --arg q "$qid" '[.needs[] | select(.card == $q or .id == $q)] | length == 1')" = true ]
  [ "$(cr app snapshot --json | jq -r --arg q "$qid" '.needs[] | select(.id == $q) | .kind')" = round ]
}

@test "XO types a live blocked ask after a progress line" {
  id="$(new_task --backend command --command true)"; dispatch_mark "$id"
  cr event "$id" blocked "The lead is out."
  cr event "$id" progress "Still looking at other parts meanwhile."
  qid="$(cr ask "$id" do "Plug the lead back in")"
  forid="$(cr ask show "$qid" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  [ "$(cr app snapshot --json | jq -e --arg q "$qid" '[.needs[] | select(.card == $q)] | length == 1')" = true ]
  [ "$(cr app snapshot --json | jq -c --arg q "$qid" '.needs[] | select(.card == $q) | {type, guessed: .answer.guessed}')" = '{"type":"task","guessed":false}' ]
}

@test "a second-mate steer must not settle a typed card" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"; dispatch_mark "$id"
  export CHARTROOM_TASK="$id"; qd="$(cr ask "$id" do "Plug the lead back in")"
  cr event "$id" blocked --needs human "The lead is out."; unset CHARTROOM_TASK
  sz="$(wc -c < "$(log_of "$id")" | tr -d ' ')"
  run env CHARTROOM_SECOND_MATE_RUN=1 "$CHARTROOM" steer "$id" --if-unchanged "$sz" --answers "$qd" "Carry on without it."
  [ "$status" -ne 0 ]
  [[ "$output" == *"steer --answers"* ]]
  sleep 2
  [ "$(cr ask show "$qd" --json | jq -r '.answer.via // "open"')" = open ]
  ! grep -q ' steered: ' <<<"$(events "$id")"
}

@test "a dispatch does not withdraw a worker card and the card stays on the desk" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  cr event "$id" note "dispatched via command"
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn // false')" = false ]
  s="$(cr app snapshot --json)"
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 1 ]
  export CHARTROOM_TASK="$id"
  q2="$(cr ask "$id" do "Turn the flag on in the console")"
  unset CHARTROOM_TASK
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = dispatch ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$q" --json | jq -c '.answer.answers')" = '[]' ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.note')" = "superseded by the ask $q2" ]
  [ "$(cr ask show "$q2" --json | jq -r '.answer')" = null ]
}

@test "a done after progress supersedes the worker card and accept no longer waits" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  cr event "$id" progress "Carrying on."
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$forid" ]
  run cr event "$id" done "The lead is back in."
  [ "$status" -eq 0 ]
  [[ "$output" == *"chartroom: $q was superseded by the done ev-$id-"* ]]
  printf '# Report\n\nPlugged.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$forid" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = done ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$q" --json | jq -c '.answer.answers')" = '[]' ]
  [[ "$(cr ask show "$q" --json | jq -r '.answer.note')" == "superseded by the done ev-$id-"* ]]
  s="$(cr app snapshot --json)"
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 0 ]
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r '.[0].kind' <<<"$open")" = review ]
  [ "$(jq -r '.[0].card' <<<"$open")" = null ]
  cr accept "$id" >/dev/null
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
}

@test "a new typed ask after a dispatch supersedes the older worker card" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  cr event "$id" note "dispatched via command"
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  export CHARTROOM_TASK="$id"
  q2="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = dispatch ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$q" --json | jq -c '.answer.answers')" = '[]' ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.note')" = "superseded by the ask $q2" ]
  [ "$(cr ask show "$q2" --json | jq -r '.answer')" = null ]
  cr event "$id" blocked --needs human "The lead is out."
  [[ "$(cr ask show "$q2" --json | jq -r .for)" == ev-"$id"-* ]]
  [ "$(cr ask show "$q2" --json | jq -r .for)" != "$forid" ]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r --arg q "$q2" '.[0] | .card' <<<"$open")" = "$q2" ]
  [ "$(jq -r '.[0].kind' <<<"$open")" = blocked ]
}

@test "two open cards on one ask fold into the one row" {
  id="$(TITLE="Which spare" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked --needs human "The lead is out."
  export CHARTROOM_TASK="$id"
  qd="$(cr ask "$id" do "Plug the lead back in")"
  sleep 1
  qc="$(cr ask "$id" choose "Which spare?" --option west --option east --recommended)"
  unset CHARTROOM_TASK
  forid="$(cr ask show "$qd" --json | jq -r .for)"
  [ "$(cr ask show "$qc" --json | jq -r .for)" = "$forid" ]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r '.[0].type' <<<"$open")" = task ]
  [ "$(jq -c --arg q "$qd" '[.[] | select(.type == "task") | {card, questions: (.questions | length), controls: .answer.controls}]' <<<"$open")" = "$(jq -nc --arg q "$qd" '[{card:$q, questions:2, controls:["Done it","Couldn'"'"'t do it"]}]')" ]
  [ "$(jq -c --arg d "$qd" --arg c "$qc" '[.[0].questions[].card] | sort' <<<"$open")" = "$(jq -nc --arg d "$qd" --arg c "$qc" '[$d,$c] | sort')" ]
  [ "$(jq -c --arg q "$qc" '.[0].questions[] | select(.card == $q) | .controls' <<<"$open")" = '["east","west"]' ]
  [ "$(jq --arg q "$qc" '[.[] | select(.id == $q)] | length' <<<"$open")" -eq 0 ]
  [ "$(cr board --json | jq --arg id "$id" --arg q "$qc" '[.lanes.needs_you[] | select(.id == $q or (.type == "card" and .task == $id))] | length')" -eq 0 ]
  [ "$(cr board --json | jq --arg id "$id" '[.lanes.needs_you[] | select(.id == $id)] | length')" -eq 1 ]
}

@test "a steer withdraws the worker card it moves past and accept no longer waits on it" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  run cr steer "$id" "Plugged it in, carry on"
  [ "$status" -eq 0 ]
  wait_event "$id" ' exited: '
  [ "$(cr ask show "$q" --json | jq -r '.answer.via')" = steer ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$q" --json | jq -c '.answer.answers')" = '[]' ]
  [ -n "$(cr ask show "$q" --json | jq -r '.answer.at')" ]
  [[ "$(cr ask show "$q" --json | jq -r '.answer.note')" == "superseded by the steer ev-$id-"* ]]
  s="$(cr app snapshot --json)"
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 0 ]
  cr event "$id" done "The lead is back in."
  printf '# Report\n\nPlugged.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  cr accept "$id" >/dev/null
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
}

@test "a worker session cannot answer a card" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  run env CHARTROOM_TASK="$id" "$CHARTROOM" ask answer "$q" --note "Done it"
  [ "$status" -ne 0 ]
  [[ "$output" == *"a worker may not answer a card"* ]]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  run env CHARTROOM_TASK="$id" "$CHARTROOM" steer "$id" --answers "$q" "Done it"
  [ "$status" -ne 0 ]
  [[ "$output" == *"a worker may not answer a card"* ]]
  ! grep -q ' steered: ' <<<"$(events "$id")"
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  run env CHARTROOM_TASK="$id" "$CHARTROOM" ask withdraw "$q" "no longer needed"
  [ "$status" -eq 0 ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn')" = true ]
  unset CHARTROOM_TASK
  other="$(TITLE="The other bin" new_task --backend command --command true)"
  dispatch_mark "$other"
  qo="$(cr ask "$other" do "Seat the spare")"
  qi="$(cr ask --inbox read "Read the east note")"
  run env CHARTROOM_TASK="$id" "$CHARTROOM" ask withdraw "$qo" "no longer needed"
  [ "$status" -ne 0 ]
  [[ "$output" == *"only on its own task"* ]]
  [ "$(cr ask show "$qo" --json | jq -r '.answer')" = null ]
  run env CHARTROOM_TASK="$id" "$CHARTROOM" ask withdraw "$qi" "no longer needed"
  [ "$status" -ne 0 ]
  [[ "$output" == *"only on its own task"* ]]
  [ "$(cr ask show "$qi" --json | jq -r '.answer')" = null ]
}

@test "a card write that cannot be kept dies, and does not say the id was taken" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  mkdir -p "$CHARTROOM_HOME/questions"
  chmod 555 "$CHARTROOM_HOME/questions" "$CHARTROOM_HOME/tasks/$id"
  run cr ask "$id" do "Plug the lead back in"
  ec="$status"; out="$output"
  chmod 755 "$CHARTROOM_HOME/questions" "$CHARTROOM_HOME/tasks/$id"
  [ "$ec" -ne 0 ]
  [[ "$out" == *"could not keep"* ]]
  [[ "$out" != *"was taken"* ]]
  [ ! -e "$CHARTROOM_HOME/tasks/$id/asks.spool" ]
  compgen -G "$CHARTROOM_HOME/questions/q-*.json" >/dev/null && return 1

  command -v python3 >/dev/null && python3 -c 'import sqlite3' 2>/dev/null || skip "no python3 with sqlite3"
  export CHARTROOM_DB="$BATS_TEST_TMPDIR/state/chartroom/chartroom.db"
  cr init >/dev/null
  printf 'CHARTROOM_STORE=sqlite\n' >>"$CHARTROOM_HOME/config"
  id="$(TITLE="Spare bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  cr ask "$id" read "Read the east note" >/dev/null
  chmod 444 "$CHARTROOM_DB"
  run cr ask --inbox do "Plug the lead back in"
  chmod 644 "$CHARTROOM_DB"* 2>/dev/null || chmod 644 "$CHARTROOM_DB"
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not keep"* ]]
  [[ "$output" != *"was taken"* ]]
}

@test "a worker that cannot write questions leaves the card in the task folder and the watch takes it in" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  q0="$(cr ask "$id" do "Shipped the bins.")"
  [ -f "$CHARTROOM_HOME/questions/$q0.json" ]
  [ ! -e "$CHARTROOM_HOME/tasks/$id/asks.spool" ]
  chmod 555 "$CHARTROOM_HOME/questions"
  run env CHARTROOM_TASK="$id" "$CHARTROOM" ask "$id" do "Plug the lead back in"
  ec="$status"; out="$output"
  chmod 755 "$CHARTROOM_HOME/questions"
  [ "$ec" -eq 0 ]
  [[ "$out" == *"tasks/$id/asks.spool"* ]]
  [ -f "$CHARTROOM_HOME/tasks/$id/asks.spool" ]
  qid="$(jq -r .id "$CHARTROOM_HOME/tasks/$id/asks.spool")"
  [[ "$qid" == q-* ]]
  [[ "$out" == *"$qid"* ]]
  [ "$(jq -r '.questions[0].text' "$CHARTROOM_HOME/tasks/$id/asks.spool")" = "Plug the lead back in" ]
  [ "$(jq -r .asked_by "$CHARTROOM_HOME/tasks/$id/asks.spool")" = worker ]
  [ ! -e "$CHARTROOM_HOME/questions/$qid.json" ]
  run cr watch --once --timeout 3
  [[ "$status" -eq 0 || "$status" -eq 124 ]]
  [ -f "$CHARTROOM_HOME/questions/$qid.json" ]
  [ "$(cr ask show "$qid" --json | jq -r '.questions[0].text')" = "Plug the lead back in" ]
  [ "$(cr ask show "$qid" --json | jq -r .asked_by)" = worker ]
  [ "$(cr ask list --all --json | jq --arg id "$id" --arg q "$qid" '[.[] | select(.task == $id and .id == $q)] | length')" -eq 1 ]
  run cr watch --once --timeout 2
  [[ "$status" -eq 0 || "$status" -eq 124 ]]
  [ "$(cr ask list --all --json | jq --arg q "$qid" '[.[] | select(.id == $q)] | length')" -eq 1 ]
}

@test "a spool line for another task, the inbox, or another poster is refused, and a normal line is imported" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  other="$(TITLE="The other bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  dispatch_mark "$other"
  cr event "$id" blocked --needs human "The lead is out."
  evid="$(cr ask show "$(cr ask "$id" do "Shipped the bins.")" --json | jq -r .for)"
  # The normal line names this task and this worker, and carries a forged link the import must drop.
  jq -nc --arg id "$id" --arg other "$other" --arg evid "$evid" '
    {id:"q-0b31", task:$other, asked_by:"worker", type:"do", title:"Plug the lead back in",
     questions:[{text:"Plug the lead back in", type:"do"}]},
    {id:"q-0b32", task:$id, inbox:true, asked_by:"worker", type:"read", title:"Read the east note",
     questions:[{text:"Read the east note", type:"read"}]},
    {id:"q-0b33", task:$id, asked_by:"xo", type:"do", title:"Shipped the bins.",
     questions:[{text:"Shipped the bins.", type:"do"}]},
    {id:"q-0b35", task:$id, asked_by:"worker", type:"choose", title:"Which bin?",
     questions:[{text:"Which bin?", type:"choose", options:["only"]}]},
    {id:"q-0b34", task:$id, asked_by:"worker", type:"do", asked_at:"2026-01-04T00:00:00Z",
     for:"ev-forged-0", title:"Plug the lead back in",
     questions:[{text:"Plug the lead back in", type:"do"}]}
  ' >"$CHARTROOM_HOME/tasks/$id/asks.spool"
  run cr watch --once --timeout 3
  [[ "$status" -eq 0 || "$status" -eq 124 ]]
  [[ "$output" == *"q-0b31"* && "$output" == *"another task"* ]]
  [[ "$output" == *"q-0b32"* && "$output" == *"inbox"* ]]
  [[ "$output" == *"q-0b33"* && "$output" == *"not this task's worker"* ]]
  [[ "$output" == *"q-0b35"* && "$output" == *"choose needs at least two options"* ]]
  [ ! -e "$CHARTROOM_HOME/questions/q-0b31.json" ]
  [ ! -e "$CHARTROOM_HOME/questions/q-0b32.json" ]
  [ ! -e "$CHARTROOM_HOME/questions/q-0b33.json" ]
  [ ! -e "$CHARTROOM_HOME/questions/q-0b35.json" ]
  [ -f "$CHARTROOM_HOME/questions/q-0b34.json" ]
  got="$(cr ask show q-0b34 --json)"
  [ "$(jq -r .asked_by <<<"$got")" = worker ]
  [ "$(jq -r .task <<<"$got")" = "$id" ]
  [ "$(jq -r .inbox <<<"$got")" = null ]
  [ "$(jq -r .asked_at <<<"$got")" = "2026-01-04T00:00:00Z" ]
  [ "$(jq -r '.questions[0].text' <<<"$got")" = "Plug the lead back in" ]
  [ "$(jq -r .for <<<"$got")" = "$evid" ]
  [ "$(jq -r .for <<<"$got")" != "ev-forged-0" ]
  [ "$(cr ask list --all --json | jq '[.[] | select(.id == "q-0b31" or .id == "q-0b32" or .id == "q-0b33" or .id == "q-0b35")] | length')" -eq 0 ]
  run cr watch --once --timeout 2
  [[ "$status" -eq 0 || "$status" -eq 124 ]]
  [[ "$output" != *"another task"* ]]
  [[ "$output" != *"clashes"* ]]
  [ "$(cr ask list --all --json | jq '[.[] | select(.id == "q-0b34")] | length')" -eq 1 ]
}

@test "a card posted from outside the worker on a cold review's current ask is on the desk and blocks accept" {
  parent="$(TITLE="Ship the bins" new_task --backend command --command true)"
  dispatch_mark "$parent"
  cr event "$parent" done "The bins are shipped."
  printf '# Report\n\nShipped.\n' >"$CHARTROOM_HOME/tasks/$parent/report.md"
  id="$(TITLE="Read the east bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  set_meta "$id" ".review_of = \"$parent\""
  cr event "$id" decision "Which bin?"
  q="$(cr ask "$id" choose "Which bin?" --option east --recommended --option west)"
  [ "$(cr ask show "$q" --json | jq -r .asked_by)" = xo ]
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  s="$(cr app snapshot --json)"
  [ "$(jq 'length' <<<"$(card_hits "$s" "$q")")" -eq 1 ]
  run cr accept "$parent"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cold review"* ]]
  [[ "$output" == *"open question card ($q)"* ]]
}

@test "a device card with an existing id is kept only when it is the same card" {
  mine="$(TITLE="Which bin" new_task --backend command --command true)"
  dispatch_mark "$mine"
  pin_device "$mine"
  cr event "$mine" decision "Which bin?"
  run cr fleet ingest asks <<<"$(jq -nc --arg id "$mine" --arg line "2026-01-01T00:00:00Z decision: Which bin?" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:"q-0ee6", task:$id, type:"choose", asked_by:"worker", asked_at:"2026-01-03T00:00:00Z",
            title:"Which bin?", questions:[{id:1, text:"Which bin?", type:"choose",
              options:[{label:"east"},{label:"west"}]}]},
      for_line:$line}')"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = true ]
  for_mine="$(cr ask show q-0ee6 --json | jq -r .for)"
  [[ "$for_mine" == ev-"$mine"-* ]]
  jq -nc '{schema:1, id:"q-0ee6", at:"2026-01-03T00:00:01Z", via:"ask", withdrawn:true, note:"superseded by the ask", answers:[]}' \
    >"$CHARTROOM_HOME/questions/q-0ee6.answer.json"

  other="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$other"
  pin_device "$other"
  cr event "$other" blocked --needs human "The lead is out."
  line="$(events "$other" | grep ' blocked: ')"
  run cr fleet ingest asks <<<"$(jq -nc --arg id "$other" --arg line "$line" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:"q-0ee6", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-04T00:00:00Z",
            title:"Plug the lead back in", questions:[{id:1, text:"Plug the lead back in", type:"do"}]},
      for_line:$line}')"
  [ "$status" -eq 4 ]
  [[ "$output" == *"clash"* ]]
  [ "$(cr ask show q-0ee6 --json | jq -r .for)" = "$for_mine" ]
  [ "$(cr ask show q-0ee6 --json | jq -r '.questions[0].text')" = "Which bin?" ]
  [ "$(cr ask show q-0ee6 --json | jq -r .task)" = "$mine" ]
  [ "$(cr ask show q-0ee6 --json | jq -r '.answer.via')" = ask ]
  [ "$(cr ask show q-0ee6 --json | jq -r '.answer.withdrawn')" = true ]

  run cr fleet ingest asks <<<"$(jq -nc --arg id "$mine" --arg line "2026-01-01T00:00:00Z decision: Which bin?" \
    '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab",
      card:{id:"q-0ee6", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-09T00:00:00Z",
            title:"Which spare?", questions:[{id:1, text:"Which spare?", type:"do"}]},
      for_line:$line}')"
  [ "$status" -eq 4 ]
  [[ "$output" == *"clash"* ]]
  [ "$(cr ask show q-0ee6 --json | jq -r '.questions[0].text')" = "Which bin?" ]
  [ "$(cr ask show q-0ee6 --json | jq -r '.answer.via')" = ask ]
}

@test "a forged device card is not kept" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  other="$(TITLE="The other bin" new_task --backend command --command true)"
  dispatch_mark "$id"
  pin_device "$id"
  push() { # <card json>
    jq -nc --arg id "$id" --argjson card "$1" \
      '{id:$id, protocol:1, home:"acme", attempt:1, device:"n-0123456789ab", card:$card, for_line:""}'
  }
  run cr fleet ingest asks <<<"$(push "$(jq -nc --arg id "$id" \
    '{id:"q-0b42", task:$id, type:"do", asked_by:"xo", asked_at:"2026-01-02T00:00:01Z",
      title:"Plug the lead back in", questions:[{text:"Plug the lead back in", type:"do"}]}')")"
  [ "$status" -eq 2 ]
  [[ "$output" == *"not this task's worker"* ]]
  run cr fleet ingest asks <<<"$(push "$(jq -nc --arg id "$id" \
    '{id:"q-0b42", task:$id, inbox:true, type:"read", asked_by:"worker", asked_at:"2026-01-02T00:00:01Z",
      title:"Read the east note", questions:[{text:"Read the east note", type:"read"}]}')")"
  [ "$status" -eq 2 ]
  [[ "$output" == *"may not post --inbox"* ]]
  run cr fleet ingest asks <<<"$(push "$(jq -nc --arg id "$id" --arg other "$other" \
    '{id:"q-0b42", task:$other, type:"do", asked_by:"worker", asked_at:"2026-01-02T00:00:01Z",
      title:"Plug the lead back in", questions:[{text:"Plug the lead back in", type:"do"}]}')")"
  [ "$status" -eq 2 ]
  [[ "$output" == *"only on its own task"* ]]
  run cr fleet ingest asks <<<"$(push "$(jq -nc --arg id "$id" \
    '{id:"q-0b42", task:$id, type:"open", asked_by:"worker", asked_at:"2026-01-02T00:00:01Z",
      title:"What changed", questions:[{text:"What changed", type:"open"}]}')")"
  [ "$status" -eq 2 ]
  [[ "$output" == *"open needs why"* ]]
  run cr fleet ingest asks <<<"$(push "$(jq -nc --arg id "$id" \
    '{id:"q-0b42", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-02T00:00:01Z",
      title:"Plug the lead back in", questions:[{text:"api_key=abcdefgh", type:"do"}]}')")"
  [ "$status" -eq 2 ]
  [[ "$output" == *"password or key"* ]]
  [ ! -e "$CHARTROOM_HOME/questions/q-0b42.json" ]
  run cr fleet ingest asks <<<"$(push "$(jq -nc --arg id "$id" \
    '{id:"q-0b42", task:$id, type:"do", asked_by:"worker", asked_at:"2026-01-02T00:00:01Z",
      title:"Plug the lead back in", spare:"bin",
      questions:[{text:"Plug the lead back in", type:"do"}]}')")"
  [ "$status" -eq 0 ]
  [ "$(jq -r .kept <<<"$output")" = true ]
  got="$(cr ask show q-0b42 --json)"
  [ "$(jq -r .asked_by <<<"$got")" = worker ]
  [ "$(jq -r .task <<<"$got")" = "$id" ]
  [ "$(jq -r '.spare // "none"' <<<"$got")" = none ]
  [ "$(jq -r '.inbox // "none"' <<<"$got")" = none ]
  [ "$(jq -r '.questions[0].text' <<<"$got")" = "Plug the lead back in" ]
  [ "$(jq -r '.for // "none"' <<<"$got")" = none ]
  [ "$(jq -r '.log_off // "none"' <<<"$got")" = none ]
}

@test "a device mints a new id when the brain says the card clashes" {
  command -v python3 >/dev/null || skip "python3 not available"
  portf="$BATS_TEST_TMPDIR/clash.port"; logf="$BATS_TEST_TMPDIR/clash.log"; : >"$logf"
  python3 - "$portf" "$logf" <<'PY' &
import json, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
log = sys.argv[2]
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b""
        try:
            body = json.loads(raw.decode() or "{}")
        except ValueError:
            body = {}
        code, out = 200, {"ok": True, "name": "m3"}
        if self.path.endswith("/asks"):
            qid = ((body.get("card") or {}).get("id")) or ""
            with open(log, "a") as fh:
                fh.write(qid + "\n")
            if qid == "q-0ee8":
                code, out = 409, {"error": "ask id q-0ee8 clashes with a different card"}
            else:
                out = {"ok": True, "kept": True}
        data = json.dumps(out).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def log_message(self, *args):
        return
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
with open(sys.argv[1], "w") as fh:
    fh.write(str(srv.server_address[1]))
srv.serve_forever()
PY
  srv=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -s "$portf" ]] && break; sleep 0.1; done
  port="$(cat "$portf")"
  mkdir -p "$HOME/.config/chartroom" "$XDG_STATE_HOME/chartroom/device"
  printf '%s\n' "CHARTROOM_DEVICE_BRAIN=http://127.0.0.1:$port" "CHARTROOM_DEVICE_ID=n-001122334455" \
    "CHARTROOM_DEVICE_NAME=m3" "CHARTROOM_DEVICE_TOKEN_STORE=file" >"$HOME/.config/chartroom/device"
  printf '%s\n' 'test-token' >"$XDG_STATE_HOME/chartroom/device/token"
  chmod 600 "$XDG_STATE_HOME/chartroom/device/token"
  g="$XDG_STATE_HOME/chartroom/node/guests/acme"
  mkdir -p "$g/tasks/bin-east" "$g/questions" "$g/.push"
  printf '%s\n' '{"id":"bin-east","backend":"command","title":"Plug the lead"}' >"$g/tasks/bin-east/meta.json"
  printf '%s\n' '2026-01-04T00:00:00Z blocked: The lead is out.' >"$g/tasks/bin-east/events.log"
  jq -nc '{id:"q-0ee8", task:"bin-east", type:"do", asked_by:"worker", asked_at:"2026-01-04T00:00:01Z",
      title:"Plug the lead back in", questions:[{id:1, text:"Plug the lead back in", type:"do"}]}' \
    >"$g/questions/q-0ee8.json"
  jq -nc '{attempt:1, off:1, files:{}, cards:[], at:1}' >"$g/.push/bin-east.json"
  run cr device run --once
  kill "$srv" 2>/dev/null || true
  wait "$srv" 2>/dev/null || true
  [ "$status" -eq 0 ]
  [ ! -e "$g/questions/q-0ee8.json" ]
  new="$(jq -r .id "$g"/questions/q-*.json)"
  [[ "$new" == q-* && "$new" != q-0ee8 ]]
  [ "$(jq -r '.questions[0].text' "$g/questions/$new.json")" = "Plug the lead back in" ]
  [ "$(jq -r .task "$g/questions/$new.json")" = bin-east ]
  [ "$(jq -r --arg q "$new" '.asks | index($q) != null' "$g/.push/bin-east.json")" = true ]
  [ "$(jq -r '.asks | index("q-0ee8")' "$g/.push/bin-east.json")" = null ]
  grep -qx 'q-0ee8' "$logf"
  grep -qx "$new" "$logf"
}

@test "a card taken in before the event links when the worker cannot write questions, and a done withdraws it" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  mkdir -p "$CHARTROOM_HOME/questions"
  chmod 555 "$CHARTROOM_HOME/questions"
  run env CHARTROOM_TASK="$id" "$CHARTROOM" ask "$id" do "Plug the lead back in"
  [ "$status" -eq 0 ]
  [[ "$output" == *"tasks/$id/asks.spool"* ]]
  qid="$(jq -r .id "$CHARTROOM_HOME/tasks/$id/asks.spool")"
  [[ "$qid" == q-* ]]
  chmod 755 "$CHARTROOM_HOME/questions"
  cr ask list >/dev/null
  [ "$(cr ask show "$qid" --json | jq -r '.for // "none"')" = none ]

  chmod 555 "$CHARTROOM_HOME/questions"
  run env CHARTROOM_TASK="$id" "$CHARTROOM" event "$id" blocked --needs human "The lead is out."
  [ "$status" -eq 0 ]
  [[ "$output" == *"could not update typed asks on $id"* ]]
  [ -s "$CHARTROOM_HOME/tasks/$id/asks.hook" ]
  [ "$(cr ask show "$qid" --json | jq -r '.for // "none"')" = none ]
  chmod 755 "$CHARTROOM_HOME/questions"
  cr ask list >/dev/null
  forid="$(cr ask show "$qid" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  open="$(cr app snapshot --json | jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]')"
  [ "$(jq 'length' <<<"$open")" -eq 1 ]
  [ "$(jq -r --arg q "$qid" '.[0].card' <<<"$open")" = "$qid" ]
  [ "$(jq -r '.[0].answer.guessed' <<<"$open")" = false ]
  [ "$(jq -c '.[0].answer.controls' <<<"$open")" = '["Done it","Couldn'"'"'t do it"]' ]

  chmod 555 "$CHARTROOM_HOME/questions"
  run env CHARTROOM_TASK="$id" "$CHARTROOM" event "$id" done "The lead is back in."
  [ "$status" -eq 0 ]
  [[ "$output" == *"could not update typed asks on $id"* ]]
  [[ "$output" == *"could not write $qid"* ]]
  [[ "$output" != *"was already answered"* ]]
  [ "$(cr ask show "$qid" --json | jq -r '.answer')" = null ]
  chmod 755 "$CHARTROOM_HOME/questions"
  cr ask list >/dev/null
  [ "$(cr ask show "$qid" --json | jq -r .for)" = "$forid" ]
  [ "$(cr ask show "$qid" --json | jq -r '.answer.via')" = done ]
  [ "$(cr ask show "$qid" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$qid" --json | jq -c '.answer.answers')" = '[]' ]
  note="$(cr ask show "$qid" --json | jq -r '.answer.note')"
  [[ "$note" == "superseded by the done ev-$id-"* ]]
  cr ask list >/dev/null
  [ "$(cr ask show "$qid" --json | jq -r '.answer.note')" = "$note" ]
  s="$(cr app snapshot --json)"
  [ "$(jq 'length' <<<"$(card_hits "$s" "$qid")")" -eq 0 ]
  printf '# Report\n\nPlugged.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  run cr accept "$id"
  [ "$status" -eq 0 ]
  [[ "$output" != *"$qid"* ]]
  [[ "$output" != *"still needs an answer"* ]]
}

@test "a worker event does not import another task's spooled card" {
  a="$(TITLE="Plug the lead" new_task --backend command --command true)"
  b="$(TITLE="The other bin" new_task --backend command --command true)"
  dispatch_mark "$a"
  dispatch_mark "$b"
  cr event "$b" blocked --needs human "The lead is out."
  qold="$(env CHARTROOM_TASK="$b" "$CHARTROOM" ask "$b" do "Shipped the bins.")"
  [[ "$(cr ask show "$qold" --json | jq -r .for)" == ev-"$b"-* ]]
  cr event "$b" note "dispatched via command"
  [ "$(cr ask show "$qold" --json | jq -r '.answer')" = null ]
  jq -nc --arg id "$b" \
    '{id:"q-0b44", task:$id, asked_by:"worker", asked_at:"2026-01-04T00:00:00Z", type:"do", title:"Plug the lead back in", questions:[{text:"Plug the lead back in", type:"do"}]}' \
    >"$CHARTROOM_HOME/tasks/$b/asks.spool"
  qa="$(env CHARTROOM_TASK="$a" "$CHARTROOM" ask "$a" do "Plug the lead back in")"
  run env CHARTROOM_TASK="$a" "$CHARTROOM" event "$a" blocked --needs human "The lead is out."
  [ "$status" -eq 0 ]
  [[ "$output" != *"only on its own task"* ]]
  [[ "$output" != *"could not update typed asks"* ]]
  [[ "$(cr ask show "$qa" --json | jq -r .for)" == ev-"$a"-* ]]
  [ "$(cr ask show "$qold" --json | jq -r '.answer')" = null ]
  [ ! -e "$CHARTROOM_HOME/questions/q-0b44.json" ]
  cr ask list >/dev/null
  [ "$(cr ask show "$qold" --json | jq -r '.answer.via')" = dispatch ]
  [ "$(cr ask show "$qold" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$qold" --json | jq -r '.answer.note')" = "superseded by the ask q-0b44" ]
  [ "$(cr ask show q-0b44 --json | jq -r '.questions[0].text')" = "Plug the lead back in" ]
  [ "$(cr ask show "$qa" --json | jq -r '.answer')" = null ]
}

@test "H1: a worker note line withdraws the XO's typed card on its task" {
  id="$(new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked "The lead is out."
  qid="$(cr ask "$id" approve "Ship the draft?")"
  CHARTROOM_TASK="$id" cr event "$id" note "closed" || true
  [ "$(cr ask show "$qid" --json | jq -r '.answer.withdrawn // false')" = false ]
}

@test "H1b: a worker note line clears an XO approve card that guards accept" {
  id="$(new_task --backend command --command true)"
  dispatch_mark "$id"
  CHARTROOM_TASK="$id" cr event "$id" done "Shipped the draft."
  qid="$(cr ask "$id" approve "Did you check the numbers?")"
  run cr accept "$id"
  CHARTROOM_TASK="$id" cr event "$id" progress "see the earlier note: accepted"
  printf '{"kind":"note","text":"accepted"}\n' >> "$CHARTROOM_HOME/tasks/$id/asks.hook"
  cr ask list >/dev/null 2>&1 || true
  run cr accept "$id"
  [ "$(cr ask show "$qid" --json | jq -r '.answer.withdrawn // false')" = false ]
}

@test "close settles an open card and records close" {
  id="$(new_task --backend command --command true)"
  dispatch_mark "$id"
  cr event "$id" blocked "The lead is out."
  qid="$(cr ask "$id" approve "Ship the draft?")"
  CHARTROOM_TASK="$id" cr event "$id" note "closed" || true
  [ "$(cr ask show "$qid" --json | jq -r '.answer.withdrawn // false')" = false ]
  run cr close "$id"
  [ "$status" -eq 0 ]
  [ "$(cr ask show "$qid" --json | jq -r '.answer.via')" = close ]
  [ "$(cr ask show "$qid" --json | jq -r '.answer.withdrawn')" = true ]
  [ "$(cr ask show "$qid" --json | jq -r '.answer.note')" = settled ]
}

@test "a breaking blocked line chartroom writes does not withdraw a worker card" {
  id="$(TITLE="Spare lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Replug the lead")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  [ "$(cr ask show "$q" --json | jq -r .log_off)" = "${forid##*-}" ]
  line='[breaking] second-mate failed to deliver escalation for wake batch (exit 1); inspect second-mate/service.log'
  run cr event "$id" blocked "$line"
  [ "$status" -eq 0 ]
  [[ "$output" != *"superseded"* ]]
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$forid" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  # The same words, logged while this task is the worker's, still do not withdraw.
  export CHARTROOM_TASK="$id"
  run cr event "$id" blocked "$line"
  unset CHARTROOM_TASK
  [ "$status" -eq 0 ]
  [[ "$output" != *"superseded"* ]]
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$forid" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn // false')" = false ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
}

@test "ask answer accepts a type's own controls" {
  d="$(cr ask --inbox do "Plug the lead back in")"
  run cr ask answer "$d" --pick 1
  [ "$status" -eq 0 ]
  [ "$(cr ask show "$d" --json | jq -r '.answer.answers[0].choice')" = "Done it" ]
  a="$(cr ask --inbox approve "Ship the draft?")"
  run cr ask answer "$a" - <<<'{"answers":[{"q":1,"choice":"Yes"}]}'
  [ "$status" -eq 0 ]
  [ "$(cr ask show "$a" --json | jq -r '.answer.answers[0].choice')" = "Yes" ]
  r="$(cr ask --inbox read "The window moved to Thursday")"
  run cr ask answer "$r" --pick 1
  [ "$status" -eq 0 ]
  [ "$(cr ask show "$r" --json | jq -r '.answer.answers[0].choice')" = "Got it" ]
  d2="$(cr ask --inbox do "Replug the lead")"
  run cr ask answer "$d2" --pick 2
  [ "$status" -eq 0 ]
  [ "$(cr ask show "$d2" --json | jq -r '.answer.answers[0].choice')" = "Couldn't do it" ]
}

@test "ask text and an option label may start with a dash" {
  id="$(TITLE="Reset the gauge" new_task --backend command --command true)"
  dispatch_mark "$id"
  q="$(cr ask "$id" do "-12 on the gauge: reset it by hand")"
  [ "$(cr ask show "$q" --json | jq -r '.questions[0].text')" = "-12 on the gauge: reset it by hand" ]
  c="$(cr ask "$id" choose "Which window?" --option "-2 days" --option "today" --recommended)"
  [ "$(cr ask show "$c" --json | jq -c '[.questions[0].options[].label]')" = '["-2 days","today"]' ]
  run cr ask "$id" do --option
  [ "$status" -ne 0 ]
  [[ "$output" == *"needs its text"* ]]
  run cr ask "$id" choose "Which window?" --option --recommended --option today
  [ "$status" -ne 0 ]
  [[ "$output" == *"--option needs a label"* ]]
}

@test "an answered card linked to a review row keeps that card's type" {
  id="$(TITLE="Read the note" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" read "Read the east note")"
  unset CHARTROOM_TASK
  cr event "$id" done "Shipped the bins. Need: turn the flag on in the console"
  printf '# Report\n\nShipped.\n' >"$CHARTROOM_HOME/tasks/$id/report.md"
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  run cr ask answer "$q" --note "Got it"
  [ "$status" -eq 0 ]
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq -c '[.[] | select(.type == "task") | {kind, type: .answer.type, guessed: .answer.guessed, card}]' <<<"$open")" = '[{"kind":"review","type":"read","guessed":false,"card":null}]' ]
  [ "$(jq --arg q "$q" '[.needs[] | select(.type == "card" and .id == $q)] | length' <<<"$s")" -eq 1 ]
}

@test "an awaiting-input line after progress takes the row and leaves the card" {
  id="$(TITLE="The lead is out" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Plug the lead back in")"
  unset CHARTROOM_TASK
  cr event "$id" blocked --needs human "The lead is out."
  forid="$(cr ask show "$q" --json | jq -r .for)"
  [[ "$forid" == ev-"$id"-* ]]
  cr event "$id" progress "Got past it myself."
  printf '%s agent: awaiting-input: hc: agent is waiting on an approval or question prompt\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >>"$(log_of "$id")"
  [ "$(cr status --json | jq -r --arg id "$id" '.[] | select(.id == $id) | .state')" = blocked ]
  [ "$(cr ask show "$q" --json | jq -r .for)" = "$forid" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  s="$(cr app snapshot --json)"
  open="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$open")" -eq 2 ]
  [ "$(jq -c '[.[] | select(.type == "task") | {kind, state}]' <<<"$open")" = '[{"kind":"input","state":"blocked"}]' ]
  rowid="$(jq -r '[.[] | select(.type == "task")][0].id' <<<"$open")"
  [[ "$rowid" == ev-"$id"-* ]]
  [ "$rowid" != "$forid" ]
  [ "$(jq -c --arg q "$q" '[.[] | select(.type == "card" and .id == $q) | .id]' <<<"$open")" = "[\"$q\"]" ]
}

@test "a breaking blocked line chartroom writes does not bind an unlinked worker card" {
  id="$(TITLE="Spare lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  export CHARTROOM_TASK="$id"
  q="$(cr ask "$id" do "Replug the lead")"
  unset CHARTROOM_TASK
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  line='[breaking] second-mate failed to deliver escalation for wake batch (exit 1); inspect second-mate/service.log'
  run cr event "$id" blocked "$line"
  [ "$status" -eq 0 ]
  [[ "$output" != *"superseded"* ]]
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
  off="$(awk -v needle='[breaking] second-mate failed' '
    index($0, needle) { at = pos }
    { pos += length($0) + 1 }
    END { print at + 0 }
  ' "$(log_of "$id")")"
  [[ "$off" =~ ^[0-9]+$ ]]
  jq -nc --argjson o "$off" '{kind:"blocked", off:$o}' >>"$CHARTROOM_HOME/tasks/$id/asks.hook"
  cr ask list >/dev/null
  [ "$(cr ask show "$q" --json | jq -r '.for // "none"')" = none ]
  [ "$(cr ask show "$q" --json | jq -r '.answer.withdrawn // false')" = false ]
  export CHARTROOM_TASK="$id"
  run cr event "$id" blocked --needs human "The lead is out."
  unset CHARTROOM_TASK
  [ "$status" -eq 0 ]
  [[ "$(cr ask show "$q" --json | jq -r .for)" == ev-"$id"-* ]]
  [ "$(cr ask show "$q" --json | jq -r .for)" != "ev-$id-$off" ]
  [ "$(cr ask show "$q" --json | jq -r '.answer')" = null ]
}

@test "a spool line takes the task's project and initiative, and drops what is not a typed ask" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  set_meta "$id" '.initiative = "in-0b45"'
  cr event "$id" blocked --needs human "The lead is out."
  pad="$(head -c 70000 /dev/zero | tr '\0' x)"
  jq -nc --arg id "$id" --arg pad "$pad" '
    {id:"q-0b45", task:$id, asked_by:"worker", type:"do", project:"west-bin", initiative:"in-0b99",
     asked_at:"2026-06-01T00:00:00.123Z", context:"the east bin", round:{n:1, of:2},
     title:"Plug the lead back in", questions:[{text:"Plug the lead back in", type:"do"}]},
    {id:"q-0b46", task:$id, asked_by:"worker", title:"Plug the lead back in",
     questions:[{text:"Plug the lead back in"}]},
    {id:"q-0b48", task:$id, asked_by:"worker", type:"do", asked_at:"2099-01-01T00:00:00Z",
     title:"Replug the lead", questions:[{text:"Replug the lead", type:"do"}]},
    {id:"q-0b49", task:$id, asked_by:"worker", type:"read", asked_at:"2020-01-01T00:00:00Z",
     title:"Read the east note", questions:[{text:"Read the east note", type:"read"}]},
    {id:"q-0b47", task:$id, asked_by:"worker", type:"do", title:"Plug the lead back in",
     context:$pad, questions:[{text:"Plug the lead back in", type:"do"}]}
  ' >"$CHARTROOM_HOME/tasks/$id/asks.spool"
  before="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  run cr watch --once --timeout 3
  after="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  [[ "$status" -eq 0 || "$status" -eq 124 ]]
  [[ "$output" == *"q-0b46"* && "$output" == *"not a typed ask"* ]]
  [[ "$output" == *"over 65536 bytes"* ]]
  [ ! -e "$CHARTROOM_HOME/questions/q-0b46.json" ]
  [ ! -e "$CHARTROOM_HOME/questions/q-0b47.json" ]
  got="$(cr ask show q-0b45 --json)"
  [ "$(jq -r .project <<<"$got")" = proj ]
  [ "$(jq -r .initiative <<<"$got")" = in-0b45 ]
  [ "$(jq -r .context <<<"$got")" = "the east bin" ]
  [ "$(jq -c .round <<<"$got")" = '{"n":1,"of":2}' ]
  [ "$(jq -r .asked_at <<<"$got")" != "2026-06-01T00:00:00.123Z" ]
  at45="$(jq -r .asked_at <<<"$got")"
  LC_ALL=C [[ ! "$at45" < "$before" && ! "$at45" > "$after" ]]
  [ "$(cr ask show q-0b48 --json | jq -r .asked_at)" != "2099-01-01T00:00:00Z" ]
  at48="$(cr ask show q-0b48 --json | jq -r .asked_at)"
  LC_ALL=C [[ ! "$at48" < "$before" && ! "$at48" > "$after" ]]
  [ "$(cr ask show q-0b49 --json | jq -r .asked_at)" = "2020-01-01T00:00:00Z" ]
  [ "$(cr ask show q-0b49 --json | jq -r .project)" = proj ]
  [ "$(cr ask show q-0b49 --json | jq -r .initiative)" = in-0b45 ]
}
