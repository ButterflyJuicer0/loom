import type { AgentFile, AgentInfo, AgentStatus, AgentUsage, OutputFile } from "./api"
import type { LocalFile } from "./useAttachments"

/**
 * The client half of the agent protocol.
 *
 * The server sends two kinds of message and the difference is the whole design:
 *
 *   event  — has a `seq`, is persisted, is replayed on reconnect. The truth.
 *   delta  — no `seq`, transient, never replayed. The typewriter.
 *
 * So a delta is appended to a placeholder keyed by its `block_id`, and when the
 * event carrying that same `block_id` arrives it *replaces* the placeholder
 * wholesale. A stream that dies mid-sentence therefore costs nothing: the
 * placeholder is overwritten by the next event, or dropped on reconnect and
 * refetched from `since_seq`.
 *
 * Everything here is a pure function over `Transcript` so the rules are in one
 * place rather than spread through components.
 */

/**
 * How a line written here (a notice, a retry) is put into the interface's
 * language: `t` from `i18n.ts`, handed in by whoever renders the timeline.
 * Handed in rather than imported, so this file still loads as it is outside
 * the browser (`tools/transcript.mjs`), where the lines stay as written.
 */
export type Say = (text: string, vars?: Record<string, string | number>) => string

const asWritten: Say = (text, vars) =>
  vars ? text.replace(/\{(\w+)\}/g, (whole, name: string) => (name in vars ? String(vars[name]) : whole)) : text

export type AgentEvent = {
  seq: number
  at: number
  kind: string
  payload: Record<string, unknown>
}

export type AgentDelta = {
  // Monotonic per session. Deltas are appended, so applying one twice visibly
  // corrupts the output — and double delivery happens for real (see
  // `applyDelta`), which is why they are numbered like events are.
  delta_seq: number
  block_id: string
  type:
    | "block_start"
    | "text"
    | "thinking"
    | "tool_use_start"
    | "tool_output"
    | "block_end"
    // What a task (a `task` event; `block_id` is its id) is doing now.
    | "task_progress"
  chunk?: string
  block_type?: string
  name?: string
  id?: string
  activity?: string | null
  summary?: string | null
  last_tool?: string | null
  tokens?: number | null
  tools?: number | null
  ms?: number | null
}

export type Snapshot = {
  meta: AgentInfo
  events: AgentEvent[]
  last_seq: number
  truncated_before: number | null
}

/** A block still arriving as deltas, with no authoritative event yet. */
type StreamingBlock = {
  blockId: string
  kind: "text" | "thinking" | "tool_use"
  text: string
  name?: string
}

/**
 * Output streaming out of a tool that is still running, keyed by the tool
 * card's `block_id`.
 *
 * Separate from `streaming` because a tool card is usually an *event* already
 * (`tool_use` arrives before the output does), so this has to survive the
 * delta→event handover that clears `streaming`. It is cleared by `tool_result`
 * instead, which carries the authoritative output.
 */
type ToolStream = { blockId: string; text: string }

/**
 * A message we have sent but whose `:user` event has not come back yet. Or one
 * that did not get through (`failed`, with why): it stays, marked, until it is
 * sent again or let go, like a chat app's red "!".
 */
export type PendingMessage = {
  clientMsgId: string
  text: string
  // On the server already: sent by path.
  files: AgentFile[]
  // Still on this device: uploaded, all at once, before the message goes;
  // they then join `files`.
  uploads?: LocalFile[]
  // Earlier sessions picked from the + menu; see `Loom.Agent.Refs`.
  refs?: SessionRef[]
  failed?: string
}

/** An earlier session a message points at: the model is told where it is. */
export type SessionRef = { id: string; title: string }

export type Transcript = {
  events: AgentEvent[]
  lastSeq: number
  truncatedBefore: number | null
  streaming: StreamingBlock[]
  lastDeltaSeq: number
  toolStreams: ToolStream[]
  pending: PendingMessage[]
  status: AgentStatus
  usage: AgentUsage | null
  contextTokens: number
  contextWindow: number | null
  turns: number
  // The parked messages themselves, so an interrupted session can show what is
  // waiting and offer to drop a line that no longer applies.
  queue: string[]
  // What each running task last said it was doing, by task id. Transient,
  // like `streaming`: the `task` events are what is kept. See `tasksOf`.
  taskNow: Record<string, TaskNow>
}

/** A task's latest progress: the line under its name, and its counters. */
export type TaskNow = { activity?: string; lastTool?: string; tokens?: number; tools?: number; ms?: number }

