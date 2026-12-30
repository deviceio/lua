defmodule SandboxingGuideJobNodeTest do
  @moduledoc "Runs the one-job-per-BEAM recipe as `guides/sandboxing.md` prints it."
  use ExUnit.Case, async: true

  @guide Path.expand("../guides/sandboxing.md", __DIR__)

  defp code(start) do
    [code] = Regex.run(~r/```elixir\n(#{Regex.escape(start)}.*?)\n```/s, File.read!(@guide), capture: :all_but_first)
    code
  end

  # `+hmaxib` is an OTP 27 flag, as the guide says.
  if String.to_integer(System.otp_release()) < 27, do: @moduletag(:skip)

  # The job's node loads modules from disk, so the recipe is compiled to files.
  # Besides the guide's own, a copy with more time and one whose CPU limit
  # comes before its clock.
  setup_all do
    if String.to_integer(System.otp_release()) >= 27 do
      recipe = code("defmodule LuaJob do")
      dir = Path.join(System.tmp_dir!(), "lua-job-node-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      [_, node] = String.split(recipe, "defmodule JobNode do")
      node = "defmodule JobNode do" <> node

      patient = node |> rename("PatientJobNode") |> set("@timeout_ms", "5_000", "60_000")

      short_of_cpu =
        node
        |> rename("CpuJobNode")
        |> set("@timeout_ms", "5_000", "60_000")
        |> set("@cpu_seconds", "10", "4")

      for source <- [recipe, patient, short_of_cpu],
          {module, beam} <- Code.compile_string(source) do
        File.write!(Path.join(dir, "#{module}.beam"), beam)
      end

      Code.prepend_path(dir)
      on_exit(fn -> Code.delete_path(dir) end)
    end

    :ok
  end

  defp rename(code, name), do: String.replace(code, "defmodule JobNode do", "defmodule #{name} do")

  defp set(code, attribute, from, to) do
    [before, rest] = String.split(code, "#{attribute} #{from}\n")
    before <> "#{attribute} #{to}\n" <> rest
  end

  defp job(source, options \\ []), do: apply(PatientJobNode, :run, [source, options])

  test "gives what the guide shows" do
    block = String.replace(code("[\n  JobNode.run("), "JobNode.run", "PatientJobNode.run")
    {results, _bindings} = Code.eval_string(block)

    assert results == [
             {:ok, [2]},
             {:error, "Lua runtime error: instruction budget exceeded"},
             {:error, :out_of_memory}
           ]
  end

  test "stops an endless loop by the clock" do
    assert apply(JobNode, :run, ["while true do end"]) == {:error, :timeout}
  end

  test "stops it by the CPU limit when the clock is too slow" do
    assert apply(CpuJobNode, :run, ["while true do end"]) == {:error, :job_died}
  end

  test "stops one large library call" do
    source = "local s = string.rep('x', 60000000) return #string.reverse(s)"
    assert job(source, max_string_bytes: :infinity) == {:error, :out_of_memory}
  end

  test "refuses a reply which is too large" do
    source = "local s = string.rep('x', 100000) local t = {} for i = 1, 100 do t[i] = s end return t"
    assert job(source) == {:error, :reply_too_large}
  end

  test "gives a script's error, cut to size" do
    assert {:error, message} = job("error(string.rep('x', 100000))")
    assert byte_size(message) == 1_000
    assert :binary.referenced_byte_size(message) == 1_000
  end
end
