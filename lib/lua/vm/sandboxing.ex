defmodule Lua.VM.Sandboxing do
  @moduledoc false
  # What `Lua.new/1` starts from, the paths it closes when it is given no
  # `:sandboxed`, and the function put in place of a closed one. They share a
  # module because, where code can be reloaded, each state made checks the code
  # of every module its template came from.

  alias Lua.Util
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

  # The function `Lua.sandbox/2` puts in place of the one it closes. `Lua.docs/1`
  # knows it by this module, so a state keeps no list of what it closed: such a
  # list repeats every one of these closures when the state is copied to another
  # process.
  def stub(path) do
    fn args ->
      raise Lua.RuntimeException, "#{Util.format_function(path, Enum.count(args))} is sandboxed"
    end
  end

  # Whether a value in a state is a stub. The state holds it inside the closure
  # which calls a host function.
  def stub?({:native_func, wrapper}) do
    {:env, env} = Function.info(wrapper, :env)
    Enum.any?(env, &(is_function(&1) and Function.info(&1, :module) == {:module, __MODULE__}))
  end

  def stub?(_value), do: false
end
