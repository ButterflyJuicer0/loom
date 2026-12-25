---
name: loom-guide
description: Answer questions about Loom itself — what it can do, how a feature works or is set up, where its settings and data live, how to deploy or restart it. Use when the user asks about Loom, this web UI, its sessions, projects, tasks/cron, devices, browser, canvas, keys or deployment ("loom 怎么…", "这个软件支持…吗", "how do I … in Loom").
---

# loom-guide: read Loom's own docs before answering

Loom's documentation lives in its checkout, which is not necessarily your
working directory. Find it from the service:

```sh
systemctl cat loom | grep WorkingDirectory    # usually ~/loom
```

Then read the file that fits the question, rather than answering from memory:

- `README.md` — what Loom does, feature by feature, for the user.
- `docs/architecture.md` — how each part works: sessions, channels, devices
  (loom-node), the browser, cron, files.
- `docs/deploy.md` — installing, the systemd unit, `rel/deploy.sh`, restarts.
- `docs/backends.md` — the Claude Code, Codex and Kiro backends.
- `docs/keys.md` — API keys and credentials.

Some features are told only in the skill that uses them and in
`CHANGELOG.md`, not yet in the docs above:

- **Sessions talking to each other.** A message can be written into a
  session that already exists, without opening it: by the user from that
  session's … menu → *Send a message…*, or by an agent with
  `loom-session send ID --text "…"` (`POST /api/tidy/send`, one path for both
  in `Loom.Agent.Relay`). It waits for that session's turn to end, then is
  its next turn. Only the user's own sessions take one — not an employee's,
  Dream's or the bell's, nor the sender's own. An agent's message shows as
  "↪ From <session>", and the receiving agent treats it as a request from
  that session, not the user, and checks with the user before acting on it.
  An agent sends only with the user's yes. How to find the id and write the
  message: the loom-sessions skill (`skills/loom-sessions/SKILL.md`, "Sending
  into another session"). To start a new session with a brief instead, that
  is loom-handoff.
- **The night's sleep card.** Every project's sleep report gathers in one
  bell notice, a part (and a question) per project. Its session takes a
  project off the card once that project's proposals are carried out or
  declined — `loom-notice act ID done --part "<project>"`, or `--items 1,3`
  for some of them — and the notice settles when no part is left; later
  updates from other projects no longer bring a done part back. Each night a
  project's sleep is shown what it still has on the card, carries what is
  still open into its new post, or takes the part off with
  `loom-notice withdraw sleep` (`lib/loom/notices.ex`, `Loom.Dream.Prompt`).
- **A dream that failed.** When a sleep's turn ends in an error (the model
  could not be reached), it does not count: "last dreamed" goes back to the
  night before, the sessions stay "to go over", and it is tried again an hour
  later while the night window lasts, otherwise the next night. Dream's
  Memory tab says so in red with why, and Settings → Recent nights marks the
  night "failed" (`frontend/src/Sleep.tsx`). The run is kept in
  `~/.loom/dream.json` with `failed` and why (`lib/loom/dream.ex`).
- **Which engine a session runs on.** Every row in the sidebar shows the
  engine's icon — Claude Code, Codex or Kiro — after the status dot, with its
  name on hover (`BackendIcon` in `frontend/src/Sidebar.tsx`). An idle row
  keeps the dot's place, so titles line up. The engine is fixed for a
  session's life; to carry one on in another, use its … menu → *Continue in
  new chat* and the arrow beside it.
- **Codex not installed.** Codex sessions need the `codex` CLI on the host.
  Without it, a new Codex session is refused with "Codex is not installed on
  this machine": the chat shows that in its red banner (the first message is
  marked not sent with the same reason) and asks again every 30 s, and it
  leaves nothing on disk; the backend logs that once, not
  every minute, and picks `codex` up within a minute of it being installed
  (no restart).
- **All sessions gone from the sidebar.** They are only on disk
  (`~/.loom/sessions`) until a process brings each back; the sidebar and
  `loom-session list` show the live ones. If the session supervisor gives up
  (many sessions crashing at once), `Loom.Agent.Bootstrap` notices and
  restores every session again within seconds; the log says "SessionSupervisor
  went down … restoring the sessions". On a dev node (`mix phx.server`) a
  session that receives output while its backend module is being recompiled
  waits for the new code (up to 10 s) instead of crashing. Sessions still
  missing after a minute: restart Loom.
