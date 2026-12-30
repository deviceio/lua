defmodule Website.OutputCollectionTest do
  # Not async: it traces every new process.
  use ExUnit.Case, async: false

  alias Website.LuaSandbox

  # A server under load may not get to the printed output for a while. The run
  # waits for it: it never reports success with the output left out.
  test "a run waits for its output however long the collector takes" do
    :erlang.trace(:new_processes, true, [:receive, :send])
    on_exit(fn -> :erlang.trace(:new_processes, false, [:receive, :send]) end)

    # The loop leaves time to hold the collector back before it is asked.
    source = "print('kept') for i = 1, 500000 do end"
    run = Task.async(fn -> LuaSandbox.run(source, nil, timeout_ms: 30_000) end)

    assert_receive {:trace, collector, :receive, {:line, "kept"}}, 30_000
    :erlang.suspend_process(collector)
    # Seen at the sender: a suspended process takes nothing in.
    assert_receive {:trace, _, :send, {:dump, _}, ^collector}, 30_000

    # Far longer than any fixed wait the run could be tempted to give up after.
    refute Task.yield(run, 500)
    :erlang.resume_process(collector)

    assert %{status: :ok, output: "kept"} = Task.await(run, 30_000)
  end
end
