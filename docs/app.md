# The chartroom app

The app is one place for every home on the brain. It opens on Needs me and acts through chartroom's own verbs. This page covers running it, how access works, and how it is built.

## What it does

One app for every home on the brain, served by chartroom and reached over the tailnet: it opens
on **Needs me**, one inbox of every decision, plan to approve, blocker and report across every
home, answered in place from a quick view beside the list. It is a React PWA in `app/`, shipped
in this repo with no build step (React and htm are vendored), and served by `lib/app/server.py`
(Python standard library). It replaces the old web dashboard, which is retired
([docs/dashboard.md](dashboard.md)): `chartroom dashboard` now opens the app.

```bash
chartroom app serve --daemon     # 127.0.0.1:4516 (CHARTROOM_APP_PORT), for Tailscale Serve
chartroom app service on         # macOS: a LaunchAgent keeps it up and starts it again after a reboot
chartroom app doctor             # the server, who may come in, and the Serve command to run
chartroom app open               # this machine's browser (start it first with --no-auth)
chartroom app stop               # (or: status); the LaunchAgent only when it runs for this config
```

- **Who gets in.** The server listens on 127.0.0.1 only. `tailscale serve --bg --https=443
  http://127.0.0.1:4516` puts it on your tailnet over HTTPS (which the PWA needs) and names the
  person at each request; only `CHARTROOM_APP_USER`, your Tailscale login, gets in. There is no
  password. `--no-auth` drops the identity check for this machine's own browser, and then
  refuses anything that came through a proxy. [docs/app.md](app.md) has the details.
- **Acting from it.** Mark read, accept, close and snooze run as they would in the terminal
  (`artifact done`, `todo done`, `accept`, `close`, `snooze`). Answers, approvals and anything
  typed go to that home's XO as your own words (`chartroom tell`), and its `watch` wakes with
  `[commander <id>] ...`. The app shows when the XO has read one.
- **Instant.** Every action is queued in the page: the item moves at once, and an outbox kept in
  the browser sends it in the background, retrying while the server cannot be reached. The
  server accepts it at once and runs the verb behind it in order, per home. An action that
  fails comes back with the reason and a Retry.
- **Several at once.** Select rows (their checkbox, `x`, `Shift+J`/`Shift+K`, shift-click, `⌘A`)
  and a bar acts on all of them: Mark done (an inbox question or a draft is marked done; a
  finished task is accepted), Accept, Close, Snooze. One action per item: each one succeeds or
  fails on its own, and Close never discards work: a task that cannot be closed cleanly
  refuses and says why.
- **Gone cold.** An ask left open 14 days or more folds under a collapsed **Gone cold** section at
  the bottom of Needs me, with its count (the header says "· N gone cold"). Its row's age turns
  amber, and its card asks "Still want it?":
  - **Keep** (`Enter` on its row) starts its age again: it is back on the desk for another 14 days
    (`snooze keep <ref>`; age counts from the later of when it was asked and when it was kept).
  - **Drop** tells that home's XO you no longer want it (`todo drop <ref> --via app`):
    - an inbox question or a draft is ticked off first, as Mark done does (an inbox item with the
      drafts folded inside it), and the XO withdraws or closes what it belonged to;
    - a task, its question or a card the XO posted is only told about: nothing is closed from the
      page. The XO withdraws the card, or closes or parks the task, and asks you before it discards
      work that has not landed. Until then the item sits in Sent (the drop is recorded in
      `drops.ndjson`, or the store), and it cannot be dropped twice. A newer question from the same
      task is open again.
  - Never folded: a permission card (it has its own clock), an initiative's story approval
    (nothing records when its stories were proposed, and it is what lets the initiative's work
    start) and anything `--breaking`.
  - In Sent and Snoozed nothing folds, and `Enter` there does what the row's button says. Rows
    sort oldest first by the age they show, so a kept item counts from its keep.
  - A jump to a folded item, from search (`⌘K`) or a notification, opens the section first, so
    the cursor lands on that item.
  The rule lives in `lib/route.jq` alone (`cold_days`, `cold_at`): the snapshot stamps each item's
  `cold_at` with it, and `chartroom todo` lists the same items last, under "gone cold".
