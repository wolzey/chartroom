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

@test "snapshot: kind and controls come from the type; a typed ask on a task is not a second card" {
  id="$(TITLE="Plug the lead" new_task --backend command --command true)"
  dispatch_mark "$id"
  doq="$(cr ask "$id" do "Plug the lead back in" --returns output)"
  cr event "$id" blocked --needs human "The lead is out."
  s="$(cr app snapshot --json)"
  items="$(jq -c --arg id "$id" '[.needs[] | select(.task == $id and .sent == null)]' <<<"$s")"
  [ "$(jq 'length' <<<"$items")" -eq 1 ]
  [ "$(jq -r '.[0].kind' <<<"$items")" = do ]
  [ "$(jq -r '.[0].group' <<<"$items")" = unblock ]
  [ "$(jq -c '.[0].answer | {type, returns, guessed, controls}' <<<"$items")" = '{"type":"do","returns":"output","guessed":false,"controls":["Done it","Couldn'"'"'t do it"]}' ]
  [ "$(jq -r '.[0].card' <<<"$items")" = "$doq" ]
  extra="$(cr ask "$id" read "The spare is labeled")"
  pair="$(cr app snapshot --json | jq -c --arg tid "$id" --arg q "$extra" --arg d "$doq" '[.needs[] | select(.sent == null and .task == $tid) | {kind, card}] | sort_by(.kind)')"
  [ "$pair" = '[{"kind":"do","card":"'"$doq"'"},{"kind":"read","card":"'"$extra"'"}]' ]

  cid="$(TITLE="Pick a bin" new_task --backend command --command true)"
  qid="$(cr ask "$cid" choose "Which bin?" --option "Far bin" --option "Near bin" --recommended --note)"
  one="$(jq -c --arg id "$qid" '.needs[] | select(.id == $id)' <<<"$(cr app snapshot --json)")"
  [ "$(jq -r .kind <<<"$one")" = choose ]
  [ "$(jq -c '.answer.options' <<<"$one")" = '[{"label":"Near bin","rec":true,"note":true},{"label":"Far bin","rec":false,"note":false}]' ]
  [ "$(jq -c '.answer.controls' <<<"$one")" = '["Near bin","Far bin"]' ]
  [ "$(jq -r '.answer.guessed' <<<"$one")" = false ]

  aid="$(cr ask --inbox approve "Ship the draft?")"
  [ "$(cr app snapshot --json | jq -r --arg id "$aid" '.needs[] | select(.id == $id) | "\(.kind) \(.answer.controls | join("/"))"')" = "approve Yes/No" ]
  rid="$(cr ask --inbox read "The window moved to Thursday")"
  [ "$(cr app snapshot --json | jq -r --arg id "$rid" '.needs[] | select(.id == $id) | "\(.kind) \(.group) \(.answer.controls[0])"')" = "read read Got it" ]
  oid="$(cr ask --inbox open "What should the label say?" --why "the words are not known yet")"
  [ "$(cr app snapshot --json | jq -c --arg id "$oid" '.needs[] | select(.id == $id) | {kind, why: .answer.why, controls: .answer.controls}' )" = '{"kind":"open","why":"the words are not known yet","controls":[]}' ]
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

@test "the brief teaches the typed ask and still shows the Options form" {
  id="$(new_task --backend command --command true)"
  b="$CHARTROOM_HOME/tasks/$id/brief.md"
  grep -q 'Options: (1) ... (2) ...' "$b"
  grep -q 'Replug the sensor straight into the Mac' "$b"
  grep -q -- '--needs human' "$b"
  grep -q -- '--phase' "$b"
}
