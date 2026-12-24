defmodule Lua.VM.GCSuiteStressTest do
  @moduledoc """
  The official Lua 5.3 suite, with a minor collection inside every native call, the
  collector's invariants checked at every 50th (`GC_CHECK_EVERY`), and a minor and
  a major collection at the end of each file.
  """
  use ExUnit.Case, async: true

  alias Lua.GCCheck
  alias Lua.SuiteRunner

  @moduletag :lua53
  @moduletag :gc_suite
  # Only a guard against a hang: gc.lua alone runs for a minute on an idle machine,
  # and many times that on a busy one.
  @moduletag timeout: 1_800_000

  @dir "test/lua53_tests"
  # Files the suite runner does not run either.
  @deferred ~w(main.lua files.lua attrib.lua verybig.lua)
  @skips SuiteRunner.load_skip_map!("test/lua53_skips.exs")
  @every String.to_integer(System.get_env("GC_CHECK_EVERY", "50"))

  for file <- @dir |> File.ls!() |> Enum.filter(&String.ends_with?(&1, ".lua")) |> Enum.sort(), file not in @deferred do
    entries = Map.get(@skips, file, [])

    if !Enum.any?(entries, &(&1.lines == :all)) do
      @file_name file
      @ranges Enum.map(entries, & &1.lines)

      test "#{file} under collection stress" do
        source = @dir |> Path.join(@file_name) |> File.read!() |> SuiteRunner.apply_skip_ranges(@ranges)
        lua = @dir |> SuiteRunner.prepare() |> GCCheck.stress_natives(check: @every)

        ExUnit.CaptureIO.capture_io(fn ->
          {_, lua} = Lua.eval!(lua, source, source: @file_name)
          GCCheck.invariant!(lua.state)

          for mode <- [:minor, :major] do
            GCCheck.collected!(lua.state, Lua.gc(lua, mode: mode).state, [], mode)
          end
        end)
      end
    end
  end
end