- **Question cards.** A worker's `decision` (its options parsed from its own words), an inbox
  question, and a card posted with `chartroom ask` are all cards. A typed ask
  (`chartroom ask <task|--inbox> do|choose|approve|read|open`) names its controls: Done it /
  Couldn't do it, one button per option, Yes / No, Got it, or a text box.
  - The snapshot carries that type, the options (recommended first), and whether the ask returns
    output. An older event with no type is still shown, and marked guessed.
  - Only an answer settles a card, and it settles only that card. Answering one card leaves the
    others. A typed card stays open until it is answered, withdrawn by name, or its task is
    closed. A newer decision, blocked or failed line re-links a worker card posted after the
    earlier ask. A card posted at or before that ask is withdrawn, the worker is warned, and
    the record is superseded by the newer ask, only when that task's own worker wrote the line
    or a device forwarded it. A line chartroom writes itself does not supersede, and a line
    someone else logged does not withdraw.
  - Accept records Got it on a read card linked to that done, via accept, and only after
    every accept guard has passed. A refused accept leaves that read open. A do, choose, or
    approve card linked to that done still blocks Accept, and the message names the card.
    Accept all skips those rows. Close withdraws every open typed card on the task. Accept
    refuses first, so a card that blocked it is still open when Accept stops. A cold review's
    card on the desk still blocks Accept.
  - A worker session cannot answer a card. When relaying the commander's answer to a typed ask,
    the XO uses `chartroom steer <id> --answers <q-id> "<their words>"`: it steers and records
    that card answered via the sender, and only that card.
  - A plain steer (a comment, a nudge, or a second-mate steer) records no answer. A progress line
    leaves a card open. A dispatch line leaves the open cards in place.
  - A steer withdraws a worker's typed card linked to a strictly earlier ask, recorded via steer. A sibling that
    shares the answered card's ask stays open. The record says superseded by that steer. The card
    leaves the desk and no longer blocks Accept.
  - When the worker posts a new typed ask after a dispatch, the older open worker card is
    superseded by the new one, recorded via dispatch. When the same task logs done, a worker
    card posted after the ask it is on is re-linked onto that done and stays open. A worker
    card posted at or before that ask, a card with no recorded place, and a worker card with
    no link are withdrawn. The worker is warned, and that record is superseded by the done,
    not via xo. A card posted from outside the worker stays open.
  - A worker's card records the ask still open when it was posted, and where the events log
    ended. A card posted after the last ask binds to the next one by that place in the log,
    even when progress or waiting lines sit between. A progress line never drops a card. A
    card posted from outside the worker records the row's current ask, and a progress or
    waiting line leaves that link in place. Logging an ask does not move a card that already
    has a link. A newer ask re-links a worker card posted after the earlier ask.
    A card with no recorded place is not bound by the clock. With no ask open, a card posted
    from outside the worker is its own item.
  - Every open, non-withdrawn card is on the desk once. A row folds every open card linked
    to its current ask into that row's questions, except a review row: a card linked to a
    done stays its own item on the desk and in the ticket. The review row stays for Accept
    and does not carry that card. The board and `chartroom todo` fold those same cards, so
    each is one item there too and not also a posted card.
  - Questions on one JSON card may carry different types. Each question keeps its own type.
    When every typed question shares one type, that type is the card's type. A question with
    no type stays the older free-text card. The snapshot carries each question's controls,
    whether that card returns output, and its options with the recommended one first.
  - A worker's card stays off the desk when it is linked to a cold review's current ask, and
    that hidden card does not block the parent's Accept. A card posted from outside the worker
    still shows and still blocks Accept. A cold review card that is its own desk item still
    blocks Accept. An inbox card is its own item even when it names a task. A listed
    permission card carries every open card linked to that ask.
  - A worker's typed card with no link yet waits 60 seconds before a push, or until its event
    links it. When a device card's link changes, the guest pushes it again, and the brain
    updates that card's link. A withdraw recorded via ask is cleared when that link moves.
    A withdraw recorded via done is cleared when the link moves onto the done that note names.
    A progress report or a waiting line leaves the question and
    the one folded card on the row while the task is still decision, blocked or failed.
    A later awaiting-input prompt takes that row, and the card stays its own item.
  - Answering the last open card on a live row marks that row sent. Answering one while another
    card on the same ask is still open leaves the row on the card that is still open. Answering
    the card on a task in review records that card and leaves the review row up until the task
    is accepted.
  - A folded row takes its group from the declared type. Kind becomes approve when that type is
    approve. A review row stays kind review, and a blocked row stays kind blocked. A card on its
    own uses decide or approve as its kind.
  - A blocked or failed line is a do even when the words look like a plan. Plan wording is a
    guessed approve only on a decision. An explicit class of plan is an approve and not a guess.
    An untyped blocked or failed line stays a do and stays guessed, including an explicit
    human needs flag. A report that says Need: is a guessed do on
    the review row only when no declared card is linked to that done. When one is linked,
    the review row uses that card's type and does not guess, answered or not, and the
    card stays its own item. A decision
    that says Need:, and has no options, is not.
  - Only an explicit marker recommends an option: `(1) RECOMMENDED: ...`, `(1, recommended)`,
    or a trailing `RECOMMENDED`, one per question at most. An ask with several questions is a
    grilling round, answered on its own page and submitted together. The first answer wins, from
    the app or the terminal (`chartroom ask answer`). A late answer is delivered as a steer that
    starts "this may be late; the task has moved on" when that ask is no longer the open one.
