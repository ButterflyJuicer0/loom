defmodule Loom.Agent.Codex.ServerTest do
  @moduledoc """
  The degraded path: what happens to callers when there is no app-server.

  This is the state a machine without `codex` installed boots into, and the one
  every session passes through while the server is being respawned. It has to be
  a clear answer rather than a timeout — a 60-second hang with no explanation is
  how a background agent comes to look broken.
  """
  use ExUnit.Case, async: false

  alias Loom.Agent.Codex.Server

  # The application already runs the server; under test it is configured with
  # `spawn: false` (`config/test.exs`), so no real app-server exists. That is
  # exactly the degraded state these tests are about.
  setup do
    {:ok, server: Process.whereis(Server)}
  end

  test "it is part of the application, not started on demand", %{server: pid} do
    assert is_pid(pid), "Codex.Server should be running for the whole node"
  end

  test "reports itself unavailable rather than pretending" do
    refute Server.available?()
  end

  test "every call is refused immediately, not left to time out" do
    assert Server.start_thread(cwd: "/tmp") == {:error, :server_down}
    assert Server.resume_thread("some-thread") == {:error, :server_down}
    assert Server.start_turn("some-thread", "hello") == {:error, :server_down}
    assert Server.interrupt("some-thread", "some-turn") == {:error, :server_down}
  end

  test "releasing a thread is still safe with no server" do
    # Teardown runs on paths where the server may already be gone; it must not
    # crash the session that is shutting down.
    assert Server.release("some-thread") == :ok
  end

  test "the backend turns server_down into something a user can read" do
    assert {:error, reason} = Loom.Agent.Backend.Codex.start("a_1", %{})
    assert reason == "the codex app-server stopped"
  end

  test "it stays alive while unavailable", %{server: pid} do
    # The whole reason respawning happens inside the process: a crash-looping
    # child would take the application down with it.
    assert Server.start_thread(cwd: "/tmp") == {:error, :server_down}
    Process.sleep(50)
    assert Process.alive?(pid)
  end

  describe "a thread's access and environment" do
    test "the session id reaches the thread's shell commands" do
      params = Server.access(env: %{"LOOM_SESSION_ID" => "a_1"})
      assert params["sandbox"] == "danger-full-access"
      assert params["config"]["shell_environment_policy"] == %{"set" => %{"LOOM_SESSION_ID" => "a_1"}}
    end

    test "an incognito thread keeps its sandbox alongside it" do
      params = Server.access(writable_roots: ["/out"], env: %{"LOOM_SESSION_ID" => "a_1"})
      assert params["sandbox"] == "workspace-write"
      assert params["config"]["sandbox_workspace_write"]["writable_roots"] == ["/out"]
      assert params["config"]["shell_environment_policy"]["set"]["LOOM_SESSION_ID"] == "a_1"
    end

    test "without one, nothing is added" do
      refute Map.has_key?(Server.access([]), "config")
    end
  end

  test "a missing codex is logged once, not on every retry" do
    import ExUnit.CaptureLog

    log =
      capture_log(fn ->
        {:ok, pid} = GenServer.start(Server, exe: "zj-no-such-codex-binary")
        _ = :sys.get_state(pid)
        send(pid, :retry_boot)
        send(pid, :retry_boot)
        _ = :sys.get_state(pid)
        GenServer.stop(pid)
      end)

    assert length(String.split(log, "cannot start")) == 2
  end

  test "a server that never booted says why" do
    {:ok, pid} =
      ExUnit.CaptureLog.with_log(fn ->
        {:ok, pid} = GenServer.start(Server, exe: "zj-no-such-codex-binary")
        _ = :sys.get_state(pid)
        {:ok, pid}
      end)
      |> elem(0)

    assert GenServer.call(pid, :boot_error) == "not found on PATH"
    GenServer.stop(pid)
    # The application's own server (spawn: false) never tried, so it has none.
    assert Server.boot_error() == nil
  end

  test "a Codex session that cannot start leaves no folder behind" do
    id = "a_nocodex_#{System.unique_integer([:positive])}"
    assert {:error, _} = Loom.Agent.start_session(id, backend: :codex)
    refute File.exists?(Loom.Agent.Store.session_dir(id))
  end
end
