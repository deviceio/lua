defmodule Lua.NestedErrorValueTest do
  @moduledoc """
  An error raised by Lua that a host function called back into keeps the heap
  it was raised with, so a table error value still resolves afterwards.
  """
  use ExUnit.Case, async: true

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

  @modes [off: [], auto: [gc: :auto, gc_minor_after: 1, gc_major_pause: 100]]

  defp lua(opts, callback) do
    lua = Lua.set!(Lua.new(opts), [:cb], callback)
    {_, lua} = Lua.eval!(lua, @script)
    lua
  end

  defp call_g(_args, lua), do: Lua.call_function!(lua, [:g], [])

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
    assert_no_state(Map.get(exception, :original))
  end

  defp assert_no_state(_), do: :ok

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
          assert message == "error value is a table that is not in this Lua state"

          assert {:error, exception, _} = Lua.call_function(lua, [:inner], [])
          assert exception.value == "error value is a table that is not in this Lua state"
        end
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

      test "a call on another Lua state does not replace this one", %{opts: opts} do
        {_, other} = Lua.eval!(Lua.new(opts), "function g() error({other = true}) end")
        callback = fn _, _lua -> Lua.call_function!(other, [:g], []) end

        lua = lua(opts, callback)

        assert {[false, "function"], _} = Lua.eval!(lua, "local ok = pcall(cb) return ok, type(inner)")

        # Its table ids name other tables here, so the reference is not handed on.
        assert {:error, exception, _} = Lua.call_function(lua, [:inner], [])
        assert exception.value == "error value is from another Lua state"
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
