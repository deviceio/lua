defmodule Website.GcSessionTest do
  use ExUnit.Case, async: false

  alias Website.GcExamples
  alias Website.GcSession

  # The site's time limits are for its own machine, and a slow one would reach
  # them first. A test about a time limit passes its own.
  @unhurried [deadline_ms: 30_000, kill_ms: 60_000]

  defp start(opts \\ []) do
    opts = Keyword.update(opts, :limits, @unhurried, &Keyword.merge(@unhurried, &1))

    {:ok, pid} =
      GcSession.start(Keyword.put_new(opts, :address, "test-#{System.unique_integer()}"))

    on_exit(fn -> GcSession.stop(pid) end)
    pid
  end

  defp result(pid) do
    assert_receive {:gc_session, ^pid, {:result, view}}, 5_000
    view
  end

  defp run(pid, source, times \\ 1, keep? \\ false) do
    GcSession.run(pid, source, times, keep?)
    result(pid)
  end

  defp collect(pid, mode, keep? \\ false) do
    GcSession.collect(pid, mode, keep?)
    result(pid)
  end

  defp example(id), do: GcExamples.get(id).source

  test "names of collected cells are forgotten" do
    pid = start()
    run(pid, "fs = {} for i = 1, 100 do local x = i fs[i] = function() return x end end")
    run(pid, "fs = nil")
    collect(pid, :major)

    assert :sys.get_state(pid).cell_names == %{}
  end

  describe "what each example claims" do
    test "the cache leaves old jobs for a major collection" do
      pid = start()
      run(pid, example("cache"), 3)
      collect(pid, :minor)
      view = run(pid, example("cache"), 8)

      assert view.totals.dead_old > 0
      assert collect(pid, :minor).totals.dead_old > 0
      assert collect(pid, :major).totals.dead_old == 0
    end

    test "the history counts the same objects as the totals" do
      pid = start()
      view = run(pid, "keep = { {} }")
      assert %{heap: 2, without: 2} = List.last(view.history)

      view = collect(pid, :major)
      %{old: old, young: young, dead_old: dead_old, dead_young: dead_young} = view.totals
      assert List.last(view.history).heap == old + young + dead_old + dead_young
    end

    test "scratch tables collect every third run when automatic" do
      pid = start(auto?: true, minor_after: 100)
      view = run(pid, example("scratch"), 6)

      assert [[], [], [:minor], [], [], [:minor]] = Enum.map(view.history, & &1.marks)
      assert Enum.all?(view.events, &(&1.trigger == :automatic))
    end

    test "dropping the closure frees its rows" do
      pid = start()
      assert run(pid, example("closure")).totals.young > 30
      view = run(pid, example("closure"))
      assert view.output == ["9455"]
      assert view.totals.dead_young > 30
      assert collect(pid, :minor).totals.dead_young == 0
    end

    test "a cycle no root reaches is freed" do
      pid = start()
      assert run(pid, example("cycle")).totals.young == 2
      assert run(pid, example("cycle")).totals.dead_young == 2
      assert collect(pid, :major).freed == 2
    end

    test "a write to an old object is recorded and keeps the child" do
      pid = start()
      run(pid, example("barrier"))
      collect(pid, :minor)
      view = run(pid, example("barrier"))

      assert Enum.any?(view.nodes, &(&1.remembered? and &1.generation == :old))
      assert %{young: 0, old: 3} = collect(pid, :minor).totals
    end

    test "a value only the host holds needs :keep" do
      pid = start()
      assert [%{alive?: true}] = run(pid, example("host")).held
      assert [%{alive?: false}] = collect(pid, :major).held

      run(pid, example("host"), 1, true)
      assert [%{alive?: true}] = collect(pid, :major, true).held
    end

    test "50,000 records are counted, not drawn" do
      pid = start()
      view = run(pid, example("records"))
      assert view.truncated?
      assert view.nodes == []
      assert view.totals.young == 50_001

      assert collect(pid, :minor).totals.old == 50_001
      view = run(pid, example("records"))
      assert %{dead_old: 25_000, dead_young: 2_000} = view.totals
      assert collect(pid, :major).totals.dead_old == 0
    end
  end

  describe "limits" do
    test "an endless loop is stopped and the session lives" do
      pid = start()
      run(pid, "a = {}")
      view = run(pid, "while true do end")

      assert view.error =~ "instruction"
      assert view.totals.young == 1
    end

    test "a huge allocation ends only its own session" do
      pid = start(limits: [heap_words: 400_000])
      other = start()
      ref = Process.monitor(pid)

      GcSession.run(pid, "t = {} for i = 1, 100000 do t[i] = {} end", 1, false)

      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
      assert run(other, "a = 1").error == nil
    end

    test "a request past the time limit is killed from outside" do
      pid = start(limits: [kill_ms: 50, deadline_ms: 10_000, instructions: :infinity])
      ref = Process.monitor(pid)

      GcSession.run(pid, "while true do end", 1, false)

      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    end

    test "a state too large to hold between requests is dropped" do
      pid = start(limits: [retained_bytes: 100_000])
      GcSession.run(pid, "t = {} for i = 1, 5000 do t[i] = {} end", 1, false)

      assert_receive {:gc_session, ^pid, {:ended, :too_big}}, 5_000
    end

    test "an idle session ends" do
      pid = start()
      # Shortened only now: a session with a short limit from the start can end
      # before its first request arrives.
      :sys.replace_state(pid, &put_in(&1.limits.idle_ms, 20))
      run(pid, "a = 1")

      assert_receive {:gc_session, ^pid, {:ended, :idle}}
    end

    test "a session does not outlive its owner" do
      test = self()

      owner =
        spawn(fn ->
          {:ok, pid} = GcSession.start(address: "owner")
          send(test, pid)
          Process.sleep(:infinity)
        end)

      assert_receive pid when is_pid(pid)
      ref = Process.monitor(pid)
      # Signals from two senders have no order, so the session's answer is what
      # shows the monitor is in place before the owner's end can reach it.
      _ = :sys.get_state(pid)
      Process.exit(owner, :kill)

      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    end

    test "one address may hold only so many sessions" do
      for _ <- 1..GcSession.limits().sessions_per_address, do: start(address: "crowded")

      assert GcSession.start(address: "crowded") == {:error, :too_many_from_address}
      assert is_pid(start(address: "elsewhere"))
    end

    test "there is a limit on sessions in all" do
      for i <- 1..GcSession.limits().sessions, do: start(address: "full-#{i}")

      assert GcSession.start(address: "one more") == {:error, :busy}
    end

    test "a new session is refused when the VM is short of memory" do
      assert GcSession.start(address: "a", limits: [vm_bytes: 1]) == {:error, :busy}
    end

    test "an oversized source is not run" do
      pid = start()
      view = run(pid, String.duplicate("-", 20_001))

      assert view.error =~ "20000 bytes"
      assert view.runs == 0
    end

    test "strings that are not UTF-8 can still be shown" do
      pid = start()
      view = run(pid, ~S|t = { ["\255"] = "\254" } print("\255")|)

      assert [line] = view.output
      assert String.valid?(line)
      assert [%{preview: [preview]}] = view.nodes
      assert String.valid?(preview)
    end

    test "large strings count toward what a state may hold" do
      pid = start(limits: [retained_bytes: 8_000_000])

      source = "t = {} for i = 1, 20 do t[i] = string.rep(string.char(65 + i), 1000000) end"
      GcSession.run(pid, source, 1, false)

      assert_receive {:gc_session, ^pid, {:ended, :too_big}}, 5_000
    end

    test "an error message that is not UTF-8 can still be shown" do
      view = run(start(), ~S|error("bad \255 byte")|)

      assert view.error =~ "bad"
      assert String.valid?(view.error)
    end

    test "text is cut by bytes, not characters" do
      view = run(start(), "print(string.rep(string.char(204, 129), 100000))")

      assert [line] = view.output
      assert byte_size(line) <= 210
      assert String.valid?(line)
    end

    test "printing many large strings does not build them into one" do
      view =
        run(start(), """
        local s, t = string.rep("x", 999000), {}
        for i = 1, 300 do t[i] = s end
        print(table.unpack(t))
        """)

      assert view.error == nil
      assert [line] = view.output
      assert byte_size(line) <= 210
    end

    test "only the first held tables are listed" do
      pid = start()

      GcSession.run(
        pid,
        "local t = {} for i = 1, 200 do t[i] = {} end return table.unpack(t)",
        1,
        true
      )

      assert_receive {:gc_session, ^pid, {:result, view}}, 5_000
      assert length(view.held) == 20
      assert Enum.all?(view.roots, &(&1.refs == Enum.uniq(&1.refs)))
    end
  end
end