- **The note box.** It grows with what is in it, typed or accepted from a writing assistant, up to
  320 px (less on a short screen), and scrolls past that. A suggestion drawn over the page, before
  it is accepted, is not in the box, so the box cannot grow for it.
- **Readable.** Every text colour measures at least 4.5:1 (WCAG AA), light and dark, and every
  URL is a link; a GitHub PR or issue reads `repo#123`.
- **Keys.** `j`/`k` move, `Enter` answers with the recommendation (or approves, or accepts),
  `1`-`9` pick an option, `⌘↵` sends, `o` opens details, `s` snoozes, `x` selects, `⌘K` or `/`
  opens the palette. Dark and light follow the system, and the moon toggles them.
- **Tickets and the board.** A task opens as a ticket: its question, its PRs (state and checks
  from `gh`), its description (the brief, edited in place), plan, report, attachments (25 MB
  each; `chartroom attachment`), and the activity with comments that steer the worker (`@xo`
  asks the XO). The board shows every home's tasks in seven columns, filtered by home, project,
  initiative and machine. `c` anywhere writes a new task, which goes to that home's XO as a
  request (`chartroom request`).
- **Pages and drafts.** A ticket lists the task's [artifacts](../README.md#artifacts-drafts-that-outlive-the-chat)
  under "Pages and drafts", and a Needs me item shows its own. A message or runbook draft unfolds
  with its text and a Copy button. A [page](../README.md#pages-reports-to-read-and-print) opens in
  the page viewer, `#/p/<home>/<task|inbox>/<owner>/<slug>`: the page in a sandboxed frame, with
  **Download PDF** and **Open alone**. `chartroom artifact open <ref>` opens the same address, and
  ⌘K lists every open page under "Pages". How a page is served: [Pages, drafts and the terminal](#pages-drafts-and-the-terminal).
- **The worker's terminal.** A ticket's "Terminal" section shows the worker's recent events and
  terminal (`chartroom peek`), read-only. It is read when you unfold it, and again every 10 s
  while it stays open.
- **Fleet.** The machines as a list, an atom or a dashboard; each device remembers its choice, and
  `?fleet=atom` or `?fleet=dash` in a link picks one.
  - **Atom:** a machine is a nucleus, named, with how full it is round it; its sessions orbit it, each
    state its own shape and colour, and a ring marks an XO or your own session. Offline and full
    read at a glance. A session not touched for 7 days is folded into a count.
  - **Dashboard:** a card per machine: CPU and memory against its limits, load, disk and workers,
    its sessions by state, and its problems, worst first (offline, a failed sign-in with the command to
    copy, docker not answering, full, failed or stalled tasks).
  - **A session** opens its quick view, as on the board: answer it, steer it, accept it, or open its ticket.
  - **CPU and memory are what placement goes by:** the share of all cores' time spent busy over the
    last minute, and the memory in use, each with the machine's own limit as its tick. At either, the
    machine takes no new task. Load (how many processes wanted to run) and workers are for information.
  - **Named, or only counted.** A machine names its agents, and measures its CPU and memory, once its own
    chartroom has this version; until then it has only how many there are.
- **Usage.** What each subscription has left: Fleet's "Usage" strip, the Usage item in the
  sidebar, ⌘K "Usage", or `#/usage`. One card per agent, split by machine only where the readings
  differ, with its plan and account, what is used and left in each window, when each resets, how
  old the reading is (stale ones flagged) and its live workers. An agent that is out of usage or
  near its limit is marked, and the sidebar's Usage item carries a mark while one is out. A
  worker's limit stop that a fresher reading had room after is no longer out, and its card says
  so, after the reason when the card is not known (never on a card that is out). A cleared stop
  does not share a card with a machine that never had one. Where the
  account cannot be matched to the fresher reading, the card shows as not known, not out. A
  window that covers one model only (Claude's Opus week) is shown as information and never makes
  the agent "out". The readings are `chartroom usage`'s ([the README](../README.md#subscription-usage-and-moving-exhausted-work)).
- **Every home.** It reads each registered home on the machine (`chartroom homes`) in the
  background with `chartroom app snapshot --json`, again whenever a home's records change. A
  client home is left out, and refuses `chartroom app`: the app runs on its brain.

## Run it on the brain

```bash
# once: the one person the app lets in, in the brain's config file (~/.config/chartroom/config)
CHARTROOM_APP_USER=<your Tailscale login, e.g. you@example.com>

chartroom app serve --daemon     # 127.0.0.1:4516
chartroom app doctor             # what is running, who may come in, and the Serve command
```

To put it on your tailnet, run the command `doctor` prints, once. It is the standard Tailscale CLI; on a Mac with the app store version, the binary is `/Applications/Tailscale.app/Contents/MacOS/Tailscale`:

```bash
tailscale serve --bg --https=443 http://127.0.0.1:4516
```

Then open `https://<brain>.<tailnet>.ts.net/` on any of your devices. HTTPS is not optional. Installing the PWA, its service worker and push notifications all need a secure context, so a plain `http://desk:4520` cannot carry them.

On the brain itself, before Serve is set up, `chartroom app serve --daemon --no-auth` and `chartroom app open` give this machine's browser the app without an identity.

## On the phone, and notifications

- **Install.** Open the HTTPS address and add it to the home screen (Safari: Share, Add to Home Screen; Chrome: Install). It opens full screen with a tab bar: Needs me, Board, Initiatives, Fleet. A selected item opens as a sheet from the bottom.
- **Offline.** The service worker (`/sw.js`) keeps the shell and the last state. With the brain out of reach the app still opens, says how old what it shows is, and keeps your actions in the outbox until the brain is back. It always asks the network first, so a new version shows at once.
- **Notifications, with no third party.** "Turn on notifications" (the sidebar's foot, or ⌘K) asks the browser once. While the app is open in the background, a new Needs me item shows a notification. Each item notifies once per device, and what is already open when the app loads never does.
- **A tap lands on the item.** The notification links to `#/n/<home>:<id>`, which opens the item's own page:
  - a task's question, blocker or finished work: the task's details, with its question at the top;
  - a grilling round: its round page; stories to approve: their initiative; a failed sign-in: its machine on Fleet;
  - a permission card, or a question that belongs to no task: Needs me, with that card open (a sheet on the phone).
  An item answered since then opens its task, when it has one, and says it was answered.
- **However the app is.** The service worker (`app/sw.js`, `openAt`) handles the tap:
  - open, on any page, in front or behind: the window is focused and told where to go. It answers that it heard, because `navigate()` fails for a window the worker does not control and Safari has none;
  - an older page that does not answer is navigated there;
  - closed: a new window opens at the item. An installed app may open at its start page instead, so the worker keeps the target for two minutes, and a page that starts asks for it once.
- **Web Push, for a closed app.** Off unless the brain's config says `CHARTROOM_APP_PUSH=on`. Then the server sends each new item through the push service of the browser's maker (Apple, Google, Mozilla). The payload is encrypted end to end (RFC 8291, `lib/app/push.mjs` with node's built-in `node:crypto`), so that service sees only the endpoint, the size and the time. It needs node on the brain; `chartroom app doctor` says whether push can send. `CHARTROOM_APP_PUSH_SUBJECT` is the contact the push services see (a `mailto:` or `https:` URL; the default is a placeholder). On iOS, push reaches only the installed app (iOS 16.4 or later).
- **The XO answers first.** A worker's permission card, or a worker's decision or plan approval, wakes the XO at once.
  - **When a card is on Needs me:** on the same hold as the push. An open card stays off Needs me while `CHARTROOM_APP_PUSH_HOLD` seconds (120 by default) are still running. The task's own decision stays on Needs me during that hold, and a breaking task is never dropped. A listed card replaces a decision that is not breaking. The card is listed once that hold has passed, once the XO hands it over with `chartroom permit escalate`, or once less than the hold is left on its clock. A cold review's card uses the same rule. A card with no created time is listed at once.
  - **When it is pushed:** when Needs me lists it, so the list and the push agree. A decision or plan approval is pushed only if it is still open after the hold, by a read of its home made then. One the XO answers on a ruling never reaches your devices. An item routed to fyi or fold is not pushed. A card still inside its hold is not pushed while that hold is running; once the hold is over, a failed confirming read can still send it. The board and `chartroom todo` list the open desk items Needs me lists (an open posted card, proposed stories, and a permission card). An answered or withdrawn posted card stays on Needs me as sent for 48 hours and is not on the board or todo. A posted card the commander dropped is off the board and todo as well. Both read the hold at call time; a server started earlier keeps the hold it started with until it is restarted.
  - **When it is pushed at once:** a breaking decision; a card the XO hands over with `chartroom permit escalate <p-id> [--note …]`, which the card then marks as "The XO left this one to you"; and a card with less than the hold left on its clock.
  - **Withdrawn when answered:** a pushed item answered later is withdrawn. A "close" push takes the notification away instead of leaving it to say it was answered.
  - **iPhone and iPad:** Apple's push service revokes a subscription whose push shows nothing, so Apple devices get no "close" push. There the app closes such notifications when it opens. Posted cards (`chartroom ask`) and inbox questions are already for you, and push at once.
- **What the server keeps.** The VAPID keys and each device's subscription live beside the pid file (`app-push-keys.json`, `app-push-subs.json`, both 0600), never in a home. A subscription is a write (the same checks), only for an https endpoint, 20 devices at most; one the push service reports gone (404, 410) is dropped. An item is pushed once, when it first appears; what is open when the server starts, or when a home is first read, is only remembered.

## Who gets in

- **Binding.** The server binds 127.0.0.1 only. Nothing on the network reaches it except through Tailscale Serve.
- **Identity.** Tailscale Serve adds `Tailscale-User-Login` to every request it forwards from a tailnet user, and clients cannot set that header through Serve. The server compares it, ignoring case, with `CHARTROOM_APP_USER`. A request without it, or with anyone else's, gets a 403. `/healthz` is the one exception, so the CLI can tell the server is up.
- **`--no-auth`.** There is no identity check. A request is served only if it came straight to `127.0.0.1` or `localhost`: no `X-Forwarded-For`, no Tailscale identity header, and no other `Host`. So with Serve pointed at a `--no-auth` server, every request from the tailnet is refused. Use it for this machine's own browser, never as the tailnet's way in.
- **Writes.** A write must be a `POST` with `Content-Type: application/json` and the app's own `X-Chartroom-App: 1` header, which no form, link or image can send. When the browser says where the request came from (`Sec-Fetch-Site`, `Origin`), that must be this app.
- **Accepted caveat.** A process on the brain could reach 127.0.0.1 and set the identity header itself. Such a process already runs as you and can run `chartroom` and read every home, so the app gives it nothing new.

## What it reads, and how

- **Which homes.** The server reads every registered home on the machine (`chartroom homes --json`) and leaves out client homes, whose records live on their brain. A home registered later appears within a minute.
- **How each home is read.** Each home has its own background thread running `chartroom app snapshot --json` in it. That is `lib/app.sh` plus `lib/app/snapshot.jq` (including `lib/route.jq`, the shared desk router also used by `lib/lanes.jq` and `lib/todo.jq`): the task rows `status` builds, the inbox, open artifacts, cards and their answers, snoozes and the told messages, classified there and never in the server. Cold reviews (`review_of` set), recorded chat approvals, `awaiting-input` tasks and drafts owned by an open ask (which fold onto their ask's card) stay off Needs me; ship tasks in `review` whose branch has already landed on main (with no open ask on them, row A13) go to `fyi` and show in the **FYI · Shipped** group without counting on Needs me or triggering pushes. An open permission card follows the same hold as its push, including a card raised on a cold review. The server passes the hold it started with into that snapshot, so a home's own config cannot pick a different one while the server is running.
- **When.** A thread looks every 2 s at the home's change stamp and the few files the app writes. It reads again when one moves, and at least every 20 s, because a worker's live state changes with no record written.
- **Usage.** Each home's snapshot carries its subscription readings as `usage` (`lib/usage.sh`).
  Every home keeps its own, so one agent on one machine may be read in several homes; `app/src/model.js`
  merges them: a live limit hit wins (a fresher "ok" from another home never hides it), otherwise
  the newest sample. "Live" is as that home judged it: a stop a fresher reading had room after is
  no longer live there ([the README](../README.md#subscription-usage-and-moving-exhausted-work)),
  and the card says so ("A worker hit the limit, but a newer reading has room").
- **Fleet.** One background thread runs `chartroom app fleet --json`: `chartroom nodes` (each machine's probe, over ssh for the others) through `lib/app/fleet.jq`, which decides each machine's health. It runs every 5 minutes while the app is open, and at once on `POST /api/v1/fleet/check` (the page's Check again; it starts ssh probes, so it passes a write's checks). The result rides in the state as `fleet`; a failed sign-in in it is a Needs me item of no home.
- **Updates.** The page loads `GET /api/v1/state`. It loads again on each `version` event from `GET /api/v1/stream` (server-sent events), and polls every 10 s when the stream is down.
- **A newer version.** A page that stays open keeps the code it loaded. The page and the state both carry a hash of the app's own files; when an open page's differs from the state's, it says a newer Chartroom is installed, with a Reload button. It never reloads by itself, so nothing half typed is lost.

## Pages, drafts and the terminal

A ticket's files, drafts, pages and terminal are read on their own routes, each a `GET` behind the same identity check as the rest of the app:

| Route | What it serves |
|---|---|
| `/api/v1/homes/<home>/tasks/<id>/files/<file>` | `brief.md`, `plan.md`, `report.md`, `final.md` or `events.log`, and nothing else |
| `/api/v1/homes/<home>/tasks/<id>/pane` | the worker's recent events and terminal (`chartroom peek`), read-only |
| `/api/v1/homes/<home>/artifacts/<task\|inbox>/<owner>/<slug>.md` | a draft's text, as plain text |
| `/api/v1/homes/<home>/artifacts/<task\|inbox>/<owner>/<slug>.html` | a page, sandboxed (below) |
| `/api/v1/homes/<home>/artifacts/<task\|inbox>/<owner>/<slug>.pdf` | that page, printed now |

- **Pages are untrusted.** A page is HTML a worker wrote. It is served only from its own route, and only when its sidecar says it is a page, under its own policy: `sandbox` (no scripts, an opaque origin, even when opened alone), nothing fetched (`default-src 'none'`, inline styles and `data:` images only), and framed only by the app itself (`frame-ancestors 'self'`). The viewer frames it with the `sandbox` attribute too, so its links open in a new tab and nothing in it can reach the app.
- **Its PDF** is printed on request by `chartroom artifact pdf`, from the page beside it, never from a `.pdf` file that happens to be there. It is never printed for a request another site's page makes (a browser's `Sec-Fetch-Site` says so), since it is the one read that starts something. Nothing else ever runs a page.
- **The terminal** is read only while its section is open on a ticket, every 10 s.

## Readable events

A worker's event is one line in `events.log`, often a long one. The app reads it with `app/shared/eventfmt.js`, a pure parser that only adds structure:

- the kind, and `[breaking]` as a tag;
- a **headline**: the first sentence or clause, up to the first ":" or ".";
- labelled parts (`Cause:`, `Options:`, `Need:`, `Recommend:`, `Report:` and the like) as small headed blocks;
- numbered options (`(1) ... (2)`, `(A) ... (B)`, `1) ... 2)`) as a list, the recommended one marked;
- several `; `-separated facts as bullets.

Needs me reads a worker's question and its options with it, and the ticket's activity reads each event line with it. Whatever it cannot place stays the worker's words as paragraphs, and every word comes back in order (`test/js/eventfmt.test.js` holds it to that, garbage included). Nothing it renders is HTML: markup in an event is shown as text. `app/shared/markdown.js` renders a brief, plan and report the same way, with raw HTML shown as text.

**Better events in the first place.** The brief asks workers for a headline first (at most ~140 characters: what happened and what is needed), then the labelled parts, and the long part in report.md. `chartroom event <id> <kind> --detail "<the rest>" "<headline>"` writes the rest as the headline's `Details:` part on the same line, so the log format does not change.

## What it writes

The server never writes a record itself. Each write runs one chartroom verb in that home, on the brain, with a fixed argv; the commander's words go on stdin:

| In the app | Verb |
|---|---|
| Send an answer, approve a plan, request changes | `ask answer <card> --via app -` |
| A typed message with no card | `tell --via app [--re <ref>] -` |
| Accept, close | `accept <id>`, `close <id>` (never `--discard`) |
| Snooze, undo | `snooze <ref> --for/--until`, `snooze off <ref>` |
| Keep (an item gone cold) | `snooze keep <ref>` (`POST snooze` with `{"ref", "keep": true}`) |
| Mark done | `todo done <i-id>`, `artifact done <ref>` |
| Drop (an item gone cold) | `todo drop <ref> --via app` (`POST done` with `{"item", "drop": true}`; a server older than Drop answers 400): an inbox item or an artifact ticked off, and the XO told; a task, its ask (`ev-`) or a card (`q-`) only told, and shown sent until the XO acts |
| New initiative, approve its stories | `initiative new --via app`, `initiative approve <id> - --via app` |
| A comment on the plan, a proposed edit | `initiative comment <id> --section S --via app -`, `initiative propose <id> -` |
| Confirm a close | `initiative close <id> --confirm --via app` |
| A permission card: Allow once, Always for this task, Deny | `permit answer <p-id> once\|always\|deny --by app --via app [--note T]` (the permission broker, `lib/permit.sh`) |

### Instant, queued, never twice

The page never waits on a verb:

- **In the page.** An action changes the page at once and goes into an outbox, kept in the browser's `localStorage`, so a reload or a dropped tunnel loses nothing. The outbox sends each action with an id (`X-Chartroom-Action`), retries with growing waits while the server does not answer, and marks it failed when the server refuses it.
- **On the server.** A write is answered `202` as soon as it is checked. The verb runs in the background, in order, one queue per home. `GET /api/v1/state` carries each action's outcome (`actions`): `done`, or `failed` with the verb's own reason, shown with a Retry.
- **No double runs.** An id seen before is the same action, never a second run. The server keeps its actions in `app-actions.ndjson` beside the pid file (0600). After a restart, an action accepted but not finished runs, and a finished one is not repeated.
- **Bulk actions.** These are the same thing, one entry per item, so each item succeeds or fails on its own.

## Permission cards

A Claude worker's tool call that chartroom's policy would not answer by itself waits on the commander as a permission card (the permission broker: `lib/permit.sh`, `docs/permits.md`). An open card stays off Needs me for `CHARTROOM_APP_PUSH_HOLD` seconds (120 by default), the same hold the push uses, so the second mate or the XO can answer it first. It is listed once that hold has passed, once the XO escalates it (`chartroom permit escalate`), or once less than the hold is left on its clock. That includes a card on a cold review. A card that expired or lapsed stays for the same hour as before. The board and `chartroom todo` list that same card. Opening it shows the decision only when that decision is still the task's last event. It is not ticked off the list: it clears when it is answered with `chartroom permit answer <p-id> once|always|deny`. In Needs me:

- **What it shows.**
  - **The lead:** what the worker wants, in a sentence ("Wants to use your Azure login to read who can approve deploys"), from its own description and the rule.
  - **Why it came to you, in plain words:** "Asked because it uses your Azure login", with the repo and the time left. It never shows the rule code.
  - **The call:** its first line that does something; Show command unfolds the whole call, never cut.
  - **An escalated card:** "The XO left this one to you", with the XO's note.
- **The clock.** A countdown to the broker's deny (15 minutes by default). A retry card, for a call auto mode already refused, says so instead.
- **The answers.** One row: Allow once, Always for this task, Deny, and a note. Under the row, what Always covers, in a few words ("any command starting with `git push`", or "this exact command"), never less than it allows. The note goes to the worker with a deny, and with an allow on a retry card.
  - The first answer wins. A second one fails with the broker's own words, which name the first.
- **A missed card.** One whose wait ran out, or that the worker went on without, stays for an hour with "Allow now (the worker will retry)" and no Deny. The broker takes only a late allow, and then tells the worker to run the call again.
- **Order and safety.** Live blocking cards come first, nearest expiry first; they are the only items with a clock. Once a task's card is listed it replaces the task's bare decision, unless the task is breaking. During the hold the decision shows alone. No key press, bulk action or snooze answers one: Enter only puts the cursor in the note.
- **Notifications.** A card notifies (and pushes, when push is on) as "Allow <the call>?" once it is on Needs me.

## Cards and answers

- **Ids.** A card is a posted card (`q-xxxx`, `questions/<id>.json`), a worker's ask (`ev-<task>-<byte offset>` of its decision, blocked, failed or awaiting-input line), or an open inbox question (`i-xxxx`).
- **First answer wins.** An answer is `questions/<id>.answer.json`, created only if absent, so the first answer wins from any side. A second answer is refused and names the first.
- **Decisions, kept.** Every answered card that belongs to a task stays on that task's page under Decisions, newest first: each question in its own words, the answer, the note, when, and where it was answered. The list comes from `decisions_json` in `lib/ask.sh`, read by `chartroom app task <id> --json`.
  - **Which cards:** a card the XO posted with `--task`, whether answered in the app or recorded with `ask answer`, and the task's own ask answered in the app. A withdrawn card decided nothing.
  - **The initiative's page** shows the same decisions, by story, under "From its tasks" (`initiative show <id> --json`, `task_decisions`).
  - **Back from a round:** the round's page says which task or initiative it belongs to and links there. A decision links back to its round for as long as the round is still in the app (48 hours after its answer).
- **Reviews on the parent's ticket.** Cold review tasks (`review_of` set) stay off Needs me (unless `--breaking`) and appear under **Reviews** on their parent task's page (`reviews` in `chartroom app task <id> --json`); each review's own page links back to its parent.
- **Reaching the XO.** An answer from the app is also told to the XO (`relays/inbox.ndjson`, `kind: "commander"`), whose `watch` wakes with `[commander <cm-id>] [via app] ...`. The XO acks it (`tell ack`), and the app then shows "read by the XO".
- **No XO open.** The conn lease and resident XOs (one brain, step 3) are not built yet. Until they are, a message waits in the mailbox, and the app says it has not been read yet. The next XO to start that home's `watch` (streaming, or the first `--once`) wakes with every message not yet acked, and `chartroom status` counts them (`told: N unread`).
- **Versions.** Only a chartroom with `tell` wakes an XO with these messages. An older `watch` reads past them without a wake. So land and install this version, re-run `chartroom install-skills`, and restart each XO's watch before answering from the app.

## The code

```
app/index.html          the shell: vendored React, app/shared/eventfmt.js and markdown.js, then src/
app/shared/eventfmt.js  a worker's event as a readable note, and its ask's options (test/js/eventfmt.test.js)
app/shared/markdown.js  briefs, plans and reports as Markdown, raw HTML shown as text (test/js/markdown.test.js)
app/src/model.js        what is shown, pure (test/js/app-model.test.js)
app/src/main.js         routes, data, actions, keyboard
app/src/needs.js        the list and the quick view
app/src/round.js        a card of several questions
app/src/ticket.js       a task as a ticket: its question, PRs, description, plan, report, pages and drafts, attachments, terminal, activity
app/src/pages.js        drafts (their text, with Copy) and pages: the list, and the sandboxed viewer at #/p/...
app/src/read.js         a ticket or an initiative, read one at a time and always shown
app/src/outbox.js       every action queued, sent in the background, retried (pure)
app/src/palette.js      ⌘K
app/src/initiatives.js  initiatives: the list, the page (plan, stories, decisions, PRs), the approval checklist
app/src/fleet.js        Fleet: the machines, their checks, use and limits, the workers
app/src/fleetviews.js   Fleet as an atom and as a dashboard (model.js decides what is on each machine)
app/src/usage.js        subscription usage: Fleet's strip and the page at #/usage (model.js merges and words the readings)
app/src/notify.js       the service worker's registration, notifications, the push subscription
app/sw.js               the service worker: the offline shell and last state, notifications
app/manifest.webmanifest, app/icons/   what makes it installable
lib/app/push.mjs        the Web Push sender (node:crypto; RFC 8291 and 8292)
app/styles/             tokens, base and layout from the approved prototypes; app.css adds to them
app/vendor/             react 18.3.1, react-dom 18.3.1, htm 3.1.1 (LICENSES.md)
lib/app.sh              chartroom app: serve, open, stop, status, doctor, snapshot
lib/app/server.py       the server
lib/route.jq            shared desk router (included by snapshot.jq, lanes.jq and todo.jq)
lib/app/snapshot.jq     Needs me and the seven statuses
lib/app/fleet.jq        each machine's health, and its failed sign-ins as Needs me items
lib/tell.sh, lib/ask.sh, lib/snooze.sh, lib/initiative.sh
```

There is no build step: the files in `app/` are what the browser loads. Tests: `test/app.bats` (the verbs and the snapshot), `test/app-server.bats` (access, writes, files, the stream, sweep), `test/app-ticket.bats`, `test/app-initiative.bats`, `test/app-fleet.bats` (over the invented machines in `test/fixtures/app-nodes.json`, read through `CHARTROOM_APP_NODES`), `test/app-push.bats` (pushes to a fake push service on this machine, `test/js/push-sink.js`, which decrypts them as a browser would; `CHARTROOM_APP_PUSH_ALLOW_HTTP=1` lets it be plain http on 127.0.0.1, for tests only), `test/js/app-push.test.js` (the sender, against the RFC 8291 vector) and `test/js/app-model.test.js`.
