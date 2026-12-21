defmodule Loom.Agent.Bootstrap do
  @moduledoc """
  Brings every persisted session's process back up at boot.

  Startup reads only the headers, which is cheap, and starts a process for each
  session. Each one reattaches to its backend conversation — `--resume` for
  Claude Code, `thread/resume` for Codex — so a session is usable the moment the
  node is up, without waiting for a client.

  A session that was mid-turn comes back `:interrupted` rather than resuming:
  the turn belonged to a child process that died with the node. See
  `Loom.Agent.Session`.

  Restoring every session eagerly costs little: the transcript is capped and no
  conversation history is held in memory any more. The one real cost is on the
  Codex side, where each session claims its thread's writer lock — which is also
  what clears a lock left stale by an unclean shutdown.

  Runs from `handle_continue/2` so a slow disk cannot hold up the supervision
  tree, and failures are logged per session rather than taking the node down —
  one unreadable session directory must not stop the others from coming back.

  It then stays up watching `Loom.Agent.SessionSupervisor`. If that supervisor
  gives up (too many of its sessions crashing at once: on a dev node, every
  running session hitting a module mid-recompile did it on 2026-12-21) the
  application restarts it empty, and every session would be gone from the
  sidebar until the next boot although all of them are still on disk. So when
  it goes down, this waits for the new one and restores every session again.
  """
  use GenServer, restart: :transient

  require Logger

  alias Loom.Agent
  alias Loom.Agent.Store

  @supervisor Loom.Agent.SessionSupervisor

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    if Keyword.get(opts, :enabled, true) do
      {:ok, %{watch: nil}, {:continue, :restore}}
    else
      :ignore
    end
  end

  @impl true
  def handle_continue(:restore, state) do
    # Watched before restoring, so a collapse during the restore is not missed.
    state = watch(state)
    restore()
    {:noreply, state}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{watch: ref} = state) do
    Logger.warning(
      "Loom.Agent.SessionSupervisor went down (#{inspect(reason)}); restoring the sessions"
    )

    {:noreply, %{state | watch: nil}, {:continue, :restore}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # The application restarts the supervisor straight away, but the :DOWN can
  # arrive before the new one has registered its name.
  defp watch(state, tries \\ 100) do
    case Process.whereis(@supervisor) do
      pid when is_pid(pid) ->
        %{state | watch: Process.monitor(pid)}

      nil when tries > 0 ->
        Process.sleep(50)
        watch(state, tries - 1)

      nil ->
        raise "#{inspect(@supervisor)} did not come back"
    end
  end

  # The supervisor can go down in the middle of a restore. The call into it
  # then exits; this restore stops there, and the :DOWN starts the next one.
  defp start(id) do
    Agent.start_session(id, restore: true)
  catch
    :exit, reason -> {:error, {:supervisor_down, reason}}
  end

  defp restore do
    # Sessions used to live in the release's `priv/`. One-time, copy-only, and
    # a no-op once `~/.loom/sessions` exists.
    Store.migrate_legacy()

    metas = Store.list_metas()

    restored =
      Enum.reduce_while(metas, 0, fn meta, restored ->
        case start(meta[:id]) do
          {:ok, _pid} ->
            {:cont, restored + 1}

          {:error, {:supervisor_down, _}} ->
            Logger.warning("Loom.Agent: the session supervisor went down mid-restore")
            {:halt, restored}

          {:error, reason} ->
            Logger.warning("Loom.Agent cannot restore #{meta[:id]}: #{inspect(reason)}")
            {:cont, restored}
        end
      end)

    if metas != [] do
      Logger.info("Loom.Agent restored #{restored}/#{length(metas)} session(s)")
    end
  end
end
