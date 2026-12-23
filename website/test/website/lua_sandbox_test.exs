defmodule Website.LuaSandboxTest do
  @moduledoc """
  Pins that `run/1` leaves the caller alone.

  The worker is `spawn_link`ed so its death is observable, and `run/1` traps
  exits only for its own duration. Any exit signal that escapes that window
  lands on a caller that is no longer trapping and takes it down — so `run/1`
  has to cut the link itself rather than hope the signal beats the restore.
  """

  use ExUnit.Case, async: true

  alias Website.LuaSandbox

  @timeout_source """
  local n = 0
  while true do
    n = n + 1
  end
  """

  test "a snippet stopped by the wall-clock timeout does not kill a non-trapping caller" do
    parent = self()

    caller =
      spawn(fn ->
        result = LuaSandbox.run(@timeout_source)
        # Keep working after `run/1` returns: a late exit signal has to have
        # somewhere to land for the race to be observable.
        Process.sleep(150)
        send(parent, {:survived, result.status})
      end)

    ref = Process.monitor(caller)

    assert_receive {:survived, :timeout}, 10_000
    assert_receive {:DOWN, ^ref, :process, ^caller, :normal}, 1_000
  end

  test "a snippet that finishes leaves nothing in the caller's mailbox" do
    Process.flag(:trap_exit, true)

    assert %{status: :ok, returns: ["3"]} = LuaSandbox.run("return 1 + 2")

    refute_receive {:EXIT, _pid, _reason}, 100
  end

  describe "what a run hands back as text" do
    # Each of these holds one large string many times over: cheap for the
    # script, but larger than the worker's memory if converted all at once.
    test "printing many references to a large string truncates the output" do
      result =
        LuaSandbox.run("""
        local s = string.rep("x", 1000000)
        local t = {}
        for i = 1, 100 do t[i] = s end
        print("before")
        print(table.unpack(t))
        """)

      assert result.status == :ok
      assert result.output == "before\n… output truncated"
    end

    test "returned values share one limit" do
      result =
        LuaSandbox.run("""
        local s = string.rep("x", 5000)
        local t = {}
        for i = 1, 2000 do t[i] = s end
        return table.unpack(t)
        """)

      assert result.status == :ok
      assert List.last(result.returns) == "… output truncated"
      assert Enum.sum(Enum.map(result.returns, &byte_size/1)) <= 100_100
    end

    test "a large error value is cut" do
      result = LuaSandbox.run(~S|error(string.rep("é", 500000))|)

      assert result.status == :error
      assert byte_size(result.error) < 11_000
      assert String.valid?(result.error)
      assert String.ends_with?(result.error, "… error truncated")
    end

    test "print shows infinity and NaN as Lua writes them" do
      assert LuaSandbox.run("print(1/0, -1/0, 0/0)").output == "inf\t-inf\tnan"
    end

    test "short output, returns and errors are unchanged" do
      result = LuaSandbox.run(~S|print(1, "two", nil, 3.0) return 4, "five"|)

      assert result.output == "1\ttwo\tnil\t3.0"
      assert result.returns == ["4", ~S|"five"|]

      assert LuaSandbox.run(~S|error("boom")|).error =~ "boom"
    end
  end

  describe "the bytecode listing" do
    defp listed(blocks), do: Enum.sum(Enum.map(blocks, &length(&1.instructions)))

    test "stops after 500 instructions and says how many it left out" do
      source = Enum.map_join(1..1_800, " ", &"x#{rem(&1, 150)}=#{&1}")

      assert {:ok, chunk, blocks} = LuaSandbox.compile(source)
      assert listed(blocks) == 500
      assert [%{omitted: omitted}] = blocks
      assert omitted == length(chunk.prototype.instructions) - 500
      assert listed(LuaSandbox.run(source).bytecode) == 500
    end

    test "holds no more than 50 functions" do
      assert {:ok, _, blocks} = LuaSandbox.compile(String.duplicate("f=function() end ", 500))
      assert length(blocks) == 50
      assert listed(blocks) <= 500
    end

    test "is whole for a short script" do
      assert {:ok, chunk, [block]} = LuaSandbox.compile("return 1 + 2")
      assert block.omitted == 0
      assert length(block.instructions) == length(chunk.prototype.instructions)
    end
  end

  test "a run hands back no more than 100 KB of output and of returned values" do
    result =
      LuaSandbox.run(~S"""
      for i = 1, 100 do print(string.rep("x", 9999)) end
      local r = {}
      for i = 1, 100 do r[i] = string.rep("y", 5000) .. i end
      return table.unpack(r)
      """)

    assert byte_size(result.output) <= 100_100
    assert Enum.sum(Enum.map(result.returns, &byte_size/1)) <= 100_100
  end
end
