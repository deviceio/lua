defmodule Lua.VM.Limits do
  @moduledoc """
  Practical resource ceilings for stdlib operations whose output can be far
  larger than their arguments.

  These guard against denial-of-service via a single oversized allocation
  (e.g. `string.rep("x", 1e15)`, `table.unpack(t, 1, 1e12)`). Each call
  site computes the result size *before* allocating and asks here whether
  it is permitted, turning what would otherwise be an out-of-memory crash
  of the host into a catchable Lua error.

  PUC-Lua raises the same messages — "resulting string too large" on
  `size_t` overflow in `str_rep`, and "too many results to unpack" on the
  `INT_MAX` guard in `unpack`. The thresholds here sit far above any
  legitimate embedded use; they are the same guards at a practical bound
  rather than at the machine word size.

  This is the deterministic, OTP-independent layer: it never relies on the
  garbage collector or heap accounting to notice a bomb, because the bomb
  is refused before a byte is allocated.

  Work a stdlib call does outside the dispatch loop is charged to the
  `:max_instructions` budget in units: a byte scanned or built, an element
  visited or returned, a pattern-matcher step. See `charge!/2`. The `..`
  operator charges the bytes it builds at the same rate, from inside the
  dispatch loop. See `charge_built!/3`.
  """

  alias Lua.VM.ArgumentError
  alias Lua.VM.RuntimeError
  alias Lua.VM.State

  # 256 MiB. A single string this large is already pathological for an
  # embedded interpreter; legitimate snippets never approach it.
  @max_string_bytes 256 * 1024 * 1024

  # PUC-Lua's `LUAI_MAXSTACK`.
  @max_element_count 1_000_000

  # Sixteen units cost about the CPU of one Lua loop iteration.
  @work_per_instruction 16

  # Instructions charged per byte of source a running script compiles.
  @instructions_per_source_byte 4

  # 5 million nodes of roughly 5–10 words each: a few hundred MB for a
  # consumer walking the expanded result.
  @max_decode_nodes 5_000_000

  # About one node's size and the BEAM heap-binary threshold. The default
  # budget fits about 300 MB of strings.
  @decode_bytes_per_node 64

  # A hash of a million words takes a few milliseconds.
  @max_shared_function_words 1_000_000

  @max_function_terms 4_000_000

  @doc "The string-size ceiling, in bytes."
  @spec max_string_bytes() :: pos_integer()
  def max_string_bytes, do: @max_string_bytes

  @doc "The default element-count ceiling (`:max_table_elements`)."
  @spec max_element_count() :: pos_integer()
  def max_element_count, do: @max_element_count

  @doc "Structs `Lua.Encoder` may expand inside one another in one value."
  def max_encoder_depth, do: 10_000

  @doc "The default ceiling on what a function captures twice over (`:max_shared_function_words`)."
  @spec max_shared_function_words() :: pos_integer()
  def max_shared_function_words, do: @max_shared_function_words

  @doc "The default ceiling on the terms a function captures (`:max_function_terms`)."
  @spec max_function_terms() :: pos_integer()
  def max_function_terms, do: @max_function_terms

  @doc "Units of native work charged as one instruction."
  @spec work_per_instruction() :: pos_integer()
  def work_per_instruction, do: @work_per_instruction

  @doc """
  Charges `units` of native work to `:max_instructions`, one instruction per
  `work_per_instruction/0` units. Call it before the work, so an over-budget
  call raises without doing it.
  """
  @spec charge!(State.t(), integer()) :: State.t()
  def charge!(%{max_instructions: :infinity} = state, _units), do: state
  # Under one instruction of work is free, but not once the budget is spent.
  def charge!(%{max_instructions: max, instruction_count: tally} = state, units)
      when units < @work_per_instruction and tally < max, do: state

  def charge!(%{max_instructions: max, instruction_count: tally} = state, units) do
    case tally + div(units, @work_per_instruction) do
      charged when charged < max -> %{state | instruction_count: charged}
      _overdrawn -> State.tick!(state, max - 1)
    end
  end

  @doc """
  Charges `bytes` against the loop-carried `tally` and returns the new tally,
  at the rate of `charge!/2`. It raises the budget error if they do not fit,
  and reads the clock if the charge steps over a deadline check.

  The engines call it only for a `..` result of 64 bytes or more. A shorter one
  is free, which keeps the charge off the loops that build short strings and
  adds at most 63 uncounted bytes for each `..` that runs. The tally is threaded
  through the engine loops, so charging it needs no `%State{}` rebuild.
  """
  @spec charge_built!(State.t(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def charge_built!(%{max_instructions: :infinity}, tally, _bytes), do: tally

  def charge_built!(%{max_instructions: max, instruction_count: recorded} = state, tally, bytes) do
    from = max(recorded, tally)
    to = from + div(bytes, @work_per_instruction)
    stride = State.deadline_stride()

    cond do
      to >= max ->
        State.tick!(%{state | instruction_count: from}, max - 1)

      state.deadline == :infinity or div(from, stride) == div(to, stride) ->
        to

      true ->
        State.check_deadline!(%{state | instruction_count: to})
        to
    end
  end

  @doc "Positional fields a table constructor stores at a time."
  @spec constructor_batch() :: pos_integer()
  def constructor_batch, do: 50

  @doc """
  Charges the `count` values a table constructor is about to store against the
  loop-carried `tally`, reads the clock, and returns the new tally.

  The engines call it for each batch of at least `constructor_batch/0` values;
  a shorter one is free. A constructor is straight-line code, so nothing else
  checks the budget or the deadline while a long one runs.
  """
  @spec charge_constructor!(State.t(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def charge_constructor!(%{deadline: :infinity} = state, tally, count), do: charge_built!(state, tally, count)

  def charge_constructor!(state, tally, count) do
    tally = charge_built!(state, tally, count)
    State.check_deadline!(State.stamp_tally(state, tally))
    tally
  end

  @doc """
  Charges for compiling `source`, before the compile starts, when a running
  script asks for one. The deadline is checked first: a compile cannot be
  interrupted.

  One source byte costs #{@instructions_per_source_byte} instructions. A byte of ordinary code takes about
  100 reductions to compile and a byte of a dense table constructor about 500,
  so a script compiling in a loop does about as much work per instruction as one
  running ordinary code.
  """
  @spec charge_compile!(State.t(), binary()) :: State.t()
  def charge_compile!(state, source) do
    state = State.check_deadline!(state)
    charge!(state, byte_size(source) * @instructions_per_source_byte * @work_per_instruction)
  end

  @doc "Whether source of `bytes` bytes is within `max_bytes`, or why it is not."
  @spec check_source_size(non_neg_integer(), pos_integer() | :infinity) :: :ok | {:error, String.t()}
  def check_source_size(_bytes, :infinity), do: :ok
  def check_source_size(bytes, max_bytes) when bytes <= max_bytes, do: :ok
  def check_source_size(_bytes, max_bytes), do: {:error, "source exceeds max_source_bytes (#{max_bytes} bytes)"}

  # What one read of a source file asks for, so that a high limit does not
  # allocate that much before the file is known to hold it.
  @read_chunk_bytes 64 * 1024

  @doc """
  Reads a source file without reading past `max_bytes`: an oversized file is
  refused on its size, and one that grows after that is refused once one byte
  more than the limit has been read.
  """
  @spec read_source(Path.t(), pos_integer() | :infinity) ::
          {:ok, binary()} | {:too_large, String.t()} | {:error, File.posix()}
  def read_source(path, :infinity), do: File.read(path)

  def read_source(path, max_bytes) do
    # Opened before the size is looked at, so a file that cannot be read is
    # that error whatever its size.
    with {:ok, result} <- File.open(path, [:read, :binary, :raw], &read_within(&1, path, max_bytes)), do: result
  end

  defp read_within(file, path, max_bytes) do
    with {:ok, %{size: size}} <- File.stat(path),
         :ok <- check_source_size(size, max_bytes),
         {:ok, source} <- read_up_to(file, max_bytes + 1, []),
         :ok <- check_source_size(byte_size(source), max_bytes) do
      {:ok, source}
    else
      {:error, message} when is_binary(message) -> {:too_large, message}
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_up_to(_file, 0, acc), do: {:ok, IO.iodata_to_binary(acc)}

  defp read_up_to(file, left, acc) do
    case IO.binread(file, min(left, @read_chunk_bytes)) do
      :eof -> {:ok, IO.iodata_to_binary(acc)}
      {:error, reason} -> {:error, reason}
      data -> read_up_to(file, left - byte_size(data), [acc, data])
    end
  end

  @doc "Like `charge!/2`, one unit per element of `list`."
  @spec charge_elements!(State.t(), list()) :: State.t()
  def charge_elements!(%{max_instructions: :infinity} = state, _list), do: state
  def charge_elements!(state, list), do: charge!(state, length(list))

  @doc "The ceiling on the expanded size of a value decoded to Elixir, in nodes."
  @spec max_decode_nodes() :: pos_integer()
  def max_decode_nodes, do: @max_decode_nodes

  @doc "Bytes of a decoded string counted as one more node against `max_decode_nodes`."
  @spec decode_bytes_per_node() :: pos_integer()
  def decode_bytes_per_node, do: @decode_bytes_per_node

  @doc "Nodes a string counts against `max_decode_nodes` beyond its own entry; 0 for other values."
  @spec string_decode_nodes(term()) :: non_neg_integer()
  def string_decode_nodes(value) when is_binary(value), do: div(byte_size(value), @decode_bytes_per_node)
  def string_decode_nodes(_value), do: 0

  @doc "Adds `nodes` to `nodes_used`, or returns `:exhausted` past `max_nodes`."
  @spec reserve_decode_nodes(non_neg_integer(), non_neg_integer(), pos_integer() | :infinity) ::
          {:ok, non_neg_integer()} | :exhausted
  # Under `:infinity` the count is left alone so it never grows into a bignum.
  def reserve_decode_nodes(nodes_used, _nodes, :infinity), do: {:ok, nodes_used}

  def reserve_decode_nodes(nodes_used, nodes, max_nodes) when nodes_used + nodes <= max_nodes,
    do: {:ok, nodes_used + nodes}

  def reserve_decode_nodes(_nodes_used, _nodes, _max_nodes), do: :exhausted

  @doc """
  Asserts that an as-yet-unallocated string of `bytes` bytes is within the
  given ceiling (a state's `max_string_bytes`, defaulting to the practical
  bound here). Raises a catchable "resulting string too large" runtime
  error otherwise.

  Pass `state` when Lua code ran between the native call's entry and this
  check (a `string.gsub` callback, a `table.concat` `__index`): the raise
  then carries it, so a protected call keeps that code's heap effects.
  """
  # `max` may be `:infinity` (from `Lua.new(max_string_bytes: :infinity)`).
  # Erlang term ordering places every number below every atom, so an integer
  # `bytes <= :infinity` is always true and the check passes unconditionally —
  # no separate clause is needed.
  @spec check_string_size!(integer(), pos_integer() | :infinity, State.t() | nil) :: :ok
  def check_string_size!(bytes, max \\ @max_string_bytes, state \\ nil)

  def check_string_size!(bytes, max, _state) when is_integer(bytes) and bytes <= max, do: :ok

  def check_string_size!(_bytes, _max, state) do
    raise RuntimeError, value: "resulting string too large", state: state
  end

  @doc """
  Raises a catchable `"range too large"` bad-argument error, attributed to
  `function_name`, when `count` exceeds `max` (`:infinity` always passes).
  """
  @spec check_range_count!(integer(), pos_integer() | :infinity, String.t()) :: :ok
  def check_range_count!(count, max, _function_name) when is_integer(count) and count <= max, do: :ok

  def check_range_count!(_count, _max, function_name) do
    raise ArgumentError, function_name: function_name, details: "range too large"
  end

  @doc """
  Raises a catchable `"string slice too long"` error when `count` exceeds `max`.
  """
  @spec check_slice_count!(integer(), pos_integer() | :infinity) :: :ok
  def check_slice_count!(count, max) when is_integer(count) and count <= max, do: :ok

  def check_slice_count!(_count, _max) do
    raise RuntimeError, value: "string slice too long"
  end

  @doc """
  Raises a catchable `"too many results"` error when `count` exceeds `max`.
  """
  @spec check_result_count!(integer(), pos_integer() | :infinity) :: :ok
  def check_result_count!(count, max) when is_integer(count) and count <= max, do: :ok

  def check_result_count!(_count, _max) do
    raise RuntimeError, value: "too many results"
  end
end
