defmodule Lua.GCEvents do
  @moduledoc """
  Collects the `[:lua, :gc]` telemetry events the current process causes.

  Handlers are global, so one only records events sent from the process that
  attached it, and async tests do not see each other's collections.
  """

  @events [[:lua, :gc, :start], [:lua, :gc, :stop], [:lua, :gc, :exception]]

  @doc """
  Runs `fun` and returns its result with the events it caused, oldest first, as
  `{:start | :stop | :exception, measurements, metadata}`.
  """
  def capture(fun) do
    ref = make_ref()
    :ok = :telemetry.attach_many(ref, @events, &__MODULE__.handle/4, {self(), ref})

    try do
      result = fun.()
      {result, drain(ref, [])}
    after
      :telemetry.detach(ref)
    end
  end

  def handle([:lua, :gc, event], measurements, metadata, {pid, ref}) do
    if self() == pid, do: send(pid, {ref, {event, measurements, metadata}})
  end

  defp drain(ref, events) do
    receive do
      {^ref, event} -> drain(ref, [event | events])
    after
      0 -> Enum.reverse(events)
    end
  end
end
