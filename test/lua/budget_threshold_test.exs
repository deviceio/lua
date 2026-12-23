defmodule Lua.BudgetThresholdTest do
  @moduledoc """
  Pins the exact budget at which each script is charged out: a script that
  needs `n` instructions (or `n` levels of call depth) runs with a limit of
  `n` and raises with a limit of `n - 1`, on both engines.
  """

  use ExUnit.Case, async: true

  @instruction_scripts [
    {:main_for, "local s = 0 for i = 1, 100 do s = s + i end return s", 100},
    {:fn_for, "local function run() local s = 0 for i = 1, 100 do s = s + i end return s end return run()", 101},
    {:main_goto, "local i = 0 ::top:: i = i + 1 if i < 100 then goto top end return i", 100},
    {:fn_goto,
     "local function run() local i = 0 ::top:: i = i + 1 if i < 100 then goto top end return i end return run()", 101},
    {:main_while, "local i = 0 while i < 100 do i = i + 1 end return i", 101},
    {:index_fn,
     "local t = setmetatable({}, {__index = function(_, k) return k end}) local s = 0 for i = 1, 50 do s = s + t[i] end return s",
     100},
    {:fn_index,
     "local t = setmetatable({}, {__index = function(_, k) return k end}) local function run() local s = 0 for i = 1, 50 do s = s + t[i] end return s end return run()",
     101},
    {:pcall_loop,
     "local function f(x) return x end local s = 0 for i = 1, 50 do local ok, v = pcall(f, i) if not ok then error(v, 0) end s = s + v end return s",
     100},
    {:fn_calls,
     "local function f(x) return x end local function run() local s = 0 for i = 1, 50 do s = s + f(i) end return s end return run()",
     101},
    {:sort_cmp,
     "local t = {} for i = 1, 40 do t[i] = (i * 7) % 40 end table.sort(t, function(a, b) return a < b end) return t[1]",
     218},
    {:native_loop, "local s = 0 for i = 1, 50 do s = s + select('#', i) end return s", 50}
  ]

  @depth_scripts [
    {:recursion, "local function r(n) if n == 0 then return 0 end return 1 + r(n - 1) end return r(40)", 41},
    {:metamethod_chain,
     "local t = setmetatable({}, {__index = function(t, k) if k == 0 then return 0 end return t[k - 1] end}) return t[20]",
     21},
    {:pcall_recursion,
     "local function r(n) if n == 0 then return 0 end local ok, v = pcall(r, n - 1) if not ok then error(v, 0) end return v + 1 end return r(20)",
     21}
  ]

  for {name, code, needed} <- @instruction_scripts do
    test "#{name} needs exactly #{needed} instructions" do
      code = unquote(code)
      needed = unquote(needed)

      assert {_, _} = Lua.eval!(Lua.new(max_instructions: needed), code)

      assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
        Lua.eval!(Lua.new(max_instructions: needed - 1), code)
      end
    end
  end

  for {name, code, needed} <- @depth_scripts do
    test "#{name} needs exactly #{needed} levels of call depth" do
      code = unquote(code)
      needed = unquote(needed)

      assert {_, _} = Lua.eval!(Lua.new(max_call_depth: needed), code)

      assert_raise Lua.RuntimeException, ~r/stack overflow/, fn ->
        Lua.eval!(Lua.new(max_call_depth: needed - 1), code)
      end
    end
  end

  # The top-level chunk runs on the interpreter. A callee without bytecode runs
  # there too, which covers the interpreter's other call site.
  for {callee, keep_bytecode?} <- [compiled: true, interpreted: false] do
    test "a top-level call to a #{callee} function records its tick" do
      {:ok, ast} = Lua.Parser.parse("local function f() end f() f()")
      {:ok, proto} = Lua.Compiler.compile(ast)

      proto =
        if unquote(keep_bytecode?),
          do: proto,
          else: %{proto | prototypes: Enum.map(proto.prototypes, &%{&1 | bytecode: nil})}

      state = %{Lua.VM.State.new() | max_instructions: 100}

      assert {:ok, _, %{instruction_count: 2}} = Lua.VM.execute(proto, state)

      # The call that overflows is charged too.
      error = assert_raise Lua.VM.RuntimeError, fn -> Lua.VM.execute(proto, %{state | max_call_depth: 0}) end
      assert error.state.instruction_count == 1
    end
  end
end
