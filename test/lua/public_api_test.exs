defmodule Lua.PublicAPITest do
  @moduledoc """
  `import Lua` brings in every public function, documented or not, and a module
  which then defines one of the same name does not compile. So the public
  functions of `Lua` are listed here: a helper the library needs for itself
  belongs in an internal module.
  """
  use ExUnit.Case, async: true

  @functions [
    call_function: [3],
    call_function!: [3],
    deadline: [1],
    decode!: [2, 3],
    decode_list!: [2],
    delete_private: [2],
    docs: [1],
    encode!: [2],
    encode_list!: [2],
    eval: [2, 3],
    eval!: [1, 2, 3],
    file_error: [1],
    files: [1],
    format_exception: [1],
    gc: [1, 2],
    get!: [2, 3],
    get_private: [2],
    get_private!: [2],
    load_api: [2, 3],
    load_chunk!: [2],
    load_file!: [2],
    new: [0, 1],
    parse_chunk: [1],
    put_files: [2],
    put_private: [3],
    sandbox: [2],
    set!: [3],
    set_deadline: [2],
    set_lua_paths: [2],
    unwrap: [1]
  ]

  test "Lua has no public function beyond these" do
    functions = for {name, arities} <- @functions, arity <- arities, do: {name, arity}

    assert Enum.sort(Lua.__info__(:functions) -- [__struct__: 0, __struct__: 1]) == Enum.sort(functions)
    assert Lua.__info__(:macros) == [sigil_LUA: 2]
  end

  test "each of them is documented" do
    {:docs_v1, _, _, _, _, _, docs} = Code.fetch_docs(Lua)

    hidden =
      for {{:function, name, _}, _, _, :hidden, _} <- docs, name != :__struct__, do: name

    assert hidden == []
  end

  test "a module which imports Lua can define what used to clash" do
    module = Module.concat(__MODULE__, "Importer")

    Code.compile_quoted(
      quote do
        defmodule unquote(module) do
          import Lua

          def base_state, do: :mine
          def default_sandbox_names, do: :mine
          def default_sandbox_paths, do: :mine
          def use_them, do: {base_state(), default_sandbox_names(), default_sandbox_paths()}
        end
      end
    )

    assert module.use_them() == {:mine, :mine, :mine}
  end
end
