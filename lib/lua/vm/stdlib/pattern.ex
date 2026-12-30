defmodule Lua.VM.Stdlib.Pattern do
  @moduledoc """
  Lua 5.3 pattern matching engine.

  Implements Lua's pattern language, which is NOT regex but a simpler custom syntax:
  - Character classes: %a (letters), %d (digits), %l (lowercase), %u (uppercase),
    %w (alphanumeric), %s (whitespace), %p (punctuation), %c (control), . (any)
  - Quantifiers: * (0+ greedy), + (1+ greedy), - (0+ lazy), ? (0 or 1)
  - Anchors: ^ (start), $ (end)
  - Sets: [abc], [^abc], [%a%d]
  - Captures: (pattern), %1-%9 backreferences
  - Balanced: %bxy
  - Frontier: %f[set]
  - Escape: % + non-alphanumeric = literal

  A malformed pattern is an error only once the matcher reaches the fault, as
  in PUC-Lua: `find("a", "b%")` returns no match.

  Functions taking a VM state charge matcher steps to its `:max_instructions`
  budget. Captures per match and backtracking depth are capped as in PUC-Lua.
  """

  import Bitwise
  import Lua.VM.Special, only: [is_lua_number: 1]

  alias Lua.VM.Limits
  alias Lua.VM.RuntimeError
  alias Lua.VM.State
  alias Lua.VM.Stdlib.Util
  alias Lua.VM.Value

  # PUC-Lua's MAXCCALLS and LUA_MAXCAPTURES.
  @max_match_depth 200
  @max_captures 32

  # Largest 64-bit small integer: never runs out, never allocates.
  @unbounded_fuel 0x07FF_FFFF_FFFF_FFFF

  # A position where no match starts is followed by a look for a stretch to pass
  # over only when it is the last of its 64, so a subject with no such stretch
  # pays for one look in 64.
  defguardp is_stride_end(pos) when (pos &&& 63) == 63

  defguardp is_fuel_left(result) when is_integer(result) and result >= 0

  @doc """
  Find first match of pattern in subject starting at position `init` (1-based).
  Returns `{start, stop, captures}` or `:nomatch`.
  """
  def find(subject, pattern, init \\ 1) do
    {result, _state} = find(subject, pattern, init, %State{})
    result
  end

  @doc """
  Like `find/3`, charging the matcher's steps to `state`. Returns `{result, state}`.
  """
  def find(subject, pattern, init, %State{} = state) do
    {result, fuel} = find_fueled(subject, pattern, init, available_fuel(state))
    {result, settle!(fuel, state)}
  end

  defp find_fueled(subject, pattern, init, fuel) do
    len = byte_size(subject)

    case normalize_init(init, len) do
      :out_of_range ->
        {:nomatch, fuel}

      # One step per pattern byte, charged before compiling.
      start_pos when fuel >= byte_size(pattern) ->
        {anchored, pattern_elems} = compile(pattern)
        last_start = if anchored, do: start_pos, else: len
        limit = min(start_pos + 63, last_start)
        find_from(subject, start_pos, limit, last_start, pattern_elems, fuel - byte_size(pattern))

      _start_pos ->
        {:nomatch, fuel - byte_size(pattern)}
    end
  end

  # Per Lua 5.3 §6.4, init follows the same indexing rules as string.sub:
  # negative values count from the end; out-of-range low values clamp to 1.
  # A positive init beyond `len + 1` yields no match — even the empty
  # pattern doesn't match past that point.
  defp normalize_init(init, len) when init > len + 1, do: :out_of_range
  defp normalize_init(init, _len) when init > 0, do: init - 1
  defp normalize_init(init, len) when init < 0, do: max(len + init, 0)
  defp normalize_init(_init, _len), do: 0

  # Positions up to `limit` are tried one by one, so that the loop over them
  # makes a single comparison of its own at each.
  defp find_from(subject, pos, limit, last_start, pattern, fuel) when pos <= limit do
    case match_pattern(subject, pos, pattern, fuel) do
      {:match, end_pos, captures, fuel} ->
        if :unfinished in captures,
          do: {:nomatch, {:fault, "unfinished capture", fuel}},
          else: {{pos + 1, end_pos, captures}, fuel}

      fuel when is_fuel_left(fuel) ->
        find_from(subject, pos + 1, limit, last_start, pattern, fuel)

      stop ->
        {:nomatch, stop}
    end
  end

  defp find_from(_subject, pos, _limit, last_start, _pattern, fuel) when pos > last_start, do: {:nomatch, fuel}

  # Every position up to `limit` has failed: look for a stretch to pass over.
  # A look that finds none is likely to find none again soon, so the next one
  # waits longer.
  defp find_from(subject, pos, _limit, last_start, pattern, fuel) do
    {next, fuel} = skip_ahead(subject, pos, pattern, fuel)
    stride = if next == pos, do: 256, else: 64
    find_from(subject, next, min(next + stride - 1, last_start), last_start, pattern, fuel)
  end

  @doc """
  Match pattern against subject, returning captures or :nomatch.
  """
  def match(subject, pattern, init \\ 1) do
    subject |> find(pattern, init) |> to_match(subject)
  end

  @doc """
  Like `match/3`, charging the matcher's steps to `state`. Returns `{result, state}`.
  """
  def match(subject, pattern, init, %State{} = state) do
    {found, state} = find(subject, pattern, init, state)
    {to_match(found, subject), state}
  end

  defp to_match({_start, _stop, captures}, _subject) when captures != [], do: {:match, captures}
  defp to_match({start, stop, []}, subject), do: {:match, [binary_part(subject, start - 1, stop - start + 1)]}
  defp to_match(:nomatch, _subject), do: :nomatch

  @doc """
  Global match - returns the list of every match's captures (or whole match).
  """
  def gmatch(subject, pattern) do
    {iterator, state} = gmatch_start(pattern, %State{})
    gmatch_all(subject, iterator, state, [])
  end

  defp gmatch_all(subject, iterator, state, matches) do
    case gmatch_next(subject, iterator, state) do
      {nil, _iterator, _state} -> Enum.reverse(matches)
      {result, iterator, state} -> gmatch_all(subject, iterator, state, [result | matches])
    end
  end

  @doc """
  Compiles `pattern` into an opaque iterator for `gmatch_next/3`, charging
  the compile to `state`. Returns `{iterator, state}`.
  """
  def gmatch_start(pattern, %State{} = state) do
    state = settle!(available_fuel(state) - byte_size(pattern), state)
    {{gmatch_elements(pattern), 0, -1}, state}
  end

  @doc """
  Advances a `gmatch_start/2` iterator to the next match in `subject`,
  charging the steps to `state`. Returns `{captures, iterator, state}`, with
  `nil` captures once the subject is exhausted.
  """
  def gmatch_next(subject, {pattern_elems, pos, lastmatch}, %State{} = state) do
    len = byte_size(subject)

    case gmatch_step(subject, pos, len, pattern_elems, lastmatch, available_fuel(state)) do
      {:match, result, next_pos, end_pos, fuel} ->
        {result, {pattern_elems, next_pos, end_pos}, settle!(fuel, state)}

      # Parked past the end, so further calls return at once.
      {:done, fuel} ->
        {nil, {pattern_elems, len + 1, lastmatch}, settle!(fuel, state)}
    end
  end

  @doc """
  What a further call of an exhausted iterator costs, for a caller that has
  dropped the iterator: nothing, unless the budget is already overspent.
  """
  @spec gmatch_exhausted(State.t()) :: State.t()
  def gmatch_exhausted(%State{} = state), do: settle!(available_fuel(state), state)

  # Lua 5.3 §6.4 (`string.gmatch`): a leading `^` does not work as an anchor
  # (it would prevent the iteration). PUC-Lua's gmatch_aux never strips
  # it, so `match` sees it as an ordinary character — recompile the
  # pattern with the caret kept as a literal.
  defp gmatch_elements(pattern) do
    case compile(pattern) do
      {false, elems} -> elems
      {true, _elems} -> compile_elements(pattern, [])
    end
  end

  defp gmatch_step(_subject, pos, len, _pattern, _lastmatch, fuel) when pos > len, do: {:done, fuel}

  # PUC Lua's `gmatch_aux` skips a match whose end equals the previous match's
  # end — this prevents an empty match that fires immediately after a previous
  # non-empty match from being returned twice (once at the boundary, once on
  # the empty-advance step).
  defp gmatch_step(subject, pos, len, pattern, lastmatch, fuel) do
    case match_pattern(subject, pos, pattern, fuel) do
      {:match, end_pos, _, fuel} when end_pos == lastmatch ->
        # Same end as previous match — skip and try at next position.
        gmatch_step(subject, pos + 1, len, pattern, lastmatch, fuel)

      {:match, end_pos, captures, fuel} ->
        result =
          if captures == [] do
            [binary_part(subject, pos, max(end_pos - pos, 0))]
          else
            captures
          end

        if :unfinished in captures do
          {:done, {:fault, "unfinished capture", fuel}}
        else
          # Advance at least 1 to prevent infinite loop on empty match
          next_pos = if end_pos == pos, do: pos + 1, else: end_pos
          {:match, result, next_pos, end_pos, fuel}
        end

      fuel when is_fuel_left(fuel) and is_stride_end(pos) and pos < len ->
        {next, fuel} = skip_ahead(subject, pos + 1, pattern, fuel)
        gmatch_step(subject, next, len, pattern, lastmatch, fuel)

      fuel when is_fuel_left(fuel) ->
        gmatch_step(subject, pos + 1, len, pattern, lastmatch, fuel)

      stop ->
        {:done, stop}
    end
  end

  @doc """
  Global substitution. Returns `{result_string, count}`.

  `repl` is one of: binary (string), function (arity 1, `args -> result`), or
  any other term (treated as a no-op, returning the whole match).

  This entry point does NOT thread Lua VM state through the function
  replacement — any side effects in the callback (upvalue mutation, table
  writes) are dropped on the floor. For Lua-level `string.gsub` use
  `gsub_stateful/5` instead.
  """
  def gsub(subject, pattern, repl, max_n \\ nil) do
    stateful_repl =
      if is_function(repl, 1) do
        fn args, state -> {repl.(args), state} end
      else
        repl
      end

    {result, count, _state} = gsub_stateful(subject, pattern, stateful_repl, nil, max_n)

    {result, count}
  end

  @doc """
  Stateful global substitution. Returns `{result_string, count, state}`.

  When `repl` is a function it must have arity 2 — `(args, state) -> {result, state}`
  — so callbacks that mutate Lua state (upvalues, tables) thread their
  changes back out. A table replacement is `{:lookup, function}`, called
  like a function replacement but with the first capture only: its `__index`
  may run Lua too. Only a string replacement leaves the state as it was, apart
  from the charge.

  The matcher and a function replacement charge the same instruction budget.
  """
  def gsub_stateful(subject, pattern, repl, state, max_n \\ nil) do
    case available_fuel(state) - byte_size(pattern) do
      fuel when is_fuel_left(fuel) ->
        {anchored, pattern_elems} = compile(pattern)
        {result, count, state, fuel} = do_gsub(subject, anchored, pattern_elems, repl, max_n, state, fuel)
        {result, count, settle!(fuel, state)}

      overdrawn ->
        settle!(overdrawn, state)
    end
  end

  # A `^`-anchored pattern matches only at the start of the subject
  # (Lua 5.3 §6.4.1), so gsub performs at most one replacement there and
  # keeps the remainder untouched — PUC-Lua str_gsub's `anchor` flag makes
  # its scan loop run exactly once. An unanchored pattern scans every
  # position via gsub_from/13.

  defp do_gsub(subject, true, _pattern, _repl, max_n, state, fuel) when max_n != nil and max_n <= 0 do
    {subject, 0, state, fuel}
  end

  defp do_gsub(subject, true, pattern, repl, _max_n, state, fuel) do
    case match_pattern(subject, 0, pattern, fuel) do
      {:match, end_pos, captures, fuel} ->
        whole_match = binary_part(subject, 0, end_pos)
        {replacement, state, fuel} = apply_replacement(repl, whole_match, captures, 0, state, fuel)
        rest = binary_part(subject, end_pos, byte_size(subject) - end_pos)
        finish_gsub([replacement], rest, byte_size(rest), byte_size(replacement), 1, state, fuel)

      fuel ->
        {subject, 0, state, fuel}
    end
  end

  defp do_gsub(subject, false, pattern, repl, max_n, state, fuel) do
    gsub_from(subject, 0, byte_size(subject), pattern, repl, max_n, 0, [], 0, state, false, fuel, 0)
  end

  # Lua 5.3.3+ semantics: an empty match that starts where the *previous*
  # match ended (with the previous match itself being empty-and-skipped, or
  # immediately following any prior match) does not replace — we advance by
  # one byte instead. Without this, ` *` against `a b cd` double-fires at
  # every space boundary and produces `-a--b--c-d-` instead of `-a-b-c-d-`.
  #
  # The flag `skip_empty?` is set after every matched-and-applied replacement;
  # the next iteration is allowed to fire an empty match only after we've
  # advanced past that boundary.
  #
  # Unmatched bytes are not copied into `acc` one at a time: `kept` is where
  # the current run of them starts, and the run is taken as one slice of the
  # subject when a replacement or the end of the scan closes it.
  #
  # `size` is the byte count of the result up to `pos`, the pending run
  # included. Replacements can grow the result without bound relative to the
  # subject, so it is checked against the string ceiling as each one is
  # produced (see apply_replacement/6) and once more, with the unscanned
  # remainder, before the result is built.
  #
  # A stop value raises here with the latest `state`, keeping the heap
  # effects of earlier replacement callbacks and the work charged so far.

  defp gsub_from(subject, pos, len, _pattern, _repl, max_n, count, acc, size, state, _skip_empty?, fuel, kept)
       when pos > len or (max_n != nil and count >= max_n) do
    # Clamp pos so we never count past end_of_string.
    unscanned = if pos < len, do: len - pos, else: 0

    finish_gsub(acc, binary_part(subject, kept, len - kept), unscanned, size, count, state, fuel)
  end

  defp gsub_from(subject, pos, len, pattern, repl, max_n, count, acc, size, state, skip_empty?, fuel, kept) do
    case match_pattern(subject, pos, pattern, fuel) do
      {:match, end_pos, _captures, fuel} when skip_empty? and end_pos == pos ->
        # Empty match immediately after a previous match — skip without
        # replacing, advance by one byte (or terminate at end of subject).
        if pos < len do
          gsub_from(subject, pos + 1, len, pattern, repl, max_n, count, acc, size + 1, state, false, fuel, kept)
        else
          finish_gsub(acc, binary_part(subject, kept, len - kept), 0, size, count, state, fuel)
        end

      {:match, end_pos, captures, fuel} ->
        whole_match = binary_part(subject, pos, max(end_pos - pos, 0))
        {replacement, state, fuel} = apply_replacement(repl, whole_match, captures, size, state, fuel)
        acc = if kept < pos, do: [replacement, binary_part(subject, kept, pos - kept) | acc], else: [replacement | acc]
        empty_match? = end_pos == pos

        # An empty match advances by one byte, which opens the next run.
        {next_pos, kept, stepped} =
          cond do
            not empty_match? -> {end_pos, end_pos, 0}
            pos < len -> {pos + 1, pos, 1}
            true -> {pos + 1, pos, 0}
          end

        # Only flag skip on the next iteration if THIS match was non-empty
        # — the skip-empty rule guards against an empty match that fires
        # immediately on the boundary of a prior non-empty match (see
        # Lua 5.3.3 changelog). Empty matches that already advanced by a
        # byte don't trigger the guard.
        gsub_from(
          subject,
          next_pos,
          len,
          pattern,
          repl,
          max_n,
          count + 1,
          acc,
          size + byte_size(replacement) + stepped,
          state,
          not empty_match?,
          fuel,
          kept
        )

      fuel when is_fuel_left(fuel) and is_stride_end(pos) and pos < len ->
        {next, fuel} = skip_ahead(subject, pos + 1, pattern, fuel)
        size = size + (next - pos)
        gsub_from(subject, next, len, pattern, repl, max_n, count, acc, size, state, false, fuel, kept)

      fuel when is_fuel_left(fuel) ->
        if pos < len do
          gsub_from(subject, pos + 1, len, pattern, repl, max_n, count, acc, size + 1, state, false, fuel, kept)
        else
          finish_gsub(acc, binary_part(subject, kept, len - kept), 0, size, count, state, fuel)
        end

      stop ->
        settle!(stop, state)
    end
  end

  # `tail` closes the result; `unscanned` is how many of its bytes `size` does
  # not count yet.
  defp finish_gsub(acc, tail, unscanned, size, count, state, fuel) do
    result_size = size + unscanned
    check_result_size!(result_size, state, fuel)

    case fuel - result_size do
      fuel when is_fuel_left(fuel) -> {IO.iodata_to_binary([Enum.reverse(acc), tail]), count, state, fuel}
      overdrawn -> settle!(overdrawn, state)
    end
  end

  # The non-stateful `gsub/4` entry calls with `state == nil` and falls back
  # to the default ceiling.
  defp check_result_size!(size, %State{max_string_bytes: max}, _fuel) when size <= max, do: :ok

  # A callback may have spent the budget, which is then the error to report.
  defp check_result_size!(size, %State{max_string_bytes: max} = state, fuel) do
    Limits.check_string_size!(size, max, settle!(fuel, state))
  end

  defp check_result_size!(size, nil, _fuel), do: Limits.check_string_size!(size)

  # Produces the replacement for one match, refusing it when it would take
  # the result — `size` bytes so far — past the string ceiling.
  # Expanding reads the whole of `repl`, so it is charged for each match, before
  # it is read.
  defp apply_replacement(repl, whole_match, captures, size, state, fuel) when is_binary(repl) do
    fuel = fuel - byte_size(repl)
    if not is_fuel_left(fuel), do: settle!(fuel, state)

    # Replace %0 with whole match, %1-%9 with captures. A replacement with
    # no `%` comes back as the same binary; otherwise the expansion is
    # iodata, sized and checked before it is flattened.
    case expand(repl, whole_match, captures, state, fuel) do
      literal when is_binary(literal) ->
        check_result_size!(size + byte_size(literal), state, fuel)
        {literal, state, fuel}

      expansion ->
        result_size = size + IO.iodata_length(expansion)
        check_result_size!(result_size, state, fuel)
        # The result is charged when it is finished. One the fuel left cannot
        # pay for is refused here, before the expansion is built.
        if result_size > fuel, do: settle!(fuel - result_size, state)
        {IO.iodata_to_binary(expansion), state, fuel}
    end
  end

  # A table replacement is keyed by the first capture alone, so the others are
  # not read and may be left open.
  defp apply_replacement({:lookup, lookup}, whole_match, captures, size, state, fuel) do
    apply_replacement(lookup, whole_match, Enum.take(captures, 1), size, state, fuel)
  end

  # A callback runs Lua on the same tally: lend it the fuel, take back the rest.
  defp apply_replacement(repl, whole_match, captures, size, state, fuel) when is_function(repl, 2) do
    lent = store_fuel(state, fuel)
    if :unfinished in captures, do: raise(RuntimeError, value: "unfinished capture", position: :caller, state: lent)

    args = if captures == [], do: [whole_match], else: captures
    {result, state} = repl.(args, lent)

    replacement =
      case result do
        result when is_binary(result) -> result
        result when is_lua_number(result) -> Value.to_string(result)
        false -> whole_match
        nil -> whole_match
        other -> raise_invalid_replacement(other, state)
      end

    fuel = fuel_after_callback(state, fuel)
    check_result_size!(size + byte_size(replacement), state, fuel)
    {replacement, state, fuel}
  end

  defp apply_replacement(_repl, whole_match, _captures, size, state, fuel) do
    check_result_size!(size + byte_size(whole_match), state, fuel)
    {whole_match, state, fuel}
  end

  # As `replace_captures/3`, charging the matcher's work to a fault in `repl`.
  defp expand(repl, whole_match, captures, state, fuel) do
    replace_captures(repl, whole_match, captures)
  rescue
    e in RuntimeError -> reraise %{e | state: store_fuel(state, fuel)}, __STACKTRACE__
  end

  # The callback may have made heap mutations (global/table/upvalue/metatable
  # writes) that thread back through `state` before returning an invalid value.
  # Ferry the freshest `state` out on the raise so a protected unwind keeps
  # those effects (Lua 5.3 §2.3). The non-stateful `gsub/4` entry calls with
  # `state == nil`, so only attach when a real `%State{}` is in scope.
  defp raise_invalid_replacement(other, %State{} = state) do
    raise RuntimeError, value: "invalid replacement value (a #{Util.typeof(other)})", position: :caller, state: state
  end

  defp raise_invalid_replacement(other, _state) do
    raise RuntimeError, value: "invalid replacement value (a #{Util.typeof(other)})", position: :caller
  end

  # Builds iodata rather than a binary: literal runs and captures are
  # referenced, not copied, so a replacement that repeats `%0` many times
  # stays the size of the replacement string until its expanded size has
  # been checked. A replacement with no `%` comes back as-is.
  defp replace_captures(repl, whole, captures), do: literal_run(repl, repl, 0, whole, captures)

  # Scans to the next `%`; the `len` bytes of `run` before it are one piece.
  defp literal_run(<<?%, rest::binary>>, run, len, whole, captures) do
    [binary_part(run, 0, len), replace_directive(rest, whole, captures)]
  end

  defp literal_run(<<_byte, rest::binary>>, run, len, whole, captures) do
    literal_run(rest, run, len + 1, whole, captures)
  end

  defp literal_run(<<>>, run, _len, _whole, _captures), do: run

  defp replace_directive(<<c, rest::binary>>, whole, captures) when c in ?0..?9 do
    idx = c - ?0

    value =
      cond do
        idx == 0 ->
          whole

        # When the pattern has no explicit captures, %1 refers to the
        # whole match (PUC-Lua compatibility). Any higher index with no
        # captures, or any index past the number of captures, is invalid.
        idx <= length(captures) ->
          Enum.at(captures, idx - 1)

        idx == 1 ->
          whole

        true ->
          raise RuntimeError, value: "invalid capture index %#{idx}", position: :caller
      end

    [capture_to_binary(value), replace_captures(rest, whole, captures)]
  end

  defp replace_directive("%" <> rest, whole, captures) do
    ["%", replace_captures(rest, whole, captures)]
  end

  defp replace_directive(_other, _whole, _captures) do
    raise RuntimeError, value: "invalid use of '%' in replacement string", position: :caller
  end

  # Captures from `()` (position captures) are integers; everything else is
  # already a binary. Coerce to a binary so iodata-flattening downstream
  # doesn't reinterpret integers as raw bytes.
  defp capture_to_binary(value) when is_binary(value), do: value
  defp capture_to_binary(:unfinished), do: raise(RuntimeError, value: "unfinished capture", position: :caller)
  defp capture_to_binary(value) when is_integer(value), do: Integer.to_string(value)
  defp capture_to_binary(value), do: Value.to_string(value)

  # --- Pattern Compiler ---

  @doc """
  Compile a pattern string into a list of pattern elements.
  Returns `{anchored, elements}`.
  """
  def compile(pattern) do
    {anchored, rest} =
      case pattern do
        "^" <> rest -> {true, rest}
        _ -> {false, pattern}
      end

    elements = compile_elements(rest, [])
    {anchored, elements}
  end

  defp compile_elements("", acc), do: Enum.reverse(acc)

  defp compile_elements("$", acc) do
    Enum.reverse([:anchor_end | acc])
  end

  defp compile_elements("()" <> rest, acc) do
    # Position capture: records the current byte position (1-based) at this point.
    compile_elements(rest, [:position_capture | acc])
  end

  defp compile_elements("(" <> rest, acc) do
    compile_elements(rest, [:capture_start | acc])
  end

  defp compile_elements(")" <> rest, acc) do
    compile_elements(rest, [:capture_end | acc])
  end

  # A fault ends the compiled pattern: the matcher raises it on arrival, and
  # nothing after it can be reached.
  defp compile_elements(pattern, acc) do
    case compile_one_element(pattern) do
      {{:error, _message} = fault, _rest} -> Enum.reverse([fault | acc])
      {elem, rest} -> compile_quantifier(elem, rest, acc)
    end
  end

  # Only an item that matches one byte takes a quantifier; after `%b`, `%f` or a
  # back-reference, `* + - ?` are ordinary characters.
  defp compile_quantifier({:balanced, _, _} = elem, rest, acc) do
    compile_elements(rest, [elem | acc])
  end

  defp compile_quantifier({kind, _} = elem, rest, acc) when kind in [:backref, :frontier] do
    compile_elements(rest, [elem | acc])
  end

  defp compile_quantifier(elem, "*" <> rest, acc), do: compile_elements(rest, [{:greedy_star, elem} | acc])
  defp compile_quantifier(elem, "+" <> rest, acc), do: compile_elements(rest, [{:greedy_plus, elem} | acc])
  defp compile_quantifier(elem, "-" <> rest, acc), do: compile_elements(rest, [{:lazy_star, elem} | acc])
  defp compile_quantifier(elem, "?" <> rest, acc), do: compile_elements(rest, [{:optional, elem} | acc])
  defp compile_quantifier(elem, rest, acc), do: compile_elements(rest, [elem | acc])

  defp compile_one_element("." <> rest), do: {:any, rest}

  defp compile_one_element("%" <> <<c, rest::binary>>) do
    cond do
      c == ?b ->
        # Balanced match %bxy
        case rest do
          <<x, y, rest2::binary>> -> {{:balanced, x, y}, rest2}
          _ -> {malformed("missing arguments to '%b'"), ""}
        end

      c == ?f ->
        compile_frontier(rest)

      c in ?0..?9 ->
        {{:backref, c - ?0}, rest}

      true ->
        {{:class, c}, rest}
    end
  end

  defp compile_one_element("%"), do: {malformed("ends with '%'"), ""}

  defp compile_one_element("[" <> rest) do
    {negated, rest} =
      case rest do
        "^" <> r -> {true, r}
        _ -> {false, rest}
      end

    case set_length(rest, 0) do
      :error ->
        {malformed("missing ']'"), ""}

      length ->
        <<members::binary-size(^length), "]", rest::binary>> = rest
        {bitmap, classes} = set_membership(set_members(members, []))
        {{:set, negated, bitmap, classes}, rest}
    end
  end

  defp compile_one_element(<<c, rest::binary>>) do
    {{:literal, c}, rest}
  end

  defp compile_frontier("[" <> _ = pattern) do
    case compile_one_element(pattern) do
      {{:error, _message}, _rest} = fault -> fault
      {set, rest} -> {{:frontier, set}, rest}
    end
  end

  defp compile_frontier(_pattern), do: {{:error, "missing '[' after '%f' in pattern"}, ""}

  # Letters `match_char_class/2` treats as classes; `%` before any other byte
  # is that byte.
  @class_letters ~c"aAcCdDgGlLpPsSuUwWxXzZ"

  # A 256-bit membership bitmap plus the distinct classes, so a set test does
  # not grow with the number of items.
  defp set_membership(elements) do
    {mask, classes} =
      Enum.reduce(elements, {0, []}, fn
        {:literal, c}, {mask, classes} ->
          {mask ||| 1 <<< c, classes}

        {:range, lo, hi}, {mask, classes} when lo <= hi ->
          {mask ||| ((1 <<< (hi - lo + 1)) - 1) <<< lo, classes}

        {:range, _lo, _hi}, membership ->
          membership

        {:class, c}, {mask, classes} when c in @class_letters ->
          if c in classes, do: {mask, classes}, else: {mask, [c | classes]}

        {:class, c}, {mask, classes} ->
          {mask ||| 1 <<< c, classes}
      end)

    {<<mask::little-size(256)>>, classes}
  end

  defp malformed(reason), do: {:error, "malformed pattern (#{reason})"}

  # As in PUC-Lua, find where the set closes first, then read its members. The
  # first member is never the closing bracket, and `%` takes the byte after it.
  defp set_length(set, length) do
    with {size, rest} <- skip_set_member(set) do
      case rest do
        "]" <> _ -> length + size
        _ -> set_length(rest, length + size)
      end
    end
  end

  defp skip_set_member("%" <> <<_, rest::binary>>), do: {2, rest}
  defp skip_set_member("%"), do: :error
  defp skip_set_member(<<_, rest::binary>>), do: {1, rest}
  defp skip_set_member(""), do: :error

  defp set_members("", acc), do: Enum.reverse(acc)

  defp set_members("%" <> <<c, rest::binary>>, acc), do: set_members(rest, [{:class, c} | acc])

  # Only after a range ending in `%`: it reads the closing bracket, as PUC does.
  defp set_members("%", acc), do: set_members("", [{:class, ?]} | acc])

  defp set_members(<<c1, "-", c2, rest::binary>>, acc), do: set_members(rest, [{:range, c1, c2} | acc])

  defp set_members(<<c, rest::binary>>, acc), do: set_members(rest, [{:literal, c} | acc])

  # --- Pattern Matcher ---

  # Match a compiled pattern against subject starting at pos.
  #
  # Returns `{:match, end_pos, captures, fuel}`, or the fuel on failure: a
  # non-negative fuel is no match; a negative one (budget spent) or
  # `{:fault, message, fuel}` (an error for the script, with the fuel left when
  # it was reached) is a stop value callers return untouched.
  # Each call costs one step; backtracking calls also spend one level of `depth`.
  #
  # Capture model:
  #   `captures` is a list in OPENING order. Each entry is `{:open, start_pos}`
  #   while a capture is in-flight, or `{:done, value}` once closed. Position
  #   captures are appended directly as `{:done, pos+1}`.
  #
  #   `cstack` is a stack of indices into `captures`, pointing at the most
  #   recently-opened-but-not-yet-closed entry. LIFO — `capture_end` always
  #   closes the innermost open capture.
  #
  # This preserves the Lua-required ordering (captures numbered by opening
  # position) even for nested groups like `(((.).).* (%w*))`.
  defp match_pattern(subject, pos, pattern, fuel) do
    match_elements(subject, pos, pattern, [], [], fuel - 1, @max_match_depth)
  end

  # The first position from `pos` on that holds the byte a match must start with,
  # and the fuel left there, found in one walk of the subject. A single position
  # without that byte is not worth a walk, so it takes two in a row. The
  # positions passed over are charged as if `match_pattern/4` had tried each: one
  # step, and one for each capture opened before the byte.
  defp skip_ahead(subject, pos, pattern, fuel) do
    {elem, cost} = first_byte(pattern, 1)

    if cost > 0 and pos + 1 < byte_size(subject) and not matches_byte?(:binary.at(subject, pos), elem) and
         not matches_byte?(:binary.at(subject, pos + 1), elem) do
      # No further than the first position the budget can't pay for.
      window = min(byte_size(subject) - pos, div(max(fuel, 0), cost) + 1)
      start = skip_unmatched(binary_part(subject, pos, window), elem, pos)
      # A spent budget reads as it would have at the position that spent it.
      {start, max(fuel - (start - pos) * cost, -1)}
    else
      {pos, fuel}
    end
  end

  # What the byte at the start of a match must be and what reading it costs, or a
  # cost of 0, which no attempt spends, for a pattern that can match without
  # reading one there, or fail otherwise.
  defp first_byte([:capture_start | rest], cost) when cost <= @max_captures, do: first_byte(rest, cost + 1)
  defp first_byte([{:greedy_plus, elem} | _], cost), do: {elem, cost}
  defp first_byte([{tag, _} = elem | _], cost) when tag in [:literal, :class], do: {elem, cost}
  defp first_byte([{:set, _, _, _} = elem | _], cost), do: {elem, cost}
  defp first_byte(_pattern, _cost), do: {nil, 0}

  defp skip_unmatched(<<c, _::binary>>, {:literal, c}, pos), do: pos
  defp skip_unmatched(<<_, rest::binary>>, {:literal, _} = elem, pos), do: skip_unmatched(rest, elem, pos + 1)

  defp skip_unmatched(<<c, rest::binary>>, elem, pos),
    do: if(matches_byte?(c, elem), do: pos, else: skip_unmatched(rest, elem, pos + 1))

  defp skip_unmatched(<<>>, _elem, pos), do: pos

  defp match_elements(_subject, _pos, _pattern, _cstack, _captures, fuel, _depth) when fuel < 0, do: fuel

  defp match_elements(_subject, _pos, _pattern, _cstack, _captures, fuel, 0), do: {:fault, "pattern too complex", fuel}

  # All pattern elements consumed — success
  defp match_elements(_subject, pos, [], _cstack, captures, fuel, _depth) do
    {:match, pos, finalize_captures(captures), fuel}
  end

  # Anchor end — must be at end of string
  defp match_elements(subject, pos, [:anchor_end | rest], cstack, captures, fuel, depth) do
    if pos == byte_size(subject) do
      match_elements(subject, pos, rest, cstack, captures, fuel - 1, depth)
    else
      fuel
    end
  end

  defp match_elements(_subject, _pos, [:capture_start | _rest], _cstack, captures, fuel, _depth)
       when length(captures) >= @max_captures, do: {:fault, "too many captures", fuel}

  defp match_elements(_subject, _pos, [:position_capture | _rest], _cstack, captures, fuel, _depth)
       when length(captures) >= @max_captures, do: {:fault, "too many captures", fuel}

  # Capture start — append open marker, remember its index on the stack
  defp match_elements(subject, pos, [:capture_start | rest], cstack, captures, fuel, depth) do
    index = length(captures)
    match_elements(subject, pos, rest, [index | cstack], captures ++ [{:open, pos}], fuel - 1, depth)
  end

  # Position capture — record the current 1-based byte position as a number
  defp match_elements(subject, pos, [:position_capture | rest], cstack, captures, fuel, depth) do
    match_elements(subject, pos, rest, cstack, captures ++ [{:done, pos + 1}], fuel - 1, depth)
  end

  # Capture end — replace the topmost open marker with its captured value
  defp match_elements(subject, pos, [:capture_end | rest], [index | cstack], captures, fuel, depth) do
    {:open, start} = Enum.at(captures, index)
    captured = binary_part(subject, start, pos - start)
    captures = List.replace_at(captures, index, {:done, captured})
    match_elements(subject, pos, rest, cstack, captures, fuel - 1, depth)
  end

  # A ')' with no capture open to close.
  defp match_elements(_subject, _pos, [:capture_end | _rest], [], _captures, fuel, _depth),
    do: {:fault, "invalid pattern capture", fuel}

  # Greedy star (0 or more, greedy). One step per byte scanned.
  defp match_elements(subject, pos, [{:greedy_star, elem} | rest], cstack, captures, fuel, depth) do
    # Find max consecutive matches
    max_pos = greedy_count(subject, pos, elem)
    # Try from max down to 0
    backtrack_greedy(subject, pos, max_pos, rest, cstack, captures, fuel - (max_pos - pos), depth)
  end

  # Greedy plus (1 or more, greedy)
  defp match_elements(subject, pos, [{:greedy_plus, elem} | rest], cstack, captures, fuel, depth) do
    if match_class(subject, pos, elem) do
      max_pos = greedy_count(subject, pos, elem)
      backtrack_greedy(subject, pos + 1, max_pos, rest, cstack, captures, fuel - (max_pos - pos), depth)
    else
      fuel
    end
  end

  # Lazy star (0 or more, lazy)
  defp match_elements(subject, pos, [{:lazy_star, elem} | rest], cstack, captures, fuel, depth) do
    lazy_match(subject, pos, elem, rest, cstack, captures, fuel, depth)
  end

  # Optional (0 or 1)
  defp match_elements(subject, pos, [{:optional, elem} | rest], cstack, captures, fuel, depth) do
    # Try with 1 match first
    if match_class(subject, pos, elem) do
      case match_elements(subject, pos + 1, rest, cstack, captures, fuel - 1, depth - 1) do
        fuel when is_fuel_left(fuel) -> match_elements(subject, pos, rest, cstack, captures, fuel - 1, depth)
        result -> result
      end
    else
      match_elements(subject, pos, rest, cstack, captures, fuel - 1, depth)
    end
  end

  # Backref — references a previously-closed capture by 1-based index. A
  # position capture never matches. One step per byte compared.
  defp match_elements(subject, pos, [{:backref, n} | rest], cstack, captures, fuel, depth) do
    # `%0` names no capture, and `Enum.at/2` would read -1 from the end.
    case n > 0 && Enum.at(captures, n - 1) do
      {:done, captured} when is_binary(captured) ->
        cap_len = byte_size(captured)

        if pos + cap_len <= byte_size(subject) and
             binary_part(subject, pos, cap_len) == captured do
          match_elements(subject, pos + cap_len, rest, cstack, captures, fuel - 1 - cap_len, depth)
        else
          fuel - cap_len
        end

      {:done, position} when is_integer(position) ->
        fuel

      _missing_or_open ->
        {:fault, "invalid capture index %#{n}", fuel}
    end
  end

  # Frontier: the byte before `pos` is outside the set and the byte at `pos` is
  # in it. Either end of the subject reads as "\0".
  defp match_elements(subject, pos, [{:frontier, set} | rest], cstack, captures, fuel, depth) do
    previous = if pos == 0, do: 0, else: :binary.at(subject, pos - 1)
    current = if pos == byte_size(subject), do: 0, else: :binary.at(subject, pos)

    if not in_set?(previous, set) and in_set?(current, set) do
      match_elements(subject, pos, rest, cstack, captures, fuel - 1, depth)
    else
      fuel
    end
  end

  defp match_elements(_subject, _pos, [{:error, message} | _rest], _cstack, _captures, fuel, _depth),
    do: {:fault, message, fuel}

  # Balanced match %bxy. One step per byte scanned.
  defp match_elements(subject, pos, [{:balanced, open, close} | rest], cstack, captures, fuel, depth) do
    case match_balanced(subject, pos, open, close) do
      {:ok, end_pos} -> match_elements(subject, end_pos, rest, cstack, captures, fuel - 1 - (end_pos - pos), depth)
      {:nomatch, scan_end} -> fuel - (scan_end - pos)
    end
  end

  # Single element match
  defp match_elements(subject, pos, [elem | rest], cstack, captures, fuel, depth) do
    if match_class(subject, pos, elem) do
      match_elements(subject, pos + 1, rest, cstack, captures, fuel - 1, depth)
    else
      fuel
    end
  end

  # Greedy backtracking: try longest match first
  defp backtrack_greedy(_subject, min_pos, pos, _rest, _cstack, _captures, fuel, _depth) when pos < min_pos do
    fuel
  end

  defp backtrack_greedy(subject, min_pos, pos, rest, cstack, captures, fuel, depth) do
    case match_elements(subject, pos, rest, cstack, captures, fuel - 1, depth - 1) do
      fuel when is_fuel_left(fuel) ->
        backtrack_greedy(subject, min_pos, pos - 1, rest, cstack, captures, fuel, depth)

      result ->
        result
    end
  end

  # Lazy matching: try shortest match first
  defp lazy_match(subject, pos, elem, rest, cstack, captures, fuel, depth) do
    # Try matching 0 characters first
    case match_elements(subject, pos, rest, cstack, captures, fuel - 1, depth - 1) do
      fuel when is_fuel_left(fuel) ->
        # Try consuming one more character
        if match_class(subject, pos, elem) do
          lazy_match(subject, pos + 1, elem, rest, cstack, captures, fuel, depth)
        else
          fuel
        end

      result ->
        result
    end
  end

  # Count max greedy matches from pos
  defp greedy_count(subject, pos, elem) do
    <<_::binary-size(^pos), rest::binary>> = subject
    skip_matched(rest, elem, pos)
  end

  defp skip_matched(<<c, rest::binary>>, elem, pos),
    do: if(matches_byte?(c, elem), do: skip_matched(rest, elem, pos + 1), else: pos)

  defp skip_matched(<<>>, _elem, pos), do: pos

  # Match balanced %bxy. Returns `{:ok, end_pos}` or `{:nomatch, scan_end}`.
  defp match_balanced(subject, pos, open, close) do
    len = byte_size(subject)

    if pos >= len or :binary.at(subject, pos) != open do
      {:nomatch, pos}
    else
      match_balanced_inner(subject, pos + 1, len, open, close, 1)
    end
  end

  defp match_balanced_inner(_subject, pos, len, _open, _close, _depth) when pos >= len, do: {:nomatch, len}

  defp match_balanced_inner(subject, pos, len, open, close, depth) do
    c = :binary.at(subject, pos)

    cond do
      c == close and depth == 1 -> {:ok, pos + 1}
      c == close -> match_balanced_inner(subject, pos + 1, len, open, close, depth - 1)
      c == open -> match_balanced_inner(subject, pos + 1, len, open, close, depth + 1)
      true -> match_balanced_inner(subject, pos + 1, len, open, close, depth)
    end
  end

  # Match a single character class at position
  defp match_class(_subject, pos, _elem) when pos < 0, do: false

  defp match_class(subject, pos, _elem) when pos >= byte_size(subject), do: false

  defp match_class(subject, pos, :any) do
    pos < byte_size(subject)
  end

  defp match_class(subject, pos, {:literal, c}) do
    :binary.at(subject, pos) == c
  end

  defp match_class(subject, pos, {:class, c}) do
    ch = :binary.at(subject, pos)
    match_char_class(ch, c)
  end

  defp match_class(subject, pos, {:set, _negated, _bitmap, _classes} = set) do
    in_set?(:binary.at(subject, pos), set)
  end

  # `match_class/3` for a byte already read, for the walks over the subject.
  defp matches_byte?(_ch, :any), do: true
  defp matches_byte?(ch, {:literal, c}), do: ch == c
  defp matches_byte?(ch, {:class, c}), do: match_char_class(ch, c)
  defp matches_byte?(ch, {:set, _negated, _bitmap, _classes} = set), do: in_set?(ch, set)

  defp in_set?(ch, {:set, negated, bitmap, classes}) do
    matched = (:binary.at(bitmap, ch >>> 3) >>> (ch &&& 7) &&& 1) == 1 or in_classes?(ch, classes)
    matched != negated
  end

  defp in_classes?(_ch, []), do: false
  defp in_classes?(ch, [c | rest]), do: match_char_class(ch, c) or in_classes?(ch, rest)

  # Character class matchers
  defp match_char_class(ch, ?a), do: ch in ?a..?z or ch in ?A..?Z
  defp match_char_class(ch, ?A), do: not (ch in ?a..?z or ch in ?A..?Z)
  defp match_char_class(ch, ?d), do: ch in ?0..?9
  defp match_char_class(ch, ?D), do: ch not in ?0..?9
  defp match_char_class(ch, ?l), do: ch in ?a..?z
  defp match_char_class(ch, ?L), do: ch not in ?a..?z
  defp match_char_class(ch, ?u), do: ch in ?A..?Z
  defp match_char_class(ch, ?U), do: ch not in ?A..?Z
  defp match_char_class(ch, ?w), do: ch in ?a..?z or ch in ?A..?Z or ch in ?0..?9
  defp match_char_class(ch, ?W), do: not (ch in ?a..?z or ch in ?A..?Z or ch in ?0..?9)

  defp match_char_class(ch, ?s), do: ch in [?\s, ?\t, ?\n, ?\r, ?\v, 0x0C]

  defp match_char_class(ch, ?S), do: ch not in [?\s, ?\t, ?\n, ?\r, ?\v, 0x0C]

  defp match_char_class(ch, ?p) do
    ch in ?!..?/ or ch in ?:..?@ or ch in ?[..?` or ch in ?{..?~
  end

  defp match_char_class(ch, ?P) do
    not (ch in ?!..?/ or ch in ?:..?@ or ch in ?[..?` or ch in ?{..?~)
  end

  defp match_char_class(ch, ?c), do: ch < 32 or ch == 127
  defp match_char_class(ch, ?C), do: not (ch < 32 or ch == 127)

  # %g — printable characters except space (ASCII 0x21..0x7E)
  defp match_char_class(ch, ?g), do: ch in 0x21..0x7E
  defp match_char_class(ch, ?G), do: ch not in 0x21..0x7E

  # %x — hexadecimal digit
  defp match_char_class(ch, ?x), do: ch in ?0..?9 or ch in ?a..?f or ch in ?A..?F
  defp match_char_class(ch, ?X), do: not (ch in ?0..?9 or ch in ?a..?f or ch in ?A..?F)

  # %z — the byte with value 0 (deprecated in 5.2+, present in 5.3 reference);
  # %Z — its complement.
  defp match_char_class(ch, ?z), do: ch == 0
  defp match_char_class(ch, ?Z), do: ch != 0

  # Escaped literal (non-alphanumeric after %)
  defp match_char_class(ch, literal), do: ch == literal

  # Strip the {:done, value} wrappers in opening order. A capture still open at
  # the end of the pattern is `:unfinished`, an error for whoever reads it.
  defp finalize_captures(captures) do
    Enum.map(captures, fn
      {:done, value} -> value
      {:open, _} -> :unfinished
    end)
  end

  # --- Step budget ---
  #
  # Fuel is the steps left before the tally reaches `max_instructions`, so it
  # alone determines the tally to charge back.
  # A matcher step and a byte of the result are each one unit of work.

  defp available_fuel(%State{max_instructions: max, instruction_count: tally}) when is_integer(max) do
    (max - 1 - tally) * Limits.work_per_instruction()
  end

  defp available_fuel(_state), do: @unbounded_fuel

  defp store_fuel(%State{max_instructions: max} = state, fuel) when is_integer(max) do
    %{state | instruction_count: max - 1 - div(fuel, Limits.work_per_instruction())}
  end

  defp store_fuel(state, _fuel), do: state

  # `store_fuel/2` kept whole instructions only; the lent remainder comes back.
  defp fuel_after_callback(%State{max_instructions: max} = state, lent_fuel) when is_integer(max) do
    available_fuel(state) + rem(lent_fuel, Limits.work_per_instruction())
  end

  defp fuel_after_callback(_state, lent_fuel), do: lent_fuel

  # Charges what is left, or raises with `state` so `pcall` keeps heap effects.
  defp settle!(fuel, state) when is_fuel_left(fuel), do: store_fuel(state, fuel)

  # Ticking past the last allowed instruction raises the budget error.
  defp settle!(fuel, %State{max_instructions: max} = state) when is_integer(fuel), do: State.tick!(state, max - 1)

  defp settle!({:fault, message, fuel}, state) do
    raise RuntimeError, value: message, position: :caller, state: store_fuel(state, fuel)
  end
end
