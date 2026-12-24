defmodule SandboxingGuideTest do
  @moduledoc "Runs the process wrapper and the deadline example as `guides/sandboxing.md` prints them."
  use ExUnit.Case, async: true

  @guide Path.expand("../guides/sandboxing.md", __DIR__)

  defp code(start) do
    [code] = Regex.run(~r/```elixir\n(#{Regex.escape(start)}.*?)\n```/s, File.read!(@guide), capture: :all_but_first)
    code
  end

  # The recipe's second-long timeout can fire on a busy machine before a script
  # reaches the end a test is about. Those tests run the same code with more time.
  defp patient(code) do
    patient =
      code
      |> String.replace("defmodule SafeLua do", "defmodule PatientSafeLua do")
      |> String.replace("@timeout_ms 1_000", "@timeout_ms 20_000")

    [_, _] = String.split(patient, "@timeout_ms 20_000")
    patient
  end

  setup_all do
    if String.to_integer(System.otp_release()) >= 27 do
      recipe = code("defmodule SafeLua do")
      Code.eval_string(recipe)
      Code.eval_string(patient(recipe))
    end

    :ok
  end

  test "the deadline example stops an endless loop" do
    {{:error, message}, _bindings} = Code.eval_string(code("lua = Lua.new(max_instructions: 10_000_000) |>"))
    assert message =~ "deadline exceeded" or message =~ "instruction budget exceeded"
  end

  test "the source size example refuses a large script" do
    {value, _bindings} = Code.eval_string(code("untrusted_source = String.duplicate"))
    assert value == {:error, :source_too_large}
  end

  test "the nesting depth example refuses deeply nested source" do
    {result, _bindings} = Code.eval_string(code("lua = Lua.new(max_nesting_depth: 200)"))
    assert result
  end

  describe "SafeLua" do
    # `include_shared_binaries` is an OTP 27 option, as the guide says.
    if String.to_integer(System.otp_release()) < 27, do: @describetag(:skip)

    # In a process of its own that traps nothing. Gives the result, and what the
    # recipe left behind: messages, and whether the caller still traps no exits.
    defp run(source, recipe \\ PatientSafeLua) do
      {caller, ref} =
        spawn_monitor(fn ->
          result = apply(recipe, :run, [Lua.new(), source])
          # Long enough for a late exit signal to arrive.
          Process.sleep(100)
          exit({:survived, result, Process.info(self(), [:messages, :trap_exit])})
        end)

      assert_receive {:DOWN, ^ref, :process, ^caller, reason}, 30_000
      assert {:survived, result, [messages: [], trap_exit: false]} = reason
      result
    end

    test "returns what a script returns" do
      assert run("return 1 + 1, 'x'") == {:ok, [2, "x"]}
    end

    test "stops an endless loop, and the caller survives it" do
      for _ <- 1..3, do: assert(run("while true do end", SafeLua) == {:error, :timeout})
    end

    test "stops a script that fills the memory, and the caller survives it" do
      assert run("local t = {} for i = 1, 1e9 do t[i] = string.rep('x', 1000000) end") == {:error, :memory_limit}
    end

    @tag :capture_log
    test "returns the error of a script that fails" do
      assert {:error, {%Lua.RuntimeException{} = error, _stacktrace}} = run("error('no')")
      assert Exception.message(error) =~ "no"
    end

    @tag :capture_log
    test "a loop ends on its own after its caller is killed" do
      test = self()
      lua = Lua.set!(Lua.new(), [:started], fn _ -> send(test, {:worker, self()}) && [] end)
      caller = spawn(fn -> apply(SafeLua, :run, [lua, "started() while true do end"]) end)

      assert_receive {:worker, worker}, 5_000
      ref = Process.monitor(worker)
      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^ref, :process, ^worker, {%Lua.RuntimeException{}, _}}, 30_000
    end
  end
end
