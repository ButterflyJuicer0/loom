defmodule Loom.NodeWaits do
  @moduledoc """
  Sessions waiting for a device to come back online (`loom-node wait`).

  An agent that needs a device which is offline — a Mac asleep — used to poll
  `loom-node list` from a background command, which ran into that command's
  time limit long before the device returned, and the user had to go and say
  "it is back" in each session. A wait is the other way round: the session
  says which device it needs and ends its turn; this process hears the device
  connect (`{:node_online, id}` on `"nodes"`, from `Loom.Nodes`) and writes a
  message into the session, which carries on from there.

  A wait is one per session and device — asking again replaces the note — and
  lasts `@ttl`. One that runs out is told so too, so the session does not sit
  on a promise nobody will keep. Waits are kept in `node-waits.json` beside
  the device registry, so a restart of Loom does not drop them; a device that
  reconnected while Loom was down is caught by the sweep at boot.

  The message goes in with `mode: :queue`: a session mid-turn finishes what it
  is doing first.
  """
  use GenServer

  require Logger

  alias Loom.Nodes

  @name __MODULE__
  @ttl :timer.hours(24)
  @sweep :timer.minutes(1)
  @max_note 500

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, @name))
  end

  @doc """
  Have `session` told when the device called `name` is online. `{:ok, :online}`
  if it already is (nothing is kept), `{:ok, :waiting, until_ms}` otherwise, or
  `:unknown` for a device that is not registered.
  """
  def wait(session, name, note \\ nil, server \\ @name)
      when is_binary(session) and is_binary(name),
      do: GenServer.call(server, {:wait, session, name, note})

  @doc "Stop waiting. `:ok` whether or not there was a wait."
  def cancel(session, name, server \\ @name), do: GenServer.call(server, {:cancel, session, name})

  @doc "The waits still open, oldest first."
  def list(server \\ @name), do: GenServer.call(server, :list)

  @doc "Where the waits are kept."
  def path do
    dir = Application.get_env(:loom, Nodes, [])[:dir] || Loom.Agent.Store.home()
    Path.join(dir, "node-waits.json")
  end

  # ── GenServer ───────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    state = %{
      path: Keyword.get(opts, :path, path()),
      nodes: Keyword.get(opts, :nodes, Nodes),
      submit: Keyword.get(opts, :submit, &submit/3),
      ttl: Keyword.get(opts, :ttl, @ttl),
      sweep: Keyword.get(opts, :sweep, @sweep),
      waits: []
    }

    Phoenix.PubSub.subscribe(Loom.PubSub, "nodes")
    Process.send_after(self(), :sweep, state.sweep)
    {:ok, %{state | waits: load(state.path)}, {:continue, :catch_up}}
  end

  # Devices that came back while this process was not listening.
  @impl true
  def handle_continue(:catch_up, state) do
    online = for %{online: true, id: id} <- safe_list(state.nodes), do: id
    {:noreply, Enum.reduce(online, state, &fire/2)}
  end

  @impl true
  def handle_call({:wait, session, name, note}, _from, state) do
    case Nodes.lookup(name, state.nodes) do
      :unknown ->
        {:reply, :unknown, state}

      {:ok, _pid} ->
        {:reply, {:ok, :online}, state}

      {:offline, node} ->
        wait = %{
          session: session,
          node: node.id,
          name: node.name,
          note: clean(note),
          until: now() + state.ttl
        }

        waits = Enum.reject(state.waits, &same?(&1, session, node.id)) ++ [wait]
        {:reply, {:ok, :waiting, wait.until}, save(%{state | waits: waits})}
    end
  end

  def handle_call({:cancel, session, name}, _from, state) do
    waits =
      Enum.reject(
        state.waits,
        &(&1.session == session and String.downcase(&1.name) == String.downcase(name))
      )

    state = if waits == state.waits, do: state, else: save(%{state | waits: waits})
    {:reply, :ok, state}
  end

  def handle_call(:list, _from, state), do: {:reply, state.waits, state}

  @impl true
  def handle_info({:node_online, id}, state), do: {:noreply, fire(id, state)}

  def handle_info(:sweep, state) do
    Process.send_after(self(), :sweep, state.sweep)
    now = now()
    {expired, waits} = Enum.split_with(state.waits, &(&1.until <= now))

    for w <- expired do
      tell(state, w, "⏳ 设备 #{w.name} 一直没有上线，不再等了。", """
      [Loom: this session asked to be told when the device "#{w.name}" came online \
      (`loom-node wait`). It has not come online in the time a wait lasts, and Loom has \
      stopped waiting. Not written by the user. Do what can be done without the device, \
      and tell the user what is left for when it is back.]#{note(w)}\
      """)
    end

    state = if expired == [], do: state, else: save(%{state | waits: waits})
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # ── Internals ───────────────────────────────────────────────────────────

  defp fire(node_id, state) do
    {due, waits} = Enum.split_with(state.waits, &(&1.node == node_id))

    for w <- due do
      tell(state, w, "🔌 设备 #{w.name} 已上线。" <> shown_note(w), """
      [Loom: the device "#{w.name}" is online again. This session asked to be told \
      (`loom-node wait`); this message is from Loom, not written by the user. Carry on \
      with what was waiting for the device.]#{note(w)}\
      """)
    end

    if due == [], do: state, else: save(%{state | waits: waits})
  end

  defp tell(state, wait, display, prompt) do
    case state.submit.(wait.session, display, prompt) do
      {:ok, _how} -> :ok
      other -> Logger.warning("node wait: could not tell #{wait.session}: #{inspect(other)}")
    end
  end

  defp submit(session, display, prompt) do
    if Loom.Agent.exists?(session),
      do: Loom.Agent.submit(session, display, origin: "node", mode: :queue, prompt: prompt),
      else: {:error, :no_session}
  catch
    :exit, reason -> {:error, reason}
  end

  defp note(%{note: nil}), do: ""
  defp note(%{note: note}), do: "\n\nThe note left with the wait: " <> note

  defp shown_note(%{note: nil}), do: ""
  defp shown_note(%{note: note}), do: "\n\n" <> note

  defp same?(wait, session, node), do: wait.session == session and wait.node == node

  defp clean(note) when is_binary(note) do
    case note |> String.trim() |> String.slice(0, @max_note) do
      "" -> nil
      note -> note
    end
  end

  defp clean(_), do: nil

  defp safe_list(nodes) do
    Nodes.list(nodes)
  catch
    :exit, _ -> []
  end

  defp now, do: System.system_time(:millisecond)

  defp load(path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{"waits" => waits}} when is_list(waits) <- Jason.decode(body) do
      for %{"session" => s, "node" => n, "name" => name, "until" => u} = w <- waits,
          is_binary(s) and is_binary(n) and is_binary(name) and is_integer(u),
          do: %{session: s, node: n, name: name, note: clean(w["note"]), until: u}
    else
      _ -> []
    end
  end

  defp save(state) do
    File.mkdir_p!(Path.dirname(state.path))
    tmp = state.path <> ".tmp"
    File.write!(tmp, Jason.encode_to_iodata!(%{waits: state.waits}))
    File.rename!(tmp, state.path)
    state
  end
end