- **Devices on a network with broken IPv6.** loom-node retries a failed dial
  over IPv4 only, then keeps trying IPv4 first, so such a device comes online
  without turning IPv6 off. It needs a loom-node with this fix: an older one
  is updated by reinstalling (`loomctl node reinstall DEVICE`). Details:
  `docs/architecture.md` §4.4, "Broken IPv6"; code: `dialSocket` in
  `node/phx.go`.
- **Android phone: "the Android app was not built on this host".** The APK
  is only built when the host has a JDK and Android SDK, and deploy skips it
  without saying so. Build it once and copy it to `priv/node/loom-node.apk`,
  then make a fresh install code. Steps: skills/loom-cli, "When a device does
  not connect"; background: `node/android/README`.
- **A session waiting for an offline device.** `loom-node wait DEVICE
  [--note TEXT]` (run by the agent, from its session) leaves the session's
  name with Loom and returns; when the device connects, Loom sends that
  session a message ("设备 … 已上线", plus the note; tagged 设备上线 in the
  chat like a cron message) and the agent carries on
  — nobody has to go and say "the Mac is awake". One wait per session and
  device, 24 hours, then the session is told it ran out; `--cancel` drops it.
  Kept in `~/.loom/node-waits.json`, so a restart keeps them. Agents should
  not poll `loom-node list` in a background loop instead. It needs a
  `loom-node` on the host built with the `wait` command. Code:
  `lib/loom/node_waits.ex`, `NodeController.wait/2`, `cliWait` in
  `node/cli.go`; agent-facing rules in `node/SKILL.md`.
- **Device sessions in the sidebar: lit vs grey.** The sidebar section is
  titled "Manage devices" (设备管理); it lists the devices, each opening that
  device's Claude Code / Codex sessions. Adding, renaming or removing a device
  is the "Devices" button at the foot of the sidebar. A device row is lit
  whenever the device is online, grey only when it is offline. Only macOS and
  Linux rows open the sessions view (it runs `python3` on the device); an
  online Windows or Android row is lit but does not open, and says so on
  hover. Code: the `devices.map` under DEVICE_SESSIONS_SECTION in
  `frontend/src/Sidebar.tsx`.
- **A PDF in the canvas.** On a desktop and on Android it is shown in a frame
  by the browser's own viewer. Safari on an iPhone/iPad draws only the first
  page in a frame, so there Loom draws the pages itself with pdf.js: every
  page in one column, scrolled with a finger, zoomed by a pinch or a double
  tap, the page number ("3 / 21") floating at the foot. No search, text
  selection or printing in that view; a PDF's canvas head has a button,
  "在新标签页打开" (open in a new tab), which opens the file in a tab of its
  own with the system viewer for those. Code: `View` in
  `frontend/src/Canvas.tsx`, `frontend/src/PdfView.tsx`; the fonts and
  decoders pdf.js fetches are copied to `/vendor/pdfjs/` by
  `frontend/tools/vendor.mjs`.
- **A chat's header buttons.** On a desktop the top right of a chat lists
  every action as its own icon, left to right: model (opens the list of
  models), terminals, canvas, continue in a new chat (opens the list of
  engines), share, keep (an incognito chat only), meeting mode, reload.
  Hovering one, or reaching it with Tab, opens its name under it — the model
  button's says which model the chat is on. On a phone there is no room and
  no hover: the same actions are under the one `…`. Code: `HeaderActions`
  and `Tip` (desktop), `PaneMenu` (phone) in `frontend/src/Chat.tsx`; the
  tip is shadcn/ui's `components/ui/tooltip.tsx`, styled `.head-tip` in
  `theme.css`.
- **BTW: a question on the side, while the agent works.** In a chat's
  composer, the speech-bubble-with-a-question-mark button beside the thinking
  level opens a small panel above the composer with an input of its own;
  `/btw <question>` typed in the composer does the same, and while a turn is
  running a second button appears beside send that asks the typed text on the
  side instead of sending it. The question goes to a *copy* of the
  conversation as it stands that moment — the turn under way included — which
  answers once in the panel and is thrown away. The turn carries on: it is
  not interrupted or steered, nothing is queued, and neither the question nor
  the answer joins the conversation (the agent never knows it was asked).
  Each question is a fresh copy, so a later one sees how far the work has got
  by then; the earlier questions in the panel go along with it. Limits: Claude
  Code and Codex sessions only (Kiro's conversation cannot be copied, so the
  button is not there); one answer at a time per session; the copy cannot
  act — in Claude Code every tool call is refused, in Codex it is read-only —
  so it answers from the conversation and what the model knows, and a
  question that needs something run or looked up belongs in the chat; no
  attachments; the panel's list is kept with the session (`btw.json` in its
  directory, 40 items) and shown on every device, until cleared with the
  bin. It costs a model call each time, read mostly from the session's prompt
  cache, and is not counted in the session's cost. Code: `Loom.Agent.Btw`
  and `Loom.Agent.Btw.Worker`, `fork_spec/1` in each backend,
  `/api/agents/:id/btw`; `frontend/src/Btw.tsx`, `useBtw.ts`; measurements in
  `docs/backends.md` §6.15.
