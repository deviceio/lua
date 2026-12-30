defmodule Lua.RescuedErrorValuePropertyTest do
  @moduledoc """
  Whatever host functions an error table passes through, a script or a host
  that can read it afterwards reads the table that was raised, and never
  another one.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  defmodule WrappedError do
    @moduledoc false
    defexception [:original]

    def message(%{original: original}), do: Exception.message(original)
  end

  # What one layer does with the failure of the layer under it. All but
  # `:script_rethrow` are host functions.
  @layers [
    :call,
    :eval,
    :reraise,
    :host_exception,
    :runtime_exception,
    :call_function,
    :call_function_raise,
    :call_function_host_exception,
    :eval3_host_exception,
    :value_as_reason,
    :value_returned,
    :value_raised_again,
    :allocate_then_call,
    :kept,
    :other_state,
    :script_rethrow
  ]

  @modes [off: [], auto: [gc: :auto, gc_minor_after: 1, gc_major_pause: 100]]

  # A table the script is handed is the raised one, or cannot be read at all.
  @caught """
  local ok, value = pcall(top)
  local later = {tag = 'later'}
  if type(value) ~= 'table' then return ok end
  local readable, tag = pcall(function() return value.tag end)
  if readable then return ok, tag end
  return ok
  """

  for {mode, opts} <- @modes do
    property "no error value names another table, with gc #{mode}" do
      check all(
              layers <- list_of(member_of(@layers), min_length: 1, max_length: 9),
              max_runs: 200
            ) do
        lua = build(unquote(opts), layers)

        {results, _} = Lua.eval!(lua, @caught)
        assert results in [[true], [false], [false, "raised"]]

        assert_returned(lua)
        assert_raised(lua)
      end
    end
  end

  # `Lua.call_function/3` returns the state the error belongs to, so every
  # reference in the exception it returns can be read with that state.
  defp assert_returned(lua) do
    case Lua.call_function(lua, ["top"], []) do
      {:ok, _, _} ->
        :ok

      {:error, exception, lua} ->
        {_, lua} = Lua.encode!(lua, %{tag: "later"})

        for reference <- references(exception) do
          assert Lua.decode!(lua, reference) == [{"tag", "raised"}]
        end
    end
  end

  # `Lua.call_function!/3` returns no state, so a reference is either refused by
  # the state the call was made on, or names the raised table.
  defp assert_raised(lua) do
    Lua.call_function!(lua, ["top"], [])
  rescue
    exception ->
      {_, lua} = Lua.encode!(lua, %{tag: "later"})

      for reference <- references(exception) do
        case decode(lua, reference) do
          {:ok, decoded} -> assert decoded == [{"tag", "raised"}]
          :refused -> :ok
        end
      end
  end

  defp decode(lua, reference) do
    {:ok, Lua.decode!(lua, reference)}
  rescue
    Lua.RuntimeException -> :refused
  end

  # The table references held by an exception and those it wraps.
  defp references(%_{} = exception) do
    own =
      case exception do
        %{value: {:tref, _} = reference} -> [reference]
        _ -> []
      end

    own ++ references(Map.get(exception, :original))
  end

  defp references(_), do: []

  # `f0` raises; `f1` calls `f0` through the first layer, and so on; `top` is
  # the last of them.
  defp build(opts, layers) do
    lua =
      opts
      |> Lua.new()
      |> Lua.set!([:keep], &keep/2)

    {_, lua} =
      Lua.eval!(lua, """
      function old() error({tag = 'old'}) end
      function f0() local t = {tag = 'raised'} error(t) end
      keep()
      """)

    assert_received {:kept, kept}

    lua =
      layers
      |> Enum.with_index(1)
      |> Enum.reduce(lua, fn {layer, index}, lua -> add_layer(lua, layer, index, kept) end)

    {_, lua} = Lua.eval!(lua, "top = f#{length(layers)}")
    lua
  end

  defp keep(_, lua) do
    Lua.call_function!(lua, ["old"], [])
  rescue
    exception ->
      send(self(), {:kept, exception})
      []
  end

  defp add_layer(lua, :script_rethrow, index, _kept) do
    {_, lua} =
      Lua.eval!(lua, """
      function f#{index}()
        local ok, value = pcall(f#{index - 1})
        local other = {tag = 'other'}
        if not ok then error(value) end
      end
      """)

    lua
  end

  defp add_layer(lua, layer, index, kept) do
    inner = "f#{index - 1}"
    lua = Lua.set!(lua, ["h#{index}"], fn _, lua -> host(layer, lua, inner, kept) end)

    {_, lua} =
      Lua.eval!(lua, """
      function f#{index}()
        local value = h#{index}()
        local other = {tag = 'other'}
        if value ~= nil then error(value) end
      end
      """)

    lua
  end

  defp host(:call, lua, inner, _), do: Lua.call_function!(lua, [inner], [])
  defp host(:eval, lua, inner, _), do: Lua.eval!(lua, "#{inner}()")

  defp host(:reraise, lua, inner, _) do
    Lua.call_function!(lua, [inner], [])
  rescue
    e -> reraise e, __STACKTRACE__
  end

  defp host(:host_exception, lua, inner, _) do
    Lua.call_function!(lua, [inner], [])
  rescue
    e -> reraise WrappedError, [original: e], __STACKTRACE__
  end

  defp host(:runtime_exception, lua, inner, _) do
    Lua.call_function!(lua, [inner], [])
  rescue
    e -> reraise Lua.RuntimeException, e, __STACKTRACE__
  end

  defp host(:call_function, lua, inner, _) do
    case Lua.call_function(lua, [inner], []) do
      {:ok, values, lua} -> {values, lua}
      {:error, e, lua} -> {:error, raised_value(e), lua}
    end
  end

  defp host(:call_function_raise, lua, inner, _) do
    case Lua.call_function(lua, [inner], []) do
      {:ok, values, lua} -> {values, lua}
      {:error, e, _} -> raise e
    end
  end

  defp host(:call_function_host_exception, lua, inner, _) do
    case Lua.call_function(lua, [inner], []) do
      {:ok, values, lua} -> {values, lua}
      {:error, e, _} -> raise WrappedError, original: e
    end
  end

  defp host(:eval3_host_exception, lua, inner, _) do
    case Lua.eval(lua, "#{inner}()") do
      {:ok, _, lua} -> {[], lua}
      {:error, e, _} -> raise WrappedError, original: e
    end
  end

  # The last three hand on the reference a rescued exception holds, after
  # making a table that would take its id.
  defp host(:value_as_reason, lua, inner, _) do
    Lua.call_function!(lua, [inner], [])
  rescue
    e ->
      {_, lua} = Lua.encode!(lua, %{tag: "other"})
      {:error, raised_value(e), lua}
  end

  defp host(:value_returned, lua, inner, _) do
    Lua.call_function!(lua, [inner], [])
  rescue
    e ->
      {_, lua} = Lua.encode!(lua, %{tag: "other"})
      {[raised_value(e)], lua}
  end

  defp host(:value_raised_again, lua, inner, _) do
    Lua.call_function!(lua, [inner], [])
  rescue
    e ->
      {_, lua} = Lua.encode!(lua, %{tag: "other"})
      Lua.call_function!(lua, [:error], [raised_value(e)])
  end

  defp host(:allocate_then_call, lua, inner, _) do
    {_, lua} = Lua.encode!(lua, %{tag: "other"})
    Lua.call_function!(lua, [inner], [])
  end

  defp host(:kept, _lua, _inner, kept), do: raise(WrappedError, original: kept)

  defp host(:other_state, _lua, _inner, _), do: Lua.eval!(Lua.new(), "error({tag = 'foreign'})")

  # The value on the innermost exception that has one.
  defp raised_value(%{value: nil, original: original}), do: raised_value(original)
  defp raised_value(%{value: value}), do: value
  defp raised_value(_), do: nil
end
