defmodule Lua.RuntimeException do
  @moduledoc """
  Raised when a Lua program fails at runtime — bad argument types,
  arithmetic on a non-number, indexing a nil, an explicit `error()`
  call from Lua, or any other dynamic failure inside the VM.

  `Exception.message/1` returns a plain, single-line, ANSI-free string — the
  error body plus a compact ` (at source:line)` suffix — safe to drop into a
  `Logger` call or an error tracker. Control characters and invalid UTF-8 in
  the body, which a script controls through `error()`, are escaped Lua-style
  (`\\n`, `\\027`), and a body over 2 KB is truncated. There is no `:message`
  struct field; the message is composed lazily from `:original` (and the
  semantic fields below), so there is no field that reads back `nil` for the
  common case of a wrapped VM error.

  For a rich, human-readable report (location header, stack trace, suggestions,
  and ANSI color on a TTY) use `Lua.format_exception/1` — this is what
  `mix lua.eval` prints. For structured error reporting (JSON, a UI) use
  `to_map/2`.

  Fields:

    * `:original`    — the underlying VM error term
    * `:kind`        — the category of failure: `:error` (an explicit `error()`
      call), `:type`, `:argument`, `:assertion`, or `:internal`; `nil` for
      host-side API errors that don't originate from a Lua value
    * `:value`       — the raised Lua value (per §6.1), as `pcall`/`xpcall`
      would hand it back; `nil` when there is no Lua-side value
    * `:state`       — `nil` on an exception the library raises or returns
    * `:line`        — line number where the error was raised
    * `:source`      — source name (filename or the default `<eval>`)
    * `:call_stack`  — list of Lua frames at failure
    * `:cause`       — the `Lua.FileError` behind a file that could not
      be saved, or `nil`

  An exception that leaves the outermost call holds no VM state. Inside a host
  function, an exception from a nested call that failed still holds that call's
  heap in a hidden field, so that the script can go on with its writes.
  `inspect/1` does not print it, but sending the exception to another process,
  from a `Task` or to an error tracker for example, copies the whole heap. From
  inside a host function, pass on `Exception.message/1` or `to_map/2` instead.
  """
  alias Lua.Util
  alias Lua.VM.ArgumentError
  alias Lua.VM.AssertionError
  alias Lua.VM.InternalError
  alias Lua.VM.ProtectedCall
  alias Lua.VM.RuntimeError
  alias Lua.VM.TypeError

  @runtime_prefix "Lua runtime error: "
  @max_message_bytes 2048

  @type kind :: :error | :type | :argument | :assertion | :internal

  @type t :: %__MODULE__{}

  defexception [:original, :kind, :value, :state, :line, :source, :call_stack, :cause]

  @impl true
  def exception({:lua_error, error, _state}) do
    %__MODULE__{original: error}
  end

  def exception(list) when is_list(list) do
    # Validate the descriptor eagerly so a missing key fails at the raise site
    # rather than lazily inside `message/1`. The list itself is the semantic
    # source — `message/1` reads `:scope`/`:function`/`:message` back off it.
    Keyword.fetch!(list, :scope)
    Keyword.fetch!(list, :function)
    Keyword.fetch!(list, :message)

    %__MODULE__{original: list}
  end

  def exception(error) when is_binary(error) do
    %__MODULE__{original: String.trim(error)}
  end

  def exception(error) do
    # Copy structured fields off VM exceptions (TypeError, RuntimeError,
    # AssertionError, ArgumentError, InternalError) so consumers can
    # pattern-match on `:kind` / `:value` / `:line` / `:source` without having
    # to re-parse the message string. `:kind`/`:value` come back `nil` for
    # arbitrary Elixir exceptions, which carry no Lua-side value.
    {line, source, call_stack} = extract_context(error)
    kind = kind(error)

    # No message is stored — `message/1` renders the wrapped error lazily. The
    # inner VM exceptions gate ANSI on `IO.ANSI.enabled?/0` at render time
    # (issue #384); freezing their rendered message here would bake in escape
    # codes from the TTY-attached VM process and leak them into log sinks.
    %__MODULE__{
      # The VM state riding on the exception is internal. The outermost call
      # takes it off the rest of a wrapped chain.
      original: ProtectedCall.strip_outer_state(error),
      kind: kind,
      value: kind && ProtectedCall.error_value(error),
      line: line,
      source: source,
      call_stack: call_stack
    }
  end

  # Plain, single-line, ANSI-free rendering. The wrapped VM exception's
  # `message/1` returns just the error body; we prefix it and append the Lua
  # source location so a log line carries the "where" without a multi-line
  # block. The rich render lives in `format/1`.
  @impl true
  def message(%__MODULE__{} = exception) do
    {body, suffix} = parts(exception, [])
    log_safe(body) <> escape(suffix)
  end

  @doc false
  # The same text unescaped and uncut, as `pcall` hands it back to a script.
  @spec raw_message(t()) :: String.t()
  def raw_message(%__MODULE__{} = exception) do
    {body, suffix} = parts(exception, [])
    prefix_message(body) <> suffix
  end

  # Nested host callbacks wrap one of these in another at every level, and each
  # wrapper only adds its location. Rendering level by level would copy the
  # whole message once per level, so collect the locations and join them once.
  defp parts(%__MODULE__{original: %__MODULE__{} = inner} = exception, suffixes),
    do: parts(inner, [location_suffix(exception) | suffixes])

  defp parts(%__MODULE__{original: original} = exception, suffixes) when is_exception(original),
    do: {Exception.message(original), IO.iodata_to_binary([location_suffix(exception) | suffixes])}

  defp parts(%__MODULE__{} = exception, suffixes), do: {body(exception), IO.iodata_to_binary(suffixes)}

  defp body(%__MODULE__{original: list}) when is_list(list),
    do: "#{format_function(list[:scope], list[:function])} failed, #{list[:message]}"

  defp body(%__MODULE__{original: binary}) when is_binary(binary), do: String.trim(binary)

  defp body(%__MODULE__{original: {tag, _, _} = term}) when tag in [:badarith, :illegal_index],
    do: Util.format_error(term)

  defp body(%__MODULE__{original: original}), do: inspect(original)

  @doc """
  Renders the rich, multi-line report for this error — location header, stack
  trace, and suggestions — with ANSI color when `IO.ANSI.enabled?/0` is true.

  This is the terminal/REPL rendering `mix lua.eval` prints and what
  `Lua.format_exception/1` delegates to. For the plain, single-line, log-safe
  string use `Exception.message/1`; for structured data use `to_map/2`.
  """
  @spec format(t()) :: String.t()
  def format(%__MODULE__{original: original}) when is_exception(original) do
    prefix_message(rich(original))
  end

  def format(%__MODULE__{} = exception), do: raw_message(exception)

  @doc """
  Returns a wire-safe structured map — `message`, `source`, `line`,
  `call_stack`, `source_context`, `suggestion`, `error_kind` — with no ANSI
  escapes in any field. Intended for JSON payloads, structured logs, and
  UI-facing error reporting.

  Pass `:source_code` to populate `source_context`. Wrapped VM errors delegate
  to their own `to_map/2`; host-side errors (no Lua value) return a minimal map.
  """
  @spec to_map(t(), keyword()) :: map()
  def to_map(exception, opts \\ [])

  def to_map(%__MODULE__{original: %RuntimeError{} = o}, opts), do: RuntimeError.to_map(o, opts)

  def to_map(%__MODULE__{original: %TypeError{} = o}, opts), do: TypeError.to_map(o, opts)

  def to_map(%__MODULE__{original: %AssertionError{} = o}, opts), do: AssertionError.to_map(o, opts)

  def to_map(%__MODULE__{original: %ArgumentError{} = o}, opts), do: ArgumentError.to_map(o, opts)

  def to_map(%__MODULE__{} = e, _opts), do: minimal_map(e)

  defp rich(%RuntimeError{} = o), do: RuntimeError.format(o)
  defp rich(%TypeError{} = o), do: TypeError.format(o)
  defp rich(%AssertionError{} = o), do: AssertionError.format(o)
  defp rich(%ArgumentError{} = o), do: ArgumentError.format(o)
  defp rich(%InternalError{} = o), do: InternalError.format(o)
  defp rich(other), do: Exception.message(other)

  defp minimal_map(%__MODULE__{} = e) do
    %{
      type: nil,
      message: message(e),
      source: e.source,
      line: e.line,
      call_stack: e.call_stack || [],
      source_context: nil,
      suggestion: nil,
      error_kind: nil
    }
  end

  defp location_suffix(%__MODULE__{source: source, line: line}) when not is_nil(source) and not is_nil(line),
    do: " (at #{source}:#{line})"

  defp location_suffix(%__MODULE__{source: source}) when not is_nil(source), do: " (at #{source})"
  defp location_suffix(%__MODULE__{line: line}) when not is_nil(line), do: " (at line #{line})"
  defp location_suffix(_), do: ""

  # Cut before prefixing, so a body as large as `max_string_bytes` is not copied.
  defp log_safe(body) when byte_size(body) > @max_message_bytes do
    escape(prefix_message(binary_part(body, 0, @max_message_bytes))) <>
      "... (#{byte_size(body) - @max_message_bytes} more bytes)"
  end

  defp log_safe(body), do: escape(prefix_message(body))

  defp escape(text), do: escape(text, "")

  defp escape(<<>>, acc), do: acc
  defp escape(<<?\n, rest::binary>>, acc), do: escape(rest, acc <> "\\n")
  defp escape(<<?\r, rest::binary>>, acc), do: escape(rest, acc <> "\\r")
  defp escape(<<?\t, rest::binary>>, acc), do: escape(rest, acc <> "\\t")
  defp escape(<<byte, rest::binary>>, acc) when byte < 0x20 or byte == 0x7F, do: escape(rest, acc <> decimal_escape(byte))

  # C1 controls (U+0080–U+009F) include NEL and the 8-bit CSI some terminals
  # honor; U+2028 and U+2029 end a line for Unicode-aware log viewers.
  defp escape(<<char::utf8, rest::binary>>, acc) when char in 0x80..0x9F or char in [0x2028, 0x2029],
    do: escape(rest, acc <> escape_bytes(<<char::utf8>>))

  defp escape(<<char::utf8, rest::binary>>, acc), do: escape(rest, <<acc::binary, char::utf8>>)
  defp escape(<<byte, rest::binary>>, acc), do: escape(rest, acc <> decimal_escape(byte))

  defp escape_bytes(bytes), do: for(<<byte <- bytes>>, into: "", do: decimal_escape(byte))

  defp decimal_escape(byte), do: "\\" <> String.pad_leading(Integer.to_string(byte), 3, "0")

  defp prefix_message(@runtime_prefix <> _ = msg), do: msg
  defp prefix_message(msg), do: @runtime_prefix <> msg

  defp extract_context(error) when is_struct(error) do
    {Map.get(error, :line), Map.get(error, :source), Map.get(error, :call_stack)}
  end

  defp extract_context(_), do: {nil, nil, nil}

  # Classify a wrapped VM exception into its user-facing category. Arbitrary
  # Elixir exceptions (no Lua-side value) return `nil`.
  defp kind(%RuntimeError{}), do: :error
  defp kind(%TypeError{}), do: :type
  defp kind(%ArgumentError{}), do: :argument
  defp kind(%AssertionError{}), do: :assertion
  defp kind(%InternalError{}), do: :internal
  defp kind(_), do: nil

  defp format_function([], function), do: "#{function}()"

  defp format_function(scope, function) do
    "#{Enum.join(scope, ".")}.#{function}()"
  end
end