- **A tool's full output.** A tool card shows the first lines of its output.
  When there is more, the last lines fade out and a line under it reads
  **展开全部输出（N 行） / Show all output (N lines)**. Tap it, or the card's
  header, to see the whole output, which scrolls once it passes most of the
  screen. **收起输出 / Fold the output** folds it again. Loom keeps the whole
  output; only the view is folded. `ToolOutput` in `frontend/src/Chat.tsx`.
- **Context compaction: when, and what the chat shows.** A Claude Code
  session compacts itself (summarises the conversation and goes on from the
  summary) when its context nears the *auto-compact window*, not the model's
  whole window: for Fable 5.2 on the 1M window the "auto" value is 400k, so
  it fires at about 370k. It is `autoCompactWindow` (tokens, at least
  100000) in `~/.claude/settings.json`, or the env
  `CLAUDE_CODE_AUTO_COMPACT_WINDOW`; `claude -p "/autocompact"` prints the
  one in force. A compaction takes a minute or two. The backend reports
  `compacting` (a session event) when it starts, `compacted`
  (`pre_tokens` → `post_tokens`) when it is done, and `compact_failed`
  (`error`) when it did not happen; `/compact` typed in a chat runs one by
  hand. Codex reports only `compacted`. The chat shows **正在压缩上下文…（已 45 秒）**, ticking,
  while it runs; the same line then becomes **上下文已自动压缩：371K → 42K**
  (or 上下文已压缩), or **压缩未完成：** and Claude Code's reason; a turn that ends first takes the line away.
  `buildTimeline` in `frontend/src/agent.ts`.