/**
 * What a tool call that takes a while runs as, in Claude Code: a subagent (the
 * Agent tool) or a shell command. In the foreground the turn waits for it; the
 * user can send it to the background from its tool card, where it carries on
 * by itself and the agent is told when it ends, or stop it. See
 * `Loom.Agent.Backend.ClaudeCode`, "Tasks".
 */
export type Task = {
  id: string
  // The tool call that started it: what "to the background" names.
  toolUseId?: string
  kind: string
  // A subagent's type ("general-purpose", "Explore", …).
  agent?: string
  description: string
  background: boolean
  status: "running" | "completed" | "failed" | "stopped"
  summary?: string
  error?: string
  startedAt: number
  // When it ended, and the seq of the last event about it.
  endedAt?: number
  seq: number
  now: TaskNow
}

export const emptyTranscript: Transcript = {
  events: [],
  lastSeq: 0,
  truncatedBefore: null,
  streaming: [],
  lastDeltaSeq: 0,
  toolStreams: [],
  pending: [],
  status: "idle",
  usage: null,
  contextTokens: 0,
  contextWindow: null,
  turns: 0,
  queue: [],
  taskNow: {},
}

/**
 * Fold a join reply in.
 *
 * Pass `previous` when this is a *re*join: the reply then only carries events
 * after `since_seq`, so replacing state with it would throw the history away.
 * Keeping `lastSeq` also makes `applyEvent` drop anything we already had.
 *
 * Streaming buffers are always discarded — a half-written placeholder has no
 * authoritative counterpart yet, and everything real is in `events`.
 */
export function applySnapshot(
  snapshot: Snapshot,
  previous?: Transcript,
): Transcript {
  const base: Transcript = {
    ...(previous ?? emptyTranscript),
    streaming: [],
    lastDeltaSeq: 0,
    toolStreams: [],
    taskNow: {},
    status: snapshot.meta.status,
    contextTokens: snapshot.meta.context_tokens ?? 0,
    contextWindow: snapshot.meta.context_window ?? null,
    usage: snapshot.meta.usage ?? null,
    turns: snapshot.meta.turns ?? 0,
    queue: snapshot.meta.queue ?? [],
    truncatedBefore: snapshot.truncated_before,
  }
  return snapshot.events.reduce(applyEvent, base)
}

export function applyEvent(t: Transcript, event: AgentEvent): Transcript {
  // The join snapshot and the broadcast stream overlap by design (we subscribe
  // after snapshotting), so duplicates are expected rather than exceptional.
  if (event.seq <= t.lastSeq) return t

  const p = event.payload
  const blockId = p.block_id as string | undefined
  const clientMsgId = p.client_msg_id as string | undefined

  return {
    ...t,
    // A turn taken back: its events go, from the message that began it on.
    events:
      event.kind === "withdrawn"
        ? [...t.events.filter((e) => e.seq < Number(p.from_seq)), event]
        : [...t.events, event],
    lastSeq: event.seq,
    // This is the delta→event handover: the event supersedes the placeholder
    // its chunks were going into.
    streaming: blockId
      ? t.streaming.filter((b) => b.blockId !== blockId)
      : t.streaming,
    // A tool's streamed output is only superseded by its *result*, not by the
    // `tool_use` event — that one arrives before any output exists.
    toolStreams:
      event.kind === "tool_result"
        ? t.toolStreams.filter((s) => s.blockId !== String(p.id))
        : t.toolStreams,
    pending:
      event.kind === "user" && clientMsgId
        ? t.pending.filter((m) => m.clientMsgId !== clientMsgId)
        : t.pending,
    status: statusAfter(t.status, event),
    queue: queueAfter(t.queue, event),
    usage: (p.usage as AgentUsage | undefined) ?? t.usage,
    contextTokens: (p.context_tokens as number | undefined) ?? t.contextTokens,
    contextWindow: (p.context_window as number | undefined) ?? t.contextWindow,
    turns: event.kind === "turn_done" ? t.turns + 1 : t.turns,
  }
}

function statusAfter(current: AgentStatus, event: AgentEvent): AgentStatus {
  if (event.kind !== "status") return current
  const next = event.payload.status as AgentStatus
  // Every status the server sends now is a resting state, so unlike the old
  // protocol there is nothing to filter out.
  return next
}

/**
 * The queue only ever changes by server decree.
 *
 * It is not derived from counting `user` events, because the two disagree
 * constantly: a message typed mid-turn is usually handed straight to the
 * running turn and never queued at all, while a refused steer, an interrupt, a
 * drop and a drain each move the queue differently. The server sends the list
 * and that list wins.
 */
function queueAfter(current: string[], event: AgentEvent): string[] {
  if (event.kind === "queue") {
    return (event.payload.messages as string[] | undefined) ?? current
  }
  // A turn starting means the queue went out with it.
  if (event.kind === "status" && event.payload.status === "starting") return []
  return current
}

