defmodule Website.SharedLimitsTest do
  # Takes every slot of the site's gate, so nothing else may run meanwhile.
  use DemoWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  # Closing a page mid-run logs that its task was killed.
  @moduletag :capture_log

  alias Website.GcSession
  alias Website.LuaSandbox
  alias Website.RunGate

  defp take_every_slot do
    test = self()

    for slot <- 1..RunGate.limits().slots do
      pid =
        spawn(fn ->
          send(test, {:held, RunGate.acquire({:test, slot})})
          Process.sleep(:infinity)
        end)

      on_exit(fn -> Process.exit(pid, :kill) end)
      assert_receive {:held, :ok}, 5_000
      pid
    end
  end

  # As many runs of `key` as may wait, so that its next is turned away at once.
  defp fill_places(key) do
    for _ <- 1..RunGate.limits().max_waiting_per_key do
      pid = spawn(fn -> RunGate.acquire(key) end)
      on_exit(fn -> Process.exit(pid, :kill) end)
    end

    wait_until(fn -> waiting() == RunGate.limits().max_waiting_per_key end)
  end

  defp free(holders), do: Enum.each(holders, &Process.exit(&1, :kill))

  defp waiting, do: length(:sys.get_state(RunGate).waiting)

  defp wait_until(check, tries \\ 1_000) do
    cond do
      check.() -> :ok
      tries == 0 -> flunk("condition not met")
      true -> Process.sleep(5) && wait_until(check, tries - 1)
    end
  end

  defp submit(view, "/memory", source),
    do: view |> form("#memory-form", %{source: source}) |> render_submit()

  defp submit(view, _path, source), do: render_submit(view, "run", %{"source" => source})

  test "a script is turned away when its visitor has no place left to wait" do
    take_every_slot()
    fill_places("visitor")

    assert %{status: :error, error: error} = LuaSandbox.run("return 1", "visitor")
    assert error =~ "busy"
  end

  test "a script says when it waits and when it starts" do
    holders = take_every_slot()
    test = self()

    task =
      Task.async(fn -> LuaSandbox.run("return 40 + 2", "visitor", notify: {test, :run}) end)

    assert_receive {:lua_queued, :run}
    refute_received {:lua_started, :run}

    free(holders)
    assert_receive {:lua_started, :run}, 5_000
    assert %{status: :ok, returns: ["42"]} = Task.await(task)
  end

  test "a memory page session is turned away too, and keeps its state" do
    {:ok, pid} = GcSession.start(address: "turned-away")
    take_every_slot()
    fill_places("turned-away")

    GcSession.run(pid, "a = {}", 1, false)

    assert_receive {:gc_session, ^pid, :busy}, 5_000
    assert Process.alive?(pid)
    GcSession.stop(pid)
  end

  test "a memory page session says when it waits and when it starts" do
    {:ok, pid} = GcSession.start(address: "patient")
    holders = take_every_slot()

    GcSession.run(pid, "a = {}", 1, false)
    assert_receive {:gc_session, ^pid, :queued}

    free(holders)
    assert_receive {:gc_session, ^pid, :started}, 5_000
    GcSession.stop(pid)
  end

  test "a memory page session stops waiting when its page ends" do
    test = self()

    owner =
      spawn(fn ->
        {:ok, pid} = GcSession.start(address: "gone")
        send(test, {:session, pid})
        receive do: (:run -> GcSession.run(pid, "a = {}", 1, false))
        Process.sleep(:infinity)
      end)

    assert_receive {:session, pid}
    ref = Process.monitor(pid)
    take_every_slot()
    send(owner, :run)
    wait_until(fn -> waiting() == 1 end)

    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 5_000
    assert waiting() == 0
  end

  for path <- ["/playground/hello", "/tour", "/memory"] do
    test "#{path} shows that a run is waiting, then what it did", %{conn: conn} do
      {:ok, view, _html} = live(conn, unquote(path), on_error: :warn)
      holders = take_every_slot()

      # What the run prints is not in its source, so only its output can match.
      submit(view, unquote(path), ~S|print("ran " .. 6 * 7)|)
      wait_until(fn -> render(view) =~ "Waiting for a free slot" end)

      free(holders)
      wait_until(fn -> render(view) =~ "ran 42" end)
      refute render(view) =~ "Waiting for a free slot"
    end

    test "#{path} leaves the queue when the page is closed", %{conn: conn} do
      {:ok, view, _html} = live(conn, unquote(path), on_error: :warn)
      take_every_slot()

      submit(view, unquote(path), "print(1)")
      wait_until(fn -> waiting() == 1 end)

      Process.flag(:trap_exit, true)
      Process.exit(view.pid, :kill)
      wait_until(fn -> waiting() == 0 end)
    end
  end
end