- **Take the last turn back (撤回这一轮).** For a message sent to the wrong
  session, say. Under the user's last message, beside copy, an undo arrow
  shows when the session is a Claude Code one, at rest, with nothing queued.
  After a confirm, that message and everything after it leave the
  conversation, and a line 已撤回一轮：“…” stands where they were. The agent
  forgets them too: the next turn runs on a fork of Claude Code's
  conversation cut just before that message (`--resume-session-at`, a hidden
  flag of Claude Code's), under a new id, and the old record stays on disk.
  Files the turn changed are not restored. The events are not deleted but
  moved to `withdrawn.jsonl` in the session's directory. Loom has no button
  to bring them back. Only the last turn can be taken back, but it can be
  done again to go one more turn back. Not for Codex or Kiro sessions.
  The message taken back goes back into the composer of the browser that
  took it back, with its attachments (unless something is already typed
  there), so it can be amended and sent again, or copied to another
  session — the way to add to a message after stopping its turn. Session
  API: `Loom.Agent.withdraw/1` (returns `{:ok, %{text, files}}`), channel
  event `withdraw` (replies `%{message: %{text, files}}`), event kind
  `withdrawn`; `WithdrawButton` in `frontend/src/Chat.tsx`.
- **A tool call that takes too long: send it to the background, or stop it.**
  In a Claude Code session, a tool call the turn is waiting on gets controls
  on its own row — the "using N tools" row, and the tool's card inside it —
  once Claude Code runs it as a task: a subagent (the Agent tool) at once, a
  shell command after about three seconds. The row then shows how long it
  has run, **转后台 / To background** and a square. To background: the call
  returns at once, the agent goes on with the rest of the turn, the work
  carries on by itself, and when it ends Claude Code tells the agent, which
  takes a turn of its own to read the outcome. The square stops that call
  only; the turn goes on. A call in the background says so on its card
  (后台运行, then how it ended), the row counts them, and while the session is
  otherwise at rest the line where "Working…" would be says how many are
  still running. Work in the background keeps the session's process alive
  past its 15-minute idle timer and through `/reload` until it is done, and
  carries on through a Loom restart and a change of the session's model or
  thinking level. Limits: Claude Code only; only subagents
  and shell commands — an ordinary MCP tool call cannot be sent on (Claude
  Code answers `backgrounded: false`) nor stopped by itself, and neither can
  the built-in file and web tools: stop the turn instead; what a subagent
  starts itself has no controls; a background subagent's own steps are not
  shown, only its card's line; Claude Code stops a background command after
  30 minutes. Code: "Tasks" in `Loom.Agent.Backend.ClaudeCode`,
  `Session.background/2` and `stop_task/2`, the channel's `background` /
  `stop_task`; `TaskControl` in `frontend/src/Chat.tsx`, `tasksOf` in
  `agent.ts`; measurements in docs/backends.md §6.16.
- **Signing in: passkeys, and a yes from a signed-in device.** A device signs
  in with a passkey (Face ID, Touch ID, Windows Hello, Android's screen
  lock), or with the password *and* an Allow pressed within two minutes on a
  device already signed in — every signed-in device shows "Sign-in request ·
  Allow / Deny", and phones with notifications on get a push. The password
  alone works only while no device is signed in. Settings → Sign-in adds a
  passkey on this device (it asks for the password again), lists the
  passkeys and the signed-in devices, and signs one out; a device unused for
  30 days is signed out by itself. Limits: a passkey works only at the
  address it was made at, and needs https; devices signed in before this
  existed stay signed in and appear in the list the next time they open
  Loom; `loomctl login` waits for an Allow like any new device (it shows as
  `loomctl · <host>`). No device left to press Allow: docs/deploy.md §7 —
  on a dev server, stop Loom, empty `"logins"` in `~/.loom/auth.json`, start
  it. Code: `Loom.Auth`, `Loom.Auth.WebAuthn`, `LoomWeb.AuthController`;
  `frontend/src/Login.tsx`, `SignIn.tsx`. Ported from quanquan1996/loom
  0.7.0 (itself after EthanLLL/loom).
- **What the service log keeps.** The backend logs to journald
  (`journalctl -u loom-backend`); it runs with `MIX_ENV=dev`, so requests and
  channel events are logged with their parameters at debug level. The text
  people send or type (messages, drafts, notes, report details, prompts),
  file bytes, device output and node commands show as `[FILTERED]`, and
  terminal keystrokes and device frames are not logged at all — so a pasted
  key does not end up in the journal. Ids, names and paths stay. Entries
  written before this change are still in the journal until it rotates.
  Code: `:filter_parameters` in `config/config.exs`; `log_handle_in: false`
  in `LoomWeb.TerminalChannel` and `LoomWeb.NodeChannel`.
- **Language of the interface.** Settings → Language: 中文 or English, per
  device (localStorage), Chinese by default; changing it reloads the page.
  Only the interface is translated — titles, replies and notices show as they
  come. Mechanism: `t("English")` looks the text up in the Chinese
  dictionaries `frontend/src/i18n/zh/*.ts` (one per source file) and falls
  back to the English (`frontend/src/i18n.ts`); a string still in English in
  the Chinese interface is one nobody has put in a dictionary.
- **Themes.** Settings → Theme: "Loom 默认" (the original look) and eight
  designed themes — 山山兔, 蔚蓝 (Celeste), 以撒 (The Binding of Isaac:
  Rebirth), 星露谷物语 (Stardew Valley), 小丑牌 (Balatro), 我的世界
  (Minecraft), 死亡细胞 (Dead Cells), 泰拉瑞亚 (Terraria) — each light and
  dark (the Appearance switch), per device. They are tributes: every picture
  is Loom's own pixel art drawn after screenshots of the real thing; nothing
  is taken from a game's files. A designed theme is colours, corners,
  shadows and a font (system fonts, or the bundled pixel font) as shadcn/ui
  tokens, plus pictures and motion of its own for every kind of component;
  in the game themes the line under a turn shows context usage as the
  game's gauge (energy bar, experience bar, hearts …) and each tool has its
  own picture; motion stops under the system's "reduce motion". In 我的世界
  the hearts and shanks over the composer follow the working day by the
  device's clock (9:00–17:30, lunch 12:00–13:00; `frontend/src/workday.ts`
  sets `--workday-energy` / `--workday-food`): the hearts run down from 9:00
  to one at 17:30, the shanks to one by noon, back to full over lunch, and
  down to one again by 17:30; outside those hours both are full, every day
  alike, and not configurable. Its budget line has a diamond. How: `settings.ts` puts the theme in
  `data-style` and light/dark in `data-theme` on `<html>`. **A theme is its
  own files and nothing else** (`frontend/tools/themes/README.md`): tokens
  `frontend/tools/themes/<id>.json` → `src/themes/<id>.tokens.css` and
  `<id>.meta.json` (`node tools/themes.mjs <id>`), mapped onto Loom's
  variables by `themes.css`; design `src/themes/<id>.css`; pictures
  `src/themes/art/<id>-*.svg` from `tools/art/<id>.mjs`
  (`node tools/theme-art.mjs <id>`; `<id>-mark.svg` is the one on its card).
  Nothing is listed by hand: `themes.ts` and the picker find them by name,
  and `themes/index.ts` fetches a theme's stylesheets only when it is chosen
  (`settings.ts` sets `data-style` once they have arrived), so the page
  loads one theme's CSS, not all of them. What components expose to themes: `--usage` (0–1) and `data-usage` on
  `.turn-line` for a context gauge, `data-tool` on `.tool`, `.tool-chip` and
  `.tool.group` for a picture per tool, and the bundled pixel font Fusion
  Pixel (OFL, `frontend/public/fonts`) behind `--font-pixel`. Don't set `position` on `.sidebar`
  in a theme: it is a drawer on a phone. Tailwind CSS and shadcn/ui
  components (`frontend/src/components/ui`, `components.json`) are available
  for new UI; the theme picker (`ThemePicker.tsx`) is built with them.