/**
 * Fold a delta in, once.
 *
 * The `delta_seq` guard is not defensive programming — it fixes a real defect.
 * phoenix.js skips the leave push when a channel has not finished joining (it
 * fakes a local "ok"), so a mount-then-immediately-remount — which React
 * StrictMode does on every mount — leaves a channel alive on the server, still
 * subscribed and still pushing. Measured: every delta arrived exactly twice
 * while `socket.channels` held only one channel.
 *
 * Events survived that because `seq` already deduplicated them. Deltas append,
 * so a double produced text interleaved with itself ("AAWS Lambda WebWS
 * Lambda Web Functions"), and a duplicate arriving *after* the authoritative
 * event had cleared the placeholder rebuilt it as a stray empty block.
 */
export function applyDelta(t: Transcript, delta: AgentDelta): Transcript {
  if (delta.delta_seq !== undefined && delta.delta_seq <= t.lastDeltaSeq) return t
  t = { ...t, lastDeltaSeq: delta.delta_seq ?? t.lastDeltaSeq }

  if (delta.type === "block_end") return t

  if (delta.type === "task_progress") {
    const now: TaskNow = {
      ...t.taskNow[delta.block_id],
      ...(delta.activity || delta.summary ? { activity: delta.summary || delta.activity || undefined } : {}),
      ...(delta.last_tool ? { lastTool: delta.last_tool } : {}),
      ...(typeof delta.tokens === "number" ? { tokens: delta.tokens } : {}),
      ...(typeof delta.tools === "number" ? { tools: delta.tools } : {}),
      ...(typeof delta.ms === "number" ? { ms: delta.ms } : {}),
    }
    return { ...t, taskNow: { ...t.taskNow, [delta.block_id]: now } }
  }

  // Tool output goes into its own bucket, appended onto the card the
  // `tool_use` event already created. Only Codex streams this; a ten-minute
  // build is why it exists.
  if (delta.type === "tool_output") {
    const existing = t.toolStreams.find((s) => s.blockId === delta.block_id)
    const chunk = delta.chunk ?? ""
    return {
      ...t,
      toolStreams: existing
        ? t.toolStreams.map((s) =>
            s.blockId === delta.block_id ? { ...s, text: s.text + chunk } : s,
          )
        : [...t.toolStreams, { blockId: delta.block_id, text: chunk }],
    }
  }

  const existing = t.streaming.find((b) => b.blockId === delta.block_id)

  if (!existing) {
    const block = newBlock(delta)
    return block ? { ...t, streaming: [...t.streaming, block] } : t
  }

  if (delta.type !== "text" && delta.type !== "thinking") return t

  return {
    ...t,
    streaming: t.streaming.map((b) =>
      b.blockId === delta.block_id
        ? { ...b, text: b.text + (delta.chunk ?? "") }
        : b,
    ),
  }
}

function newBlock(delta: AgentDelta): StreamingBlock | null {
  if (delta.type === "tool_use_start") {
    return {
      blockId: delta.block_id,
      kind: "tool_use",
      text: "",
      name: delta.name,
    }
  }

  const kind =
    delta.type === "thinking" || delta.block_type === "thinking"
      ? "thinking"
      : "text"

  // A chunk can arrive before its `block_start` (or without one at all), so a
  // block is created on first sight rather than only on block_start.
  if (delta.type === "block_start") {
    return { blockId: delta.block_id, kind, text: "" }
  }
  if (delta.type === "text" || delta.type === "thinking") {
    return { blockId: delta.block_id, kind, text: delta.chunk ?? "" }
  }
  return null
}

/**
 * A reply's text without the tool calls the model wrote into it as text.
 *
 * It happens: a response ends as if a tool were being called but holds no
 * call, only the call's markup at the end of its text (`<invoke name="Bash">`
 * and its parameters). Claude Code asks the model again, and the markup is
 * left in the reply. The server takes it off new replies
 * (`Loom.Agent.Backend.ClaudeCode.strip_stray_calls/1`, the same rule); this
 * is for the ones already recorded, and for the text as it streams.
 *
 * Only a run of calls that reaches the end of the text goes, and never one
 * inside a code fence: a reply that explains the syntax keeps its example.
 */
