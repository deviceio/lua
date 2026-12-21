defmodule Lua.NestedEvalBudgetTest do
  @moduledoc """
  A `Lua.eval!/2` made from a host function that a running script called
  charges the running evaluation's `:max_instructions` budget and call depth
  instead of starting a fresh one. A top-level eval still starts fresh.
  """
  use ExUnit.Case, async: true

  @inner "local n = 0 while n < 300 do n = n + 1 end"

  defp new_lua(opts) do
    lua = Lua.new([sandboxed: []] ++ opts)

    lua =
      Lua.set!(lua, [:host_eval], fn [code], lua ->
        {results, lua} = Lua.eval!(lua, code)
        {results, lua}
      end)

    lua =
      Lua.set!(lua, [:host_eval_chunk], fn [code], lua ->
        {chunk, lua} = Lua.load_chunk!(lua, code)
        {results, lua} = Lua.eval!(lua, chunk)
        {results, lua}
      end)

    lua
  end

  defp run(lua, code), do: Lua.eval!(lua, code)

  describe "instruction budget" do
    for host <- ["host_eval", "host_eval_chunk"] do
      test "#{host}: a loop bouncing through the callback is bounded by one budget" do
        lua = new_lua(max_instructions: 1000)
        script = "for i = 1, 100 do #{unquote(host)}(#{inspect(@inner)}) end"

        assert_raise Lua.RuntimeException, ~r/instruction/, fn -> run(lua, script) end
      end
    end

    test "a nested eval that spins forever stops" do
      lua = new_lua(max_instructions: 1000)

      assert_raise Lua.RuntimeException, ~r/instruction/, fn ->
        run(lua, ~s[host_eval("while true do end")])
      end
    end

    test "work that fits in the one budget still succeeds" do
      lua = new_lua(max_instructions: 100_000)
      assert {[], _} = run(lua, "for i = 1, 10 do host_eval(#{inspect(@inner)}) end")
    end

    test "each top-level eval still starts fresh" do
      lua = new_lua(max_instructions: 1000)

      lua =
        Enum.reduce(1..50, lua, fn _, lua ->
          {_, lua} = run(lua, "host_eval(#{inspect(@inner)})")
          lua
        end)

      assert %Lua{} = lua
    end

    test "a failing nested eval does not leave the state marked as running" do
      lua = new_lua(max_instructions: 1000)

      assert {[false, _], lua} = run(lua, ~s[return pcall(host_eval, "while true do end")])
      assert {_, _} = run(lua, "local n = 0 for i = 1, 200 do n = n + 1 end")
    end
  end

  describe "call depth" do
    test "an eval recursing through the callback hits the depth limit" do
      lua = new_lua(max_call_depth: 50)

      assert_raise Lua.RuntimeException, ~r/stack overflow/, fn ->
        run(lua, ~s[function f() return host_eval("f()") end f()])
      end
    end
  end

  describe "call depth without Lua function frames" do
    test "a chunk that evaluates itself through the callback is bounded" do
      lua = new_lua(max_call_depth: 50)

      result =
        try do
          run(lua, ~s[code = "host_eval(code)" host_eval(code)])
        rescue
          e in Lua.RuntimeException -> e
        end

      assert %Lua.RuntimeException{} = result
      assert Exception.message(result) =~ "stack overflow"
    end
  end

  # These pin a documented limitation (see `Lua.new/1`), not desired behavior.
  # The state is a plain value, so a copy cannot know its evaluation has ended,
  # and an old copy does not carry work done after it was taken.
  describe "documented limitations of state handled inside a callback" do
    test "limitation: a state kept from a callback gets no fresh budget later" do
      test = self()

      lua =
        Lua.set!(Lua.new(sandboxed: [], max_instructions: 1000), [:grab], fn _, lua ->
          send(test, {:kept, lua})
          []
        end)

      {_, lua} = run(lua, "for i = 1, 900 do end grab()")
      assert_received {:kept, kept}

      assert {["ran"], _} = run(lua, "for i = 1, 200 do end return 'ran'")

      assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
        run(kept, "for i = 1, 200 do end return 'ran'")
      end
    end

    test "limitation: returning the old state does not charge the nested work" do
      lua =
        Lua.set!(Lua.new(sandboxed: [], max_instructions: 1000), [:discard], fn [code], lua ->
          {results, _ran} = Lua.eval!(lua, code)
          results
        end)

      script = "for i = 1, 100 do discard(#{inspect(@inner)}) end return 'done'"

      assert {["done"], _} = run(lua, script)
    end
  end

  describe "require" do
    @tag :tmp_dir
    test "a module body counts against the running budget", %{tmp_dir: dir} do
      File.write!(Path.join(dir, "spin_mod.lua"), "for i = 1, 600 do end return true")
      lua = new_lua(max_instructions: 1000)

      lua = Lua.set_lua_paths(lua, Path.join(dir, "?.lua"))

      assert_raise Lua.RuntimeException, ~r/instruction/, fn ->
        run(lua, """
        for i = 1, 5 do
          package.loaded.spin_mod = nil
          require("spin_mod")
        end
        """)
      end
    end
  end
end