- **Opening a project's files.** On a project's page → Files, a Markdown,
  image, video, PDF, HTML, table or text file opens in a viewer in place; the
  download mark on its row still downloads it. Served from a signed, sandboxed
  `/project-files/<id>/<token>/` prefix (`LoomWeb.CanvasController`).
- **Screenshots a tool returned.** When an agent reads an image (a
  screenshot taken with `Read`, a browser capture), Claude Code sessions keep
  it: the bytes go to `~/.loom/sessions/<id>/shots/<hash>.<ext>` (named by
  content, so a repeat is one file; deleted with the session) and the
  `tool_result` event lists them as `images: [{name, media_type}]`, while
  `output` still says `[image]`. `GET /api/agents/<id>/shots/<name>` serves
  one (`Loom.Agent.Shots`). On the page the tool card shows them as
  thumbnails without being opened (a folded "used N tools" row shows its
  calls' images too, up to six and "+N"); a click shows one in the canvas,
  where a click (a tap on a phone) toggles fit and actual size and the
  download button saves it. Images read before this existed were not kept.
  Codex and Kiro results are not covered.
- **Searching chats.** The magnifier beside the bell at the top of the
  sidebar, or ⌘K (Ctrl+K off Apple devices; not from inside the terminal),
  opens Search: empty it lists the latest chats, typed in it finds chats by
  title at once and by what was said (the user's messages and the agent's
  replies, not tools or thinking) from `GET /api/search`. Archived chats are
  found too and marked "archived"; incognito, employee, Dream and bell
  sessions are not. A full scan of every `events.jsonl` per query, no index
  (`Loom.Agent.Search`); UI in `frontend/src/Search.tsx`.
- **Moving a session into a new project.** A session's … menu → *Move to
  project* lists the projects and ends in *New project…*: a name typed there
  and Enter creates the project (name only; instructions later in Projects)
  and moves the session into it. Code: `createAndMove` in
  `frontend/src/SessionMenu.tsx`.
- **The session trash.** Deleting a session moves its directory to
  `~/.loom/sessions/.trash/<id>.<unix ms>`; there is no page for it. To put
  one back, `mv` it to `~/.loom/sessions/<id>` and restart
  Loom so the sidebar picks it up. After 30 days an entry is removed for good
  (`Loom.Agent.Trash`, hourly; `Store.purge_trash/2`). Device sessions deleted
  from Sessions go to that machine's own trash instead and are not purged.
- **Giving a virtual employee work from another session.** There is no CLI
  for it; a session uses the HTTP API on the host
  (`http://127.0.0.1:4000/api`, header
  `authorization: Bearer $(cat ~/.loom/cli-token)`; routes in
  `lib/loom_web/router.ex`, `EmployeeController`). `GET /employees` and
  `/employees/<id>` show `status`, `hours`, `wake_at`, `kpis`, `model`,
  `max_turn_min`. A task is a KPI plus a wake-up: `POST /employees/<id>/kpis`
  (`title`, optional `detail`, `criteria`, `due`, `priority`), then
  `POST /employees/<id>/wake {"note": "…"}`. Outside its `hours` the wake
  waits for them; to start now, `PATCH /employees/<id> {"hours": null}`, wake
  it, and put the hours back once `turn_started_at` is set. `PATCH` also sets
  `model` (an employee cannot change its own), `heartbeat_min`,
  `max_turn_min`, `budget_usd` and the other settings of its page. Do this
  only when the user asked for it. An employee's reports reach the user
  through the bell: every turn's work card is read, including the turn a
  queued message follows (docs/architecture.md §2.9). To check that a report
  arrived, look for the notice itself (`GET /notices`, or
  `~/.loom/notices.json`), not the employee's word.
- **An employee's wake-up failed (429, gateway down).** Its Updates say "The
  turn failed: …" with the provider's error. Claude Code has by then retried
  up to ten times over about three minutes. Loom wakes the employee again
  after 15, 30, 60, then 120 minutes (never later than its heartbeat, and
  within its hours), then goes back to the heartbeat until a turn ends well.
  Nothing has to be done for a limit that passes; to try now, wake it from
  its page. A weekly report that failed is tried again the same day.
  `Loom.Employees` `next_wake/3`, `@retry_min`.
- **Changing an employee's model takes effect at once.** In its Settings
  (Agent, model and budget; the menu has the agent's models, a session's
  menu included) or with `PATCH /employees/<id> {"model": "…"}` (`""`: the
  agent's default), both its chat and its work session take the new model,
  and each one's next turn runs on it — Claude Code, Kiro and Codex
  employees alike; there is no need to patch its sessions or to pause it. A
  turn already running finishes on the model it began on (no agent can
  change model inside a turn): Settings says so under the model while that
  lasts, the employee's `model_switch` (`from`, `to`, `work`, `chat`) says
  the same over the API, and "Cut the work turn and switch now"
  (`POST /employees/<id>/switch_now`) interrupts the work turn and wakes it
  again at once on the new model — for a turn stuck retrying a model that
  will not answer. It does not cut a reply in the chat (stop that in the
  chat), and it leaves earlier days' sessions alone. An id that is not
  shaped like a model id is refused; one the provider does not know is
  accepted, and the next turn fails with the provider's error.
  docs/architecture.md §2.9, `Loom.Employees.switch_model/1`.
- **Teams of employees, and their board.** Employees that work on one
  thing can be put in a team (sidebar → Employees → *New team*, or the gear
  on a team's page: name, goal, optional project, members). An employee is
  in one team at most; the rest stay on their own. The sidebar lists a
  team's members under its row; the row opens the team's page: a card per
  member (status, current KPI, task counts, its last line; whoever needs
  the user comes first), *Wake all* / *Pause all*, and the team's tasks as
  a board, *By status* (To do, Doing, Blocked, To check, Done) or *By
  person*. A task has a title, "done when", an owner, who raised it, a
  status and a note. The user adds, hands out, accepts and sends back
  tasks on the page; a task's box has *See <owner>'s work* (its work
  session — where to look when the task is blocked) and *Chat with
  <owner>*; members move their own and raise tasks for each other
  in their work cards (`tasks`, `task_add`) — a member's "done" is "To
  check" until whoever raised it accepts. Members read a new task or a
  change at their next wake-up, not at once (use *Wake all*, or wake the
  one). From another session: `GET/POST /api/teams`,
  `PATCH/DELETE /api/teams/<id>`, `POST /api/teams/<id>/tasks`,
  `PATCH/DELETE /api/teams/<id>/tasks/<task>` — only when the user asked.
  Not there: a team budget (budgets stay per employee), a team chat,
  dragging cards, tasks linked to KPIs. docs/architecture.md §2.9,
  `Loom.Employees.Teams`, `frontend/src/Team.tsx`.

If the docs don't settle it, read the code: `lib/` (Elixir server),
`frontend/src/` (UI), `node/` (loom-node). Say which you checked.

Don't restart Loom unasked. Restart it with
`_build/prod/rel/loom/bin/loom rpc 'Loom.Restarter.request()'`, which is how
`rel/deploy.sh` does it — never `systemctl restart`. Claude Code and Kiro turns,
this one included, keep running through the restart and are taken back by the
new node (docs/architecture.md §2.3), so the request waits only for Codex turns.
To check something after the restart, add a temporary `Loom.Cron` job aimed at
your own session to wake you, and delete it when done.