export function stripStrayCalls(text: string): string {
  if (!text.includes("invoke name=")) return text
  for (const open of text.matchAll(/<(?:antml:)?invoke name="/g)) {
    const head = text.slice(0, open.index)
    const fenced = (head.split("```").length - 1) % 2 === 1
    if (!fenced && onlyCalls(text.slice(open.index))) {
      return head.replace(/(?:\s*<(?:antml:)?function_calls>)?\s*$/, "")
    }
  }
  return text
}

// Whole calls, then nothing — or one more that was cut short: still its
// opening tag and then its parameters, not a sentence that mentions the tag.
function onlyCalls(tail: string): boolean {
  const rest = tail
    .replace(/<(?:antml:)?invoke name="[^"\n]*">[\s\S]*?<\/(?:antml:)?invoke>/g, "")
    .replace(/<\/?(?:antml:)?function_calls>/g, "")
    .trim()
  return (
    rest === "" ||
    /^<(?:antml:)?invoke name="[^"\n]*">\s*(?:<(?:antml:)?parameter name="[^"\n]*">(?:(?!<(?:antml:)?invoke name=")[\s\S])*)?$/.test(rest)
  )
}

/**
 * The session's tasks, oldest first: every `task` event about one folded
 * into it (the first says what it is, the rest are patches), with what it
 * last said it was doing.
 */
export function tasksOf(t: Transcript): Task[] {
  const tasks = new Map<string, Task>()
  for (const event of t.events) {
    if (event.kind !== "task") continue
    const p = event.payload
    const id = String(p.id)
    const had = tasks.get(id)
    const status = (p.status as Task["status"] | undefined) ?? had?.status ?? "running"
    const task: Task = {
      id,
      toolUseId: (p.tool_use_id as string | undefined) ?? had?.toolUseId,
      kind: (p.kind as string | undefined) ?? had?.kind ?? "task",
      agent: (p.agent as string | undefined) ?? had?.agent,
      description: (p.description as string | undefined) ?? had?.description ?? "",
      background: (p.background as boolean | undefined) ?? had?.background ?? false,
      status,
      summary: (p.summary as string | undefined) ?? had?.summary,
      error: (p.error as string | undefined) ?? had?.error,
      startedAt: had?.startedAt ?? event.at,
      endedAt: status === "running" ? undefined : (had?.endedAt ?? event.at),
      seq: event.seq,
      now: { ...had?.now },
    }
    // How it ended carries its last counters.
    for (const key of ["tokens", "tools", "ms"] as const) {
      if (typeof p[key] === "number") task.now[key] = p[key] as number
    }
    tasks.set(id, task)
  }
  return [...tasks.values()].map((task) =>
    task.status === "running" && t.taskNow[task.id] ? { ...task, now: { ...task.now, ...t.taskNow[task.id] } } : task,
  )
}

/** How many tasks are running with no turn waiting for them. */
export function backgroundCount(t: Transcript): number {
  return tasksOf(t).filter((task) => task.status === "running" && task.background).length
}

export function addPending(t: Transcript, pending: PendingMessage): Transcript {
  return { ...t, pending: [...t.pending.filter((p) => p.clientMsgId !== pending.clientMsgId), pending] }
}

/** Replace one in place, keeping its place in the list. */
export function updatePending(t: Transcript, pending: PendingMessage): Transcript {
  return {
    ...t,
    pending: t.pending.map((p) => (p.clientMsgId === pending.clientMsgId ? pending : p)),
  }
}

/** Mark one as not got through (`reason`), or as on its way again (null). */
export function markPending(t: Transcript, clientMsgId: string, reason: string | null): Transcript {
  return {
    ...t,
    pending: t.pending.map((p) =>
      p.clientMsgId === clientMsgId ? { ...p, failed: reason ?? undefined } : p,
    ),
  }
}

export function dropPending(t: Transcript, clientMsgId: string): Transcript {
  return { ...t, pending: t.pending.filter((p) => p.clientMsgId !== clientMsgId) }
}

/** Whether a turn is in flight — which is not the same as "not idle". */
export function isBusy(t: Transcript): boolean {
  return t.status === "starting" || t.status === "running"
}

// ── Timeline ───────────────────────────────────────────────────────────────

// `images`: what the tool handed the model to look at (a screenshot it read),
// kept by the server under the session's `shots/` (Claude Code only; see
// `Loom.Agent.Shots`). Absent when there were none.
export type ToolResult = { ok: boolean; output: string; images?: ToolImage[] }
export type ToolImage = { name: string; media_type: string }

// A scheduled prompt, as `Loom.Cron.list/0` reports it. Times are ISO 8601,
// UTC; `cron` is matched in UTC too.
export type CronJob = {
  id: string
  name: string
  cron: string
  target: string
  target_title: string | null
  prompt: string
  next_at: string | null
  last_run_at: string | null
  last_error: string | null
}

export type TimelineItem =
  | {
      key: string
      kind: "user"
      text: string
      // Shown as chips. The paths went to the model in the message it
      // received, not in `text` — see `Loom.Agent.Files`.
      files: AgentFile[]
      // Our own bubble's files not uploaded yet, shown from the device.
      uploads?: LocalFile[]
      // Earlier sessions it points at, shown as chips.
      refs: SessionRef[]
      origin?: string
      // When the server took it, ms since the epoch. Absent while it is still
      // our own optimistic bubble.
      at?: number
      queued: boolean
      pending: boolean
      // Not got through, and why; with the id to send it again by.
      failed?: string
      clientMsgId?: string
    }
  // `replies`: what the agent expects might be said next, offered above the
  // composer; `questions`, the same for several things asked at once — see
  // `splitReplies`.
  | {
      key: string
      kind: "assistant"
      text: string
      streaming: boolean
      replies?: string[]
      questions?: Question[]
    }
  | { key: string; kind: "thinking"; text: string; streaming: boolean }
  | {
      key: string
      kind: "tool"
      name: string
      input: Record<string, unknown>
      // Output streaming out while it runs. Replaced by `result` when the tool
      // finishes — the stream is for liveness, the result is the truth.
      streamed: string
      result: ToolResult | null
      // What Claude Code runs for this call when it takes a while — a
      // subagent, a shell command — which is what can be sent to the
      // background or stopped; see `Task`.
      task?: Task
    }
  | { key: string; kind: "question"; question: string; options: string[] }
  // A finished stretch of tool calls folded into one card; see `foldFinished`.
  // `steps` are the tool cards and any thinking with words in it, in order.
  | { key: string; kind: "tools"; steps: TimelineItem[]; tools: number; failed: number }
  // What a turn left in the output directory, offered for download. `more`
  // counts files past the server's cap.
  | { key: string; kind: "outputs"; files: OutputFile[]; more: number }
  | { key: string; kind: "notice"; text: string }
  | { key: string; kind: "retry"; text: string }
  // A compaction under way, since `at`; `over` when its turn ended without
  // saying how it went, which takes the line away.
  | { key: string; kind: "compacting"; at: number; over?: boolean }
  // The answer to `/cron`: every scheduled job, as of when it was typed.
  | { key: string; kind: "cron"; jobs: CronJob[] }
  | { key: string; kind: "error"; text: string }
  | {
      key: string
      kind: "turn"
      at: number
      contextTokens: number
      contextWindow: number | null
      // The model that answered, and the one asked for when the agent says
      // (Claude Code); they differ after a fallback. Older turns have neither.
      model: string | null
      expected: string | null
    }

/**
 * Flatten the transcript into what gets rendered.
 *
 * Events come first in `seq` order, then the still-streaming placeholders, then
 * our own unacknowledged messages. That order is right because the server emits
 * a response's events only after the whole response is assembled — so every
 * delta currently in flight belongs after everything already evented.
 */
export function buildTimeline(t: Transcript, say: Say = asWritten): TimelineItem[] {
  const items: TimelineItem[] = []
  // The task each tool call started, if it started one, by the call's id.
  const taskOf = new Map<string, Task>()
  for (const task of tasksOf(t)) if (task.toolUseId) taskOf.set(task.toolUseId, task)
  // tool_use id → index in `items`, so its result can be attached to the card
  // rather than floating as a separate bubble.
  const toolIndex = new Map<string, number>()
  // Typed mid-turn and waiting (`status: "queued"`): shown in the queue panel,
  // not here, until it goes out — with the next turn, or into this one by
  // Send now. Then it lands where it was sent, not where it was typed. One
  // dropped from the queue never appears.
  type Held = { item: TimelineItem; as: string }
  let held: Held[] = []
  // Where the line for a compaction under way is, so its end (done or
  // failed) takes its place: one line, live or replayed.
  let compacting = -1
  const settle = (item: TimelineItem) => {
    if (compacting >= 0) items[compacting] = item
    else items.push(item)
    compacting = -1
  }
  // The turn ended and never said: no line left saying it is still going.
  const abandon = () => {
    const line = items[compacting]
    if (line?.kind === "compacting") items[compacting] = { ...line, over: true }
    compacting = -1
  }
  let interrupted = false
  const release = () => {
    for (const h of held) items.push(h.item)
    held = []
  }

  for (const event of t.events) {
    const p = event.payload
    const key = `e${event.seq}`

    switch (event.kind) {
      case "user":
        if (p.status === "queued") {
          held.push({
            as: String(p.queued_as ?? p.text ?? ""),
            item: {
              key,
              kind: "user",
              text: String(p.text ?? ""),
              files: (p.files as AgentFile[] | undefined) ?? [],
              refs: (p.refs as SessionRef[] | undefined) ?? [],
              origin: p.origin as string | undefined,
              at: event.at,
              queued: false,
              pending: false,
            },
          })
          break
        }
        // Continuing a stopped session sends what was parked first.
        if (interrupted) release()
        items.push({
          key,
          kind: "user",
          text: String(p.text ?? ""),
          files: (p.files as AgentFile[] | undefined) ?? [],
          refs: (p.refs as SessionRef[] | undefined) ?? [],
          origin: p.origin as string | undefined,
          at: event.at,
          queued: p.status === "queued",
          pending: false,
        })
        break

      case "assistant_text": {
        const raw = String(p.text ?? "")
        const text = stripStrayCalls(raw)
        // A reply that was nothing but calls written as text says nothing.
        if (text.trim() === "" && raw.trim() !== "") break
        items.push({
          key,
          kind: "assistant",
          ...splitReplies(text),
          streaming: false,
        })
        break
      }

      // The model wrote its tool calls as text instead of making them, and
      // Claude Code asked it again: why a second answer follows the first.
      // The turn before it, taken back: a line where it was, so the gap is
      // not a mystery, with the first words of the message it began with.
      case "withdrawn": {
        const said = String(p.text ?? "").split("\n")[0].slice(0, 40)
        items.push({
          key,
          kind: "notice",
          text: said ? say("Took back a turn: “{text}”", { text: said }) : say("Took back a turn"),
        })
        break
      }
      case "call_retry":
        items.push({
          key,
          kind: "notice",
          text: say("The model wrote a tool call out as text instead of making it, and was asked again"),
        })
        break

      case "thinking":
        items.push({
          key,
          kind: "thinking",
          text: String(p.text ?? ""),
          streaming: false,
        })
        break

      case "tool_use":
        toolIndex.set(String(p.id), items.length)
        items.push({
          key,
          kind: "tool",
          name: String(p.name ?? "tool"),
          input: (p.input as Record<string, unknown>) ?? {},
          streamed: streamFor(t, String(p.block_id ?? p.id)),
          result: null,
          ...(taskOf.has(String(p.id)) ? { task: taskOf.get(String(p.id)) } : {}),
        })
        break

      case "tool_result": {
        const at = toolIndex.get(String(p.id))
        const result: ToolResult = {
          ok: p.status !== "error",
          output: String(p.output ?? ""),
          ...(Array.isArray(p.images) && p.images.length > 0 ? { images: p.images as ToolImage[] } : {}),
        }
        if (at !== undefined) {
          const card = items[at]
          if (card.kind === "tool") items[at] = { ...card, result }
        } else {
          // The matching tool_use fell outside the retained transcript.
          items.push({
            key,
            kind: "tool",
            name: String(p.name ?? "tool"),
            input: {},
            streamed: "",
            result,
          })
        }
        break
      }

      case "question":
        items.push({
          key,
          kind: "question",
          question: String(p.question ?? ""),
          options: (p.options as string[]) ?? [],
        })
        break

      case "error":
        abandon()
        items.push({ key, kind: "error", text: String(p.message ?? say("error")) })
        break

      // Where the session went, and who put it there.
      case "project_moved": {
        const name = p.name ? String(p.name) : null
        const text = !name
          ? say("Removed from its project")
          : p.auto
            ? say("Loom filed this session under {name}", { name })
            : say("Moved to {name}", { name })
        items.push({ key, kind: "notice", text })
        break
      }

      case "api_retry": {
        // The API refused a request and the backend is about to try again.
        // One line for the whole run of them, showing the latest: ten
        // attempts would otherwise be ten lines saying the same thing.
        const status = p.status ? `${p.status}${p.error ? ` ${p.error}` : ""}` : String(p.error ?? say("error"))
        const delay = Number(p.delay_ms ?? 0)
        // Codex gives neither a delay nor an error kind, and might not count.
        const count = p.attempt ? ` ${p.attempt}${p.max_retries ? `/${p.max_retries}` : ""}` : ""
        const text =
          delay >= 1000
            ? say("API {status}, retrying{count} in {s}s", { status, count, s: Math.round(delay / 1000) })
            : say("API {status}, retrying{count}", { status, count })
        const last = items[items.length - 1]
        if (last?.kind === "retry") items[items.length - 1] = { ...last, text }
        else items.push({ key, kind: "retry", text })
        break
      }

      // A line from Loom itself, for the user: what a guard refused, say.
      case "loom_note":
        items.push({ key, kind: "notice", text: String(p.text ?? "") })
        break

      case "compacted": {
        // The backend compacted its own context. Worth one line so a jump in
        // the token count has an explanation. Claude Code reports the sizes;
        // Codex does not, and its count catches up on the next turn.
        const pre = Number(p.pre_tokens)
        const post = Number(p.post_tokens)
        let text = p.trigger === "auto" ? say("context compacted automatically") : say("context compacted")
        if (pre > 0 && post > 0) text += say(": {pre} → {post}", { pre: kTokens(pre), post: kTokens(post) })
        settle({ key, kind: "notice", text })
        break
      }

      case "compacting":
        // Claude Code began compacting: a minute or two with nothing else
        // said, which without this line looks like a hung turn.
        compacting = items.length
        items.push({ key, kind: "compacting", at: event.at })
        break

      case "compact_failed": {
        const error = p.error ? String(p.error) : ""
        settle({
          key,
          kind: "notice",
          text: error ? say("context not compacted: {error}", { error }) : say("context not compacted"),
        })
        break
      }

      case "reload_requested":
        // `/reload` is answered by loom, not the model; say what it set off.
        items.push({
          key,
          kind: "notice",
          text: say("reload: Claude Code restarts on its next turn, Codex once no Codex turn is running"),
        })
        break

      case "cron_jobs":
        items.push({ key, kind: "cron", jobs: (p.jobs as CronJob[] | undefined) ?? [] })
        break

      case "output_files":
        items.push({
          key,
          kind: "outputs",
          files: (p.files as OutputFile[] | undefined) ?? [],
          more: Number(p.more ?? 0),
        })
        break

      case "renamed":
        break

      case "queue": {
        // Queue depth is header state, not a transcript entry. But it says
        // what became of the held messages: sent into the turn, or dropped.
        if (p.sent) {
          release()
        } else {
          const left = [...((p.messages as string[] | undefined) ?? [])]
          held = held.filter((h) => {
            const i = left.indexOf(h.as)
            if (i < 0) return false
            left.splice(i, 1)
            return true
          })
        }
        break
      }

      case "turn_failed":
        abandon()
        break

      case "turn_done":
        abandon()
        items.push({
          key,
          kind: "turn",
          at: event.at,
          contextTokens: Number(p.context_tokens ?? 0),
          contextWindow: (p.context_window as number | null) ?? null,
          model: typeof p.model === "string" ? p.model : null,
          expected: typeof p.expected === "string" ? p.expected : null,
        })
        break

      case "status": {
        // A turn starting takes the whole queue with it.
        if (p.status === "starting") release()
        interrupted = p.status === "interrupted"
        // Running states drive the header indicator, not the transcript. Only
        // a stop is worth a line, because it explains why the output ends
        // mid-thought — and the server says why it stopped.
        if (p.status === "interrupted") {
          abandon()
          items.push({
            key,
            kind: "notice",
            text: String(p.message ?? say("interrupted")),
          })
        }
        break
      }

      // `usage` is a header number, not a transcript entry.
      default:
        break
    }
  }

  for (const block of t.streaming) {
    if (block.kind === "tool_use") {
      items.push({
        key: `s${block.blockId}`,
        kind: "tool",
        name: block.name ?? "tool",
        input: {},
        streamed: streamFor(t, block.blockId),
        result: null,
      })
    } else {
      items.push({
        key: `s${block.blockId}`,
        kind: block.kind === "thinking" ? "thinking" : "assistant",
        text: block.kind === "thinking" ? block.text : splitReplies(stripStrayCalls(block.text)).text,
        streaming: true,
      })
    }
  }

  for (const p of t.pending) {
    items.push({
      key: `p${p.clientMsgId}`,
      kind: "user",
      text: p.text,
      files: p.files,
      uploads: p.uploads,
      refs: p.refs ?? [],
      queued: false,
      pending: true,
      failed: p.failed,
      clientMsgId: p.clientMsgId,
    })
  }

  return items.filter((item) => item.kind !== "compacting" || !item.over)
}

const REPLIES_MARK = "<!-- loom:replies"

/**
 * One of several things asked at once: its answers, and whether more than one
 * of them can go together.
 */
export type Question = { title: string; multi: boolean; options: string[] }

// No more than a card can hold: questions in one block, answers to each.
const MAX_REPLIES = 5

/**
 * Take the suggested replies off the end of a reply.
 *
 * The agent is asked (`Loom.Agent.Output`) to close a reply whose answer it can
 * foresee with an HTML comment listing a few, one per line. Markdown here shows
 * `html` tokens as literal text, so the block comes off before rendering — and
 * mid-stream too, along with a mark still being typed, so it never flashes up.
 *
 * Several things asked at once come as questions: a `# title` line (`#+` when
 * more than one answer can go together) ahead of each one's answers.
 */
export function splitReplies(raw: string): { text: string; replies?: string[]; questions?: Question[] } {
  const at = raw.lastIndexOf(REPLIES_MARK)
  if (at < 0) {
    // A mark half-way through arriving: `<!-- loo`.
    for (let n = Math.min(REPLIES_MARK.length - 1, raw.length); n >= 2; n--) {
      if (raw.endsWith(REPLIES_MARK.slice(0, n))) return { text: raw.slice(0, -n).trimEnd() }
    }
    return { text: raw }
  }
  const text = raw.slice(0, at).trimEnd()
  const lines = raw
    .slice(at + REPLIES_MARK.length)
    .split("-->")[0]
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line !== "")
  const answer = (line: string) => line.replace(/^(?:[-*•]|\d+[.)])\s+/, "").trim()
  const fits = (line: string) => line !== "" && line.length <= 120

  if (lines.some((line) => line.startsWith("#"))) {
    const questions: Question[] = []
    for (const line of lines) {
      const head = line.match(/^#(\+?)\s*(.*)$/)
      if (head) {
        // Its number is the card's to show.
        const title = head[2].replace(/^\d+[.)、]\s*/, "").trim()
        questions.push({ title, multi: head[1] === "+", options: [] })
      } else {
        const q = questions[questions.length - 1]
        const option = answer(line)
        if (q && fits(option) && !q.options.includes(option) && q.options.length < MAX_REPLIES) q.options.push(option)
      }
    }
    const asked = questions.filter((q) => q.options.length > 0).slice(0, MAX_REPLIES)
    return { text, questions: asked.length > 0 ? asked : undefined }
  }

  const replies = lines.map(answer).filter(fits).slice(0, MAX_REPLIES)
  return { text, replies: replies.length > 0 ? replies : undefined }
}

export type Offered = { key: string; replies?: string[]; questions?: Question[] }

/**
 * The replies to offer now, and the reply they follow: the newest reply's,
 * while the turn that wrote it is the last thing in the conversation. Anything
 * said since — a message, a new turn — and they no longer apply.
 */
export function currentReplies(items: TimelineItem[]): Offered | null {
  for (let i = items.length - 1; i >= 0; i--) {
    const item = items[i]
    if (item.kind === "turn" || item.kind === "outputs") continue
    return item.kind === "assistant" && !item.streaming && (item.replies || item.questions)
      ? { key: item.key, replies: item.replies, questions: item.questions }
      : null
  }
  return null
}

/**
 * Fold every finished stretch of tool calls into one card.
 *
 * While a turn runs, each call is its own card, because watching them land is
 * how you know it is not stuck. Once the turn is over they are history: ten
 * cards of `cat` and `grep` push the answer off the screen, and the answer is
 * what you came back for. So a stretch of consecutive tools and thinking —
 * between the user's message, the replies, the turn's end — becomes one
 * "used N tools" card that opens to the same cards as before. Stretches, not
 * whole turns: a reply written between two batches of calls stays where it
 * was written.
 *
 * Thinking with no words in it ("thought for a moment") says nothing once the
 * turn is over and is dropped; thinking that has words goes inside the card.
 *
 * Folded from the first call, not once the turn is over: the steps open only
 * when asked, during the turn too. The card a turn is still adding to says
 * so (see `ToolGroup`), and gains its calls as they come, under the same key,
 * so one opened by hand stays open.
 *
 * While the agent is busy, empty thinking at the very end stays: until the
 * first call or word, it is the only sign that anything is happening.
 */
export function foldFinished(items: TimelineItem[], busy: boolean): TimelineItem[] {
  const out: TimelineItem[] = []
  let run: TimelineItem[] = []

  const flush = () => {
    const tools = run.filter((s) => s.kind === "tool")
    if (tools.length > 0) {
      out.push({
        key: `g${run[0].key}`,
        kind: "tools",
        steps: run,
        tools: tools.length,
        failed: tools.filter((s) => s.kind === "tool" && s.result?.ok === false).length,
      })
    } else {
      // Thinking on its own, with no tools to sit under, stays as it was.
      out.push(...run)
    }
    run = []
  }

  items.forEach((item, i) => {
    if (item.kind === "tool") {
      run.push(item)
    } else if (item.kind === "thinking") {
      if (item.text.trim() !== "") run.push(item)
      else if (busy && i === items.length - 1) {
        flush()
        out.push(item)
      }
    } else {
      flush()
      out.push(item)
    }
  })
  flush()

  return out
}

function streamFor(t: Transcript, blockId: string): string {
  return t.toolStreams.find((s) => s.blockId === blockId)?.text ?? ""
}

// 15723 → "16K", 1257 → "1.3K": one decimal only where it carries anything.
function kTokens(n: number): string {
  if (n < 1000) return String(n)
  return n < 10_000 ? `${(n / 1000).toFixed(1)}K` : `${Math.round(n / 1000)}K`
}

export function newClientMsgId(): string {
  return "c_" + Math.random().toString(36).slice(2, 10)
}
