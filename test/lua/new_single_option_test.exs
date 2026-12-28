defmodule Lua.NewSingleOptionTest do
  use ExUnit.Case, async: true

  # `debug: false` is the default, so naming it gives the same VM through the
  # path that validates every option and patches the limits in.
  for opts <- [
        [sandboxed: []],
        [sandboxed: [[:os, :exit]]],
        [exclude: []],
        [exclude: [[:require]]],
        [exclude: [[:os, :getenv], [:require], [:package]]]
      ] do
    test "Lua.new(#{inspect(opts)}) is the VM the other options leave alone" do
      opts = unquote(opts)

      assert Lua.new(opts) == Lua.new(opts ++ [debug: false])
    end
  end

  test "a bad value is refused the same way with or without another option" do
    for opts <- [[sandboxed: :none], [exclude: :none]] do
      expected = catch_error(Lua.new(opts ++ [debug: false]))

      assert catch_error(Lua.new(opts)).__struct__ == expected.__struct__
    end
  end
end
