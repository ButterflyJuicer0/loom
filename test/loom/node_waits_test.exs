defmodule Loom.NodeWaitsTest do
  @moduledoc """
  A session waiting for an offline device (`Loom.NodeWaits`): told when it
  connects, once; told when the wait runs out; kept across a restart.
  """
  # Not async: `{:node_online, id}` goes out on the one "nodes" topic.
  use ExUnit.Case, async: false

  alias Loom.{Nodes, NodeWaits}

  setup do
    dir = Path.join(System.tmp_dir!(), "node-waits-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    nodes =
      start_supervised!(
        {Nodes,
         name: :"nodes_#{System.unique_integer([:positive])}",
         path: Path.join(dir, "nodes.json"),
         cli_path: Path.join(dir, "cli.json")}
      )

    {:ok, dir: dir, nodes: nodes}
  end

  defp start_waits(ctx, opts \\ []) do
    test = self()

    opts =
      Keyword.merge(
        [
          name: :"waits_#{System.unique_integer([:positive])}",
          path: Path.join(ctx.dir, "node-waits.json"),
          nodes: ctx.nodes,
          submit: fn session, display, prompt ->
            send(test, {:told, session, display, prompt})
            {:ok, :started}
          end
        ],
        opts
      )

    start_supervised!({NodeWaits, opts}, id: opts[:name])
  end

  defp device(ctx, name) do
    {:ok, node, _code} = Nodes.create(name, nil, ctx.nodes)
    node
  end

  defp connect(ctx, node) do
    pid = spawn(fn -> Process.sleep(:infinity) end)
    {:ok, _} = Nodes.connected(node.id, pid, %{"os" => "darwin"}, ctx.nodes)
    pid
  end

  test "the session is told when the device connects, once, with its note", ctx do
    waits = start_waits(ctx)
    mac = device(ctx, "mac")

    assert {:ok, :waiting, until} = NodeWaits.wait("a_one", "Mac", "  run build.sh next ", waits)
    assert until > System.system_time(:millisecond)
    assert [%{session: "a_one", name: "mac", note: "run build.sh next"}] = NodeWaits.list(waits)

    pid = connect(ctx, mac)
    assert_receive {:told, "a_one", display, prompt}
    assert display =~ "mac"
    assert display =~ "run build.sh next"
    assert prompt =~ "online again"
    assert prompt =~ "not written by the user"
    assert NodeWaits.list(waits) == []

    # It drops and comes back: nobody is waiting any more.
    Process.exit(pid, :kill)
    connect(ctx, mac)
    refute_receive {:told, _, _, _}, 100
  end

  test "only the sessions waiting on that device are told", ctx do
    waits = start_waits(ctx)
    mac = device(ctx, "mac")
    _pc = device(ctx, "pc")

    {:ok, :waiting, _} = NodeWaits.wait("a_mac1", "mac", nil, waits)
    {:ok, :waiting, _} = NodeWaits.wait("a_mac2", "mac", nil, waits)
    {:ok, :waiting, _} = NodeWaits.wait("a_pc", "pc", nil, waits)

    connect(ctx, mac)
    assert_receive {:told, "a_mac1", _, _}
    assert_receive {:told, "a_mac2", _, _}
    refute_receive {:told, "a_pc", _, _}, 100
    assert [%{session: "a_pc"}] = NodeWaits.list(waits)
  end

  test "a device already online, or not registered, keeps nothing", ctx do
    waits = start_waits(ctx)
    connect(ctx, device(ctx, "mac"))

    assert {:ok, :online} = NodeWaits.wait("a_one", "mac", nil, waits)
    assert :unknown = NodeWaits.wait("a_one", "nope", nil, waits)
    assert NodeWaits.list(waits) == []
  end

  test "asking again replaces the note; cancel drops the wait", ctx do
    waits = start_waits(ctx)
    mac = device(ctx, "mac")

    {:ok, :waiting, _} = NodeWaits.wait("a_one", "mac", "first", waits)
    {:ok, :waiting, _} = NodeWaits.wait("a_one", "mac", "second", waits)
    assert [%{note: "second"}] = NodeWaits.list(waits)

    assert :ok = NodeWaits.cancel("a_one", "MAC", waits)
    assert NodeWaits.list(waits) == []
    connect(ctx, mac)
    refute_receive {:told, _, _, _}, 100
  end

  test "a wait that runs out says so", ctx do
    waits = start_waits(ctx, ttl: 0, sweep: 20)
    device(ctx, "mac")

    {:ok, :waiting, _} = NodeWaits.wait("a_one", "mac", "the deck", waits)
    assert_receive {:told, "a_one", display, prompt}, 500
    assert display =~ "不再等"
    assert prompt =~ "stopped waiting"
    assert prompt =~ "the deck"
    assert NodeWaits.list(waits) == []
  end

  test "waits survive a restart, and a device back in the meantime is caught", ctx do
    waits = start_waits(ctx, name: :waits_restart)
    mac = device(ctx, "mac")
    device(ctx, "pc")
    {:ok, :waiting, _} = NodeWaits.wait("a_mac", "mac", nil, waits)
    {:ok, :waiting, _} = NodeWaits.wait("a_pc", "pc", nil, waits)

    stop_supervised!(:waits_restart)
    connect(ctx, mac)
    refute_receive {:told, _, _, _}, 50

    waits = start_waits(ctx, name: :waits_restart)
    assert_receive {:told, "a_mac", _, _}
    assert [%{session: "a_pc", name: "pc"}] = NodeWaits.list(waits)
  end
end
