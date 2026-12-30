defmodule Lua.VM.Defaults do
  @moduledoc false
  # What `Lua.new/1` starts from: the standard library, and the paths it closes
  # when it is given no `:sandboxed`.

  alias Lua.VM.Bootstrap
  alias Lua.VM.State
  alias Lua.VM.Stdlib
  alias Lua.VM.Stdlib.Debug

  @paths [
    [:io, :stdin],
    [:io, :stdout],
    [:io, :stderr],
    [:io, :read],
    [:io, :write],
    [:io, :open],
    [:io, :close],
    [:io, :lines],
    [:io, :popen],
    [:io, :tmpfile],
    [:io, :output],
    [:io, :input],
    [:io, :flush],
    [:io, :type],
    [:file],
    [:os, :execute],
    [:os, :exit],
    [:os, :getenv],
    [:os, :remove],
    [:os, :rename],
    [:os, :tmpname],
    [:package],
    [:load],
    [:loadfile],
    [:require],
    [:dofile],
    [:loadstring]
  ]

  # All of `debug` but these is sandboxed, so that a function added to the
  # library is closed to scripts unless it is listed here.
  @allowed_debug ["getinfo", "traceback"]

  @sandboxed_debug for name <- Enum.sort(Debug.function_names()),
                       name not in @allowed_debug,
                       do: [:debug, String.to_atom(name)]

  @paths @paths ++ @sandboxed_debug

  # As `Lua.docs/1` names them. Made once.
  @names Enum.map(@paths, fn path -> Enum.map(path, &Atom.to_string/1) end)

  def paths, do: @paths
  def names, do: @names

  # The standard library with nothing closed.
  def base_state do
    Bootstrap.fetch({__MODULE__, :base_state}, fn -> Stdlib.install(State.new()) end)
  end
end
