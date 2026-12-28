defmodule Lua.VM.FunctionSizeNestedErrorTest do
  @moduledoc """
  A function measured inside a nested call keeps its charge, and the call keeps
  its writes, when an error carries them out through the host function.
  """
  use ExUnit.Case, async: true

  # `wrap` and `publish` make a host function over a new list of `n` numbers.
  @script """
  function f(n, fail) seen = n wrap(n) if fail then error({code = 9}) end end
  function p(n) seen = n publish(n) end
  """

  defp capture(data), do: fn _ -> [length(data)] end

  defp lua(opts) do
    lua =
      opts
      |> Lua.new()
      |> Lua.set!([:wrap], fn [n], lua ->
        {_function, lua} = Lua.encode!(lua, capture(Enum.to_list(1..n)))
        {[], lua}
      end)
      |> Lua.set!([:publish], fn [n], lua ->
        {[], Lua.set!(lua, [:made], capture(Enum.to_list(1..n)))}
      end)
      |> Lua.set!([:nested], fn [name | args], lua -> Lua.call_function!(lua, [name], args) end)

    {_, lua} = Lua.eval!(lua, @script)
    lua
  end

  defp run(opts, script) do
    {results, lua} = Lua.eval!(lua(opts), script)
    assert lua.state.cold.callback_mark == nil
    {results, lua.state.instruction_count}
  end

  # `error/1` crossing a host function reaches the host with its table.
  defp error_of(lua, args) do
    assert {:error, exception, lua} = Lua.call_function(lua, [:nested], args)
    {exception, lua}
  end

  defp raised_value(%{value: nil, original: original}), do: raised_value(original)
  defp raised_value(%{value: value}), do: value

  test "measuring is charged once whether or not the nested call then fails" do
    count = fn n, fail ->
      {results, count} = run([max_instructions: 100_000], "return pcall(nested, 'f', #{n}, #{fail}), seen")
      assert results == [not fail, n]
      count
    end

    charged = count.(8_000, false) - count.(1, false)

    assert charged > 500
    assert count.(8_000, true) - count.(1, true) == charged
  end

  test "a table raised after measuring still resolves" do
    {exception, lua} = error_of(lua(max_instructions: 100_000), ["f", 8_000, true])

    assert Lua.decode!(lua, raised_value(exception)) == [{"code", 9}]
    assert Lua.get!(lua, [:seen]) == 8_000
    assert lua.state.instruction_count >= 500
    assert lua.state.cold.callback_mark == nil
  end

  test "a refusal inside a nested call keeps the call's writes and its charge" do
    count = fn max_terms ->
      opts = [max_instructions: 100_000, max_function_terms: max_terms]

      {exception, lua} = error_of(lua(opts), ["f", 20_000])
      assert Exception.message(exception) =~ ":max_function_terms (#{max_terms})"
      assert Lua.get!(lua, [:seen]) == 20_000

      {[false, 20_000], count} = run(opts, "return pcall(nested, 'f', 20000), seen")
      count
    end

    # The walk stops at the limit: 14,400 more terms are 900 more instructions.
    assert_in_delta count.(16_000) - count.(1_600), 900, 100
  end

  test "a budget spent on measuring inside a nested call keeps the call's writes" do
    for name <- ["f", "p"] do
      {exception, lua} = error_of(lua(max_instructions: 1_000), [name, 20_000])
      assert Exception.message(exception) =~ "instruction budget exceeded"
      assert Lua.get!(lua, [:seen]) == 20_000

      assert {[false, 20_000], count} = run([max_instructions: 1_000], "return pcall(nested, '#{name}', 20000), seen")
      assert count >= 1_000
    end
  end

  test "a refusal after a rescued nested error is charged to the handed state" do
    lua =
      Lua.set!(lua(max_instructions: 100_000, max_function_terms: 16_000), [:retry], fn _, lua ->
        try do
          Lua.call_function!(lua, [:f], [1, true])
        rescue
          Lua.RuntimeException -> Lua.set!(lua, [:made], capture(Enum.to_list(1..20_000)))
        end

        []
      end)

    {[false, nil], lua} = Lua.eval!(lua, "return pcall(retry), seen")

    assert lua.state.instruction_count >= 1_000
    assert lua.state.cold.callback_mark == nil
  end
end
