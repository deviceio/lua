defmodule Lua.NestedErrorValueTest do
  @moduledoc """
  An error raised by Lua that a host function called back into keeps the heap
  it was raised with, so a table error value still resolves afterwards.
  """
  use ExUnit.Case, async: true

  alias Lua.VM.RuntimeError

  @script """
  function g() n = {} error({code = {9}}) end
  function deep() outer_callback() end
  function inner() cb() end
  """

  defmodule WrappedError do
    @moduledoc false
    defexception [:original]

    def message(%{original: original}), do: Exception.message(original)
  end

  defmodule Callback do
    @moduledoc false
    use Lua.API

    deflua cb(), state do
      Lua.call_function!(state, [:g], [])
    end
  end

  @dead_table "error value is a table that is not in this Lua state: it was made by a call that failed. " <>
                "To hand it on, make that call with Lua.call_function/3 and return the state it gives you"

  @modes [off: [], auto: [gc: :auto, gc_minor_after: 1, gc_major_pause: 100]]

  defp lua(opts, callback) do
    lua = Lua.set!(Lua.new(opts), [:cb], callback)
    {_, lua} = Lua.eval!(lua, @script)
    lua
  end

  @refused "error value was raised without the Lua state it belongs to; " <>
             "to pass a value of this state to pcall, return {:error, value, lua}"

  defp call_g(_args, lua), do: Lua.call_function!(lua, [:g], [])

  defp relay([fun], lua), do: Lua.call_function!(lua, fun, [])

  defp safe([fun], lua) do
    case Lua.call_function(lua, fun, []) do
      {:ok, values, lua} -> {values, lua}
      {:error, e, lua} -> {:error, e.value, lua}
    end
  end

  # Host functions that each run `code` in a state the script has nothing to do
  # with, and let its error through.
  defp foreign_hosts(opts, code) do
    run = fn -> Lua.eval!(Lua.set!(Lua.new(), [:there], fn _ -> ["ran"] end), code) end

    wrapped = fn _, _ ->
      try do
        run.()
      rescue
        e -> raise Lua.RuntimeException, e
      end
    end

    two_deep = fn _, _ ->
      other = Lua.set!(Lua.new(), [:relay], &relay/2)
      Lua.eval!(other, "relay(function() relay(function() #{code} end) end)")
    end

    opts
    |> Lua.new()
    |> Lua.set!([:one_arg], fn _ -> run.() end)
    |> Lua.set!([:two_arg], fn _, _ -> run.() end)
    |> Lua.set!([:wrapped], wrapped)
    |> Lua.set!([:two_deep], two_deep)
    |> Lua.set!([:relay], &relay/2)
    |> Lua.set!([:safe], &safe/2)
  end

  defp assert_value_resolves(lua, name) do
    assert {:error, exception, lua} = Lua.call_function(lua, [name], [])
    value = raised_value(exception)
    assert [{"code", [{1, 9}]}] = Lua.decode!(lua, value)
    assert_no_state(exception)

    # A table made afterwards is a new one, and the error value is unchanged.
    lua = Lua.set!(lua, [:kept], value)
    {[fresh], lua} = Lua.eval!(lua, "return {}", decode: false)
    refute Lua.unwrap(fresh) == value
    assert [{"code", [{1, 9}]}] = Lua.decode!(lua, value)

    {exception, lua}
  end

  # An exception wrapped a second time keeps the value on the one it wraps.
  defp raised_value(%{value: nil, original: original}), do: raised_value(original)
  defp raised_value(%{value: value}), do: value

  # The VM state must not leave the library on an exception.
  defp assert_no_state(exception) when is_exception(exception) do
    refute Map.has_key?(exception, :__lua_nested__)
    refute Map.has_key?(exception, :__lua_state__)
    refute match?(%{state: %Lua.VM.State{}}, exception)
    refute Map.has_key?(exception, :__lua_disowned__)
    assert_no_state(Map.get(exception, :original))
  end

  defp assert_no_state(_), do: :ok

  # The exception a host function rescues when a nested `eval!/2` fails in turn
  # on a `call_function!/3` of its own.
  defp kept_exception(opts) do
    lua = lua(opts, &call_g/2)

    lua =
      Lua.set!(lua, [:keep], fn _, lua ->
        try do
          Lua.eval!(lua, "who = 'kept' cb()")
        rescue
          e -> send(self(), {:kept, e})
        end

        []
      end)

    {_, _} = Lua.eval!(lua, "keep()")
    assert_received {:kept, exception}
    exception
  end

  # Raises it from a host function of a second state, in the evaluation that made
  # the marker and in a later one.
  defp assert_kept_does_not_replace(opts, raising) do
    lua = lua(opts, raising.(kept_exception(opts)))
    probe = "local ok = pcall(cb) return ok, who, mine[1]"

    assert {[false, "this", 1], _} = Lua.eval!(lua, "who = 'this' mine = {1} " <> probe)

    {_, lua} = Lua.eval!(lua, "who = 'this' mine = {1}")
    assert {[false, "this", 1], _} = Lua.eval!(lua, probe)

    assert {:error, _, lua} = Lua.call_function(lua, [:inner], [])
    assert Lua.get!(lua, [:who]) == "this"
  end

  # What a copy of the exception to another process would take, after it has
  # crossed `depth` host functions.
  defp exception_size(opts, nested, depth) do
    lua =
      Lua.set!(Lua.new(opts), [:host], fn
        [0], lua -> Lua.eval!(lua, "error({})")
        [n], lua -> nested.(lua, n - 1)
      end)

    lua =
      Lua.set!(lua, [:top], fn [n], lua ->
        try do
          nested.(lua, n)
        rescue
          e -> send(self(), {:size, :erts_debug.flat_size(e)})
        end

        []
      end)

    {_, lua} =
      Lua.eval!(lua, """
      big = {}
      for i = 1, 2000 do big[i] = {i} end
      function down(n) host(n) end
      """)

    Lua.eval!(lua, "top(#{depth})")
    assert_received {:size, size}
    size
  end

  for {mode, opts} <- @modes do
    describe "with gc #{mode}" do
      @describetag opts: opts

      test "a table raised through call_function!/3 resolves", %{opts: opts} do
        {exception, lua} = assert_value_resolves(lua(opts, &call_g/2), :inner)
        assert [{"code", [{1, 9}]}] = Lua.decode!(lua, exception.original.value)
        assert Lua.get!(lua, [:n]) == []
      end

      test "a table raised through eval!/2 resolves", %{opts: opts} do
        callback = fn _, lua -> Lua.eval!(lua, "error({code = {9}})") end
        assert_value_resolves(lua(opts, callback), :inner)
      end

      test "the callback can raise the exception again", %{opts: opts} do
        reraising = fn args, lua ->
          try do
            call_g(args, lua)
          rescue
            e -> reraise e, __STACKTRACE__
          end
        end

        wrapping = fn args, lua ->
          try do
            call_g(args, lua)
          rescue
            e -> reraise Lua.RuntimeException, e, __STACKTRACE__
          end
        end

        assert_value_resolves(lua(opts, reraising), :inner)
        assert_value_resolves(lua(opts, wrapping), :inner)
      end

      test "a table resolves through two levels of callbacks", %{opts: opts} do
        lua = lua(opts, &call_g/2)

        lua =
          Lua.set!(lua, [:outer_callback], fn _, lua ->
            {_, lua} = Lua.eval!(lua, "mine = {1}")
            Lua.call_function!(lua, [:inner], [])
          end)

        {_, lua} = assert_value_resolves(lua, :deep)
        assert Lua.get!(lua, [:mine]) == [{1, 1}]
      end

      test "a table created by the callback before the call survives", %{opts: opts} do
        callback = fn _, lua ->
          {ref, lua} = Lua.encode!(lua, %{"code" => [9]})
          Lua.call_function!(lua, [:error], [ref])
        end

        assert_value_resolves(lua(opts, callback), :inner)
      end

      test "call_function/3 in a callback hands the table to pcall", %{opts: opts} do
        callback = fn _, lua ->
          {:error, exception, lua} = Lua.call_function(lua, [:g], [])
          {:error, exception.value, lua}
        end

        assert {[false, 9], _} =
                 Lua.eval!(lua(opts, callback), "local ok, e = pcall(cb) local t = {} return ok, e.code[1]")
      end

      test "a script's pcall gets the value the callback let through", %{opts: opts} do
        script = "local ok, e = pcall(cb) local xok, x = xpcall(cb, function(m) return m end) return e.code[1], x.code[1]"
        assert {[9, 9], _} = Lua.eval!(lua(opts, &call_g/2), script)

        for {raised, expected} <- [{"'boom', 0", "boom"}, {"42", 42}, {"false", false}, {"", nil}] do
          lua = lua(opts, &call_g/2)
          {_, lua} = Lua.eval!(lua, "function g() error(#{raised}) end")

          assert {[^expected], _} = Lua.eval!(lua, "local ok, e = pcall(cb) return e")
        end
      end

      test "the value is the same through host functions nested in each other", %{opts: opts} do
        relay = fn
          [0], lua -> Lua.call_function!(lua, [:g], [])
          [n], lua -> Lua.call_function!(lua, [:down], [n - 1])
        end

        for raised <- ["error({code = 7})", "assert(false, {code = 7})"] do
          lua = lua(opts, &call_g/2)
          lua = Lua.set!(lua, [:host], relay)
          {_, lua} = Lua.eval!(lua, "function g() #{raised} end function down(n) host(n) end")

          assert {["table", 7], _} =
                   Lua.eval!(lua, "local ok, e = pcall(host, 3) local t = {} return type(e), e.code")
        end
      end

      test "a script's pcall gets the value a nested eval!/2 raised", %{opts: opts} do
        lua = lua(opts, fn _, lua -> Lua.eval!(lua, "raiser()") end)

        for body <- ["error({code = 7})", "assert(false, {code = 7})", "error('boom', 0)", "error(false)", "error()"] do
          {_, lua} = Lua.eval!(lua, "function raiser() #{body} end")

          probe = fn call ->
            "local ok, e = pcall(#{call}) local t = {} if type(e) == 'table' then return e.code end return e"
          end

          {plain, _} = Lua.eval!(lua, probe.("raiser"))
          assert {^plain, _} = Lua.eval!(lua, probe.("cb"))
        end
      end

      test "a script's pcall gets the value a host function passes on from eval/3", %{opts: opts} do
        reraising = fn _, lua ->
          case Lua.eval(lua, "raiser()") do
            {:ok, values, lua} -> {values, lua}
            {:error, e, _lua} -> raise e
          end
        end

        returning = fn _, lua ->
          case Lua.eval(lua, "raiser()") do
            {:ok, values, lua} -> {values, lua}
            {:error, e, lua} -> {:error, e.value, lua}
          end
        end

        probe = fn name ->
          """
          local ok, e = pcall(#{name})
          local t = {}
          if type(e) == 'table' then return ok, type(e), e.code end
          return ok, type(e), e
          """
        end

        bodies = [
          "error({code = 7})",
          "assert(false, {code = 7})",
          "error(42)",
          "error('boom', 0)",
          "error('boom')",
          "error(false)",
          "error()"
        ]

        for callback <- [reraising, returning], body <- bodies do
          {_, lua} = Lua.eval!(lua(opts, callback), "function raiser() #{body} end")
          {plain, _} = Lua.eval!(lua, probe.("raiser"))
          assert {^plain, _} = Lua.eval!(lua, probe.("cb"))
        end
      end

      test "a script's pcall gets a function it raised, through two host functions", %{opts: opts} do
        script = """
        local raised = function() return 7 end
        local ok, e = pcall(relay, function() relay(function() error(raised) end) end)
        return ok, rawequal(e, raised)
        """

        assert {[false, true], _} = Lua.eval!(Lua.set!(Lua.new(opts), [:relay], &relay/2), script)
      end

      test "the mark left on a disowned exception does not reach the host", %{opts: opts} do
        lua = Lua.set!(Lua.new(opts), [:cb], fn _ -> Lua.eval!(Lua.new(), "error({})") end)

        assert {:error, exception, _} = Lua.call_function(lua, [:cb], [])
        assert_no_state(exception)

        exception = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "cb()") end
        assert_no_state(exception)
      end

      test "a script cannot reach a hidden table by raising its id in another state", %{opts: opts} do
        isolated = fn [code] ->
          {r, _} = Lua.eval!(Lua.new(), code)
          r
        end

        each = fn [list, f], lua ->
          lua =
            Enum.reduce(Lua.decode!(lua, list), lua, fn {_, v}, lua ->
              {_, lua} = Lua.call_function!(lua, f, [v])
              lua
            end)

          {[], lua}
        end

        lua = opts |> Lua.new() |> Lua.set!([:isolated], isolated) |> Lua.set!([:each], each)

        {_, lua} =
          Lua.eval!(lua, """
          local secret = {api_key = 'hidden-value'}
          config = setmetatable({}, {
            __index = function(_, k) return secret[k] and 'shown:' .. secret[k]:sub(1, 3) end,
            __metatable = 'locked'
          })
          """)

        assert {["not found"], _} =
                 Lua.eval!(lua, """
                 for pad = 0, 400 do
                   local code = "for i = 1, " .. pad .. " do local t = {} end error({})"
                   local ok, e = pcall(each, {1}, function() isolated(code) end)
                   if type(e) == "table" and rawget(e, "api_key") then return e.api_key end
                 end
                 return "not found"
                 """)
      end

      test "another state's value is refused however many host functions it crosses", %{opts: opts} do
        for leaf <- [:one_arg, :two_arg, :wrapped, :two_deep],
            raised <- ["{}", "function() end", "there", "print"],
            pad <- [0, 3, 20] do
          code = "for i = 1, #{pad} do local t = {} end error(#{raised})"
          lua = foreign_hosts(opts, code)

          for call <- [
                "pcall(#{leaf})",
                "pcall(relay, function() #{leaf}() end)",
                "pcall(relay, function() relay(function() #{leaf}() end) end)",
                "pcall(safe, function() #{leaf}() end)",
                "pcall(relay, function() safe(function() #{leaf}() end) end)"
              ] do
            assert {[false, message], _} = Lua.eval!(lua, "return #{call}")
            # `e.value` is nil on an exception wrapped twice, so `safe` can pass that on.
            assert message in [@refused, nil], "#{call} with #{code}"
          end
        end
      end

      test "an exception holding another state does not replace the script's", %{opts: opts} do
        {_, other} = Lua.eval!(Lua.new(opts), "who = 'other'")
        foreign = fn -> raise RuntimeError, value: "x", state: other.state end

        for callback <- [fn _ -> foreign.() end, fn _, _ -> foreign.() end] do
          lua = Lua.set!(Lua.new(opts), [:cb], callback)

          assert {[false, "x", "mine"], _} =
                   Lua.eval!(lua, "who = 'mine' local ok, e = pcall(cb) return ok, e, who")
        end
      end

      test "a one-argument host function holding an earlier lua hands on no reference", %{opts: opts} do
        for body <- ["error({})", "error(function() end)"], call <- ["cb", "stale"] do
          holding = fn _, lua ->
            Process.put(:earlier, lua)
            {_, lua} = Lua.eval!(lua, "who = 'now' local t = {} inner()")
            {[], lua}
          end

          inner = fn _ -> Lua.eval!(Process.get(:earlier), "#{body}") end

          lua = opts |> lua(holding) |> Lua.set!([:inner], inner) |> Lua.set!([:relay], &relay/2)
          {_, lua} = Lua.eval!(lua, "stale = cb")

          for protected <- ["pcall(#{call})", "pcall(relay, function() #{call}() end)"] do
            # The write made since that `lua` was handed out survives.
            script = "who = 'before' local ok, e = #{protected} return ok, e, who"

            assert {[false, @refused, "now"], _} = Lua.eval!(lua, script)
          end
        end
      end

      test "a failed call keeps its writes and its instructions", %{opts: opts} do
        lua = lua([max_instructions: 1000] ++ opts, &call_g/2)

        {_, lua} =
          Lua.eval!(lua, "function g() for i = 1, 600 do end made = {code = 7} error(made) end")

        assert {[true, 7], _} =
                 Lua.eval!(lua, "local ok, e = pcall(cb) local t = {} return e == made, made.code")

        assert {[false, message], _} =
                 Lua.eval!(lua, "return pcall(function() pcall(cb) for i = 1, 600 do end end)")

        assert message =~ "instruction budget exceeded"
      end

      test "a one-argument host function cannot hand a script another state's value", %{opts: opts} do
        {_, other} = Lua.eval!(Lua.new(opts), "function g() error(print) end function t() error({}) end")

        for name <- [:g, :t] do
          lua = Lua.set!(Lua.new(opts), [:cb], fn _ -> Lua.call_function!(other, [name], []) end)

          assert {[false, @refused], _} = Lua.eval!(lua, "return pcall(cb)")
        end
      end

      test "userdata raised without its state is not handed to pcall", %{opts: opts} do
        {userdata, lua} = Lua.encode!(Lua.new(opts), {:userdata, :mine})
        {:udref, _} = userdata
        raising = fn -> raise RuntimeError, value: userdata end

        for callback <- [fn _ -> raising.() end, fn _, _ -> raising.() end] do
          lua = Lua.set!(lua, [:cb], callback)

          assert {[false, @refused], _} = Lua.eval!(lua, "return pcall(cb)")
        end
      end

      test "a table returned as {:error, reason} in another state is not handed to pcall", %{opts: opts} do
        other = Lua.set!(Lua.new(opts), [:g], fn _, lua -> {:error, %{a: 1}, lua} end)

        original = fn ->
          try do
            Lua.eval!(other, "g()")
          rescue
            e in Lua.RuntimeException -> reraise e.original, __STACKTRACE__
          end
        end

        for run <- [fn -> Lua.eval!(other, "g()") end, original],
            callback <- [fn _ -> run.() end, fn _, _ -> run.() end] do
          lua = Lua.set!(Lua.new(opts), [:cb], callback)

          assert {[false, @refused], _} = Lua.eval!(lua, "local mine, too = {}, {} return pcall(cb)")
        end
      end

      test "the instructions behind a refused error still count", %{opts: opts} do
        holding = fn _, lua ->
          Process.put(:earlier, lua)
          {_, lua} = Lua.eval!(lua, "inner()")
          {[], lua}
        end

        burn = fn -> Lua.eval!(Process.get(:earlier), "for i = 1, 600 do end error({})") end

        # The count travels on the wrapper, or only in the state the exception holds.
        holds_state = fn _ ->
          {_, after_work} = Lua.eval!(Process.get(:earlier), "for i = 1, 600 do end")
          raise RuntimeError, value: "x", state: after_work.state
        end

        for inner <- [fn _ -> burn.() end, holds_state] do
          lua = lua([max_instructions: 1000] ++ opts, holding)
          lua = Lua.set!(lua, [:inner], inner)

          assert {[false, message], _} =
                   Lua.eval!(lua, "return pcall(function() pcall(cb) for i = 1, 600 do end end)")

          assert message =~ "instruction budget exceeded"
        end
      end

      test "a reference the callback's state does not hold is not handed to pcall", %{opts: opts} do
        stale_state = fn args, lua ->
          try do
            call_g(args, lua)
          rescue
            e in Lua.RuntimeException -> {:error, e.value, lua}
          end
        end

        bare_original = fn args, lua ->
          try do
            call_g(args, lua)
          rescue
            e in Lua.RuntimeException -> reraise e.original, __STACKTRACE__
          end
        end

        script = """
        local ok, a = pcall(cb)
        local xok, b = xpcall(cb, function(m) return m end)
        local t = {}
        return a, b
        """

        for callback <- [stale_state, bare_original] do
          lua = lua(opts, callback)

          assert {[message, message], _} = Lua.eval!(lua, script)

          # `stale_state` raises the value with a state that does not hold it;
          # `bare_original` raises it with no state at all.
          expected =
            if callback == stale_state,
              do: @dead_table,
              else: @refused

          assert message == expected
          assert {:error, exception, _} = Lua.call_function(lua, [:inner], [])
          assert exception.value == expected
        end
      end

      test "a rescued reference handed back with the old state never names another value", %{opts: opts} do
        # Each makes a table first, or after, so that the id of the raised table
        # is taken by something else in the state the value goes back with.
        rescued = fn hand_back ->
          fn args, lua ->
            try do
              call_g(args, lua)
            rescue
              e in Lua.RuntimeException -> hand_back.(e.value, lua)
            end
          end
        end

        as_reason = rescued.(fn value, lua -> {:error, value, lua} end)

        after_encoding =
          rescued.(fn value, lua ->
            {_table, lua} = Lua.encode!(lua, %{host: "mine"})
            {_table, lua} = Lua.encode!(lua, %{host: "also mine"})
            {:error, value, lua}
          end)

        for callback <- [as_reason, after_encoding] do
          assert {[false, message], _} = Lua.eval!(lua(opts, callback), "return pcall(cb)")
          assert message == @dead_table
        end

        returned = rescued.(fn value, lua -> {[nil, value], lua} end)

        script = """
        local _, value = cb()
        local mine = {code = 'mine'}
        local ok, message = pcall(function() return value.code end)
        return rawequal(value, mine), ok, message
        """

        assert {[false, false, message], _} = Lua.eval!(lua(opts, returned), script)
        assert message =~ "cannot use a table that is not in this Lua state"
        assert message =~ "Lua.call_function/3"
      end

      test "the host cannot decode a rescued reference as another table", %{opts: opts} do
        for nested <- [&call_g([], &1), &Lua.eval!(&1, "error({code = 'raised'})")] do
          callback = fn _, lua ->
            try do
              nested.(lua)
            rescue
              e in Lua.RuntimeException ->
                {_, lua} = Lua.eval!(lua, "return {code = 'other'}", decode: false)

                assert_raise Lua.RuntimeException, ~r/not in this Lua state/, fn ->
                  Lua.decode!(lua, e.value)
                end

                ["refused"]
            end
          end

          assert {["refused"], _} = Lua.eval!(lua(opts, callback), "return cb()")
        end
      end

      test "userdata made by the failed call is refused too", %{opts: opts} do
        callback = fn _, lua ->
          try do
            Lua.eval!(lua, "error(make())")
          rescue
            e in Lua.RuntimeException -> {:error, e.value, lua}
          end
        end

        lua = opts |> lua(callback) |> Lua.set!([:make], fn _, lua -> {[{:userdata, :secret}], lua} end)

        assert {[false, message], _} = Lua.eval!(lua, "return pcall(cb)")
        assert message =~ "userdata that is not in this Lua state: it was made by a call that failed"
      end

      test "a held back reference stored by a script survives a collection", %{opts: opts} do
        callback = fn _, lua ->
          try do
            call_g([], lua)
          rescue
            e in Lua.RuntimeException -> {[nil, e.value], lua}
          end
        end

        {_, lua} = Lua.eval!(lua(opts, callback), "local _, value = cb() keep = {value}")

        assert {["table"], _} = lua |> Lua.gc() |> Lua.eval!("return type(keep[1])")
      end

      test "a rescued reference to a table the state does hold stays usable", %{opts: opts} do
        callback = fn [table], lua ->
          try do
            Lua.call_function!(lua, [:error], [table])
          rescue
            e in Lua.RuntimeException -> {:error, e.value, lua}
          end
        end

        script = "local mine = {} local ok, e = pcall(cb, mine) return ok, rawequal(e, mine)"

        assert {[false, true], _} = Lua.eval!(lua(opts, callback), script)
      end

      test "a nested error let through two evaluations keeps its table", %{opts: opts} do
        # The middle evaluation holds the table, the outer callback does not.
        middle = fn _, lua ->
          lua
          |> Lua.set!([:inner], fn [t], lua -> Lua.call_function!(lua, [:error], [t]) end)
          |> Lua.eval!("inner({code = 'deep'})")
        end

        assert {[false, "deep"], _} = Lua.eval!(lua(opts, middle), "local ok, e = pcall(cb) return ok, e.code")
      end

      test "an exception kept from an earlier call does not roll the state back", %{opts: opts} do
        callback = fn _, lua ->
          case Process.get(:kept) do
            nil ->
              try do
                Lua.call_function!(lua, [:g], [])
              rescue
                e ->
                  Process.put(:kept, e)
                  []
              end

            kept ->
              raise kept
          end
        end

        {_, lua} = Lua.eval!(lua(opts, callback), "cb() later = {42}")

        assert {[false, 42], _} = Lua.eval!(lua, "local ok = pcall(cb) return ok, later[1]")
      end

      test "an exception from a nested eval!/2 kept for later does not replace the state", %{opts: opts} do
        assert_kept_does_not_replace(opts, fn e -> fn _, _ -> raise e end end)
        assert_kept_does_not_replace(opts, fn e -> fn _ -> raise e end end)
      end

      test "a nested eval!/2 error kept from an earlier call does not roll this state back", %{opts: opts} do
        callback = fn _, lua ->
          case Process.get(:kept_eval) do
            nil ->
              try do
                lua |> Lua.set!([:fail], &call_g/2) |> Lua.eval!("who = 'kept' fail()")
              rescue
                e -> Process.put(:kept_eval, e)
              end

              []

            kept ->
              raise kept
          end
        end

        {_, lua} = Lua.eval!(lua(opts, callback), "cb() who = 'this' mine = {1}")

        assert {[false, "this", 1], _} = Lua.eval!(lua, "local ok = pcall(cb) return ok, who, mine[1]")
      end

      test "a call on another Lua state does not replace this one", %{opts: opts} do
        {_, other} = Lua.eval!(Lua.new(opts), "function g() error({other = true}) end")
        callback = fn _, _lua -> Lua.call_function!(other, [:g], []) end

        lua = lua(opts, callback)

        assert {[false, "function"], _} = Lua.eval!(lua, "local ok = pcall(cb) return ok, type(inner)")

        # Its table ids name other tables here, so the reference is not handed on.
        assert {:error, exception, _} = Lua.call_function(lua, [:inner], [])
        assert exception.value == @refused
      end

      test "an exception that crossed many host functions holds one heap", %{opts: opts} do
        for nested <- [&Lua.call_function!(&1, [:down], [&2]), &Lua.eval!(&1, "down(#{&2})")] do
          shallow = exception_size(opts, nested, 1)
          assert exception_size(opts, nested, 20) < shallow * 2
        end
      end

      test "a host exception around a rescued one keeps its table", %{opts: opts} do
        wrapping = fn [fun], lua ->
          try do
            Lua.call_function!(lua, fun, [])
          rescue
            e -> reraise WrappedError, [original: e], __STACKTRACE__
          end
        end

        lua = opts |> Lua.new() |> Lua.set!([:wrap], wrapping)
        {_, lua} = Lua.eval!(lua, "function go() wrap(function() error({code = 9}) end) end")

        assert {:error, exception, lua} = Lua.call_function(lua, [:go], [])
        assert [{"code", 9}] = Lua.decode!(lua, raised_value(exception.original.original))
      end

      test "a table raised through many nested host functions resolves", %{opts: opts} do
        lua = opts |> Lua.new() |> Lua.set!([:relay], &relay/2)

        {_, lua} =
          Lua.eval!(lua, """
          function down(n)
            if n == 0 then error({code = 9}) end
            relay(function() down(n - 1) end)
          end
          """)

        for depth <- [5, 6, 20] do
          assert {:error, exception, after_call} = Lua.call_function(lua, [:down], [depth])
          assert [{"code", 9}] = Lua.decode!(after_call, raised_value(exception))
          assert {:error, exception, after_eval} = Lua.eval(lua, "down(#{depth})")
          assert [{"code", 9}] = Lua.decode!(after_eval, raised_value(exception))
        end
      end

      test "a host function in a deep chain resolves what call_function and eval return", %{opts: opts} do
        probe = fn [inner], lua ->
          {:error, returned, after_call} = Lua.call_function(lua, inner, [])
          {:error, evaluated, after_eval} = Lua.eval(lua, "error({code = 9})")

          {[
             Lua.decode!(after_call, raised_value(returned)) == [{"code", 9}],
             Lua.decode!(after_eval, raised_value(evaluated)) == [{"code", 9}]
           ], lua}
        end

        lua = opts |> Lua.new() |> Lua.set!([:relay], &relay/2) |> Lua.set!([:probe], probe)

        {_, lua} =
          Lua.eval!(lua, """
          function down(n)
            if n == 0 then error({code = 9}) end
            relay(function() down(n - 1) end)
          end
          """)

        for depth <- [1, 5, 6, 20] do
          assert {[true, true], _} = Lua.eval!(lua, "return probe(function() down(#{depth}) end)")
        end
      end

      test "raising a rescued reference again never names another table", %{opts: opts} do
        callback = fn _, lua ->
          try do
            call_g([], lua)
          rescue
            e in Lua.RuntimeException ->
              {_, lua} = Lua.encode!(lua, %{who: "something else"})
              Lua.call_function!(lua, [:error], [e.value])
          end
        end

        lua = lua(opts, callback)

        assert {[false, message], _} = Lua.eval!(lua, "return pcall(cb)")
        assert message == @dead_table

        assert {:error, exception, _} = Lua.call_function(lua, [:inner], [])
        assert raised_value(exception) == @dead_table

        exception = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "cb()") end
        assert Exception.message(exception) =~ "it was made by a call that failed"
      end

      test "using a rescued reference says why, and only why", %{opts: opts} do
        callback = fn _, lua ->
          try do
            call_g([], lua)
          rescue
            e in Lua.RuntimeException -> {[nil, e.value], lua}
          end
        end

        script = "local _, value = cb() return pcall(function() return value.code end)"

        assert {[false, message], _} = Lua.eval!(lua(opts, callback), script)
        assert message =~ "cannot use a table that is not in this Lua state: it was made by a call that failed"
        refute message =~ "collection"
      end

      test "a table resolves through a deflua function", %{opts: opts} do
        lua = opts |> Lua.new() |> Lua.load_api(Callback)
        {_, lua} = Lua.eval!(lua, @script)

        assert_value_resolves(lua, :inner)
      end

      test "a host exception around the raised one keeps the callee's writes", %{opts: opts} do
        callback = fn args, lua ->
          try do
            call_g(args, lua)
          rescue
            e -> reraise WrappedError, [original: e], __STACKTRACE__
          end
        end

        lua = lua(opts, callback)

        assert {[false, "table"], _} = Lua.eval!(lua, "local ok = pcall(cb) return ok, type(n)")

        assert {:error, exception, lua} = Lua.call_function(lua, [:inner], [])
        assert Lua.get!(lua, [:n]) == []
        assert_no_state(exception)
        refute inspect(exception, limit: :infinity, structs: false) =~ "Lua.VM.State"
      end
    end
  end
end
