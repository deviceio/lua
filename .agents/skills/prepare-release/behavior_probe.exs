# Runs every `*.lua` file in a directory through a fresh `Lua.new/0` state and
# prints one stable line per file: the returned values, or the exception module
# and message. Run it once under the last release tag and once under the
# candidate, then diff the two outputs.
#
#     mix run --no-start .agents/skills/prepare-release/behavior_probe.exs PROBE_DIR > out.txt
#
# A probe is a Lua chunk that returns whatever it wants to observe. Keep each
# one small and deterministic: no os.time(), no math.random() without a seed,
# no printing addresses. Wrap risky calls in pcall and return the status and
# message if the failure shape is the thing being checked. A probe that reads
# a feature the tag does not have simply errors under the tag, which is the
# difference you want to see.
#
# The output format is deliberately dull so that `diff` is the only tool needed.

defmodule BehaviorProbe do
  @moduledoc false

  def run([dir]) do
    dir
    |> Path.join("*.lua")
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.each(fn path ->
      IO.puts("#{Path.basename(path, ".lua")} => #{outcome(File.read!(path))}")
    end)
  end

  def run(_), do: IO.puts(:stderr, "usage: behavior_probe.exs PROBE_DIR") && System.halt(2)

  defp outcome(source) do
    task = Task.async(fn -> evaluate(source) end)

    case Task.yield(task, 10_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, text} -> text
      nil -> "TIMEOUT after 10s"
      {:exit, reason} -> "EXIT #{inspect(reason, limit: 5)}"
    end
  end

  defp evaluate(source) do
    {values, _lua} = Lua.eval!(Lua.new(), source)
    "ok " <> inspect(values, limit: 50, printable_limit: 200)
  rescue
    exception ->
      message = exception |> Exception.message() |> String.replace(~r/\s*\n\s*/, " | ") |> String.slice(0, 400)
      "raise #{inspect(exception.__struct__)}: #{message}"
  catch
    kind, reason -> "#{kind} #{inspect(reason, limit: 5)}"
  end
end

BehaviorProbe.run(System.argv())
