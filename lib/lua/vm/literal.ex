defmodule Lua.VM.Literal do
  @moduledoc false
  # A table that is known whole before a program runs, made by one instruction:
  # a value put in the hole of a template compiled with its module. It does what
  # the instructions of the same table constructor do, in their order: the outer
  # table is made first, keys are stored as they come, positional values a batch
  # at a time, and each full batch is charged. Each run makes new tables.

  alias Lua.VM.Executor
  alias Lua.VM.Limits
  alias Lua.VM.State
  alias Lua.VM.Table

  @type spec :: {:list, [term()]} | {:record, [{term(), term()}]}

  # `tally` is the engine's running instruction count.
  @spec load(spec(), State.t(), non_neg_integer()) :: {{:tref, non_neg_integer()}, State.t(), non_neg_integer()}
  def load({:list, items}, state, tally) do
    {tref, state} = State.alloc_table(state)
    {state, tally} = batches(items, tref, 0, state, tally)
    {tref, state, tally}
  end

  def load({:record, pairs}, state, tally) do
    {{:tref, id} = tref, state} = State.alloc_table(state)

    {state, tally} =
      Enum.reduce(pairs, {state, tally}, fn {key, value}, {state, tally} ->
        {value, state, tally} = value(value, state, tally)
        {Executor.dispatcher_raw_set(State.get_table(state, tref), id, key, value, state), tally}
      end)

    {tref, state, tally}
  end

  defp batches([], _tref, _offset, state, tally), do: {state, tally}

  defp batches(items, tref, offset, state, tally) do
    {batch, rest} = Enum.split(items, Limits.constructor_batch())

    {pairs, {state, tally, next}} =
      Enum.map_reduce(batch, {state, tally, offset}, fn item, {state, tally, i} ->
        {value, state, tally} = value(item, state, tally)
        {{i + 1, value}, {state, tally, i + 1}}
      end)

    {state, tally} = charge(state, tally, next - offset)
    state = State.update_table(state, tref, &Table.put_many(&1, pairs))
    batches(rest, tref, next, state, tally)
  end

  # No value is a tuple but a table's description.
  defp value({kind, _} = spec, state, tally) when kind in [:list, :record], do: load(spec, state, tally)
  defp value(value, state, tally), do: {value, state, tally}

  defp charge(state, tally, count) do
    if count >= Limits.constructor_batch() do
      tally = Limits.charge_constructor!(state, tally, count)
      {State.stamp_tally(state, tally), tally}
    else
      {state, tally}
    end
  end
end
