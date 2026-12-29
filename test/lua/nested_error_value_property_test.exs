defmodule Lua.NestedErrorValuePropertyTest do
  @moduledoc """
  However host functions are stacked between a `pcall` and an error, the script
  gets the very value it raised, or a string. It never gets a reference that
  came from somewhere else.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  @layers ~w(relay evaluate reraise returning wrap bare)

  # What raises at the bottom: the script itself, or a host function that ran
  # something in a state other than the one the script is in.
  @leaves ~w(own one_arg two_arg wrapped two_deep stale)

  property "a script never receives a reference it did not create" do
    check all(
            layers <- list_of(member_of(@layers), max_length: 5),
            leaf <- member_of(@leaves),
            raised <- member_of(["mine", "{}", "function() end", "print", "coroutine.create(print)"]),
            pad <- integer(0..30)
          ) do
      raise_it = "for i = 1, #{pad} do local t = {} end error(#{raised})"
      call = if leaf == "own", do: "error(mine)", else: "#{leaf}()"
      body = List.foldr(layers, call, fn layer, inner -> "#{layer}(function() #{inner} end)" end)

      script = """
      mine = {}
      local ok, e = pcall(function() #{body} end)
      return ok, type(e), rawequal(e, mine)
      """

      assert {[false, type, same], _} = Lua.eval!(lua(raise_it), script)

      if leaf == "own",
        do: assert(same or type in ["string", "nil"], script),
        else: assert(type in ["string", "nil"], script)
    end
  end

  defp lua(code) do
    run = fn -> Lua.eval!(Lua.new(), code) end

    wrapped = fn _, _ ->
      try do
        run.()
      rescue
        e -> raise Lua.RuntimeException, e
      end
    end

    two_deep = fn _, _ ->
      Lua.new()
      |> Lua.set!([:relay], &relay/2)
      |> Lua.eval!("relay(function() relay(function() #{code} end) end)")
    end

    # A one-argument function evaluating on a `lua` a callback was handed
    # before the script went on.
    stale = fn _, lua ->
      earlier = lua
      {_, lua} = Lua.eval!(Lua.set!(lua, [:inner], fn _ -> Lua.eval!(earlier, code) end), "local t = {} inner()")
      {[], lua}
    end

    Enum.reduce(
      [
        relay: &relay/2,
        evaluate: &evaluate/2,
        reraise: &reraising/2,
        returning: &returning/2,
        wrap: &wrap/2,
        bare: &bare/2,
        one_arg: fn _ -> run.() end,
        two_arg: fn _, _ -> run.() end,
        wrapped: wrapped,
        two_deep: two_deep,
        stale: stale
      ],
      Lua.new(),
      fn {name, fun}, lua -> Lua.set!(lua, [name], fun) end
    )
  end

  defp relay([fun], lua), do: Lua.call_function!(lua, fun, [])

  defp evaluate([fun], lua), do: Lua.eval!(Lua.set!(lua, [:arg], fun), "arg()")

  defp reraising([fun], lua) do
    case Lua.eval(Lua.set!(lua, [:arg], fun), "arg()") do
      {:ok, values, lua} -> {values, lua}
      {:error, e, _lua} -> raise e
    end
  end

  defp returning([fun], lua) do
    case Lua.call_function(lua, fun, []) do
      {:ok, values, lua} -> {values, lua}
      {:error, e, lua} -> {:error, e.value, lua}
    end
  end

  defp wrap([fun], lua) do
    Lua.call_function!(lua, fun, [])
  rescue
    e -> reraise Lua.RuntimeException, e, __STACKTRACE__
  end

  defp bare([fun], lua) do
    Lua.call_function!(lua, fun, [])
  rescue
    e in Lua.RuntimeException -> reraise e.original, __STACKTRACE__
  end
end
