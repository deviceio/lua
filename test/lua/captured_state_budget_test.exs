defmodule Lua.CapturedStateBudgetTest do
  @moduledoc """
  A `%Lua{}` that a host function keeps from its call is an ordinary state once
  that evaluation has ended: a later top-level `Lua.eval!/2` or
  `Lua.call_function/3` on it starts with a fresh `:max_instructions` budget and
  an empty call stack. While the evaluation is still running, the same state
  keeps charging it.
  """
  use ExUnit.Case, async: true

  @turns_200 "for i = 1, 200 do end return 'ran'"

  # `grab()` sends the state it was handed to the test process.
  defp new_lua(opts) do
    test = self()

    Lua.set!(Lua.new([sandboxed: []] ++ opts), [:grab], fn [], lua ->
      send(test, {:captured, lua})
      {[], lua}
    end)
  end

  defp captured do
    assert_received {:captured, lua}
    lua
  end

  defp capture(lua, script) do
    Lua.eval!(lua, script)
    captured()
  end

  describe "instruction budget" do
    test "a later eval on a captured state starts fresh" do
      kept = capture(new_lua(max_instructions: 1000), "for i = 1, 900 do end grab()")

      assert {["ran"], _} = Lua.eval!(kept, @turns_200)
    end

    test "a later eval of a chunk on a captured state starts fresh" do
      kept = capture(new_lua(max_instructions: 1000), "for i = 1, 900 do end grab()")
      {chunk, kept} = Lua.load_chunk!(kept, @turns_200)

      assert {["ran"], _} = Lua.eval!(kept, chunk)
    end

    test "a later call_function on a captured state starts fresh" do
      kept =
        capture(new_lua(max_instructions: 1000), """
        function turns() for i = 1, 200 do end return 'ran' end
        for i = 1, 900 do end
        grab()
        """)

      assert {:ok, ["ran"], _} = Lua.call_function(kept, [:turns], [])
    end

    test "evaluating state after captured state never runs out" do
      lua = new_lua(max_instructions: 1000)

      Enum.reduce(1..20, lua, fn _, lua ->
        capture(lua, "for i = 1, 300 do end grab()")
      end)
    end

    test "a state captured by an evaluation that then failed starts fresh" do
      lua = new_lua(max_instructions: 1000)

      assert_raise Lua.RuntimeException, fn ->
        Lua.eval!(lua, "for i = 1, 900 do end grab() error('boom')")
      end

      assert {["ran"], _} = Lua.eval!(captured(), @turns_200)
    end

    test "a state captured during a call_function starts fresh" do
      {_, lua} =
        Lua.eval!(new_lua(max_instructions: 1000), "function work() for i = 1, 900 do end grab() end")

      assert {:ok, _, _} = Lua.call_function(lua, [:work], [])
      assert {["ran"], _} = Lua.eval!(captured(), @turns_200)
    end

    test "a state captured by an evaluation whose process was killed starts fresh" do
      test = self()

      lua =
        Lua.set!(Lua.new(max_instructions: 1000), [:grab_and_block], fn [], lua ->
          send(test, {:captured, lua})
          Process.sleep(:infinity)
        end)

      {pid, ref} = spawn_monitor(fn -> Lua.eval!(lua, "for i = 1, 900 do end grab_and_block()") end)
      assert_receive {:captured, kept}
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

      assert {["ran"], _} = Lua.eval!(kept, @turns_200)
    end

    test "a captured state read back after its evaluation is gone starts fresh" do
      # Only the task ever holds the evaluation's liveness flag, so it is gone
      # by the time the binary is read back.
      binary =
        fn ->
          kept = capture(new_lua(max_instructions: 1000), "for i = 1, 900 do end grab()")
          :erlang.term_to_binary(kept)
        end
        |> Task.async()
        |> Task.await()

      assert {["ran"], _} = Lua.eval!(:erlang.binary_to_term(binary), @turns_200)
    end

    test "while the evaluation is running, another process is charged to it" do
      lua =
        Lua.set!(Lua.new(max_instructions: 1000), [:in_task], fn [], lua ->
          task =
            Task.async(fn -> assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "for i = 1, 200 do end") end end)

          %Lua.RuntimeException{} = Task.await(task)
          {["charged"], lua}
        end)

      assert {["charged"], _} = Lua.eval!(lua, "for i = 1, 900 do end return in_task()")
    end
  end

  test "an evaluation another process started keeps its budget after the outer one returns" do
    test = self()

    lua =
      [max_instructions: 1000]
      |> new_lua()
      |> Lua.set!([:gate], fn [], lua ->
        send(test, {:in_worker, self()})

        receive do
          :go -> {[], lua}
        end
      end)
      |> Lua.set!([:again], fn [], lua ->
        Lua.eval!(lua, "for i = 1, 200 do end")
        {[], lua}
      end)
      |> Lua.set!([:start_worker], fn [], lua ->
        task =
          Task.async(fn ->
            assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
              Lua.eval!(lua, "gate() for i = 1, 900 do end again()")
            end
          end)

        assert_receive {:in_worker, worker}
        send(test, {:worker, task, worker})
        {[], lua}
      end)

    Lua.eval!(lua, "start_worker()")

    assert_received {:worker, task, worker}
    send(worker, :go)
    assert %Lua.RuntimeException{} = Task.await(task)
  end

  test "a state returned by a callback stays part of the evaluation that called it" do
    lua =
      [max_instructions: 1000]
      |> new_lua()
      |> Lua.set!([:swap], fn [], _lua ->
        assert_received {:captured, old}
        {[], old}
      end)
      |> Lua.set!([:nested], fn [], lua ->
        Lua.eval!(lua, "for i = 1, 200 do end")
        {[], lua}
      end)

    Lua.eval!(lua, "grab()")

    assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
      Lua.eval!(lua, "swap() for i = 1, 900 do end nested()")
    end
  end

  describe "call depth" do
    @recurse "local function down(n) if n > 0 then down(n - 1) end end down(40)"

    test "a state captured deep in a recursion has the whole depth again" do
      kept =
        capture(new_lua(max_call_depth: 50), """
        local function down(n) if n > 0 then down(n - 1) else grab() end end
        down(40)
        """)

      assert {[], _} = Lua.eval!(kept, @recurse)
    end

    test "call_function on it has the whole depth again" do
      kept =
        capture(new_lua(max_call_depth: 50), """
        function recurse(n) if n > 0 then recurse(n - 1) end end
        local function down(n) if n > 0 then down(n - 1) else grab() end end
        down(40)
        """)

      assert {:ok, [], _} = Lua.call_function(kept, [:recurse], [40])
    end
  end
end
