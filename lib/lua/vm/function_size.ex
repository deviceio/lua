defmodule Lua.VM.FunctionSize do
  @moduledoc false
  # Keeps a script from multiplying what a wrapped Elixir callback costs to hash
  # and compare.
  #
  # A function is a term holding everything it captured. Using it as a table key,
  # comparing it or sending it to another process walks that term by every path,
  # in one BEAM call the instruction budget cannot interrupt. Memory shares a term
  # captured twice, but the walk does not: forty layers that each capture the one
  # below twice are 2^40 visits.
  #
  # So each wrapped callback is measured when it is made, and carries the result:
  #
  #   * `size`: the words a walk of it visits, counted by every path.
  #   * `excess`: the part of that which comes from capturing more than one
  #     wrapped function. What the largest one brings is free, so a chain in which
  #     each layer captures one function counts nothing. Every further one,
  #     including the same one again, is counted.
  #
  # While Lua is running, the measurement is charged to the instruction budget,
  # and a callback whose `excess` passes the state's `:max_shared_function_words`
  # is not made, nor one with more than `:max_function_terms` to look at. So each
  # function a script has had made holds at most that much on account of capturing
  # functions twice. That is all it bounds: data captured again at every layer of
  # a chain is not counted, so what a walk visits can still grow with the number
  # of layers.
  #
  # A callback made while nothing is running is the host's own and is never
  # refused. One that passes a limit carries its size and no `excess`, so a
  # script can have it captured once, and a second capture counts all of it.
  #
  # The measurement does not enter wrapped functions, which carry their own. It
  # visits everything else by every path, as a hash would.
  #
  # A callback often makes a function over data it captured itself, on every
  # call. So a measurement also records what it found for each large term the
  # callback captured (`parts`), and a callback wrapping another function passes
  # those on (`hint`). A term that is the very same one in memory is then added up
  # without being walked. The result is what a full walk would give, which it has
  # to be: the record is part of the function, and Lua compares functions.
  #
  # A `%Lua{}` or state taken while code is running holds the functions the
  # script has made, so they count like any other capture. One taken between
  # runs holds what the host set, and each callback the host closed over it holds
  # the ones set before. Counting those would refuse a host for setting a
  # handful of callbacks, which no script can add to, so they add to `size` only.

  alias Lua.VM.State

  @tag :"$lua_function_size"

  # Where `size` and `excess` stop counting. Far above any limit worth setting,
  # and low enough that sums stay cheap integers.
  @most Bitwise.bsl(1, 50)

  # Stands for `:infinity` terms.
  @unbounded Bitwise.bsl(1, 58)

  # A captured term with fewer terms than this is as quick to walk as to look up.
  @part_terms 64

  # A walk of this many words takes well under a millisecond.
  @quick_to_hash 10_000

  # How many parts are recorded, to keep the lookup short.
  @most_parts 8

  @typedoc "What a wrapped function carries: its size, its excess and its large parts."
  @type t :: {atom(), non_neg_integer(), non_neg_integer(), [{non_neg_integer(), tuple()}]}

  @typedoc "A callback and the parts of its record."
  @type hint :: {function(), [{non_neg_integer(), tuple()}]} | nil

  @doc "The `hint` for wrapping functions from inside `fun`, whose record is `record`."
  @spec hint(function(), t()) :: hint()
  def hint(_fun, {@tag, _size, _excess, []}), do: nil
  def hint(fun, {@tag, _size, _excess, parts}), do: {fun, parts}

  @doc """
  Whether `fun` was measured and found small enough to hash whole. Equal
  functions give the same answer: it depends only on what they carry.
  """
  @spec quick_to_hash?(function()) :: boolean()
  def quick_to_hash?(fun) when is_function(fun) do
    {:env, env} = Function.info(fun, :env)

    case measured(fun, env) do
      {size, _excess} -> size <= @quick_to_hash
      nil -> false
    end
  end

  @doc "The `excess` of a record, in words."
  @spec excess(t()) :: non_neg_integer()
  def excess({@tag, _size, excess, _parts}), do: excess

  @doc """
  The record of a function that was not measured. Its size is unknown, so it
  counts as the most there can be: a state with limits may be handed it too.
  """
  @spec unmeasured() :: t()
  def unmeasured, do: {@tag, @most, 0, []}

  @doc """
  The record of a host's function that passes a limit: its size, or the most
  there can be when it was not all looked at, and no `excess`.
  """
  @spec over_limit(t() | :too_large) :: t()
  def over_limit(:too_large), do: unmeasured()
  def over_limit({@tag, size, _excess, parts}), do: {@tag, size, 0, parts}

  @doc """
  Measures `fun`, looking at no more than `max_terms` terms.

  Returns the record, or `:too_large`, along with the number of terms that were
  walked.
  """
  @spec measure(function(), pos_integer() | :infinity, hint()) :: {t() | :too_large, non_neg_integer()}
  def measure(fun, max_terms, hint \\ nil) when is_function(fun) do
    max = if max_terms == :infinity, do: @unbounded, else: max_terms
    {:env, env} = Function.info(fun, :env)

    case measured(fun, env) do
      {size, excess} ->
        {record({1, size, size, excess}, []), 1}

      nil ->
        measure_env(env, known(hint), max - 1, {2 + length(env), 0, 0, 0}, [], 0, 1)
    end
  end

  # One captured term at a time, to record what each large one came to. `walked`
  # counts the terms looked at here: one for a captured term added up from
  # `known`, whatever it holds.
  defp measure_env([], _known, _left, sums, parts, _index, walked), do: {record(sums, parts), walked}

  defp measure_env([term | env], known, left, sums, parts, index, walked) do
    case find(known, term) do
      {_words, _total, _largest, _excess, terms} = part when terms <= left ->
        next(env, known, left - terms, sums, parts, index, walked + 1, part)

      nil ->
        case walk([term], left, 0, 0, 0, 0) do
          {:too_large, after_term, pending} ->
            {:too_large, walked + left - max(after_term, 0) + pending}

          {after_term, words, total, largest, excess} ->
            terms = left - after_term
            part = {words, total, largest, excess, terms}
            next(env, known, after_term, sums, parts, index, walked + terms, part)
        end

      _too_many_terms ->
        {:too_large, walked + 1}
    end
  end

  defp next(env, known, left, {words, total, largest, excess}, parts, index, walked, part) do
    {words2, total2, largest2, excess2, terms} = part
    parts = if terms >= @part_terms and length(parts) < @most_parts, do: [{index, part} | parts], else: parts
    sums = {words + words2, total + total2, max(largest, largest2), excess + excess2}
    measure_env(env, known, left, sums, parts, index + 1, walked)
  end

  defp record({words, total, largest, excess}, parts) do
    {@tag, min(words + total, @most), min(excess + total - largest, @most), parts}
  end

  # The captured terms the hint speaks of, with what each came to.
  defp known(nil), do: []

  defp known({fun, parts}) do
    {:env, env} = Function.info(fun, :env)
    Enum.map(parts, fn {index, part} -> {Enum.at(env, index), part} end)
  end

  defp find([{known, part} | rest], term) do
    if :erts_debug.same(known, term), do: part, else: find(rest, term)
  end

  defp find([], _term), do: nil

  # A walk that gives up says what was left and how much it had unpacked and not
  # yet looked at, which is work too.
  defp walk(stack, left, _words, _total, _largest, _excess) when left < 0, do: {:too_large, left, length(stack)}
  defp walk([], left, words, total, largest, excess), do: {left, words, total, largest, excess}

  defp walk([fun | stack], left, words, total, largest, excess) when is_function(fun) do
    {:env, env} = Function.info(fun, :env)

    case measured(fun, env) do
      {size, fun_excess} ->
        walk(stack, left - 1, words + 1, total + size, max(largest, size), excess + fun_excess)

      nil ->
        walk(env ++ stack, left - 1, words + 2 + length(env), total, largest, excess)
    end
  end

  defp walk([[head | tail] | stack], left, words, total, largest, excess) do
    walk([head, tail | stack], left - 1, words + 2, total, largest, excess)
  end

  # A tuple or map too wide for what is left is refused before it is unpacked.
  defp walk([tuple | _] = stack, left, _words, _total, _largest, _excess)
       when is_tuple(tuple) and tuple_size(tuple) > left, do: {:too_large, left, length(stack)}

  defp walk([tuple | stack], left, words, total, largest, excess) when is_tuple(tuple) do
    stack = Tuple.to_list(tuple) ++ stack
    walk(stack, left - 1, words + 1 + tuple_size(tuple), total, largest, excess)
  end

  defp walk([%{__struct__: struct} = snapshot | stack], left, words, total, largest, excess)
       when struct in [Lua, State] do
    fields = Map.from_struct(snapshot)

    if running?(snapshot) do
      walk([fields | stack], left - 1, words, total, largest, excess)
    else
      case walk([fields], left - 1, 0, 0, 0, 0) do
        {:too_large, left, pending} ->
          {:too_large, left, pending + length(stack)}

        {left, inner_words, inner_total, _largest, _excess} ->
          walk(stack, left, words + inner_words + inner_total, total, largest, excess)
      end
    end
  end

  defp walk([map | _] = stack, left, _words, _total, _largest, _excess) when is_map(map) and map_size(map) > left,
    do: {:too_large, left, length(stack)}

  defp walk([map | stack], left, words, total, largest, excess) when is_map(map) do
    stack = :maps.fold(fn key, value, stack -> [key, value | stack] end, stack, map)
    walk(stack, left - 1, words + 1 + 2 * map_size(map), total, largest, excess)
  end

  defp walk([binary | stack], left, words, total, largest, excess) when is_bitstring(binary) do
    walk(stack, left - 1, words + 2 + div(bit_size(binary), 64), total, largest, excess)
  end

  # A hash reads every digit of a big integer.
  defp walk([integer | stack], left, words, total, largest, excess)
       when is_integer(integer) and (integer > 0xFFFFFFFFFFFF or integer < -0xFFFFFFFFFFFF) do
    words = words + 1 + div(:erlang.external_size(integer), 8)
    walk(stack, left - 1, words, total, largest, excess)
  end

  defp walk([_leaf | stack], left, words, total, largest, excess),
    do: walk(stack, left - 1, words + 1, total, largest, excess)

  defp running?(%State{running: running}), do: running
  defp running?(%{state: %State{running: running}}), do: running
  defp running?(_snapshot), do: false

  # What a wrapped callback carries. `Lua` makes all of them.
  defp measured(fun, env) do
    with {:module, Lua} <- Function.info(fun, :module),
         {@tag, size, excess, _parts} <- List.keyfind(env, @tag, 0) do
      {size, excess}
    else
      _ -> nil
    end
  end
end
