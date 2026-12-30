defmodule Lua.VM.Stdlib.String do
  @moduledoc """
  String standard library functions for Lua 5.3.

  This module implements the Lua string library, providing functions for string
  manipulation. All functions are registered in the global `string` table when
  the standard library is installed.

  ## Implemented Functions

  - `string.lower(s)` - converts string to lowercase
  - `string.upper(s)` - converts string to uppercase
  - `string.len(s)` - returns length of string in bytes
  - `string.sub(s, i [, j])` - extracts substring (1-based indexing)
  - `string.rep(s, n [, sep])` - repeats string with optional separator
  - `string.reverse(s)` - reverses a string
  - `string.byte(s [, i [, j]])` - returns byte values of characters
  - `string.char(...)` - creates string from byte values
  - `string.format(fmt, ...)` - C-style string formatting

  ## Pattern Matching

  - `string.find(s, pattern [, init [, plain]])` - find pattern in string
  - `string.match(s, pattern [, init])` - match pattern and return captures
  - `string.gmatch(s, pattern)` - iterate over all matches
  - `string.gsub(s, pattern, repl [, n])` - global substitution
  """

  @behaviour Lua.VM.Stdlib.Library

  import Bitwise
  import Lua.VM.Special, only: [is_special: 1, is_lua_number: 1]

  alias Lua.VM.ArgumentError
  alias Lua.VM.Executor
  alias Lua.VM.FloatFormat
  alias Lua.VM.Limits
  alias Lua.VM.RuntimeError
  alias Lua.VM.State
  alias Lua.VM.Stdlib.Args
  alias Lua.VM.Stdlib.Pattern
  alias Lua.VM.Stdlib.String.Pack
  alias Lua.VM.Stdlib.Util
  alias Lua.VM.Value

  @impl true
  def lib_name, do: "string"

  @doc false
  def docs do
    [
      {"string.byte", "s [, i [, j]]", "Returns the byte values of s from position i to j.",
       limits: "max_table_elements"},
      {"string.char", "...", "Returns a string made of the given byte values.", limits: "max_string_bytes"},
      {"string.find", "s, pattern [, init [, plain]]",
       "Finds the first match of a Lua pattern in s and returns its start, end and captures, or nil.",
       limits: "the instruction budget"},
      {"string.format", "formatstring, ...", "Formats values into a string, as C printf does.",
       limits: "max_string_bytes and the instruction budget"},
      {"string.gmatch", "s, pattern", "Returns an iterator over the matches of pattern in s.",
       limits: "the instruction budget"},
      {"string.gsub", "s, pattern, repl [, n]",
       "Returns s with matches of pattern replaced by a string, table or function, and the number of matches.",
       limits: "max_string_bytes and the instruction budget"},
      {"string.len", "s", "Returns the length of s in bytes.", []},
      {"string.lower", "s", "Returns s with letters in lower case.",
       differs: "Letters outside ASCII in UTF-8 text are converted too; PUC Lua in the C locale leaves them alone."},
      {"string.match", "s, pattern [, init]", "Returns the captures of the first match of pattern in s, or nil.",
       limits: "the instruction budget"},
      {"string.pack", "fmt, ...", "Packs values into a binary string described by fmt.", limits: "max_string_bytes"},
      {"string.packsize", "fmt", "Returns the size of a string packed with a fixed-size fmt.", []},
      {"string.rep", "s, n [, sep]", "Returns n copies of s, separated by sep.",
       limits: "max_string_bytes and the instruction budget"},
      {"string.reverse", "s", "Returns s with its bytes in reverse order.", []},
      {"string.sub", "s, i [, j]", "Returns the part of s from position i to j. Negative positions count from the end.",
       []},
      {"string.unpack", "fmt, s [, pos]", "Reads the values packed in s according to fmt, then the next position.",
       limits: "max_table_elements"},
      {"string.upper", "s", "Returns s with letters in upper case.",
       differs: "Letters outside ASCII in UTF-8 text are converted too; PUC Lua in the C locale leaves them alone."},
      {"string.dump", "function [, strip]", "Returns a binary form of a function.", missing: true}
    ]
  end

  @impl true
  def install(%State{} = state) do
    # Create string table with all functions
    string_table = %{
      "lower" => {:native_func, &string_lower/2},
      "upper" => {:native_func, &string_upper/2},
      "len" => {:native_func, &string_len/2},
      "sub" => charged(&string_sub/2, 1, 2),
      "rep" => charged(&string_rep/2, 1, 1),
      "reverse" => {:native_func, &string_reverse/2},
      "byte" => charged(&string_byte/2, 1, 2),
      "char" => charged(&string_char/2, 0, :all),
      "format" => {:native_func, &string_format/2},
      "find" => charged(&string_find/2, 2, 1),
      "match" => charged(&string_match/2, 2, 1),
      "gmatch" => {:native_func, &string_gmatch/2},
      "gsub" => charged(&string_gsub/2, 3, 1),
      "packsize" => {:native_func, &string_packsize/2},
      "pack" => {:native_func, &string_pack/2},
      "unpack" => {:native_func, &string_unpack/2}
    }

    # Create the string table in VM state
    {tref, state} = State.alloc_table(state, string_table)

    # Register as global
    state = State.set_global(state, "string", tref)

    # Create string metatable with __index = string table
    # This enables ("hello"):upper() syntax
    {mt_ref, state} = State.alloc_table(state, %{"__index" => tref})

    # Store as the type metatable for strings
    %{state | metatables: Map.put(state.metatables, "string", mt_ref)}
  end

  # Reading a numeric string costs work in proportion to its length, so the
  # `count` arguments after the first `skip`, which a function converts to
  # numbers, are charged before it runs.
  defp charged(function, skip, count) do
    {:native_func,
     fn
       args, %State{max_instructions: :infinity} = state ->
         function.(args, state)

       args, state ->
         # Arguments that are already numbers, the usual case, cost nothing.
         case numeral_bytes(args, skip, count) do
           0 ->
             function.(args, state)

           bytes ->
             case Limits.charge!(state, bytes) do
               ^state -> function.(args, state)
               charged -> Util.keep_charge(charged, &function.(args, &1))
             end
         end
     end}
  end

  defp numeral_bytes([_ | rest], skip, count) when skip > 0, do: numeral_bytes(rest, skip - 1, count)
  defp numeral_bytes(args, _skip, :all), do: string_argument_bytes(args, 0)

  defp numeral_bytes([arg | rest], 0, count) when count > 0 and is_binary(arg),
    do: byte_size(arg) + numeral_bytes(rest, 0, count - 1)

  defp numeral_bytes([_ | rest], 0, count) when count > 0, do: numeral_bytes(rest, 0, count - 1)
  defp numeral_bytes(_args, _skip, _count), do: 0

  # string.lower(s) - converts string to lowercase
  defp string_lower([str | _], state) when is_binary(str) do
    state = Limits.charge!(state, byte_size(str))
    result = String.downcase(str)
    {[result], charge_growth!(state, byte_size(result), byte_size(str))}
  end

  defp string_lower(args, state), do: string_lower([Args.string(args, 1, "string.lower")], state)

  # string.upper(s) - converts string to uppercase
  defp string_upper([str | _], state) when is_binary(str) do
    state = Limits.charge!(state, byte_size(str))
    result = String.upcase(str)
    {[result], charge_growth!(state, byte_size(result), byte_size(str))}
  end

  defp string_upper(args, state), do: string_upper([Args.string(args, 1, "string.upper")], state)

  # string.len(s) - returns length of string
  defp string_len([str | _], state) when is_binary(str) do
    {[byte_size(str)], state}
  end

  defp string_len(args, state), do: string_len([Args.string(args, 1, "string.len")], state)

  # string.sub(s, i [, j]) - returns substring from position i to j
  defp string_sub([str, i | rest], state) when is_binary(str) and is_integer(i) do
    j =
      case rest do
        [] -> -1
        [j | _] when is_integer(j) -> j
        _ -> sub_end(rest)
      end

    # Mirror PUC-Lua's str_sub: keep 1-based positions, then clamp.
    len = byte_size(str)
    start_pos = posrelat(i, len)
    end_pos = posrelat(j, len)

    start_pos = if start_pos < 1, do: 1, else: start_pos
    end_pos = if end_pos > len, do: len, else: end_pos

    result =
      if start_pos <= end_pos do
        binary_part(str, start_pos - 1, end_pos - start_pos + 1)
      else
        ""
      end

    {[result], state}
  end

  defp string_sub(args, state) do
    str = Args.string(args, 1, "string.sub")
    i = Args.integer(args, 2, "string.sub")
    string_sub([str, i | Enum.drop(args, 2)], state)
  end

  # A third argument that is not an integer as it stands: nil, or one to convert.
  defp sub_end([nil | _]), do: -1
  defp sub_end([j | _]), do: Args.integer!(j, 3, "string.sub")

  # string.rep(s, n [, sep]) - repeats string s n times with optional separator
  defp string_rep([str, n | rest], state) when is_binary(str) and is_integer(n) do
    do_string_rep(str, n, rest, state)
  end

  defp string_rep(args, state) do
    str = Args.string(args, 1, "string.rep")
    n = Args.integer(args, 2, "string.rep")
    string_rep([str, n | Enum.drop(args, 2)], state)
  end

  defp do_string_rep(str, n, rest, state) do
    sep = separator(rest)

    if n <= 0 do
      {[""], state}
    else
      # Compute the result size from the count *before* building it, so an
      # oversized request fails with a catchable error instead of trying to
      # allocate (and OOM the host on) a multi-petabyte binary.
      size = n * byte_size(str) + (n - 1) * byte_size(sep)
      Limits.check_string_size!(size, state.max_string_bytes)
      state = Limits.charge!(state, size)
      # `:binary.copy/2` refuses a huge count even of nothing.
      result = if size == 0, do: "", else: build_rep(str, n, sep)
      {[result], state}
    end
  end

  defp separator([]), do: ""
  defp separator([sep | _]) when is_binary(sep), do: sep
  defp separator([nil | _]), do: ""
  defp separator([sep | _]), do: Args.string!(sep, 3, "string.rep")

  # Build the repeated string with allocation proportional to the *result*
  # size. The obvious `Enum.map_join(1..n, sep, ...)` materializes an
  # n-element list (plus its iolist) as transient garbage — for a large `n`
  # that is tens of times the size of the result itself, which spikes the
  # process heap and trips `max_heap_size` on sandboxed processes (and bloats
  # the reachable garbage observed through `Lua.call_function!/3`, since that
  # path returns before the next GC sweeps it). `:binary.copy/2` allocates the
  # backing binary exactly once, in a single pass.
  defp build_rep(str, n, ""), do: :binary.copy(str, n)
  defp build_rep(str, n, sep), do: :binary.copy(str <> sep, n - 1) <> str

  # string.reverse(s) - reverses a string byte-by-byte (Lua strings are
  # byte arrays, not codepoint sequences — so a NUL or non-UTF-8 byte
  # must come back at the mirror position).
  defp string_reverse([str | _], state) when is_binary(str) do
    state = Limits.charge!(state, byte_size(str))
    reversed = str |> :binary.bin_to_list() |> Enum.reverse() |> :binary.list_to_bin()
    {[reversed], state}
  end

  defp string_reverse(args, state), do: string_reverse([Args.string(args, 1, "string.reverse")], state)

  # string.byte(s [, i [, j]]) - returns byte values of characters at positions i to j
  defp string_byte([str | rest], state) when is_binary(str) do
    i = byte_bound(rest, 2, 1)
    j = byte_bound(Enum.drop(rest, 1), 3, i)

    # Per Lua 5.3 §6.4.2, string.byte semantics: posi = max(i, 1) (after
    # normalising negative indices); posj = min(j, #s). If posj < posi the
    # call returns no bytes.
    len = byte_size(str)
    posi = if i < 0, do: max(len + i + 1, 1), else: max(i, 1)
    posj = if j < 0, do: len + j + 1, else: min(j, len)

    if posj < posi or posi > len or posj < 1 do
      {[], state}
    else
      count = posj - posi + 1
      Limits.check_slice_count!(count, state.cold.max_table_elements)
      state = Limits.charge!(state, count)
      {:binary.bin_to_list(str, posi - 1, count), state}
    end
  end

  defp string_byte(args, state) do
    string_byte([Args.string(args, 1, "string.byte") | Enum.drop(args, 1)], state)
  end

  defp byte_bound([value | _], _n, _default) when is_integer(value), do: value
  defp byte_bound([nil | _], _n, default), do: default
  defp byte_bound([value | _], n, _default), do: Args.integer!(value, n, "string.byte")
  defp byte_bound([], _n, default), do: default

  # string.char(...) - converts byte values to characters
  defp string_char(args, state) do
    state = Limits.charge_elements!(state, args)
    bytes = char_bytes(args, 1)

    # Every argument is one byte, so the result's size is the argument count:
    # refuse an oversized result before building it.
    Limits.check_string_size!(length(bytes), state.max_string_bytes, state)
    {[:erlang.list_to_binary(bytes)], state}
  end

  defp char_bytes([], _n), do: []

  defp char_bytes([arg | rest], n) do
    byte = Args.integer!(arg, n, "string.char")

    if byte < 0 or byte > 255 do
      raise ArgumentError, function_name: "string.char", arg_num: n, details: "value out of range"
    end

    [byte | char_bytes(rest, n + 1)]
  end

  # Upper bound on cached format templates. The set of distinct format strings
  # a program uses is normally tiny; the cap just stops a program that builds
  # unbounded distinct format strings from growing the cache without limit —
  # past the cap, uncached strings simply recompile each call (no eviction).
  @format_cache_limit 512

  # string.format(formatstring, ...) - formats strings with C-style format specifiers
  defp string_format([fmt | args], state) when is_binary(fmt) do
    scanned = format_bytes(state, fmt, args)
    Util.keep_charge(Limits.charge!(state, scanned), &render_charged_format(&1, fmt, args, scanned))
  end

  defp string_format(args, state) do
    string_format([Args.string(args, 1, "string.format") | Enum.drop(args, 1)], state)
  end

  defp render_charged_format(state, fmt, args, scanned) do
    {segments, state} = compiled_format(fmt, state)
    # `argn` is the 1-based position of the next value argument. The format
    # string is arg #1, so the first conversion consumes arg #2; PUC reports a
    # missing value against this index ("bad argument #2 ... (no value)").
    rendered = render_format(segments, args, [], 2, 0, state.max_string_bytes)
    finish_format(rendered, state, scanned)
  end

  defp finish_format(result, state, scanned) when is_binary(result),
    do: {[result], charge_growth!(state, byte_size(result), scanned)}

  # `%s` writes a table or a function as `tostring` does, `__tostring` and
  # `__name` included. That can run Lua, which the renderer cannot, so it stops
  # at such a value and is resumed with the string. The conversions before it
  # have been checked by then, and an error after it keeps what it did.
  defp finish_format({:tostring, arg, segments, args, acc, argn, size}, state, scanned) do
    {string, state} = format_string_of(arg, state)

    # The string a metamethod gave is read and copied like any argument.
    state = Limits.charge!(state, byte_size(string))
    scanned = scanned + byte_size(string)

    Util.keep_charge(state, fn state ->
      rendered = render_format(segments, [string | args], acc, argn, size, state.max_string_bytes)
      finish_format(rendered, state, scanned)
    end)
  end

  defp format_string_of(arg, state) do
    case Lua.VM.Stdlib.tostring_value(arg, state) do
      {string, state} when is_binary(string) -> {string, state}
      {number, state} when is_lua_number(number) -> {Value.to_string(number), state}
      {_, state} -> raise RuntimeError, value: "'__tostring' must return a string", state: state
    end
  end

  # Nothing is charged under `:infinity`, so the arguments are not walked.
  defp format_bytes(%State{max_instructions: :infinity}, _fmt, _args), do: 0
  defp format_bytes(_state, fmt, args), do: byte_size(fmt) + string_argument_bytes(args, 0)

  # A result longer than what was charged before it was built is charged for
  # the difference: padding, number conversions and case mapping can grow one.
  defp charge_growth!(state, built, charged) when built > charged, do: Limits.charge!(state, built - charged)
  defp charge_growth!(state, _built, _charged), do: state

  defp string_argument_bytes([arg | rest], total) when is_binary(arg),
    do: string_argument_bytes(rest, total + byte_size(arg))

  defp string_argument_bytes([_arg | rest], total), do: string_argument_bytes(rest, total)
  defp string_argument_bytes([], total), do: total

  # Look the format string up in the per-VM template cache, compiling and
  # memoizing it on a miss. The parse (literal splitting + spec scanning) is
  # independent of the arguments, so a format string reused across calls is
  # scanned once; only `render_format/3` runs per call. State is threaded
  # rather than stored globally to keep the VM's value semantics intact.
  defp compiled_format(fmt, %{format_cache: cache} = state) do
    case cache do
      %{^fmt => segments} ->
        {segments, state}

      _ ->
        segments = compile_format(fmt)

        cache =
          if map_size(cache) < @format_cache_limit do
            Map.put(cache, fmt, segments)
          else
            cache
          end

        {segments, %{state | format_cache: cache}}
    end
  end

  # Specifier bytes that, when they appear immediately after `%`, mean the
  # directive carries no flags/width/precision (those all precede the
  # conversion char). Such a directive needs no width/sign passes, so it
  # compiles to a `{:bare, char}` segment that renders via `convert_raw/6`.
  @bare_specifiers ~c"diuxXoeEfgGaAscq"

  # Compile a format string into a flat segment list of `{:lit, binary}`,
  # `{:bare, char}`, and `{:spec, spec_tuple}` parts — parsing each `%`
  # directive exactly once. Literal runs are split on the `%` byte (ASCII
  # 0x25, never a UTF-8 continuation byte, so safe for multibyte literals).
  defp compile_format(str), do: compile_format(str, [])

  defp compile_format(str, acc) do
    case :binary.split(str, "%") do
      [literal] -> :lists.reverse(prepend_literal(acc, literal))
      [literal, rest] -> compile_directive(rest, prepend_literal(acc, literal))
    end
  end

  # A second `%` escapes a literal percent; otherwise the directive begins a
  # specifier — a bare conversion char (fast path) or a full spec to parse.
  defp compile_directive("%" <> rest, acc), do: compile_format(rest, [{:lit, "%"} | acc])

  defp compile_directive(<<c, rest::binary>>, acc) when c in @bare_specifiers do
    compile_format(rest, [{:bare, c} | acc])
  end

  # A spec which cannot be read ends the template. It is refused when rendering
  # reaches it, so that the conversions before it are checked and run first.
  defp compile_directive(rest, acc) do
    case read_format_spec(rest) do
      {:ok, spec, rest2} -> compile_format(rest2, [{:spec, spec} | acc])
      {:invalid, _details} = invalid -> :lists.reverse([invalid | acc])
    end
  end

  defp read_format_spec(str) do
    {spec, rest} = parse_format_spec(str)
    {:ok, spec, rest}
  rescue
    error in ArgumentError -> {:invalid, error.details}
  end

  defp prepend_literal(acc, ""), do: acc
  defp prepend_literal(acc, literal), do: [{:lit, literal} | acc]

  # Render compiled segments against the argument list. `acc` is an iolist
  # appended as `[acc, piece]` (O(1) per step), materialized exactly once via
  # `IO.iodata_to_binary/1` at the base case.
  #
  # `size` is the iolist's running byte count, checked against `max_bytes` in
  # every clause so a call is refused as soon as its output passes the
  # ceiling, not after the rest of it has been built. A conversion that makes
  # a fresh binary (width padding, a large `%f`, `%q` escaping) is held in the
  # iolist until the flatten, so the check must come before the next piece is
  # built. One piece (at most 99 bytes of padding, or an escaped `%q`
  # argument) can still be built before the call is refused.
  defp render_format([], _args, acc, _argn, _size, _max_bytes) do
    IO.iodata_to_binary(acc)
  end

  defp render_format([{:lit, literal} | rest], args, acc, argn, size, max_bytes) do
    size = size + byte_size(literal)
    Limits.check_string_size!(size, max_bytes)
    render_format(rest, args, [acc, literal], argn, size, max_bytes)
  end

  defp render_format([{:bare, ?s} | _] = segments, [arg | args], acc, argn, size, _max_bytes) when is_tuple(arg),
    do: {:tostring, arg, segments, args, acc, argn, size}

  defp render_format(
         [{:spec, {_flags, _width, _precision, ?s}} | _] = segments,
         [arg | args],
         acc,
         argn,
         size,
         _max_bytes
       )
       when is_tuple(arg), do: {:tostring, arg, segments, args, acc, argn, size}

  # A missing argument is reported first, by the last clause.
  defp render_format([{:invalid, details} | _], [_ | _], _acc, _argn, _size, _max_bytes) do
    raise ArgumentError, function_name: "string.format", details: details
  end

  defp render_format([{:bare, c} | rest], [arg | remaining_args], acc, argn, size, max_bytes) do
    piece = convert_raw(c, arg, argn, nil, 0, nil)
    size = size + piece_size(piece)
    Limits.check_string_size!(size, max_bytes)
    render_format(rest, remaining_args, [acc, piece], argn + 1, size, max_bytes)
  end

  defp render_format([{:spec, spec} | rest], [arg | remaining_args], acc, argn, size, max_bytes) do
    piece = apply_format_spec(spec, arg, argn)
    size = size + piece_size(piece)
    Limits.check_string_size!(size, max_bytes)
    render_format(rest, remaining_args, [acc, piece], argn + 1, size, max_bytes)
  end

  defp render_format([_segment | _], [], _acc, argn, _size, _max_bytes) do
    raise ArgumentError,
      function_name: "string.format",
      arg_num: argn,
      details: "no value"
  end

  # A conversion is a binary unless width padding made it a short list of
  # binaries (see apply_width_flags/3); those shapes are sized here without
  # a BIF call per piece.
  defp piece_size(piece) when is_binary(piece), do: byte_size(piece)
  defp piece_size([a, b]) when is_binary(a) and is_binary(b), do: byte_size(a) + byte_size(b)

  defp piece_size([a, b, c]) when is_binary(a) and is_binary(b) and is_binary(c),
    do: byte_size(a) + byte_size(b) + byte_size(c)

  defp piece_size(piece), do: IO.iodata_length(piece)

  # PUC-Lua's `scanformat` reads at most two width and two precision digits and
  # errors on a third. Mirror that with a digit-count limit (not a value limit)
  # so the error message matches and a spec like `%.2000000000f` cannot drive a
  # giant `String.duplicate`/padding allocation.
  @max_format_digits 2

  # PUC-Lua's flag scan tolerates the five flag characters once each before
  # erroring; six or more flag characters trip the "repeated flags" guard.
  @max_format_flags 5

  # Parse a format spec: [flags][width][.precision]specifier
  defp parse_format_spec(str) do
    {flags, flag_count, str} = parse_flags(str, 0, 0)

    if flag_count > @max_format_flags do
      raise ArgumentError, function_name: "string.format", details: "repeated flags"
    end

    {width, width_digits, str} = parse_width(str)
    {precision, precision_digits, str} = parse_precision(str)
    {specifier, str} = parse_specifier(str)
    check_format_field!(width_digits)
    check_format_field!(precision_digits)
    {{flags, width, precision, specifier}, str}
  end

  defp check_format_field!(digits) when digits <= @max_format_digits, do: :ok

  defp check_format_field!(_digits) do
    raise ArgumentError,
      function_name: "string.format",
      details: "invalid conversion (width or precision too long)"
  end

  # Flags are parsed once into an integer bitmask so the apply path reads
  # precomputed bits instead of re-scanning a binary per specifier. Only the
  # minus and zero bits affect output today (`+`, space, `#` are accepted by
  # PUC-Lua's parser but ignored when rendering); the mask carries all five so
  # the parse stays a single pass without changing behavior.
  @flag_minus 0b00001
  @flag_zero 0b00010
  @flag_plus 0b00100
  @flag_space 0b01000
  @flag_hash 0b10000

  defp parse_flags(<<?-, rest::binary>>, mask, n), do: parse_flags(rest, mask ||| @flag_minus, n + 1)
  defp parse_flags(<<?0, rest::binary>>, mask, n), do: parse_flags(rest, mask ||| @flag_zero, n + 1)
  defp parse_flags(<<?+, rest::binary>>, mask, n), do: parse_flags(rest, mask ||| @flag_plus, n + 1)
  defp parse_flags(<<?\s, rest::binary>>, mask, n), do: parse_flags(rest, mask ||| @flag_space, n + 1)
  defp parse_flags(<<?#, rest::binary>>, mask, n), do: parse_flags(rest, mask ||| @flag_hash, n + 1)

  defp parse_flags(str, mask, n), do: {mask, n, str}

  defp parse_width(<<c, _::binary>> = str) when c in ?0..?9 do
    parse_number(str, 0, 0)
  end

  defp parse_width(str), do: {nil, 0, str}

  defp parse_precision("." <> rest) do
    case rest do
      <<c, _::binary>> when c in ?0..?9 ->
        parse_number(rest, 0, 0)

      _ ->
        {0, 0, rest}
    end
  end

  defp parse_precision(str), do: {nil, 0, str}

  defp parse_number(<<c, rest::binary>>, acc, digits) when c in ?0..?9 do
    parse_number(rest, acc * 10 + (c - ?0), digits + 1)
  end

  defp parse_number(str, acc, digits), do: {acc, digits, str}

  # Keep the conversion char as a raw integer code point so apply_format_spec/3
  # dispatches on BEAM integer patterns rather than one-byte binaries.
  defp parse_specifier(<<c, rest::binary>>), do: {c, rest}

  defp parse_specifier("") do
    raise ArgumentError,
      function_name: "string.format",
      details: "invalid format string"
  end

  # Apply a format spec to a value
  #
  # %q emits a self-describing Lua literal whose exact byte sequence the reader
  # must parse back to the original value. C printf field-width padding would
  # corrupt that literal, so %q ignores flags, width and precision, as PUC-Lua
  # 5.3 does, and never threads through the width/sign machinery. Every other
  # conversion takes the padding pipeline below.
  defp apply_format_spec({_flags, _width, _precision, ?q}, arg, argn) do
    format_quoted(arg, argn)
  end

  defp apply_format_spec({flags, width, precision, specifier}, arg, argn) do
    specifier
    |> convert_raw(arg, argn, precision, flags, width)
    |> apply_sign_flag(flags, specifier)
    |> apply_width_flags(width_flags(flags, precision, specifier, arg), width)
  end

  # C printf ignores the `0` flag when an integer conversion has a precision,
  # and pads an infinity or a NaN with spaces whatever the flag says.
  defp width_flags(flags, precision, specifier, _arg) when precision != nil and specifier in ~c"diuxXo",
    do: flags &&& bnot(@flag_zero)

  defp width_flags(flags, _precision, _specifier, arg) when is_number(arg), do: flags

  defp width_flags(flags, _precision, _specifier, arg) when (flags &&& @flag_zero) != 0 do
    if is_special(numeric_value(arg)), do: flags &&& bnot(@flag_zero), else: flags
  end

  defp width_flags(flags, _precision, _specifier, _arg), do: flags

  # A string that spells a number, such as "1e999", converts to it.
  defp numeric_value(value) when is_binary(value), do: Value.parse_number(value) || value
  defp numeric_value(value), do: value

  # Render the raw (un-padded, un-signed) conversion for a specifier. Shared by
  # the full parse path above and the bare-specifier fast path in
  # `render_format/3`'s `{:bare, c}` clause.
  # A numeric specifier reads its argument as a number, and an integer one as an
  # integer. `argn` is the argument's position, for the error.
  defp convert_raw(specifier, arg, argn, precision, flags, width) when specifier in ~c"diuxXoc" and not is_integer(arg) do
    convert_number(specifier, Args.integer!(arg, argn, "string.format"), argn, precision, flags, width)
  end

  defp convert_raw(specifier, arg, argn, precision, flags, width) when specifier in ~c"feEgGaA" and not is_number(arg) do
    convert_number(specifier, Args.number!(arg, argn, "string.format"), argn, precision, flags, width)
  end

  defp convert_raw(specifier, arg, argn, precision, flags, width),
    do: convert_number(specifier, arg, argn, precision, flags, width)

  defp convert_number(specifier, arg, argn, precision, flags, width) do
    case specifier do
      ?d -> format_spec_integer(arg, precision)
      ?i -> format_spec_integer(arg, precision)
      ?u -> format_spec_unsigned(arg, precision)
      ?f -> format_spec_float(arg, precision || 6, flags)
      ?e -> format_spec_scientific(arg, precision || 6, flags, :lower)
      ?E -> format_spec_scientific(arg, precision || 6, flags, :upper)
      ?g -> format_spec_general(arg, precision || 6, flags, :lower)
      ?G -> format_spec_general(arg, precision || 6, flags, :upper)
      ?x -> format_spec_hex(arg, precision, flags, :lower)
      ?X -> format_spec_hex(arg, precision, flags, :upper)
      ?o -> format_spec_octal(arg, precision, flags)
      ?a -> format_spec_hexfloat(arg, precision, flags, :lower)
      ?A -> format_spec_hexfloat(arg, precision, flags, :upper)
      ?c -> format_char(arg)
      ?s -> format_spec_string(arg, precision, flags, width)
      # Reached by a bare %q; one with modifiers is answered before this.
      ?q -> format_quoted(arg, argn)
      _ -> raise ArgumentError, function_name: "string.format", details: "invalid option '%#{<<specifier>>}'"
    end
  end

  # The `+` and space flags only affect signed conversions (PUC-Lua passes them
  # to C printf, where they are no-ops for %u/%o/%x and the rest). `+` forces a
  # leading sign on non-negatives; a space reserves a blank where the sign would
  # be. `+` wins when both are present, matching C.
  @signed_numeric [?d, ?i, ?f, ?e, ?E, ?g, ?G, ?a, ?A]

  defp apply_sign_flag(<<?-, _::binary>> = raw, _flags, _specifier), do: raw

  defp apply_sign_flag(raw, flags, specifier) when specifier in @signed_numeric do
    cond do
      (flags &&& @flag_plus) != 0 -> "+" <> raw
      (flags &&& @flag_space) != 0 -> " " <> raw
      true -> raw
    end
  end

  defp apply_sign_flag(raw, _flags, _specifier), do: raw

  # For an integer conversion, C's precision is the least number of digits, and
  # zero with a precision of 0 has none.
  defp format_spec_integer(val, nil), do: Integer.to_string(val)
  defp format_spec_integer(val, precision) when val < 0, do: "-" <> integer_digits(-val, 10, precision)
  defp format_spec_integer(val, precision), do: integer_digits(val, 10, precision)

  defp format_spec_unsigned(val, precision), do: integer_digits(as_unsigned64(val), 10, precision)

  defp integer_digits(val, base, nil), do: Integer.to_string(val, base)
  defp integer_digits(0, _base, 0), do: ""

  defp integer_digits(val, base, precision) do
    digits = Integer.to_string(val, base)
    missing = precision - byte_size(digits)
    if missing > 0, do: fill("0", missing) <> digits, else: digits
  end

  # C printf writes the infinities and NaN as words.
  defp format_spec_float(val, _precision, _flags) when is_special(val), do: special_string(val, :lower)

  # The `#` flag keeps the decimal point when no digits follow it.
  defp format_spec_float(val, 0, flags) when (flags &&& @flag_hash) != 0, do: fixed_float(val / 1, 0) <> "."

  defp format_spec_float(val, precision, _flags), do: fixed_float(val / 1, precision)

  # C printf/PUC-Lua case these words by the conversion: "inf" and "nan" for the
  # lowercase specifiers (%e/%g/%a/%f) and "INF" and "NAN" for the uppercase ones.
  defp special_string(val, :lower), do: Value.to_string(val)
  defp special_string(val, :upper), do: String.upcase(Value.to_string(val))

  # Format a finite float to exactly `precision` fixed decimal places,
  # matching C printf/PUC-Lua %f (round-half-to-even, sign preserved).
  defp fixed_float(float_val, 0) do
    float_sign(float_val) <> Integer.to_string(round_half_even(abs(float_val)))
  end

  defp fixed_float(float_val, precision) do
    fixed_decimal_digits(float_sign(float_val), abs(float_val), precision)
  end

  # Format a non-negative finite float to exactly `n` (>= 1) fixed decimal
  # places via exact bignum arithmetic on the IEEE-754 significand. The value
  # is `mant * 2^e2`, so `value * 10^n = mant * 5^n * 2^(e2 + n)` is an exact
  # rational; round it half-to-even (matching C printf / PUC-Lua %f on ties
  # such as 0.125 -> 0.12, and consistent with the p=0 path) to an integer,
  # then place the decimal point. This prints the true IEEE-754 digits of the
  # stored double, matching PUC-Lua/C and diverging from the old
  # `:io_lib.format/2` output for large-magnitude floats (a conformance
  # improvement). It also sidesteps `:io_lib`'s general-purpose digit
  # machinery, which dominated the profile of format-heavy loops.
  defp fixed_decimal_digits(sign, abs_val, n) do
    <<_sign::1, exp::11, frac::52>> = <<abs_val::float>>

    {mant, e2} =
      cond do
        exp == 0 and frac == 0 -> {0, 0}
        exp == 0 -> {frac, -1074}
        true -> {frac + (1 <<< 52), exp - 1075}
      end

    p = e2 + n
    scaled = mant * pow5(n)

    rounded =
      cond do
        mant == 0 -> 0
        p >= 0 -> scaled <<< p
        true -> round_half_even_int(scaled, 1 <<< -p)
      end

    place_decimal(sign, Integer.to_string(rounded), n)
  end

  # 5^n by binary exponentiation (n is bounded by the format-field digit cap).
  defp pow5(n), do: pow5(n, 1, 5)
  defp pow5(0, acc, _), do: acc
  defp pow5(n, acc, base) when (n &&& 1) == 1, do: pow5(n >>> 1, acc * base, base * base)
  defp pow5(n, acc, base), do: pow5(n >>> 1, acc, base * base)

  # Round the exact rational `num / den` to the nearest integer, ties to even.
  # `num` and `den` are always non-negative and `den = 1 <<< -p > 0`.
  defp round_half_even_int(num, den) do
    q = div(num, den)
    r2 = rem(num, den) * 2

    cond do
      r2 > den -> q + 1
      r2 < den -> q
      (q &&& 1) == 0 -> q
      true -> q + 1
    end
  end

  # `digits` is always ASCII (`Integer.to_string/1`), so pad by bytes — avoids
  # `String.pad_leading/3`'s grapheme counting, which showed up hot here.
  # The sign is written in the same go, so that the number is built once.
  defp place_decimal(sign, digits, n) do
    case byte_size(digits) - n do
      whole when whole > 0 ->
        <<whole::binary-size(^whole), fraction::binary>> = digits
        <<sign::binary, whole::binary, ".", fraction::binary>>

      missing ->
        <<sign::binary, "0.", fill("0", -missing)::binary, digits::binary>>
    end
  end

  # A width and a precision have two digits at most, so all the fill there can be
  # is written here once, and each use takes a slice of it.
  @blanks String.duplicate(" ", 99)
  @zeros String.duplicate("0", 99)

  defp fill(" ", count), do: binary_part(@blanks, 0, count)
  defp fill("0", count), do: binary_part(@zeros, 0, count)

  # Derive the printed sign from the IEEE-754 sign bit, not `< 0.0`. On the
  # BEAM `-0.0 < 0.0` is false, which would drop the sign of negative zero;
  # C printf/PUC-Lua print "-0.000000" for it. Reading the sign bit treats
  # exact -0.0 as negative while leaving +0.0 and positive values unsigned.
  defp float_sign(float_val) do
    <<sign_bit::1, _::63>> = <<float_val::float>>
    if sign_bit == 1, do: "-", else: ""
  end

  # Round a non-negative float to the nearest integer, ties to even,
  # matching C printf %.0f. :erlang.round/1 rounds half away from zero,
  # so resolve the exact-half tie explicitly.
  defp round_half_even(abs_val) when abs_val >= 0.0 do
    floor = :erlang.trunc(abs_val)
    frac = abs_val - floor

    cond do
      frac < 0.5 -> floor
      frac > 0.5 -> floor + 1
      rem(floor, 2) == 0 -> floor
      true -> floor + 1
    end
  end

  defp format_spec_scientific(val, _precision, _flags, case_style) when is_special(val),
    do: special_string(val, case_style)

  defp format_spec_scientific(val, precision, flags, case_style) when is_number(val) do
    str = FloatFormat.scientific(val / 1, precision, (flags &&& @flag_hash) != 0)
    if case_style == :upper, do: String.upcase(str), else: str
  end

  defp format_spec_general(val, _precision, _flags, case_style) when is_special(val), do: special_string(val, case_style)

  defp format_spec_general(val, precision, flags, case_style) when is_number(val) do
    str = FloatFormat.general(val / 1, precision, (flags &&& @flag_hash) != 0)
    if case_style == :upper, do: String.upcase(str), else: str
  end

  # The `#` flag puts "0x" before a value which is not zero.
  defp format_spec_hex(val, precision, flags, case_style) do
    digits = integer_digits(as_unsigned64(val), 16, precision)
    prefix = if (flags &&& @flag_hash) != 0 and val != 0, do: "0x", else: ""

    case case_style do
      :upper -> String.upcase(prefix, :ascii) <> digits
      # `Integer.to_string/2` emits uppercase hex; lowercase the ASCII A–F bytes
      # directly instead of routing through `String.downcase/1`'s Unicode path,
      # which showed up hot in format-heavy loops.
      :lower -> prefix <> lower_hex(digits, <<>>)
    end
  end

  defp lower_hex(<<>>, acc), do: acc
  defp lower_hex(<<b, rest::binary>>, acc) when b >= ?A and b <= ?F, do: lower_hex(rest, <<acc::binary, b + 32>>)
  defp lower_hex(<<b, rest::binary>>, acc), do: lower_hex(rest, <<acc::binary, b>>)

  # The `#` flag makes the first digit a 0.
  defp format_spec_octal(val, precision, flags) do
    case integer_digits(as_unsigned64(val), 8, precision) do
      <<?0, _::binary>> = digits -> digits
      digits when (flags &&& @flag_hash) != 0 -> "0" <> digits
      digits -> digits
    end
  end

  # PUC-Lua's %x/%X/%o/%u read the integer as an unsigned 64-bit value, so a
  # negative argument prints its two's-complement bit pattern.
  defp as_unsigned64(val) when val < 0, do: val + 0x10000000000000000
  defp as_unsigned64(val), do: val

  # %a/%A render a float as a C99 hexadecimal float literal.
  defp format_spec_hexfloat(val, _precision, _flags, case_style) when is_special(val), do: special_string(val, case_style)

  defp format_spec_hexfloat(arg, precision, flags, case_style) when is_number(arg) do
    str = float_to_hexfloat(arg / 1, precision, (flags &&& @flag_hash) != 0)
    if case_style == :upper, do: String.upcase(str), else: str
  end

  defp format_spec_string(arg, precision, flags, width) do
    str = Util.to_lua_string(arg)

    # PUC-Lua routes a bare `%s` straight to the buffer (embedded zeros are
    # fine) but sends any modified spec through C `sprintf`, which truncates at
    # the first NUL; it guards that path by rejecting strings that contain a
    # zero byte.
    if (flags != 0 or width != nil or precision != nil) and contains_zero?(str) do
      raise ArgumentError,
        function_name: "string.format",
        details: "string contains zeros"
    end

    case precision do
      nil -> str
      n -> binary_part(str, 0, min(n, byte_size(str)))
    end
  end

  defp contains_zero?(<<>>), do: false
  defp contains_zero?(<<0, _::binary>>), do: true
  defp contains_zero?(<<_, rest::binary>>), do: contains_zero?(rest)

  # C's `%c` keeps the low byte of the integer it is given.
  defp format_char(val), do: <<val &&& 0xFF>>

  # %q emits a literal that the Lua reader parses back to the same value.
  # Strings are quoted byte-by-byte following PUC-Lua's `addquoted`; numbers,
  # nil and booleans follow `addliteral`. Other types have no literal form.
  defp format_quoted(val, _argn) when is_binary(val) do
    IO.iodata_to_binary([?", quote_string_bytes(val), ?"])
  end

  defp format_quoted(val, _argn) when is_integer(val) do
    # math.mininteger has no decimal literal form (its negation overflows), so
    # PUC-Lua emits it as a hexadecimal literal that wraps to the same value.
    if val == -0x8000000000000000 do
      "0x8000000000000000"
    else
      Integer.to_string(val)
    end
  end

  defp format_quoted(val, _argn) when is_float(val), do: quote_float(val)
  # No numeral spells these, so PUC-Lua writes expressions that evaluate to them.
  defp format_quoted(:inf, _argn), do: "1e9999"
  defp format_quoted(:neg_inf, _argn), do: "-1e9999"
  defp format_quoted(:nan, _argn), do: "(0/0)"
  defp format_quoted(nil, _argn), do: "nil"
  defp format_quoted(true, _argn), do: "true"
  defp format_quoted(false, _argn), do: "false"

  defp format_quoted(_, argn) do
    raise ArgumentError,
      function_name: "string.format",
      arg_num: argn,
      details: "value has no literal form"
  end

  # Escape a string body following PUC-Lua `addquoted`: `"`, `\` and newline
  # take a backslash before the literal byte; other control bytes become a
  # decimal escape, zero-padded to three digits only when the next byte is a
  # digit (so the reader cannot fold it into the escape).
  defp quote_string_bytes(<<>>), do: []

  defp quote_string_bytes(<<c, rest::binary>>) when c in [?", ?\\, ?\n] do
    [?\\, c | quote_string_bytes(rest)]
  end

  defp quote_string_bytes(<<c, rest::binary>>) when c < 32 or c == 127 do
    digits =
      case rest do
        <<d, _::binary>> when d in ?0..?9 -> String.pad_leading(Integer.to_string(c), 3, "0")
        _ -> Integer.to_string(c)
      end

    [?\\, digits | quote_string_bytes(rest)]
  end

  defp quote_string_bytes(<<c, rest::binary>>), do: [c | quote_string_bytes(rest)]

  # %q on a finite float emits a C99 hexadecimal float literal so the value
  # round-trips through the reader with no rounding. Infinities use the same
  # overflowing/underflowing decimal literals PUC-Lua's `quotefloat` does.
  @float_inf <<0::1, 0x7FF::11, 0::52>>

  defp quote_float(val) do
    case <<val::float>> do
      @float_inf -> "1e9999"
      <<1::1, 0x7FF::11, 0::52>> -> "-1e9999"
      _ -> float_to_hexfloat(val, nil, false)
    end
  end

  # A float is 1 (0 for a subnormal or zero) and 13 hex digits of fraction,
  # times a power of two. Without a precision the trailing zeros are left out;
  # with one the fraction is rounded half to even, which can make the leading
  # digit 2, as C writes it. `#` keeps the point when no digit follows it.
  defp float_to_hexfloat(val, precision, point?) do
    <<_::1, exp::11, mantissa::52>> = <<abs(val)::float>>

    {lead, exponent} =
      cond do
        exp != 0 -> {1, exp - 1023}
        mantissa == 0 -> {0, 0}
        true -> {0, -1022}
      end

    {lead, fraction} = hex_fraction(lead, mantissa, precision)
    point = if fraction != "" or point?, do: ".", else: ""
    exponent_sign = if exponent >= 0, do: "+", else: ""

    "#{float_sign(val)}0x#{lead}#{point}#{fraction}p#{exponent_sign}#{exponent}"
  end

  defp hex_fraction(lead, mantissa, nil), do: {lead, mantissa |> hex_digits(13) |> String.trim_trailing("0")}

  defp hex_fraction(lead, mantissa, precision) when precision >= 13,
    do: {lead, hex_digits(mantissa, 13) <> fill("0", precision - 13)}

  defp hex_fraction(lead, mantissa, precision) do
    rounded = round_half_even_int(lead <<< 52 ||| mantissa, 1 <<< (4 * (13 - precision)))
    bits = 4 * precision
    fraction = if precision == 0, do: "", else: hex_digits(rounded &&& (1 <<< bits) - 1, precision)

    {rounded >>> bits, fraction}
  end

  defp hex_digits(value, count) do
    value
    |> Integer.to_string(16)
    |> String.downcase(:ascii)
    |> String.pad_leading(count, "0")
  end

  # The bytes that make a pattern more than the text it spells.
  @pattern_specials ~c"^$*+?.([%-"

  # A byte walk, not `String.contains?/2`: that builds a matcher for the list of
  # specials on every call, which costs far more than a typical search.
  defp plain_text?(<<byte, _::binary>>) when byte in @pattern_specials, do: false
  defp plain_text?(<<_, rest::binary>>), do: plain_text?(rest)
  defp plain_text?(<<>>), do: true

  # `find` and `match` take the position to start at as their third argument.
  defp init_argument([], _function_name), do: 1
  defp init_argument([init | _], _function_name) when is_integer(init), do: init
  defp init_argument([nil | _], _function_name), do: 1
  defp init_argument([init | _], function_name), do: Args.integer!(init, 3, function_name)

  # The subject and pattern as strings, followed by the rest of the arguments.
  defp subject_and_pattern!(args, function_name) do
    s = Args.string(args, 1, function_name)
    pattern = Args.string(args, 2, function_name)
    [s, pattern | Enum.drop(args, 2)]
  end

  # string.find(s, pattern [, init [, plain]])
  defp string_find([s, pattern | rest], state) when is_binary(s) and is_binary(pattern) do
    init = init_argument(rest, "string.find")
    plain = Enum.at(rest, 1, false)

    # A position past the end finds nothing, and the pattern is never read.
    if init > byte_size(s) + 1 do
      {[nil], state}
    else
      plain = plain != nil and plain != false
      state = Limits.charge!(state, byte_size(pattern))
      Util.keep_charge(state, &find_from(s, pattern, init, plain, &1))
    end
  end

  defp string_find(args, state), do: string_find(subject_and_pattern!(args, "string.find"), state)

  defp find_from(s, pattern, init, plain, state) do
    # Like PUC-Lua's `str_find_aux`, a pattern with nothing to interpret is
    # searched for as text, so a lone ")" is found rather than rejected.
    if plain or plain_text?(pattern) do
      len = byte_size(s)

      search_pos =
        cond do
          init > 0 -> init - 1
          init < 0 -> max(len + init, 0)
          true -> 0
        end

      state = Limits.charge!(state, len - search_pos)

      # `:binary.match/3` has no empty needle: it is found where the search starts.
      found =
        if pattern == "",
          do: {search_pos, 0},
          else: :binary.match(s, pattern, scope: {search_pos, len - search_pos})

      case found do
        {start, found_len} ->
          {[start + 1, start + found_len], state}

        :nomatch ->
          {[nil], state}
      end
    else
      case Pattern.find(s, pattern, init, state) do
        {{start, stop, captures}, state} ->
          {[start, stop | captures], state}

        {:nomatch, state} ->
          {[nil], state}
      end
    end
  end

  # string.match(s, pattern [, init])
  defp string_match([s, pattern | rest], state) when is_binary(s) and is_binary(pattern) do
    init = init_argument(rest, "string.match")

    case Pattern.match(s, pattern, init, state) do
      {{:match, captures}, state} -> {captures, state}
      {:nomatch, state} -> {[nil], state}
    end
  end

  defp string_match(args, state), do: string_match(subject_and_pattern!(args, "string.match"), state)

  # string.gmatch(s, pattern) - returns iterator function
  defp string_gmatch([s, pattern | _], state) when is_binary(s) and is_binary(pattern) do
    {iterator, state} = Pattern.gmatch_start(pattern, state)

    # A cell and not a private value: private values are collector roots, so an
    # abandoned iterator would never be freed.
    {id, state} = State.alloc_cell(state, iterator)

    # Tagged, so that the collector sees a cell in what the function captured.
    cell = {:upvalue_cell, id}
    iter_func = {:native_func, fn _args, call_state -> gmatch_advance(s, cell, call_state) end}

    {[iter_func], state}
  end

  defp string_gmatch(args, state), do: string_gmatch(subject_and_pattern!(args, "string.gmatch"), state)

  # An exhausted iterator's state is dropped, so a loop over many `gmatch`
  # calls does not grow the state with each one. A missing entry therefore
  # means there is nothing left to match, or, under `gc: :auto`, that a
  # collection freed an iterator only the host still holds. There the entry is
  # kept as a marker, so that the two can be told apart, until a collection
  # takes it with the iterator.
  defp gmatch_advance(s, {:upvalue_cell, id}, %State{upvalue_cells: cells} = state) do
    case cells do
      %{^id => :exhausted} ->
        {[nil], Pattern.gmatch_exhausted(state)}

      %{^id => iterator} ->
        case Pattern.gmatch_next(s, iterator, state) do
          {nil, _iterator, state} ->
            {[nil], gmatch_done(state, id)}

          {result, iterator, state} ->
            {result, %{state | upvalue_cells: Map.put(state.upvalue_cells, id, iterator)}}
        end

      _ when state.gc.auto? ->
        State.dangling_cell!(state)

      _ ->
        {[nil], Pattern.gmatch_exhausted(state)}
    end
  end

  defp gmatch_done(%State{gc: %{auto?: true}, upvalue_cells: cells} = state, id),
    do: %{state | upvalue_cells: Map.put(cells, id, :exhausted)}

  defp gmatch_done(state, id), do: State.delete_cell(state, id)

  # string.gsub(s, pattern, repl [, n])
  defp string_gsub([s, pattern, repl | rest], state) when is_binary(s) and is_binary(pattern) do
    max_n = replacement_limit(rest)

    # Determine stateful replacement: either a binary (literal pattern repl)
    # or a 2-arity fn `(args, state) -> {result, state}` so callback side
    # effects (upvalue mutation, table writes) thread back out of gsub.
    repl_fn =
      cond do
        is_binary(repl) ->
          repl

        # A number is a replacement string, written as `tostring` writes it.
        is_lua_number(repl) ->
          Value.to_string(repl)

        match?({:tref, _}, repl) ->
          # Table replacement: the key is the first capture, and the lookup
          # follows `__index`, which may run Lua and change the state.
          {:lookup, fn [key], st -> Executor.table_index(repl, key, st) end}

        match?({:lua_closure, _, _}, repl) or match?({:compiled_closure, _, _}, repl) or match?({:native_func, _}, repl) ->
          # Only strings come out of a replacement, so what one call leaves
          # behind the next may free.
          floor = state.next_id

          fn args, st ->
            {results, st} = Executor.call_callback(repl, args, st, floor)
            result = List.first(results)
            value = if result == nil or result == false, do: false, else: result
            {value, st}
          end

        true ->
          raise_bad_replacement(repl)
      end

    {result, count, state} = Pattern.gsub_stateful(s, pattern, repl_fn, state, max_n)
    {[result, count], state}
  end

  defp string_gsub(args, state) do
    case subject_and_pattern!(args, "string.gsub") do
      [_, _] -> raise_bad_replacement(:no_value)
      converted -> string_gsub(converted, state)
    end
  end

  defp replacement_limit([]), do: nil
  defp replacement_limit([nil | _]), do: nil
  defp replacement_limit([n | _]), do: Args.integer!(n, 4, "string.gsub")

  @spec raise_bad_replacement(term()) :: no_return()
  defp raise_bad_replacement(repl), do: Args.type_error!(repl, 3, "string.gsub", "string/function/table")

  defp apply_width_flags(str, flags, width) do
    width = width || 0

    # Width and padding are measured in bytes, matching PUC-Lua, which hands
    # the width straight to C's printf. The numeric specifiers (%d/%f/%x/...)
    # emit single-byte ASCII so bytes and codepoints coincide there, but `%s`
    # can carry multibyte text, so both the threshold and the fill must count
    # bytes (e.g. format("%6s", "café") -> " café", one fill byte, not two).
    deficit = width - byte_size(str)

    if deficit <= 0 do
      str
    else
      minus? = (flags &&& @flag_minus) != 0
      zero? = (flags &&& @flag_zero) != 0

      pad_char = if zero? and not minus?, do: "0", else: " "

      pad = fill(pad_char, deficit)

      # Return an iolist rather than concatenating with `<>`: the padded
      # result threads through the `[acc, piece]` accumulator in
      # `render_format/6` and is materialised exactly once at that function's
      # base case via `IO.iodata_to_binary/1`, so each width-flagged specifier
      # no longer allocates a fresh padded binary.
      if minus? do
        # Left justify
        [str, pad]
      else
        # Right justify (default)
        # Handle zero-padding with sign and the %a/%A "0x" prefix — both must
        # stay leftmost, ahead of the zero fill. C printf places the zero fill
        # after a sign and after the "0x"/"0X" radix prefix, never before them
        # (e.g. "%08a" of 1.0 -> "0x001p+0", not "000x1p+0").
        case str do
          <<sign, ?0, x, body::binary>>
          when pad_char == "0" and sign in [?-, ?+, ?\s] and x in [?x, ?X] ->
            [<<sign, ?0, x>>, pad, body]

          <<?0, x, body::binary>> when pad_char == "0" and x in [?x, ?X] ->
            [<<?0, x>>, pad, body]

          <<sign, body::binary>> when pad_char == "0" and sign in [?-, ?+, ?\s] ->
            [<<sign>>, pad, body]

          _ ->
            [pad, str]
        end
      end
    end
  end

  # Helper: convert Lua 1-based index to 0-based, handle negative indices

  # PUC-Lua's posrelat: keep 1-based positions, translate negatives.
  # Negative indices are relative to len+1 (so -1 = len). If a negative is
  # smaller than -len, it clamps to 0 (which the caller then bumps to 1).
  defp posrelat(pos, _len) when pos >= 0, do: pos
  defp posrelat(pos, len) when -pos > len, do: 0
  defp posrelat(pos, len), do: len + pos + 1

  # string.pack(fmt, v1, v2, ...) — pack values per fmt
  # Padding and `c<n>` make the result's size unknown until it is built.
  defp string_pack([fmt | args], state) when is_binary(fmt) do
    state = Limits.charge!(state, byte_size(fmt))
    packed = Pack.pack(fmt, args, state.max_string_bytes)
    {[packed], Limits.charge!(state, byte_size(packed))}
  end

  defp string_pack(args, state) do
    string_pack([Args.string(args, 1, "string.pack") | Enum.drop(args, 1)], state)
  end

  # string.unpack(fmt, s [, pos]) — unpack values; returns vN..., next_pos
  defp string_unpack([fmt, s | rest], state) when is_binary(fmt) and is_binary(s) do
    pos = start_position(rest)

    state = Limits.charge!(state, byte_size(fmt))
    {Pack.unpack(fmt, s, pos, state.cold.max_table_elements), state}
  end

  defp string_unpack(args, state) do
    fmt = Args.string(args, 1, "string.unpack")
    str = Args.string(args, 2, "string.unpack")
    string_unpack([fmt, str | Enum.drop(args, 2)], state)
  end

  defp start_position([]), do: 1
  defp start_position([nil | _]), do: 1
  defp start_position([pos | _]), do: Args.integer!(pos, 3, "string.unpack")

  # string.packsize(fmt) — return size in bytes for fixed-size formats
  defp string_packsize([fmt | _], state) when is_binary(fmt) do
    state = Limits.charge!(state, byte_size(fmt))
    {[Pack.packsize(fmt)], state}
  end

  defp string_packsize(args, state) do
    string_packsize([Args.string(args, 1, "string.packsize")], state)
  end
end
