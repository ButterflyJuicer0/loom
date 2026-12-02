defmodule LoomWeb.AgentChannel do
  @moduledoc """
  One channel per *attachment* to an agent session, not per session — several
  devices join `agent:<id>` at once and all of them both receive and send.

  Client → server:
    - "submit"    : %{"text" => _, "client_msg_id" => _, "files" => [%{"path" => _}],
                      "refs" => [%{"id" => _}]}
    - "interrupt" : %{}
    - "background" : %{"tool_use_id" => _} (or none: every foreground task)
    - "stop_task" : %{"task_id" => _}

  Server → client:
    - "event" : one transcript event, `%{seq:, at:, kind:, payload:}`
    - "btw"   : the side questions' list, or a chunk of an answer (`Loom.Agent.Btw`)

  Join replies with everything after the client's `since_seq`, so a phone
  opening cold passes 0 and gets the transcript, while a laptop reconnecting
  passes its last seq and gets only the gap.

  Nothing here holds session state: the `Loom.Agent.Session` process owns it and
  broadcasts on PubSub, so a channel crash or a closed tab costs nothing.
  """
  use Phoenix.Channel

  alias Loom.Agent

  @impl true
  def join("agent:" <> id, params, socket) do
    if Agent.exists?(id) do
      since_seq = params |> Map.get("since_seq", 0) |> normalize_seq()
      device = Map.get(params, "device", "unknown")

      {:ok, snapshot} = Agent.attach(id, since_seq)

      # No `Phoenix.PubSub.subscribe/2` here: `Phoenix.Channel.Server` already
      # subscribed this process to `"agent:<id>"` on the endpoint's PubSub
      # before `join/3` ran, and the session broadcasts on exactly that topic.
      # Subscribing again put two entries in the registry for one process, so
      # every broadcast was delivered twice. Events survived it — the client
      # drops any `seq` it has already seen — but deltas are appended, so the
      # doubling interleaved streamed text with itself.
      #
      # That subscription being in place *before* the snapshot is a feature: an
      # event emitted in between arrives as a broadcast the client then ignores
      # by seq, which is strictly better than a gap.
      {:ok, snapshot, socket |> assign(:session_id, id) |> assign(:device, device)}
    else
      {:error, %{reason: "unknown_session"}}
    end
  end

  @impl true
  def handle_in("submit", %{"text" => text} = params, socket) when is_binary(text) do
    case Agent.submit(socket.assigns.session_id, text,
           origin: socket.assigns.device,
           client_msg_id: Map.get(params, "client_msg_id"),
           files: file_paths(params),
           # Mid-turn, the chat's messages wait for the turn by default;
           # "steer" puts one straight into it.
           mode: if(params["mode"] == "steer", do: :steer, else: :queue),
           refs: ref_ids(params)
         ) do
      {:ok, disposition} ->
        # The user wrote here: what the bell had open for this session is answered.
        Loom.Notices.replied(socket.assigns.session_id)
        {:reply, {:ok, %{status: disposition}}, socket}

      {:error, reason} ->
        {:reply, {:error, %{reason: inspect(reason)}}, socket}
    end
  end

  def handle_in("submit", _params, socket) do
    {:reply, {:error, %{reason: "submit requires a `text` string"}}, socket}
  end

  def handle_in("interrupt", _params, socket) do
    # Queued messages survive an interrupt on purpose: stopping the agent must
    # not immediately start something else. The user continues by typing, which
    # sends the parked messages along with the new one.
    case Agent.interrupt(socket.assigns.session_id) do
      :ok -> {:reply, :ok, socket}
      {:error, reason} -> {:reply, {:error, %{reason: inspect(reason)}}, socket}
    end
  end

  # What the turn is waiting on — a subagent, a command — sent on without it:
  # one tool call's task, or with no id every one. See `Loom.Agent.Session.background/2`.
  def handle_in("background", params, socket) do
    case Agent.background(socket.assigns.session_id, params["tool_use_id"]) do
      :ok -> {:reply, :ok, socket}
      {:error, reason} -> {:reply, {:error, %{reason: reason_text(reason)}}, socket}
    end
  end

  def handle_in("stop_task", %{"task_id" => task_id}, socket) do
    case Agent.stop_task(socket.assigns.session_id, task_id) do
      :ok -> {:reply, :ok, socket}
      {:error, reason} -> {:reply, {:error, %{reason: reason_text(reason)}}, socket}
    end
  end

  def handle_in("steer_queued", _params, socket) do
    case Agent.steer_queued(socket.assigns.session_id) do
      :ok -> {:reply, :ok, socket}
      {:error, reason} -> {:reply, {:error, %{reason: inspect(reason)}}, socket}
    end
  end

  # The last turn taken back: the user's last message and what followed it.
  # See `Loom.Agent.Session.withdraw/1`. The reply carries the message taken
  # back (`text`, `files`), to this client only: it puts it in its composer.
  def handle_in("withdraw", _params, socket) do
    case Agent.withdraw(socket.assigns.session_id) do
      {:ok, message} -> {:reply, {:ok, %{message: message}}, socket}
      {:error, reason} -> {:reply, {:error, %{reason: reason_text(reason)}}, socket}
    end
  end

  def handle_in("drop_queued", %{"index" => index}, socket) when is_integer(index) do
    case Agent.drop_queued(socket.assigns.session_id, index) do
      :ok -> {:reply, :ok, socket}
      {:error, reason} -> {:reply, {:error, %{reason: to_string(reason)}}, socket}
    end
  end

  def handle_in("rename", %{"title" => title}, socket) when is_binary(title) do
    case Agent.rename(socket.assigns.session_id, title) do
      :ok -> {:reply, :ok, socket}
      {:error, reason} -> {:reply, {:error, %{reason: to_string(reason)}}, socket}
    end
  end

  @impl true
  def handle_info({:agent_event, _id, event}, socket) do
    push(socket, "event", event)
    {:noreply, socket}
  end

  # Transient streaming chunks. No `seq`, not persisted, never replayed: a
  # client appends them to the placeholder named by `block_id` and throws the
  # buffer away when the authoritative event for that `block_id` arrives (or on
  # reconnect). That is what makes a dropped stream cost nothing.
  def handle_info({:agent_delta, _id, delta}, socket) do
    push(socket, "delta", delta)
    {:noreply, socket}
  end

  # The composer's draft, written from some device; see `Loom.Agent.Draft`.
  def handle_info({:agent_draft, _id, draft}, socket) do
    push(socket, "draft", draft)
    {:noreply, socket}
  end

  # A side question's list, or a chunk of its answer; see `Loom.Agent.Btw`.
  def handle_info({:agent_btw, _id, payload}, socket) do
    push(socket, "btw", payload)
    {:noreply, socket}
  end

  defp reason_text(reason) when is_binary(reason), do: reason
  defp reason_text(:unsupported), do: "this session's agent has no tasks"
  defp reason_text(reason), do: inspect(reason)

  defp normalize_seq(seq) when is_integer(seq) and seq >= 0, do: seq
  defp normalize_seq(_), do: 0

  # Attachments arrive as the objects `POST /api/agents/:id/files` returned, but
  # only the path is trusted input to anything — and the session checks even
  # that against its own files directory before the model hears about it.
  defp file_paths(%{"files" => files}) when is_list(files) do
    Enum.flat_map(files, fn
      %{"path" => path} when is_binary(path) -> [path]
      path when is_binary(path) -> [path]
      _ -> []
    end)
  end

  defp file_paths(_params), do: []

  # Earlier sessions picked from the + menu, by id; `Loom.Agent.Refs` checks them.
  defp ref_ids(%{"refs" => refs}) when is_list(refs) do
    Enum.flat_map(refs, fn
      %{"id" => id} when is_binary(id) -> [id]
      id when is_binary(id) -> [id]
      _ -> []
    end)
  end

  defp ref_ids(_params), do: []
end
