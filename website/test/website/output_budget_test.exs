defmodule Website.OutputBudgetTest do
  @moduledoc """
  A run's text is held to its budget where it is produced: what goes past it is
  never put into a message.
  """

  # Traces every process started while a test runs, so it runs alone.
  use ExUnit.Case, async: false

  alias Website.GcSession
  alias Website.LuaSandbox

  @bytes 100_000
  @lines 5_000
  @error_bytes 10_000
  @note "… output truncated"

  # Runs `source` and returns, beside its result, the printed lines that were
  # sent from the script's process to its collector.
  defp traced(source, opts \\ []) do
    test = self()
    tracer = spawn_link(fn -> trace_loop([], test) end)
    :erlang.trace(:new_processes, true, [:send, {:tracer, tracer}])

    result =
      try do
        LuaSandbox.run(source, nil, [bytecode: false] ++ opts)
      after
        :erlang.trace(:new_processes, false, [:send])
      end

    ref = :erlang.trace_delivered(:all)
    assert_receive {:trace_delivered, :all, ^ref}
    send(tracer, :report)
    assert_receive {:sent, lines}

    {result, lines}
  end

  defp trace_loop(lines, test) do
    receive do
      {:trace, _, :send, {:line, line}, _} -> trace_loop([line | lines], test)
      :report -> send(test, {:sent, Enum.reverse(lines)})
      _ -> trace_loop(lines, test)
    end
  end

  defp printed_bytes(lines), do: Enum.sum(Enum.map(lines, &(byte_size(&1) + 1))) - 1

  describe "what is sent while a script prints" do
    test "stops at the line cap" do
      {result, lines} = traced("for i = 1, 20000 do print(i) end")

      assert length(lines) == @lines
      assert String.ends_with?(result.output, "\n5000\n" <> @note)
    end

    test "stops at the byte cap" do
      {result, lines} = traced("local s = string.rep('x', 999) for i = 1, 1000 do print(s) end")

      assert length(lines) == 100
      assert printed_bytes(lines) <= @bytes
      assert String.ends_with?(result.output, @note)
    end

    test "stays stopped when each print is inside a pcall that then fails" do
      {result, lines} =
        traced("""
        local p = print
        for i = 1, 3000 do
          pcall(function() p(string.rep("x", 100)) error("no") end)
        end
        """)

      assert result.status == :ok
      assert printed_bytes(lines) <= @bytes
      assert length(lines) <= div(@bytes, 101) + 1
    end

    test "stays stopped across callbacks" do
      {result, lines} =
        traced("""
        string.gsub(string.rep("x", 4000), "x", function() print("a") end)
        string.gsub(string.rep("x", 4000), "x", function() print("b") end)
        local t = {} for i = 1, 100 do t[i] = -i end
        table.sort(t, function(a, b) print("c") return a < b end)
        """)

      assert result.status == :ok
      assert length(lines) == @lines
    end

    test "is nothing for a line that does not fit, and nothing after it" do
      {result, lines} =
        traced("print('before') print(string.rep('x', 200000)) print('after')")

      assert lines == ["before"]
      assert result.output == "before\n" <> @note
    end

    test "is bounded when the script then fails" do
      {result, lines} = traced("for i = 1, 20000 do print(i) end error('boom')")

      assert result.status == :error
      assert length(lines) == @lines
      assert result.error =~ "boom"
    end

    test "starts afresh with each run" do
      LuaSandbox.run("for i = 1, 20000 do print(i) end")

      assert LuaSandbox.run("print('next')").output == "next"
    end

    test "counts bytes that are not UTF-8 as the text that replaces them" do
      {result, lines} = traced("for i = 1, 100 do print(string.rep('\\255', 999)) end")

      assert printed_bytes(Enum.map(lines, &String.replace_invalid/1)) <= @bytes
      assert String.valid?(result.output)
    end
  end

  describe "printed output at the thresholds" do
    test "no output" do
      assert LuaSandbox.run("return").output == ""
    end

    test "as many bytes as the cap, and one more" do
      exact = LuaSandbox.run("print(string.rep('x', #{@bytes}))")
      assert exact.output == String.duplicate("x", @bytes)

      over = LuaSandbox.run("print(string.rep('x', #{@bytes + 1}))")
      assert over.output == @note
    end

    test "the newlines between lines and the tabs within them count" do
      # 50,000 bytes, a newline, and 49,999 bytes.
      exact =
        "print(string.rep('a', 50000)) print(string.rep('b', 24999), string.rep('c', 24999))"

      assert byte_size(LuaSandbox.run(exact).output) == @bytes

      over = LuaSandbox.run(exact <> " print('')")
      assert String.ends_with?(over.output, "\n" <> @note)
      assert byte_size(over.output) <= @bytes + byte_size("\n" <> @note)
    end

    test "as many empty lines as the cap, and one more" do
      exact = LuaSandbox.run("for i = 1, #{@lines} do print() end")
      assert exact.output == String.duplicate("\n", @lines - 1)

      over = LuaSandbox.run("for i = 1, #{@lines + 1} do print() end")
      # The last line that fits ends with its newline, and the note follows it.
      assert over.output == String.duplicate("\n", @lines) <> @note
    end

    test "a character of several bytes is never cut in half" do
      result = LuaSandbox.run("for i = 1, 100 do print(string.rep('é', 1000)) end")

      assert String.valid?(result.output)
      assert byte_size(result.output) <= @bytes + byte_size("\n" <> @note)
    end
  end

  describe "what `io.write` sends" do
    test "is held to the cap once it is valid UTF-8" do
      result = LuaSandbox.run("io.write(string.rep('\\255', 90000))", nil, profile: :files)

      assert String.valid?(result.output)
      assert byte_size(result.output) <= @bytes + byte_size("\n" <> @note)
      assert String.ends_with?(result.output, @note)
    end

    test "keeps a character that arrives in two writes" do
      result = LuaSandbox.run("io.write('\\195') io.write('\\169')", nil, profile: :files)

      assert result.output == "é"
    end

    test "keeps a character that `io.write` begins and `print` finishes" do
      result = LuaSandbox.run("io.write('\\195') print('\\169')", nil, profile: :files)

      assert result.output == "é"
    end

    test "as small slices of large strings is kept without keeping the strings" do
      result =
        LuaSandbox.run(
          """
          for i = 1, 6 do
            local big = string.rep(tostring(i), 8000000)
            io.write(big:sub(1, 1000))
          end
          io.write("end")
          """,
          nil,
          profile: :files
        )

      assert result.status == :ok
      assert byte_size(result.output) == 6003
    end
  end

  describe "returned values and errors" do
    test "the separators between returned values count" do
      result =
        LuaSandbox.run("local t = {} for i = 1, 60000 do t[i] = 1 end return table.unpack(t)")

      shown = Enum.join(result.returns, ", ")
      assert List.last(result.returns) == @note
      assert byte_size(shown) <= @bytes + byte_size(", " <> @note)
    end

    test "an error message of bytes that are not UTF-8 is cut as the text that replaces them" do
      result = LuaSandbox.run("error(string.rep('\\255', 90000))")

      assert String.valid?(result.error)
      assert byte_size(result.error) <= @error_bytes + byte_size("… error truncated")
    end

    test "a short error message of such bytes is valid text" do
      result = LuaSandbox.run("error('\\255\\254')")

      assert String.valid?(result.error)
    end

    test "a run that prints, returns and fails stays within its three budgets" do
      result =
        LuaSandbox.run("""
        for i = 1, 20000 do print(string.rep("x", 100)) end
        error(string.rep("y", 500000))
        """)

      assert byte_size(result.output) <= @bytes + byte_size("\n" <> @note)
      assert byte_size(result.error) <= @error_bytes + byte_size("… error truncated")
      assert :erlang.external_size(result) < @bytes + @error_bytes + 1_000
    end
  end

  describe "the memory page" do
    defp session(opts) do
      {:ok, pid} = GcSession.start([address: make_ref()] ++ opts)
      Process.monitor(pid)
      on_exit(fn -> GcSession.stop(pid) end)
      pid
    end

    defp run(pid, source, times \\ 1) do
      GcSession.run(pid, source, times, false)
      assert_receive {:gc_session, ^pid, {:result, view}}, 5_000
      view
    end

    test "sends only the last collections of a request" do
      pid = session(auto?: true, minor_after: 50)
      view = run(pid, "for i = 1, 300000 do local t = {} end")

      assert length(view.events) == GcSession.limits().events
    end

    test "carries on after a run that collected and then failed" do
      pid = session(auto?: true, minor_after: 50)
      assert run(pid, "for i = 1, 1000 do local t = {} end error('boom')").error =~ "boom"

      assert run(pid, "print('still here')").output == ["still here"]
      refute_received {:DOWN, _, :process, ^pid, _}
    end

    test "does not count what a run that failed freed" do
      pid = session(auto?: true, minor_after: 50)
      make = "for i = 1, 1000 do local t = {} end"
      good = run(pid, make)

      assert good.freed > 0

      for _ <- 1..2 do
        failed = run(pid, make <> " error('boom')")
        assert failed.error =~ "boom"
        assert failed.events != []
        assert failed.freed == good.freed
      end

      empty = run(pid, "")
      assert List.last(empty.history).without == List.last(good.history).without
    end

    test "keeps printed lines however often it collected" do
      pid = session(auto?: true, minor_after: 50)
      view = run(pid, "for i = 1, 20000 do local t = {} end print('hello')")

      assert view.output == ["hello"]
    end

    test "says when it stopped keeping printed lines" do
      pid = session([])
      max = GcSession.limits().output_lines

      assert run(pid, "for i = 1, #{max} do print(i) end").output |> length() == max

      view = run(pid, "for i = 1, 1000 do print(i) end")
      assert length(view.output) == max + 1
      assert List.last(view.output) == @note
    end
  end
end
