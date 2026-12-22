defmodule Loom.Agent.Backend.ClaudeCode do
  @moduledoc """
  Claude Code as the engine: one long-lived `claude -p` process per session,
  spoken to over stdin/stdout in stream-json, and let go when the session idles.

  (An earlier version spawned a process per turn and tore it down on `result`.
  Every turn paid the cold start for it; see `docs/backends.md` §6.4.)

  ## One process per session, kept warm between turns

  The startup cost is paid **once per session**, not once per turn. Measured on
  one process, writing the second message only after the first turn's `result`
  had arrived:

      turn 1 (cold)   init 4.65 s   first token 9.70 s   done 9.74 s   275 MB
      turn 2          init 0.02 s   first token 1.91 s   done 1.93 s   277 MB
      turn 3          init 0.01 s   first token 1.65 s   done 1.76 s   279 MB

  Turn 3 correctly recalled both earlier answers, so the conversation really is
  live in the process rather than being re-read from disk each time. Memory grows
  about 2 MB per turn, not the hundreds an earlier note had feared.

  Spawning per turn instead would pay ~6 s *every* turn — and pre-spawning the
  next one in the background costs the same resident memory as just keeping this
  one, while churning a 275 MB process for nothing. So: keep it.

  What makes that affordable is `release/1` on an idle timer: 275 MB is the right
  price while someone is working and pure waste once they walk away. The
  conversation survives regardless, in
  `~/.claude/projects/<cwd-slug>/<uuid>.jsonl`, and comes back with `--resume`.

  ## Everything goes over stdin, including steering

  A message written while a turn is running is injected into that turn at the
  next tool-result boundary. Measured: a "stop, do this instead" sent 16 s into a
  five-step shell task arrived alongside step two's output, and the model
  abandoned steps three to five — **one** `result`, not two. With no tool
  boundary left it falls through to the next turn instead.

  So `run_turn/2` and `steer/2` write the same line to the same pipe; the
  difference is only whether a turn is already in flight.

  (`claude -p "<prompt>"` with the prompt in argv waits three seconds for stdin
  before starting — "no stdin data received in 3s" — and would put arbitrary user
  text on a command line. stdin avoids both.)

  stdin is never closed. The process is reclaimed by killing it, not by EOF.

  ## Not on a port, so a restart does not stop it

  The process is a `Loom.Agent.Proc`: stdin a FIFO, stdout a file, polled. A
  node that stops lets go of it (`detach/1`) instead of killing it, and the
  next one takes it back (`adopt/1`) with the decoding state saved beside the
  output (`checkpoint/1`) — so a turn under way when loom restarts carries on
  and is seen to the end, and an idle one is still warm.

  Slash commands ride the same pipe. `/compact` typed as a message is run by
  Claude Code itself (measured: 15.7K → 1.3K tokens, earlier context still
  recalled), and reports back only as a `compact_boundary` — see `translate/2`.
  Codex has no such passthrough; `Loom.Agent.Backend.Codex` intercepts it.

  ## Interrupting asks politely, because killing would burn the warm process

  A `control_request` with subtype `interrupt` ends the turn and leaves the
  process running and usable (measured: it answered `{"still_queued": []}` and
  was still alive 18 s later). Killing would work too — SIGKILL mid-turn leaves
  the conversation perfectly resumable — but it would throw away the warm
  process and make the next turn cold again.

  The cost is that the aborted turn reports itself as
  `result/error_during_execution` with `terminal_reason: "aborted_streaming"`,
  which is not an error at all. `interrupted?` is what lets `decode/2` recognise
  the one we asked for and stay quiet, so the session's own abort event is not
  double-reported as a failure.

  Teardown still has to kill, and killing means the whole tree: `claude` is three
  processes deep and killing the outermost **leaves the other two alive**
  (measured: a 24 MB launcher and a 224 MB runtime orphaned). So `kill_tree/1`
  snapshots descendants with `pgrep -P` *before* killing anything — once the
  parent dies the children are reparented and the relationship is gone.

  ## Which configuration gets loaded

  `--setting-sources user` loads the machine's own Claude Code config — MCP
  servers, hooks, rules — and excludes `project` and `local`. Measured:

      --setting-sources ""     20 tools,  0 MCP, 15,555 prompt tokens
      --setting-sources user   90 tools, 67 MCP, 31,001 prompt tokens

  The MCP servers are the point: web search and everything else loom used to
  implement natively now arrives this way, so paying for them is paying for the
  capability. The prompt is cached after the first turn of a session, so the
  marginal cost of the extra ~15K is a cached read.

  `project` and `local` are excluded because every session runs in the home
  directory: whatever `.claude/settings.local.json` happens to be lying around
  should not change how the agent behaves.

  Two measurements that look tempting and are not:

    * `--strict-mcp-config` cuts the prompt in half, and takes every MCP server
      with it. MCP is the only extension point left now that loom runs no tools
      of its own.
    * `--bare` cuts the prompt to 1,604 tokens, but strips Claude Code's own
      system prompt too and leaves `Bash, Edit, Read`. That throws away what we
      came for.
  """

  @behaviour Loom.Agent.Backend

  require Logger

  alias Loom.Agent.Backend
  alias Loom.Agent.Jsonl
  alias Loom.Agent.Proc

  @base_args [
    "-p",
    "--verbose",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--include-partial-messages",
    "--setting-sources",
    "user"
  ]

  # `@base_args` without the stream-json input: see fork_spec/1.
  @fork_base_args [
    "-p",
    "--verbose",
    "--output-format",
    "stream-json",
    "--include-partial-messages",
    "--setting-sources",
    "user"
  ]

  # Interrupt and teardown both kill; this is how long we give the tree to
  # actually disappear before saying so in the log. Generous because a 224 MB
  # node process can take a moment, and we only read it to warn.
  @reap_grace_ms 2_000

  @impl Backend
  def start(loom_id, meta) do
    {:ok, new(loom_id, uuid4(), meta)}
  end

  @impl Backend
  def resume(loom_id, meta) do
    case Backend.meta_get(meta, :cc_session_id) do
      id when is_binary(id) ->
        # `--resume <uuid>` locates a conversation across working directories
        # (measured), so there is nothing else to restore — provided there is a
        # conversation. A session restored before its first turn has only an id.
        {:ok, %{new(loom_id, id, meta) | started?: started?(meta, id)}}

      _ ->
        {:error, "no cc_session_id recorded for this session"}
    end
  end

  defp new(loom_id, session_id, meta) do
    %{
      # Loom's own session id, which names the process's directory.
      loom_id: loom_id,
      session_id: session_id,
      cwd: Backend.meta_get(meta, :cc_cwd) || default_cwd(),
      # Appended to Claude Code's own system prompt on every spawn — it is a
      # flag, not something the conversation remembers across `--resume`.
      instructions: Backend.meta_get(meta, :instructions),
      # An incognito session's: spawned under `Loom.Agent.Sandbox`.
      sandbox: Backend.meta_get(meta, :sandbox) == true,
      # `--model`, when the session pins one; Claude Code's default otherwise.
      model: Backend.meta_get(meta, :cc_model),
      # `--effort`: nil for the model's default. See set_effort/2.
      effort: Backend.meta_get(meta, :cc_effort),
      # `total_cost_usd` as the running process last reported it: a running
      # total since that process started, so a turn's cost is the difference.
      cost_seen: 0.0,
      # Whether Claude Code has this conversation on disk, so the next spawn
      # resumes it rather than naming it. Set by `system/init`, not by the spawn:
      # a session that is released or restarted before its first turn got going
      # has nothing to resume, and `--resume` then exits with "No conversation
      # found" on every turn after.
      started?: false,
      # A conversation of another session's to start from (`--fork-session`):
      # the first spawn copies it under this session's own id, and every later
      # one resumes that copy. See `Loom.Agent.Carry`.
      fork_from: Backend.meta_get(meta, :cc_fork_from),
      # With `fork_from`, where in it to cut (`--resume-session-at`): the
      # message before a turn the user took back. See withdraw/1.
      resume_at: Backend.meta_get(meta, :cc_resume_at),
      # Set while a spawn has not yet said `system/init`: how it was started and
      # what has been written to it since, newest first. Enough to start over
      # once if `--resume` turns out to have nothing to resume. See decode/2.
      booting: nil,
      # The running process, a `Loom.Agent.Proc`; nil when there is none.
      proc: nil,
      # What the last checkpoint saved, so an unchanged handle is not saved again.
      saved: nil,
      # Identity of the API call currently streaming. One turn makes several, and
      # the SSE `index` restarts at 0 in each — see `block_id/2`.
      message_id: nil,
      # block_ids handed out by `content_block_start`, oldest first. The
      # authoritative `assistant` messages consume them in the same order.
      pending_blocks: [],
      buffer: "",
      tools: %{},
      # Set by interrupt/1 so the `result` that follows is recognised as the one
      # we asked for rather than reported as a failure.
      interrupted?: false,
      next_control_id: 1,
      # Taken from the *last* API call of the turn, which is the only honest
      # measure of how big the conversation now is. See `context/2`.
      context_tokens: 0,
      context_window: nil,
      # The model the process was started on (`system/init`), and the one that
      # last answered this turn. They differ when Claude Code fell back, or the
      # API answered from another model; `turn_done` carries both.
      asked_model: nil,
      turn_model: nil,
      # What the process is running besides the conversation: its subagents
      # and shell commands (Claude Code's "tasks"), by task id, until each
      # says how it ended. See "Tasks" below.
      tasks: %{},
      # Tasks that went with a process Loom let go of, to be said so.
      lost: []
    }
  end

  @impl Backend
  def run_turn(handle, text) when is_binary(text) do
    with {:ok, handle} <- ensure_process(handle) do
      handle = write(handle, message_line(text))
      # Block ids need no per-turn reset: they are qualified by the API call's
      # message id, which is unique across turns. See `block_id/2`.
      {:ok, Map.merge(handle, %{tools: %{}, interrupted?: false, turn_model: nil})}
    end
  end

  # Spawned with nothing written: Claude Code loads, then waits on stdin, and
  # says `system/init` only once the first message comes.
  @impl Backend
  def warm(handle), do: ensure_process(handle)

  @impl Backend
  def steer(%{proc: nil}, _text) do
    # Nothing is running, so there is nothing to join. The session falls back to
    # starting a turn.
    {:error, "no live claude process to steer"}
  end

  def steer(handle, text) when is_binary(text) do
    # Same pipe as run_turn/2: Claude Code decides where it lands, and mid-turn
    # it lands at the next tool-result boundary.
    {:ok, write(handle, message_line(text))}
  end

  defp ensure_process(%{proc: %Proc{} = proc} = handle) do
    if Proc.alive?(proc) do
      {:ok, handle}
    else
      # The process died without us noticing. Start a new one rather than
      # writing into a pipe nobody reads.
      Proc.close(proc)
      spawn_process(%{handle | proc: nil, buffer: ""})
    end
  end

  defp ensure_process(handle), do: spawn_process(handle)

  defp spawn_process(handle) do
    args =
      @base_args ++
        model_args(handle) ++
        effort_args(handle) ++
        fallback_args() ++
        session_args(handle) ++ instruction_args(handle) ++ guard_args(handle)

    with {:ok, exe} <- executable(),
         {exe, args} = sandboxed(handle, exe, args),
         {:ok, proc} <- Proc.spawn(handle.loom_id, exe, args, handle.cwd) do
      {:ok,
       %{
         handle
         | proc: proc,
           cost_seen: 0.0,
           buffer: "",
           tools: %{},
           message_id: nil,
           pending_blocks: [],
           booting: %{resumed?: handle.started?, lines: []}
       }}
    end
  end

  # A side question (`Loom.Agent.Btw`): the same command line as the session's
  # own process, flag for flag, so the copy's request begins with the same
  # tools, system prompt and messages and is read from the prompt cache the
  # session has been writing. Measured on a 154K-token conversation, forked
  # while a tool call of its turn was running: 154,175 tokens read from the
  # cache, 1,304 written, the first word after 6.8 s. With `--tools ""` in
  # place of the hook the tool list differs and none of it is cached.
  #
  # What differs: `--fork-session` copies the conversation under an id of its
  # own, `--no-session-persistence` keeps the copy off the disk, the question
  # arrives on stdin as text rather than as stream-json (the process then
  # ends with its one turn), and a hook refuses every tool call — another
  # copy of the agent is at work in the same directory.
  @impl Backend
  def fork_spec(handle) do
    args =
      @fork_base_args ++
        model_args(handle) ++
        effort_args(handle) ++
        fallback_args() ++
        fork_session_args(handle) ++
        instruction_args(handle) ++ Loom.Agent.Guard.claude_args(handle.loom_id, :no_tools)

    with {:ok, exe} <- executable() do
      {exe, args} = sandboxed(handle, exe, args)
      {:ok, %{engine: :claude_code, exe: exe, args: args, cwd: handle.cwd}}
    end
  end

  # A session with nothing said yet has nothing to copy: the question is then
  # asked of an empty conversation in the same place.
  defp fork_session_args(%{started?: true, session_id: id}),
    do: ["--resume", id, "--fork-session", "--no-session-persistence"]

  defp fork_session_args(%{fork_from: from} = handle) when is_binary(from),
    do:
      ["--resume", from] ++
        resume_at_args(handle) ++ ["--fork-session", "--no-session-persistence"]

  defp fork_session_args(_handle), do: ["--no-session-persistence"]

  # Its conversation is kept where Claude Code keeps any started in its cwd.
  defp sandboxed(handle, exe, args) do
    Loom.Agent.Sandbox.wrap(
      Map.get(handle, :sandbox),
      exe,
      args,
      [
        handle.cwd,
        Loom.Agent.Store.output_dir(handle.loom_id),
        Loom.Agent.Sandbox.claude_project_dir(handle.cwd)
      ] ++ Loom.Agent.Sandbox.caches()
    )
  end

  defp write(handle, line) do
    # A CLI that exits at once (a bad `--resume`, a missing login) is reported
    # by the poll that finds it gone; the write into its FIFO goes nowhere.
    if handle.proc, do: Proc.write(handle.proc, line)

    case handle.booting do
      nil -> handle
      booting -> %{handle | booting: %{booting | lines: [line | booting.lines]}}
    end
  end

  # The very first turn names the conversation; every later one reattaches to
  # it. Passing both is rejected by the CLI.
  defp session_args(%{started?: false, fork_from: from, session_id: id} = handle)
       when is_binary(from),
       do: ["--resume", from] ++ resume_at_args(handle) ++ ["--fork-session", "--session-id", id]

  defp session_args(%{started?: false, session_id: id}), do: ["--session-id", id]
  defp session_args(%{session_id: id}), do: ["--resume", id]

  # A hidden flag of Claude Code's, which the Agent SDK uses to rewind:
  # resumed, the conversation ends at that message. Measured on 2.1.317, with
  # `--fork-session --session-id` and stream-json input: a fact told in the
  # turn after the cut was not remembered.
  defp resume_at_args(%{resume_at: at}) when is_binary(at), do: ["--resume-session-at", at]
  defp resume_at_args(_handle), do: []

  # Headers written before `cc_started` existed say nothing, so ask Claude
  # Code's own store whether the conversation is there.
  defp started?(meta, id) do
    case Backend.meta_get(meta, :cc_started) do
      started when is_boolean(started) -> started
      _ -> stored?(id)
    end
  end

  defp stored?(id),
    do: Path.wildcard(Path.join([claude_dir(), "projects", "*", id <> ".jsonl"])) != []

  defp claude_dir, do: System.get_env("CLAUDE_CONFIG_DIR") || Path.expand("~/.claude")

  # What to answer with when the model is unavailable. Claude Code (2.1.300)
  # switches on a 500 or 503 after one attempt, on a 529 after its retries,
  # never on a 429; the switch lasts the rest of the turn, and the next turn
  # starts on the usual model again. See docs/backends.md.
  defp fallback_args do
    case Application.get_env(:loom, Loom.Agent, [])[:claude_fallback_model] do
      model when is_binary(model) and model != "" -> ["--fallback-model", model]
      _ -> []
    end
  end

  defp model_args(%{model: model}) when is_binary(model) and model != "", do: ["--model", model]
  defp model_args(_handle), do: []

  defp effort_args(%{effort: effort}) when is_binary(effort), do: ["--effort", effort]
  defp effort_args(_handle), do: []

  defp instruction_args(%{instructions: text}) when is_binary(text) and text != "",
    do: ["--append-system-prompt", text]

  defp instruction_args(_handle), do: []

  # The permission mode, and for a virtual employee its rules: the hook on a
  # workstation, Claude Code's own permissions when it is given some
  # (`Loom.Agent.Guard.claude_args/1`). Last, as `--allowedTools` and the like
  # take every argument up to the next flag.
  defp guard_args(%{loom_id: id}), do: Loom.Agent.Guard.claude_args(id)

  defp tool_input(handle, message),
    do: Map.get(Map.get(handle, :inputs, %{}), message["tool_use_id"], %{})

  defp message_line(text) do
    Jsonl.line(%{"type" => "user", "message" => %{"role" => "user", "content" => text}})
  end

  @impl Backend
  def interrupt(%{proc: nil} = handle), do: {:ok, handle}

  def interrupt(handle) do
    # Asking beats killing: the process survives, so the next turn is still
    # warm. See the moduledoc.
    {:ok, %{control(handle, "int", %{"subtype" => "interrupt"}) | interrupted?: true}}
  end

  defp control(handle, tag, request) do
    id = "#{tag}_#{handle.next_control_id}"

    write(
      handle,
      Jsonl.line(%{"type" => "control_request", "request_id" => id, "request" => request})
    )

    %{handle | next_control_id: handle.next_control_id + 1}
  end

  # ── Tasks: what a turn is waiting on, sent on without it ──────────────────
  #
  # A subagent (the Agent tool) or a shell command runs in the foreground by
  # default: the tool call blocks, and the turn with it. Claude Code calls
  # each a task and says so on stdout — `task_started`, `task_progress`,
  # `task_updated`, `task_notification` — and takes two requests about them
  # on stdin (measured on 2.1.317, docs/backends.md §6.16):
  #
  #   * `background_tasks` with the `tool_use_id` of the blocking call: the
  #     call returns at once ("running in the background"), the turn goes on,
  #     the task keeps running, and when it settles Claude Code starts a turn
  #     of its own to read the outcome. Without an id, every foreground task —
  #     Ctrl+B in the terminal.
  #   * `stop_task` with the task's id: it is killed, and its call returns.
  #
  # Neither waits for an answer here: what happened arrives as `task_updated`.

  @impl Backend
  def background(%{proc: nil}, _tool_use_id), do: {:error, "nothing is running"}

  def background(handle, tool_use_id) do
    request =
      if is_binary(tool_use_id),
        do: %{"subtype" => "background_tasks", "tool_use_id" => tool_use_id},
        else: %{"subtype" => "background_tasks"}

    {:ok, control(handle, "bg", request)}
  end

  @impl Backend
  def stop_task(%{proc: nil}, _task_id), do: {:error, "nothing is running"}

  def stop_task(handle, task_id) when is_binary(task_id),
    do: {:ok, control(handle, "stop", %{"subtype" => "stop_task", "task_id" => task_id})}

  # Work that outlasts the turn: while there is some, the process is not to
  # be let go on the idle timer — it would take the work with it.
  @impl Backend
  def busy?(handle),
    do:
      Enum.any?(Map.get(handle, :tasks, %{}), fn {_id, task} ->
        task.background and not task.done
      end)

  # A flag, so a warm process spawned with another level is let go of; the
  # turn about to start spawns its successor, which resumes the conversation.
  # Not when that would take work in the background with it: such a process is
  # asked to change instead (measured on 2.1.334, docs/backends.md §6.16).
  @impl Backend
  def set_effort(handle, effort) do
    cond do
      Map.get(handle, :effort) == effort ->
        handle

      keeps_work?(handle) ->
        settings = %{"effortLevel" => effort}

        handle
        |> control("effort", %{"subtype" => "apply_flag_settings", "settings" => settings})
        |> Map.put(:effort, effort)

      true ->
        %{teardown(handle) | effort: effort}
    end
  end

  # Also a flag (`--model`), so the same as set_effort/2. Asked to change, the
  # process checks the model first and stays on the one it had if the API
  # refuses it: see the `control_response` in translate/2.
  @impl Backend
  def set_model(handle, model) do
    cond do
      Map.get(handle, :model) == model ->
        handle

      keeps_work?(handle) ->
        request = %{"subtype" => "set_model"}
        # Without a model: Claude Code's own default.
        request = if model, do: Map.put(request, "model", model), else: request
        handle |> control("model", request) |> Map.put(:model, model)

      true ->
        %{teardown(handle) | model: model}
    end
  end

  defp keeps_work?(handle), do: handle.proc != nil and busy?(handle)

  @impl Backend
  def release(%{proc: nil} = handle), do: {:ok, handle}
  def release(handle), do: {:ok, teardown(handle)}

  @impl Backend
  def relocate(handle, cwd, instructions) do
    {:ok, %{teardown(handle) | cwd: cwd || default_cwd(), instructions: instructions}}
  end

  # Taking the last turn back. Claude Code's own record of the conversation
  # (`~/.claude/projects/<cwd>/<id>.jsonl`) is a chain of entries, each naming
  # its parent; the user's last message is the last `user` entry that is a
  # prompt, not a tool's result. The conversation goes on as a fork of this
  # one cut at that message's parent, under a new id; this one is left on
  # disk as it was. A first message taken back leaves nothing to fork: the
  # conversation starts afresh.
  @impl Backend
  def withdraw(%{started?: false, fork_from: from} = handle) when is_binary(from),
    # Not begun yet: the fork it is waiting to make is cut one turn earlier.
    do: withdraw_in(handle, from)

  def withdraw(%{started?: false}), do: {:error, "nothing has been said yet"}
  def withdraw(handle), do: withdraw_in(handle, handle.session_id)

  defp withdraw_in(handle, from) do
    with {:ok, entries} <- record(handle.cwd, from, handle) do
      case last_prompt_parent(entries) do
        :none ->
          {:error, "no message of the user's in Claude Code's record of this conversation"}

        parent ->
          handle = teardown(handle)
          fresh = %{handle | session_id: uuid4(), started?: false, booting: nil}

          {:ok,
           case parent do
             nil -> fresh |> Map.put(:fork_from, nil) |> Map.put(:resume_at, nil)
             uuid -> fresh |> Map.put(:fork_from, from) |> Map.put(:resume_at, uuid)
           end}
      end
    end
  end

  # A conversation not yet begun but forked from another, already cut: the
  # cut point is where to read back from.
  defp record(cwd, id, handle) do
    path =
      [Path.join(Loom.Agent.Sandbox.claude_project_dir(cwd), id <> ".jsonl")]
      |> Enum.concat(Path.wildcard(Path.join([claude_home(), "projects", "*", id <> ".jsonl"])))
      |> Enum.find(&File.regular?/1)

    case path && File.read(path) do
      nil ->
        {:error, "Claude Code has no record of this conversation"}

      {:ok, body} ->
        entries =
          body
          |> String.split("\n", trim: true)
          |> Enum.flat_map(fn line ->
            case Jason.decode(line) do
              {:ok, %{} = entry} -> [entry]
              _ -> []
            end
          end)

        {:ok, upto(entries, Map.get(handle, :resume_at), handle)}

      {:error, reason} ->
        {:error, "cannot read Claude Code's record: #{inspect(reason)}"}
    end
  end

  # Not begun and already cut once: only what comes before the cut counts.
  defp upto(entries, at, %{started?: false}) when is_binary(at) do
    {before, rest} = Enum.split_while(entries, &(&1["uuid"] != at))
    before ++ Enum.take(rest, 1)
  end

  defp upto(entries, _at, _handle), do: entries

  @doc false
  # The parent of the last entry the user wrote: nil when it was the first,
  # `:none` when there is none. Public for its test.
  def last_prompt_parent(entries) do
    entries
    |> Enum.reverse()
    |> Enum.find_value(:none, fn entry -> if prompt?(entry), do: {:ok, entry["parentUuid"]} end)
    |> case do
      {:ok, parent} -> parent
      :none -> :none
    end
  end

  defp prompt?(%{"type" => "user", "message" => %{"content" => content}} = entry) do
    not (entry["isMeta"] == true or entry["isCompactSummary"] == true or
           entry["isSidechain"] == true) and typed?(content)
  end

  defp prompt?(_entry), do: false

  # Typed, not a tool's result handed back, nor a note Claude Code adds itself.
  defp typed?(text) when is_binary(text), do: not note?(text)

  defp typed?(blocks) when is_list(blocks) do
    not Enum.any?(blocks, &match?(%{"type" => "tool_result"}, &1)) and
      Enum.any?(blocks, fn
        %{"type" => "text", "text" => text} -> not note?(text)
        %{"type" => "image"} -> true
        _ -> false
      end)
  end

  defp typed?(_content), do: false

  defp note?(text),
    do:
      String.starts_with?(String.trim_leading(text), [
        "<task-notification>",
        "<local-command",
        "<command-name>"
      ])

  defp claude_home, do: System.get_env("CLAUDE_CONFIG_DIR") || Path.expand("~/.claude")

  @impl Backend
  def persist(handle) do
    %{
      cc_session_id: handle.session_id,
      cc_cwd: handle.cwd,
      cc_started: handle.started?,
      cc_fork_from: Map.get(handle, :fork_from),
      cc_resume_at: Map.get(handle, :resume_at),
      cc_model: Map.get(handle, :model),
      cc_effort: Map.get(handle, :effort)
    }
  end

  @impl Backend
  def stop(handle) do
    teardown(handle)
    :ok
  end

  defp teardown(%{proc: nil} = handle), do: handle

  defp teardown(handle) do
    Proc.kill(handle.proc)
    orphan(%{handle | proc: nil, buffer: "", saved: nil})
  end

  # The process is gone and its tasks with it: remembered, to be reported
  # with the next output there is (`lost_tasks/1`).
  defp orphan(handle) do
    ids = for {id, task} <- Map.get(handle, :tasks, %{}), not task.done, do: id

    handle
    |> Map.put(:tasks, %{})
    |> Map.put(:lost, Map.get(handle, :lost, []) ++ ids)
  end

  defp lost_tasks(handle) do
    case Map.get(handle, :lost, []) do
      [] ->
        {handle, []}

      ids ->
        {Map.put(handle, :lost, []),
         for(
           id <- ids,
           do:
             {:event, :task,
              %{id: id, status: "stopped", error: "its process was let go before it finished"}}
         )}
    end
  end

  # ── Outliving the node ───────────────────────────────────────────────────

  @impl Backend
  def detach(%{proc: nil}), do: :ok

  def detach(handle) do
    checkpoint(handle)
    Proc.close(handle.proc)
  end

  @impl Backend
  def adopt(handle) do
    case Proc.adopt(handle.loom_id) do
      # The fresh handle's instructions win: only a spawn reads them.
      {:ok, proc, saved} ->
        {:ok, %{Map.merge(handle, saved) | proc: proc, instructions: handle.instructions}}

      :error ->
        :error
    end
  end

  @impl Backend
  def checkpoint(%{proc: nil} = handle), do: handle

  def checkpoint(handle) do
    saved = Map.drop(handle, [:proc, :saved, :instructions])
    mark = :erlang.phash2({handle.proc.offset, saved})

    if mark == handle.saved do
      handle
    else
      Proc.checkpoint(handle.proc, saved)
      %{handle | saved: mark}
    end
  end

  # ── Decoding ──────────────────────────────────────────────────────────────

  @impl Backend
  def decode(%{proc: %Proc{ref: ref} = proc} = handle, {:loom_proc, ref}) do
    case Proc.poll(proc) do
      {"", proc, :alive} ->
        {:ok, %{handle | proc: proc}, []}

      {data, proc, :alive} ->
        {handle, lost} = lost_tasks(%{handle | proc: proc})
        {handle, out} = feed(handle, data)
        {:ok, handle, lost ++ out}

      {"", _proc, {:exited, status}} ->
        died(handle, status)
    end
  end

  # A poll for a process we have let go of.
  def decode(handle, {:loom_proc, _ref}), do: {:ok, handle, []}

  def decode(_handle, _message), do: :ignore

  @doc false
  # Output as read: lines may be split anywhere. Public for the tests.
  def feed(handle, chunk) do
    {lines, buffer} = Jsonl.split(handle.buffer <> chunk)
    {handle, out} = Enum.reduce(lines, {%{handle | buffer: buffer}, []}, &reduce_line/2)
    {handle, Enum.reverse(out)}
  end

  # Only reachable when the process died on its own: the one we kill ourselves
  # (`release/1`, `stop/1`) is forgotten first, so its polls no longer match
  # it. So this always means the process went away with nothing to
  # explain it — and a session left sitting in `:running` with no reason is the
  # failure mode that makes a background agent look hung.
  #
  # It fires between turns too (a crash while idle). The session then records a
  # failure for a turn that was not running, which is noisy but honest; the
  # next `run_turn/2` respawns via `ensure_process/1` either way.
  #
  # One exit is not a failure: `--resume` of a conversation Claude Code does not
  # have ("No conversation found"), before `system/init`. The record said it had
  # started and the store disagrees — a header from before `cc_started`, or a
  # store cleaned by hand. The conversation is then named afresh and the turn's
  # messages written again, so the user sees nothing but a slower start. Only
  # once per spawn: the retry is a `--session-id` spawn, which never lands here.
  @doc false
  # Public for the tests.
  def died(%{booting: %{resumed?: true} = booting} = handle, status) do
    if stored?(handle.session_id) do
      exited(handle, status)
    else
      Logger.warning(
        "ClaudeCode: no conversation #{handle.session_id} to resume; starting it afresh"
      )

      restart = %{handle | proc: nil, buffer: "", started?: false}

      case spawn_process(restart) do
        {:ok, fresh} ->
          {:ok, booting.lines |> Enum.reverse() |> Enum.reduce(fresh, &write(&2, &1)), []}

        {:error, _reason} ->
          exited(handle, status)
      end
    end
  end

  # A fork whose source Claude Code no longer has starts empty instead: the
  # first message says where the conversation was, so it can be read.
  def died(%{booting: %{}, started?: false, fork_from: from} = handle, status)
      when is_binary(from) do
    Logger.warning(
      "ClaudeCode: no conversation #{from} to fork; starting #{handle.session_id} empty"
    )

    restart = %{handle | proc: nil, buffer: "", fork_from: nil} |> Map.put(:resume_at, nil)

    case spawn_process(restart) do
      {:ok, fresh} ->
        {:ok, handle.booting.lines |> Enum.reverse() |> Enum.reduce(fresh, &write(&2, &1)), []}

      {:error, _reason} ->
        exited(handle, status)
    end
  end

  def died(handle, status), do: exited(handle, status)

  defp exited(handle, status) do
    {handle, lost} = lost_tasks(orphan(%{handle | proc: nil, booting: nil, saved: nil}))

    {:ok, handle,
     lost ++
       [
         {:event, :turn_failed,
          %{reason: "claude exited with status #{status || "?"} before finishing the turn"}}
       ]}
  end

  defp reduce_line(line, {handle, out}) do
    case Jason.decode(line) do
      {:ok, message} ->
        {handle, produced} = translate(handle, message)
        {handle, Enum.reverse(produced) ++ out}

      {:error, _} ->
        # stderr is not redirected into this stream, so a non-JSON line is a
        # protocol surprise worth seeing — but never worth crashing the session.
        Logger.warning("ClaudeCode: unparseable output line: #{String.slice(line, 0, 200)}")
        {handle, out}
    end
  end

  # ── Translation ───────────────────────────────────────────────────────────

  defp translate(handle, %{"type" => "system", "subtype" => "init"} = message) do
    # Authoritative session id. We minted it, but taking it from here means a
    # future CLI that reassigns ids cannot silently orphan the conversation.
    handle =
      Map.put(
        %{
          handle
          | session_id: message["session_id"] || handle.session_id,
            started?: true,
            booting: nil
        },
        :fork_from,
        nil
      )
      |> Map.put(:resume_at, nil)

    handle = Map.put(handle, :asked_model, message["model"])

    {handle, [{:event, :status, %{status: :running, backend_ref: handle.session_id}}]}
  end

  defp translate(handle, %{"type" => "system", "subtype" => "permission_denied"} = message) do
    # A virtual employee's permissions at work (`dontAsk`): a line in its
    # Updates. Anywhere else, under bypassPermissions, it should be
    # unreachable, and the model is being silently crippled, so it is loud.
    if Loom.Agent.Guard.guarded?(handle.loom_id),
      do:
        Loom.Agent.Guard.denied(
          handle.loom_id,
          message["tool_name"] || "?",
          tool_input(handle, message)
        ),
      else: Logger.error("ClaudeCode: permission denied despite automode: #{inspect(message)}")

    {handle,
     [
       {:event, :tool_result,
        %{
          id: message["tool_use_id"],
          name: message["tool_name"],
          status: :error,
          output: message["message"] || "permission denied"
        }}
     ]}
  end

  # A compaction, typed (`/compact` goes through stdin like any message, and
  # Claude Code runs it) or automatic. Measured on a manual one:
  #
  #     compact_metadata: trigger=manual pre_tokens=15723 post_tokens=1257
  #
  # followed by an empty `result/success` — the turn says nothing else, so this
  # is the only sign it happened. No API call follows it, so `post_tokens` is
  # also the only honest context size until the next turn's `message_start`.
  defp translate(handle, %{"type" => "system", "subtype" => "compact_boundary"} = message) do
    meta = message["compact_metadata"] || %{}

    handle =
      case meta["post_tokens"] do
        tokens when is_integer(tokens) -> %{handle | context_tokens: tokens}
        _ -> handle
      end

    {handle,
     [
       {:event, :compacted,
        %{
          trigger: meta["trigger"],
          pre_tokens: meta["pre_tokens"],
          post_tokens: meta["post_tokens"]
        }}
     ]}
  end

  # A compaction starting, and one that ended without compacting. Measured
  # (2.1.334), a `/compact` on too short a conversation:
  #
  #     status: "compacting"
  #     status: nil, compact_result: "failed", compact_error: "Not enough messages to compact."
  #
  # An automatic one at ~370k tokens takes 70–115 s with nothing else said, so
  # without the first the turn looks hung. A compaction that worked ends in
  # `compact_boundary` (`:compacted`), which is what closes it; the other
  # values of `status` ("requesting", nil after it) are not worth a word.
  defp translate(handle, %{"type" => "system", "subtype" => "status", "status" => "compacting"}),
    do: {handle, [{:event, :compacting, %{}}]}

  defp translate(
         handle,
         %{"type" => "system", "subtype" => "status", "compact_result" => "failed"} = message
       ),
       do: {handle, [{:event, :compact_failed, %{error: message["compact_error"]}}]}

  # A request the API refused (Bedrock's 503, an overload) that Claude Code is
  # about to send again, after `retry_delay_ms`. It says nothing else while it
  # waits — ten attempts at a 503 took 4½ minutes, measured — so without this
  # the turn looks hung.
  defp translate(handle, %{"type" => "system", "subtype" => "api_retry"} = message) do
    {handle,
     [
       {:event, :api_retry,
        %{
          attempt: message["attempt"],
          max_retries: message["max_retries"],
          delay_ms: message["retry_delay_ms"],
          status: message["error_status"],
          error: message["error"]
        }}
     ]}
  end

  # A safety classifier stopped the model. Claude Code says so in one of two
  # ways (measured, 2.1.312): a notice that it goes on, once, on another model,
  # or a refusal it cannot get round, which the `result` then reports as an
  # error. Either way the conversation now holds what tripped it, and every
  # later turn on that model is liable to trip it again.
  defp translate(
         handle,
         %{"type" => "system", "subtype" => "model_refusal_no_fallback"} = message
       ) do
    {handle, [{:event, :flagged, %{category: message["api_refusal_category"], fell_back: false}}]}
  end

  defp translate(handle, %{"type" => "system", "subtype" => "informational", "content" => text})
       when is_binary(text) do
    if text =~ ~r/safeguards/i,
      do: {handle, [{:event, :flagged, %{category: nil, fell_back: true}}]},
      else: {handle, []}
  end

  # A task begins. Only the conversation's own: what a subagent starts in
  # turn (`parent_task_id`) is that subagent's business, and housekeeping
  # tasks are nobody's.
  defp translate(handle, %{"type" => "system", "subtype" => "task_started", "task_id" => id} = m)
       when is_binary(id) do
    if m["parent_task_id"] || m["owned_by_subagent"] || m["skip_transcript"] || m["ambient"] do
      {handle, []}
    else
      background = m["is_backgrounded"] == true
      task = %{tool: m["tool_use_id"], background: background, done: false}

      {Map.put(handle, :tasks, Map.put(Map.get(handle, :tasks, %{}), id, task)),
       [
         {:event, :task,
          %{
            id: id,
            tool_use_id: m["tool_use_id"],
            kind: task_kind(m["task_type"]),
            agent: m["subagent_type"],
            description: m["description"],
            background: background,
            status: "running"
          }}
       ]}
    end
  end

  # What it is doing now: transient, like a typewriter's text.
  defp translate(handle, %{"type" => "system", "subtype" => "task_progress", "task_id" => id} = m) do
    if known_task?(handle, id) do
      usage = m["usage"] || %{}

      {handle,
       [
         {:delta,
          %{
            type: :task_progress,
            block_id: id,
            activity: m["description"],
            summary: m["summary"],
            last_tool: m["last_tool_name"],
            tokens: usage["total_tokens"],
            tools: usage["tool_uses"],
            ms: usage["duration_ms"]
          }}
       ]}
    else
      {handle, []}
    end
  end

  # Something about it changed: moved to the background, ended, renamed.
  defp translate(handle, %{"type" => "system", "subtype" => "task_updated", "task_id" => id} = m) do
    patch = m["patch"] || %{}

    with %{} = task <- Map.get(handle, :tasks, %{})[id],
         change when map_size(change) > 0 <-
           %{}
           |> put_some(
             :background,
             if(is_boolean(patch["is_backgrounded"]), do: patch["is_backgrounded"])
           )
           |> put_some(:status, task_status(patch["status"]))
           |> put_some(:description, patch["description"])
           |> put_some(:error, patch["error"]) do
      task = %{
        task
        | background: Map.get(change, :background, task.background),
          done: task.done or Map.get(change, :status, "running") != "running"
      }

      {Map.put(handle, :tasks, Map.put(handle.tasks, id, task)),
       [{:event, :task, Map.put(change, :id, id)}]}
    else
      _ -> {handle, []}
    end
  end

  # How it ended, in its own words: the last there is to hear of it.
  defp translate(
         handle,
         %{"type" => "system", "subtype" => "task_notification", "task_id" => id} = m
       ) do
    if known_task?(handle, id) do
      usage = m["usage"] || %{}

      event =
        %{id: id, status: task_status(m["status"]) || "completed"}
        |> put_some(:summary, m["summary"] && String.slice(m["summary"], 0, 2_000))
        |> put_some(:tokens, usage["total_tokens"])
        |> put_some(:tools, usage["tool_uses"])
        |> put_some(:ms, usage["duration_ms"])

      {Map.put(handle, :tasks, Map.delete(handle.tasks, id)), [{:event, :task, event}]}
    else
      {handle, []}
    end
  end

  defp translate(handle, %{"type" => "system"}), do: {handle, []}

  # What a subagent itself says and does (`parent_tool_use_id`: the Agent call
  # it was started by). Kept apart from the conversation's own stream: it has
  # no deltas, so it claims no block of the conversation's — which, once a
  # subagent runs beside the turn, are being streamed at the same moment.
  #
  # In the foreground its tool calls show among the turn's, as they always
  # have. In the background they do not: they would land in whatever the
  # conversation is doing by then, or after it has finished; the task's own
  # row says what it is doing. A result is still shown for a call that was.
  defp translate(handle, %{"parent_tool_use_id" => parent, "type" => type, "message" => message})
       when is_binary(parent) and type in ["assistant", "user"] do
    hidden? = background_call?(handle, parent)

    Enum.reduce(List.wrap(message["content"]), {handle, []}, fn
      %{"type" => "tool_use", "id" => id, "name" => name} = block, {acc, out} ->
        if hidden? do
          {acc, out}
        else
          {%{acc | tools: Map.put(acc.tools, id, name)},
           out ++
             [
               {:event, :tool_use,
                %{
                  id: id,
                  block_id: "sub." <> id,
                  name: name,
                  input: Map.get(block, "input", %{}),
                  parent: parent
                }}
             ]}
        end

      %{"type" => "tool_result", "tool_use_id" => id} = block, {acc, out} ->
        if hidden? and not Map.has_key?(acc.tools, id) do
          {acc, out}
        else
          {acc,
           out ++
             [
               {:event, :tool_result,
                %{
                  id: id,
                  name: Map.get(acc.tools, id, "tool"),
                  status: if(block["is_error"], do: :error, else: :ok),
                  output: describe(block["content"]),
                  parent: parent
                }
                |> with_images(acc, block)}
             ]}
        end

      _block, acc ->
        acc
    end)
  end

  # The model we asked a running process for was refused, and it stays on the
  # one it had. Said, since the turn that follows is not the one asked for;
  # and remembered as the model it is on, so the next turn asks again.
  defp translate(handle, %{
         "type" => "control_response",
         "response" => %{"subtype" => "error", "request_id" => "model_" <> _} = response
       }) do
    still = response["model"]
    reason = response["error"] || "no reason given"

    {if(is_binary(still), do: Map.put(handle, :model, still), else: handle),
     [
       {:event, :error,
        %{message: "could not switch to #{inspect(handle.model)}, still on #{still}: #{reason}"}}
     ]}
  end

  # The ack for our own interrupt. `still_queued` would list messages that
  # survived it, which cannot happen here — the session never writes a second
  # message while it is stopping one.
  defp translate(handle, %{"type" => "control_response"}), do: {handle, []}

  # Each API call announces its own prompt size here. An agentic turn makes
  # several, so this is overwritten each time and the last one wins — that is
  # the number that matters, and `result` cannot give it (see `context/2`).
  defp translate(handle, %{
         "type" => "stream_event",
         "event" => %{"type" => "message_start", "message" => message}
       }) do
    {%{
       handle
       | message_id: message["id"],
         # Each API call's blocks are self-contained: all of call N's
         # `assistant` messages arrive before call N+1 starts, so clearing here
         # bounds the list and drops anything that was never claimed.
         pending_blocks: [],
         context_tokens: context_of(message["usage"] || %{})
     }, []}
  end

  defp translate(handle, %{"type" => "stream_event", "event" => event}) do
    stream_event(handle, event)
  end

  # Claude Code splits one API call's blocks across *several* `assistant`
  # messages — one per block — so a block's position in `content` is not its
  # position in the stream. Counting it there gave the tool_use event the text
  # block's id, which made it clear the wrong placeholder and orphan its own.
  # Not the model: Claude Code's own words, written as a reply. When the API
  # gave up ("API Error: 503 …") the `result` that follows says the same as an
  # error, which is how it is shown; as a reply as well it would read as if
  # the model had said it. The rest ("No response requested." after an
  # interrupt) is noise.
  defp translate(handle, %{"type" => "assistant", "message" => %{"model" => "<synthetic>"}}),
    do: {handle, []}

  defp translate(handle, %{"type" => "assistant", "message" => %{"content" => content}} = message)
       when is_list(content) do
    # The main conversation's model; a subagent's (`parent_tool_use_id`) may
    # be another by design.
    model = message["message"]["model"]

    handle =
      if is_binary(model) and message["parent_tool_use_id"] == nil,
        do: Map.put(handle, :turn_model, model),
        else: handle

    Enum.reduce(content, {handle, []}, fn block, {acc, out} ->
      {acc, produced} = assistant_block(acc, block)
      {acc, out ++ produced}
    end)
  end

  # The model wrote its tool calls out as text instead of making them (see
  # `strip_stray_calls/1`), and Claude Code is asking it again — in a user
  # message of its own. Said, so that the second answer under the first is
  # not a mystery.
  defp translate(handle, %{
         "type" => "user",
         "isSynthetic" => true,
         "message" => %{"content" => [%{"type" => "text", "text" => text} | _]}
       })
       when is_binary(text) do
    if text =~ "failed to produce a valid tool call",
      do: {handle, [{:event, :call_retry, %{}}]},
      else: {handle, []}
  end

  defp translate(handle, %{"type" => "user", "message" => %{"content" => content}})
       when is_list(content) do
    produced =
      for %{"type" => "tool_result", "tool_use_id" => id} = block <- content do
        {:event, :tool_result,
         %{
           id: id,
           name: Map.get(handle.tools, id, "tool"),
           status: if(block["is_error"], do: :error, else: :ok),
           output: describe(block["content"])
         }
         |> with_images(handle, block)}
      end

    {handle, produced}
  end

  defp translate(handle, %{"type" => "result"} = message) do
    # The process deliberately survives: the next turn starts in 0.02 s instead
    # of 6 s. It is released on the session's idle timer, not here.
    usage = message["usage"] || %{}
    {handle, cost} = cost(handle, message)

    cond do
      handle.interrupted? ->
        # The turn we asked to stop. Claude Code reports it as
        # `error_during_execution`, which is not an error — and the session
        # emits its own abort event, so saying anything here double-reports it.
        # What it cost is still owed.
        {%{handle | interrupted?: false}, cost}

      result_ok?(message) ->
        handle = %{handle | context_window: context_window(message)}

        {handle,
         cost ++
           [
             {:event, :turn_done,
              %{
                stop_reason: message["stop_reason"],
                usage: usage,
                context_tokens: handle.context_tokens,
                context_window: handle.context_window,
                model: Map.get(handle, :turn_model) || Map.get(handle, :asked_model),
                expected: Map.get(handle, :asked_model)
              }}
           ]}

      true ->
        {handle,
         cost ++
           [
             {:event, :turn_failed,
              %{
                reason: failure_reason(message),
                terminal_reason: message["terminal_reason"],
                usage: usage
              }}
           ]}
    end
  end

  defp translate(handle, _message), do: {handle, []}

  @doc """
  A reply's text without the tool calls the model wrote into it as text.

  It happens: the response ends as if a tool were being called
  (`stop_reason: "tool_use"`) but holds no call, only the call's markup at
  the end of the text — `<invoke name="Bash"><parameter name="command">…`.
  Claude Code then asks the model to try again (measured, 2.1.317: a
  synthetic user message, "The previous response failed to produce a valid
  tool call"), and the markup is left in the reply for the user to read.

  Only a run of such calls that reaches the end of the text is taken off,
  and never one inside a code fence: a reply that explains the syntax keeps
  its example.
  """
  def strip_stray_calls(text) when is_binary(text) do
    ~r/<(?:antml:)?invoke name="/
    |> Regex.scan(text, return: :index)
    |> Enum.find_value(text, fn [{at, _len}] ->
      head = binary_part(text, 0, at)
      tail = binary_part(text, at, byte_size(text) - at)

      if only_calls?(tail) and not in_fence?(head),
        do: head |> String.replace(~r/(?:\s*<(?:antml:)?function_calls>)?\s*\z/, "")
    end)
  end

  # Whole calls, then nothing — or one more that was cut short.
  defp only_calls?(tail) do
    rest =
      tail
      |> String.replace(~r/<(?:antml:)?invoke name="[^"\n]*">.*?<\/(?:antml:)?invoke>/s, "")
      |> String.replace(~r/<\/?(?:antml:)?function_calls>/, "")
      |> String.trim()

    # Cut short, it is still a call's opening tag and then its parameters —
    # not a sentence that happens to mention the tag.
    rest == "" or
      Regex.match?(
        ~r/\A<(?:antml:)?invoke name="[^"\n]*">\s*(?:<(?:antml:)?parameter name="[^"\n]*">(?:(?!<(?:antml:)?invoke name=").)*)?\z/s,
        rest
      )
  end

  defp in_fence?(head), do: rem(length(String.split(head, "```")) - 1, 2) == 1

  defp task_kind("local_agent"), do: "agent"
  defp task_kind("local_bash"), do: "shell"
  defp task_kind(type) when is_binary(type), do: type
  defp task_kind(_type), do: "task"

  # Claude Code's words for how a task stands, as three: it ran to its end,
  # it failed, or it was stopped (killed, by the user or with its process).
  defp task_status(status) when status in ["pending", "running", "paused"], do: "running"
  defp task_status("completed"), do: "completed"
  defp task_status("failed"), do: "failed"
  defp task_status(status) when status in ["killed", "stopped"], do: "stopped"
  defp task_status(_status), do: nil

  defp known_task?(handle, id), do: is_map_key(Map.get(handle, :tasks, %{}), id)

  # Whether the Agent call `tool_use_id` is a task now in the background.
  defp background_call?(handle, tool_use_id) do
    Enum.any?(Map.get(handle, :tasks, %{}), fn {_id, task} ->
      task.tool == tool_use_id and task.background
    end)
  end

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  # This turn's share of the process's running total. A smaller total than
  # last seen means a process that started over, so all of it is this turn's.
  defp cost(handle, %{"total_cost_usd" => total}) when is_number(total) do
    seen = Map.get(handle, :cost_seen, 0.0)
    usd = if total >= seen, do: total - seen, else: total
    {Map.put(handle, :cost_seen, total * 1.0), [{:event, :cost, %{usd: usd}}]}
  end

  defp cost(handle, _message), do: {handle, []}

  # `is_error` first: a turn the API gave up on still says `"subtype":
  # "success"`, with the error in `result` and `api_error_status`.
  defp result_ok?(%{"is_error" => true}), do: false
  defp result_ok?(%{"subtype" => "success"}), do: true
  defp result_ok?(_message), do: false

  defp failure_reason(%{"is_error" => true, "result" => text})
       when is_binary(text) and text != "",
       do: text

  defp failure_reason(message), do: message["subtype"] || "unknown"

  @doc """
  How big the prompt of one API call was.

  **Not** computed from `result`, which is the sum over every API call in the
  turn. Measured on a four-step shell task:

      call 1  in=2  cache_read=10112  cache_write=20958  ->  31,072
      call 2  in=2  cache_read=31070  cache_write=  141  ->  31,213
      call 3  in=2  cache_read=31211  cache_write=  359  ->  31,572
      call 4  in=2  cache_read=31570  cache_write=  141  ->  31,713
      call 5  in=2  cache_read=31711  cache_write=  141  ->  31,854
      result  in=10 cache_read=135674 cache_write=21740  -> 157,424

  The conversation was 31,854 tokens the whole time; `result` reports the turn's
  total token traffic, because each tool call re-reads the cached prefix. Showing
  that as "context" told the user they were at 157K when they were at 32K.
  """
  def context_of(usage) do
    Enum.sum(
      for key <- ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"],
          is_integer(usage[key]),
          do: usage[key]
    )
  end

  # `modelUsage` is keyed by model id; there is one entry per model the turn
  # used, and all of them report the same window for a single-model turn.
  defp context_window(message) do
    case message["modelUsage"] do
      usage when is_map(usage) ->
        usage |> Map.values() |> Enum.find_value(fn u -> is_map(u) && u["contextWindow"] end)

      _ ->
        nil
    end
  end

  defp assistant_block(handle, %{"type" => "text", "text" => text}) do
    {block_id, handle} = claim_block(handle, nil)
    {handle, [{:event, :assistant_text, %{block_id: block_id, text: strip_stray_calls(text)}}]}
  end

  defp assistant_block(handle, %{"type" => "thinking"} = block) do
    {block_id, handle} = claim_block(handle, nil)
    {handle, [{:event, :thinking, %{block_id: block_id, text: Map.get(block, "thinking", "")}}]}
  end

  defp assistant_block(handle, %{"type" => "tool_use", "id" => id, "name" => name} = block) do
    {block_id, handle} = claim_block(handle, id)

    # Remembered so the matching tool_result, which only carries the id, can be
    # labelled with the tool that produced it.
    handle = %{handle | tools: Map.put(handle.tools, id, name)}

    # And its input, for a call a virtual employee's permissions refuse: the
    # refusal names only the tool (see the permission_denied clause).
    inputs = Map.get(handle, :inputs, %{})
    inputs = if map_size(inputs) > 50, do: %{}, else: inputs
    handle = Map.put(handle, :inputs, Map.put(inputs, id, Map.get(block, "input", %{})))

    {handle,
     [
       {:event, :tool_use,
        %{id: id, block_id: block_id, name: name, input: Map.get(block, "input", %{})}}
     ]}
  end

  defp assistant_block(handle, _block), do: {handle, []}

  # ── Matching events back to the deltas they supersede ─────────────────────

  defp remember_block(handle, block_id, tool_id) do
    %{handle | pending_blocks: handle.pending_blocks ++ [{block_id, tool_id}]}
  end

  # A tool_use carries an id that the SSE `content_block_start` also carried, so
  # it can be matched exactly. Text and thinking have nothing to match on, so
  # they take the oldest unclaimed block — which is correct because the SSE
  # stream and the `assistant` messages arrive in the same order.
  defp claim_block(handle, tool_id) do
    pending = handle.pending_blocks

    entry =
      (tool_id && Enum.find(pending, fn {_id, tid} -> tid == tool_id end)) ||
        List.first(pending)

    case entry do
      {block_id, _tid} ->
        {block_id, %{handle | pending_blocks: List.delete(pending, entry)}}

      nil ->
        # No `content_block_start` was seen for this block. Should not happen
        # with --include-partial-messages; a synthetic id keeps the event
        # renderable and simply matches no placeholder.
        {"#{handle.message_id || "m?"}.unstreamed", handle}
    end
  end

  # ── SSE passthrough ───────────────────────────────────────────────────────
  #
  # `--include-partial-messages` wraps the raw Anthropic SSE events, which is
  # the same shape the client delta protocol was built around, so this layer is
  # almost a rename.

  defp stream_event(handle, %{
         "type" => "content_block_start",
         "index" => index,
         "content_block" => %{"type" => "tool_use", "id" => id, "name" => name}
       }) do
    block_id = block_id(handle, index)

    {remember_block(handle, block_id, id),
     [{:delta, %{block_id: block_id, type: :tool_use_start, name: name, id: id}}]}
  end

  defp stream_event(handle, %{
         "type" => "content_block_start",
         "index" => index,
         "content_block" => %{"type" => type}
       }) do
    block_id = block_id(handle, index)

    {remember_block(handle, block_id, nil),
     [{:delta, %{block_id: block_id, type: :block_start, block_type: atomize(type)}}]}
  end

  defp stream_event(handle, %{
         "type" => "content_block_delta",
         "index" => index,
         "delta" => %{"type" => "text_delta", "text" => text}
       }) do
    {handle, [{:delta, %{block_id: block_id(handle, index), type: :text, chunk: text}}]}
  end

  defp stream_event(handle, %{
         "type" => "content_block_delta",
         "index" => index,
         "delta" => %{"type" => "thinking_delta", "thinking" => text}
       }) do
    {handle, [{:delta, %{block_id: block_id(handle, index), type: :thinking, chunk: text}}]}
  end

  defp stream_event(handle, %{"type" => "content_block_stop", "index" => index}) do
    {handle, [{:delta, %{block_id: block_id(handle, index), type: :block_end}}]}
  end

  # `input_json_delta` and `signature_delta` are dropped on purpose: the
  # authoritative version arrives in the `assistant` message, and a client has
  # nothing useful to do with half a JSON argument list.
  defp stream_event(handle, _event), do: {handle, []}

  # Block types are the API's to add to (`redacted_thinking`,
  # `server_tool_use`, …). An unknown one stays a string: it reaches the client
  # as the same JSON either way, and an atom per new name would never be freed.
  defp atomize("text"), do: :text
  defp atomize("thinking"), do: :thinking
  defp atomize("tool_use"), do: :tool_use
  defp atomize(other), do: other

  # A screenshot the model read is saved beside the transcript and named in
  # the event, so the page can show it; `output` keeps saying `[image]`.
  defp with_images(payload, handle, %{"content" => blocks}) when is_list(blocks) do
    case Loom.Agent.Shots.save_all(Map.get(handle, :loom_id), blocks) do
      [] -> payload
      images -> Map.put(payload, :images, images)
    end
  end

  defp with_images(payload, _handle, _block), do: payload

  defp describe(content) when is_binary(content), do: content

  defp describe(blocks) when is_list(blocks) do
    Enum.map_join(blocks, "\n", fn
      %{"type" => "text", "text" => text} -> text
      %{"type" => "image"} -> "[image]"
      other -> "[#{other["type"] || "block"}]"
    end)
  end

  defp describe(other), do: inspect(other)

  # ── Processes ─────────────────────────────────────────────────────────────

  @doc false
  # Public only so a test can assert the orphan behaviour this exists to prevent.
  def kill_tree(nil), do: :ok

  def kill_tree(os_pid) do
    # Snapshot first: killing the parent reparents the children and loses the
    # relationship, which is exactly how the 224 MB runtime gets orphaned.
    pids = [os_pid | descendants(os_pid)]
    Enum.each(pids, &kill/1)

    Process.sleep(@reap_grace_ms)

    case Enum.filter(pids, &alive?/1) do
      [] -> :ok
      survivors -> Logger.warning("ClaudeCode: processes survived SIGKILL: #{inspect(survivors)}")
    end

    :ok
  end

  defp descendants(os_pid) do
    case cmd("pgrep", ["-P", to_string(os_pid)]) do
      {:ok, output} ->
        children =
          output
          |> String.split(~r/\s+/, trim: true)
          |> Enum.flat_map(fn raw ->
            case Integer.parse(raw) do
              {pid, ""} -> [pid]
              _ -> []
            end
          end)

        children ++ Enum.flat_map(children, &descendants/1)

      :error ->
        []
    end
  end

  defp kill(os_pid), do: cmd("kill", ["-KILL", to_string(os_pid)])

  defp alive?(os_pid) do
    match?({:ok, _}, cmd("kill", ["-0", to_string(os_pid)]))
  end

  defp cmd(binary, args) do
    case System.cmd(binary, args, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      _ -> :error
    end
  rescue
    # A missing `pgrep`/`kill` must not take the session down with it; the
    # consequence is a leaked process, which the warning above will surface.
    ErlangError -> :error
  end

  # ── Misc ──────────────────────────────────────────────────────────────────

  defp executable do
    configured = Application.get_env(:loom, Loom.Agent, [])[:claude_cli] || "claude"

    case System.find_executable(configured) do
      nil -> {:error, "could not find the `#{configured}` executable on PATH"}
      path -> {:ok, path}
    end
  end

  defp default_cwd do
    Application.get_env(:loom, Loom.Agent, [])[:workspace] || System.user_home!()
  end

  @doc """
  Identity of one content block, stable between its deltas and its event.

  Qualified by the **API call's** message id, not by the turn. One agentic turn
  makes an API call per tool round and the SSE `index` restarts at 0 in each, so
  a per-turn qualifier made call 2's first block collide with call 1's — the
  second answer streamed into the first one's placeholder, which is what
  produced doubled text mid-turn.
  """
  def block_id(%{message_id: nil}, index), do: "m?.#{index}"
  def block_id(%{message_id: id}, index), do: "#{id}.#{index}"

  # Claude Code requires a syntactically valid v4 UUID for --session-id, and
  # rejects anything else. Not worth a dependency.
  defp uuid4 do
    <<head::48, _::4, mid::12, _::2, tail::62>> = :crypto.strong_rand_bytes(16)

    <<head::48, 4::4, mid::12, 2::2, tail::62>>
    |> Base.encode16(case: :lower)
    |> hyphenate()
  end

  defp hyphenate(<<a::binary-8, b::binary-4, c::binary-4, d::binary-4, e::binary-12>>) do
    "#{a}-#{b}-#{c}-#{d}-#{e}"
  end
end
