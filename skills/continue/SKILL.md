---
name: continue
description: Jump the commander straight to one crew item by its short id from the board or the app (a task like 21ba, an inbox item like i-7f3a, a permission card like p-a11a, a posted card like q-1111, or proposed stories like stories-in-1111) and bring them to the point - ask the pending decision, report the outcome, or give a one-line status. Use when the user invokes /continue <id> or $continue <id>, or says "continue <id>" / "pick up <id>". Runs in the XO session.
---

# Continue

You are the XO (the chartroom skill's rules apply). The commander gave an id; take them
straight to what it needs from them. No digest, no re-deriving, no essays. (If `chartroom` is
not on PATH, use `../../bin/chartroom` relative to this skill's directory.)

1. **Resolve.** `chartroom resolve <id> --json`. On an error (unknown or ambiguous), say it in
   one line, listing the candidates it named, and stop.
2. **Gather** only this:
   - **Inbox item** (`type: "inbox"`): its `project`, `text` and `date`. That is the question.
   - **Permission card** (`type: "permit"`): `state`, `decision`, `task`, `task_short`, `title`, and `id`
     (the card, `p-` plus hex). When `state` is `answered`, the card is already answered. When
     `decision` is set, that is the question this card stands in for. When it is null, the task
     has moved on and the question is whether to allow the tool call. An open card is answered
     with `chartroom permit answer <id> once|always|deny`.
   - **Posted card** (`type: "card"`): `text`, `id`, `show_cmd`, and `answer_cmd`. `text` is the
     question. It is answered with `chartroom ask show <id>` and `chartroom ask answer <id>`.
   - **Proposed stories** (`type: "initiative"`): `title`, `initiative`, and `page_cmd`. They are
     approved with `chartroom initiative show <initiative>`.
   - **Task** (`type: "task"`): `project`, `state`, `title`, `waiting_on`/`waiting_until`; in
     `$CHARTROOM_HOME/tasks/<id>/`: the last `decision`/`blocked`/`failed`/`done` line of its
     events (`chartroom store events <id>`, which reads a task wherever it lives; a task in the
     store has no `events.log`), the outcome section of `report.md` (if any), and PR/MR URLs in
     either.
     `plan.md` only if the decision is a plan gate.
   - Either: its open drafts, `chartroom artifact list <id>`. Give each one's ref and title in
     your answer (`chartroom artifact copy <ref>` copies it), and `chartroom artifact done
     <ref>` once the commander says it went out or ran. A `page` is a report to read: offer
     `chartroom artifact open <ref>` (the app's page viewer) or `chartroom artifact pdf <ref>`.
3. **Bring the commander to the point**, by type, then by state:
   - **Permission card** (`type: "permit"`): when `state` is `answered`, say it is already answered
     and stop. Do not ask again and do not name `chartroom permit answer`. When `decision` is set,
     ask that decision. When `decision` is null, the task has moved on: ask whether to allow the
     tool call. Do not repeat an earlier decision. Name `chartroom permit answer <id> once|always|deny`
     as how an open card is answered. Do not close or accept the card's id, and do not tick it with
     `chartroom todo done`. Do not answer the tool call yourself.
   - **Posted card** (`type: "card"`): ask the question in `text`. Name `show_cmd` and
     `answer_cmd` (`chartroom ask show <id>` and `chartroom ask answer <id>`). Do not close,
     accept, or `chartroom todo done` the card id.
   - **Proposed stories** (`type: "initiative"`): they wait on approval. Name `page_cmd`
     (`chartroom initiative show <initiative>`). Do not close, accept, or `chartroom todo done`
     the stories id.
   - `decision`, `blocked`, `awaiting-input`, or an inbox item: ask that one question, in plain
     terms, with your agent's question tool (AskUserQuestion in Claude Code, its `header` the
     project name, shortened to 12 characters if needed; otherwise one short message that starts
     with `**[<project>]**`): the worker's recommended option first, marked as recommended,
     then the others. An inbox item without a project: infer it from the question.
     Then carry out the answer exactly as the chartroom skill says: `chartroom steer` it to the
     worker (and append the commander's words to the brief's intent), write approvals into the
     brief, record lasting preferences with `chartroom rule add`, and take the answered inbox item off with
     `chartroom todo done <i-id>` (never by editing `inbox.md`).
   - Every other answer below also starts with `**[<project>]**`.
   - `review` (the worker reported `done`; it waits on the commander): Verify (chartroom skill
     step 7) if you have not already, then give the outcome, the risk and the evidence in two or
     three lines, with full PR URLs, and ask how to land it (merge locally / open a PR / leave
     it). It leaves `review` only on the commander's word: `chartroom close <id>` once it has
     landed or they drop it, or `chartroom accept <id>` when they call it done but want it kept.
   - `done`: the commander accepted it; one line on whether it has landed, and offer to close it.
   - `failed`, `stopped-silent`, `waiting-overdue`: one line on what went wrong and what you
     propose; ask only if it needs the commander's call.
   - `working`, `drafting`, `waiting`: one line of status (for `waiting`: on what, until when).
     Ask nothing.
   - `closed`: one line on how it ended.
