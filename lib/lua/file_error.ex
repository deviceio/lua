defmodule Lua.FileError do
  @moduledoc """
  What went wrong inside a file system when a script used it: it raised, threw,
  exited or gave back something that is not an answer.

  The script is told only that there was an input or output error. The host
  finds this on `Lua.file_error/1`, and on the `:cause` of the
  `Lua.RuntimeException` for a write that could not be saved.

    * `:operation`  - what was asked, such as `:stat` or `:write`. More may be added
    * `:path`       - the path it was asked about
    * `:kind`       - `:error`, `:throw` or `:exit`
    * `:reason`     - the exception, the thrown value or the exit reason
    * `:stacktrace` - where it happened, without arguments

  Its message can name hosts and paths of yours, so keep it from scripts.
  """

  @type t :: %__MODULE__{
          operation: atom(),
          path: String.t(),
          kind: :error | :throw | :exit,
          reason: term(),
          stacktrace: Exception.stacktrace()
        }

  defexception [:operation, :path, :kind, :reason, :stacktrace]

  @impl true
  def message(%__MODULE__{} = error) do
    "the file system failed to #{error.operation} #{inspect(error.path)}: " <>
      Exception.format_banner(error.kind, error.reason, error.stacktrace)
  end
end
