defmodule Website.SharedLimitsTest do
  # Takes every slot of the site's gate, so nothing else may run meanwhile.
  use ExUnit.Case, async: false

  alias Website.GcSession
  alias Website.LuaSandbox
  alias Website.RunGate

  defp take_every_slot do
    test = self()

    for slot <- 1..RunGate.limits().slots do
      pid =
        spawn(fn ->
          send(test, {:held, RunGate.acquire({:test, slot})})
          Process.sleep(:infinity)
        end)

      on_exit(fn -> Process.exit(pid, :kill) end)
      assert_receive {:held, :ok}, 5_000
    end
  end

  test "the playground is turned away when every slot is taken" do
    take_every_slot()

    assert %{status: :error, error: error} = LuaSandbox.run("return 1", "visitor")
    assert error =~ "busy"
  end

  test "a memory page session is turned away too, and keeps its state" do
    {:ok, pid} = GcSession.start(address: "turned-away")
    take_every_slot()

    GcSession.run(pid, "a = {}", 1, false)

    assert_receive {:gc_session, ^pid, :busy}, 5_000
    assert Process.alive?(pid)
    GcSession.stop(pid)
  end
end
