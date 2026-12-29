defmodule Lua.VM.GCWriteSitesTest do
  @moduledoc """
  The collector is generational, so it has to hear about every write that can make
  an old object point at a young one. `Lua.VM.State.put_table/3` is that write
  barrier. This test reads the source of `lib/` and fails when code replaces one of
  the fields the barrier protects anywhere else.

  It reads syntax and knows nothing about values, so it sees a write only where
  the field name is written out next to it. It does not see a write made through
  `apply/3`, through an alias or import of `Map`, with a key held in a variable (or
  a map or keyword list built elsewhere and then merged, or unquoted), through
  `Access.key/1`, or by building a whole struct.
  """
  use ExUnit.Case, async: true

  # field => the {file, function} pairs reviewed as safe. `gc.ex` is the collector
  # itself and is not scanned.
  #
  #   * put_table is the barrier.
  #   * store_table, in the executor and the dispatcher, is put_table's first
  #     clause inlined: a young table needs no record. It sends every other
  #     write to put_table.
  #   * alloc_table and alloc_userdata only add an object with a new id, which is
  #     young by definition.
  #   * Files.adopt adds the file handles of a later state of the run that
  #     started from this one. A handle is new, so young, or one this state has,
  #     and a userdata payload never changes. That is safe onto the state the
  #     stopped Lua started from and no other: a second run from the same state
  #     gives the same ids to other objects.
  #   * unwind_to carries the heap and the collector's records out of a failed call
  #     together, so they stay consistent with each other.
  #   * Lua.new sets the pacing options on a state nothing has collected.
  #   * put_private is the barrier for private storage, and delete_private drops
  #     its record with the value.
  #
  # `upvalue_cells` is not listed: a minor collection treats every old cell as a
  # root, so a write to a cell needs no barrier.
  @allowed %{
    tables: [
      {"lua/vm/state.ex", :put_table},
      {"lua/vm/state.ex", :alloc_table},
      {"lua/vm/state.ex", :unwind_to},
      {"lua/vm/executor.ex", :store_table},
      {"lua/vm/dispatcher.ex", :store_table}
    ],
    userdata: [
      {"lua/vm/state.ex", :alloc_userdata},
      {"lua/vm/state.ex", :unwind_to},
      {"lua/vm/files.ex", :adopt}
    ],
    gc: [
      {"lua.ex", :build},
      {"lua/vm/state.ex", :put_table},
      {"lua/vm/state.ex", :put_private},
      {"lua/vm/state.ex", :delete_private},
      {"lua/vm/state.ex", :unwind_to}
    ],
    private: [
      {"lua/vm/state.ex", :put_private},
      {"lua/vm/state.ex", :delete_private},
      {"lua/vm/state.ex", :unwind_to}
    ]
  }

  @collector "lua/vm/gc.ex"

  # `Map` calls whose second argument names the field they replace.
  @map_writers [:put, :replace, :replace!, :replace_lazy, :update, :update!, :get_and_update, :get_and_update!]

  test "every write to the heap goes through the write barrier" do
    violations =
      for path <- Path.wildcard("lib/**/*.ex"),
          file = Path.relative_to(path, "lib"),
          file != @collector,
          {field, function, line} <- writes(File.read!(path)),
          {file, function} not in @allowed[field] do
        "  lib/#{file}:#{line} in #{function} writes `#{field}`"
      end

    assert violations == [], """
    These writes bypass the garbage collector's write barrier:

    #{Enum.join(violations, "\n")}

    To store a table, call `Lua.VM.State.put_table/3` (or `update_table/3`) instead
    of replacing `state.tables`; without it a later collection can free objects the
    table still refers to.

    If the write really is safe, say why in the allow-list in
    #{Path.relative_to_cwd(__ENV__.file)} and add the function to it. That needs a
    reviewer who knows lib/lua/vm/gc.ex.
    """
  end

  test "the allow-list names only writes that exist" do
    found =
      for path <- Path.wildcard("lib/**/*.ex"),
          {field, function, _line} <- writes(File.read!(path)),
          into: MapSet.new(),
          do: {field, {Path.relative_to(path, "lib"), function}}

    stale = for {field, sites} <- @allowed, site <- sites, {field, site} not in found, do: {field, site}

    assert stale == []
  end

  test "the scan sees each way of writing a field" do
    source = """
    defmodule Sample do
      def update(state), do: %{state | tables: %{}}
      def struct_update(state), do: %State{state | userdata: %{}}
      def put(state), do: Map.put(state, :tables, %{})
      def piped(state), do: state |> Map.replace!(:userdata, %{})
      def nested(state), do: put_in(state.gc.major_at, 0)
      defp access(state) when is_map(state), do: update_in(state.tables, & &1)
      def erlang(state), do: :maps.put(:userdata, %{}, state)
      def merged(state), do: Map.merge(state, %{userdata: %{}})
      def banged(state), do: struct!(state, tables: %{})
      def lenient(state), do: state |> struct(%{gc: nil})
      def harmless(state), do: %{state | call_depth: state.tables}
    end
    """

    assert source |> writes() |> Enum.map(fn {field, function, _} -> {field, function} end) |> Enum.sort() ==
             Enum.sort(
               tables: :update,
               userdata: :struct_update,
               tables: :put,
               userdata: :piped,
               gc: :nested,
               tables: :access,
               userdata: :erlang,
               userdata: :merged,
               tables: :banged,
               gc: :lenient
             )
  end

  # `{field, function, line}` for each write to a field named in `@allowed`.
  defp writes(source) do
    {:ok, ast} = Code.string_to_quoted(source)

    for {function, body} <- functions(ast), {field, line} <- written(body), is_map_key(@allowed, field) do
      {field, function, line}
    end
  end

  defp functions(ast) do
    collect(ast, fn
      {kind, _, [head | body]} when kind in [:def, :defp, :defmacro, :defmacrop] -> [{name(head), body}]
      _ -> []
    end)
  end

  defp name({:when, _, [head | _]}), do: name(head)
  defp name({name, _, _}), do: name

  defp written(body) do
    body
    |> unpipe()
    |> collect(fn
      {:%{}, meta, [{:|, _, [_, pairs]}]} when is_list(pairs) ->
        for {field, _} <- pairs, is_atom(field), do: {field, meta[:line]}

      {{:., meta, [{:__aliases__, _, [:Map]}, call]}, _, [_, field | _]} when call in @map_writers and is_atom(field) ->
        [{field, meta[:line]}]

      # `:maps` takes the key first.
      {{:., meta, [:maps, call]}, _, [field | _]} when call in [:put, :update] and is_atom(field) ->
        [{field, meta[:line]}]

      {{:., meta, [{:__aliases__, _, [:Map]}, :merge]}, _, [_, changes | _]} ->
        named(changes, meta)

      {struct, meta, [_, changes]} when struct in [:struct, :struct!] ->
        named(changes, meta)

      {macro, meta, [path | _]} when macro in [:put_in, :update_in, :get_and_update_in] ->
        for field <- path_fields(path), do: {field, meta[:line]}

      _ ->
        []
    end)
  end

  # The fields of a map or keyword list written out at the call.
  defp named({:%{}, _, pairs}, meta), do: named(pairs, meta)
  defp named(pairs, meta) when is_list(pairs), do: for({field, _} <- pairs, is_atom(field), do: {field, meta[:line]})
  defp named(_, _), do: []

  defp unpipe(ast) do
    Macro.prewalk(ast, fn
      {:|>, _, [left, right]} -> Macro.pipe(left, right, 0)
      node -> node
    end)
  end

  defp path_fields(path) do
    collect(path, fn
      {{:., _, [_, field]}, _, []} when is_atom(field) -> [field]
      _ -> []
    end)
  end

  defp collect(ast, matches) do
    {_, found} = Macro.prewalk(ast, [], fn node, found -> {node, matches.(node) ++ found} end)
    found
  end
end
