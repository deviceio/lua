defmodule Lua.VM.FunctionSize do
  @moduledoc false
  # Keeps a wrapped Elixir callback cheap to hash and compare.
  #
  # A function is a term holding everything it captured. Using it as a table key,
  # comparing it, printing its address or sending it to another process walks
  # that term by every path, in one BEAM call the instruction budget cannot
  # interrupt. Memory shares a term captured twice, but the walk does not: forty
  # layers that each capture the one below twice are 2^40 visits.
  #
  # So each wrapped callback is measured when it is made, and carries the result:
  #
  #   * `size`: the words a walk of it visits, counted by every path.
  #   * `excess`: the part of that which comes from capturing more than one
  #     wrapped function. What the largest one brings is free, so memory the
  #     host built once costs nothing here, and neither does a chain in which
  #     each layer captures one function. Every further one, including the same
  #     one again, is counted.
  #
  # A callback whose `excess` passes the limit is not made. A walk of one that
  # was made is then bounded by what was captured once plus the limit.
  #
  # The measurement does not enter wrapped functions, which carry their own. It
  # visits everything else by every path, as a hash would, and refuses the
  # callback after `max_visits` terms: a part it has not seen could hold
  # anything.
  #
  # A `%Lua{}` or state taken while code is running holds the functions the
  # script has made, so they count like any other capture. One taken between
  # runs holds what the host set, and each callback the host closed over it holds
  # the ones set before. Counting those would refuse a host for setting a
  # handful of callbacks, which no script can add to, so they add to `size` only.

  alias Lua.VM.State

  @limit 100_000
  @max_visits 4_000_000
  @tag :"$lua_function_size"

  @type t :: {atom(), non_neg_integer(), non_neg_integer()}

  @doc "The most `excess` a wrapped function may have, in words."
  def limit, do: @limit

  @doc "The most terms a callback may capture, counted by every path."
  def max_visits, do: @max_visits

  @doc """
  Measures `fun`, returning the term its wrapper must capture.

  Returns `:too_shared` when `excess` passes `limit/0`, and `:too_large` when
  there is more than `max_visits/0` to look at.
  """
  @spec measure(function()) :: {:ok, t()} | :too_shared | :too_large
  def measure(fun) when is_function(fun) do
    case walk([fun], @max_visits, 0, [], 0) do
      :too_large ->
        :too_large

      {_left, words, sizes, excess} ->
        {total, largest} =
          Enum.reduce(sizes, {0, 0}, fn size, {total, largest} -> {total + size, max(size, largest)} end)

        excess = excess + total - largest

        if excess > @limit do
          :too_shared
        else
          {:ok, {@tag, cap(words + total), excess}}
        end
    end
  end

  # Saturates, so that the sums of forty layers stay small integers.
  defp cap(size), do: min(size, @limit + 1)

  defp walk(_stack, left, _words, _sizes, _excess) when left < 0, do: :too_large
  defp walk([], left, words, sizes, excess), do: {left, words, sizes, excess}

  defp walk([fun | stack], left, words, sizes, excess) when is_function(fun) do
    {:env, env} = Function.info(fun, :env)

    case measured(fun, env) do
      {size, fun_excess} ->
        walk(stack, left - 1, words + 1, [size | sizes], excess + fun_excess)

      nil ->
        walk(env ++ stack, left - 1, words + 2 + length(env), sizes, excess)
    end
  end

  defp walk([[head | tail] | stack], left, words, sizes, excess) do
    walk([head, tail | stack], left - 1, words + 2, sizes, excess)
  end

  # A tuple or map too wide for what is left is refused before it is unpacked.
  defp walk([tuple | _stack], left, _words, _sizes, _excess) when is_tuple(tuple) and tuple_size(tuple) > left,
    do: :too_large

  defp walk([tuple | stack], left, words, sizes, excess) when is_tuple(tuple) do
    walk(Tuple.to_list(tuple) ++ stack, left - 1, words + 1 + tuple_size(tuple), sizes, excess)
  end

  defp walk([%{__struct__: struct} = snapshot | stack], left, words, sizes, excess) when struct in [Lua, State] do
    fields = Map.from_struct(snapshot)

    if running?(snapshot) do
      walk([fields | stack], left - 1, words, sizes, excess)
    else
      with {left, inner_words, inner_sizes, _excess} <- walk([fields], left - 1, 0, [], 0) do
        walk(stack, left, words + inner_words + Enum.sum(inner_sizes), sizes, excess)
      end
    end
  end

  defp walk([map | _stack], left, _words, _sizes, _excess) when is_map(map) and map_size(map) > left, do: :too_large

  defp walk([map | stack], left, words, sizes, excess) when is_map(map) do
    stack = :maps.fold(fn key, value, stack -> [key, value | stack] end, stack, map)
    walk(stack, left - 1, words + 1 + 2 * map_size(map), sizes, excess)
  end

  defp walk([binary | stack], left, words, sizes, excess) when is_bitstring(binary) do
    walk(stack, left - 1, words + 2 + div(bit_size(binary), 64), sizes, excess)
  end

  # A hash reads every digit of a big integer.
  defp walk([integer | stack], left, words, sizes, excess)
       when is_integer(integer) and (integer > 0xFFFFFFFFFFFF or integer < -0xFFFFFFFFFFFF) do
    walk(stack, left - 1, words + 1 + div(:erlang.external_size(integer), 8), sizes, excess)
  end

  defp walk([_leaf | stack], left, words, sizes, excess), do: walk(stack, left - 1, words + 1, sizes, excess)

  defp running?(%State{running: running}), do: running
  defp running?(%{state: %State{running: running}}), do: running
  defp running?(_snapshot), do: false

  # What a wrapped callback carries. `Lua` makes all of them.
  defp measured(fun, env) do
    with {:module, Lua} <- Function.info(fun, :module),
         {@tag, size, excess} <- List.keyfind(env, @tag, 0) do
      {size, excess}
    else
      _ -> nil
    end
  end
end
