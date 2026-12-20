# Prints one sorted line per fact about the public surface of the compiled
# :lua application, so two checkouts can be compared with plain `diff`.
#
#     mix run --no-start .agents/skills/prepare-release/api_surface.exs > surface.txt
#
# "Public" means a module that mix.exs lets through `docs: [filter_modules:]`
# (the same list hexdocs publishes), and a function, macro, callback or type
# whose @doc is not `:hidden`. Set ALL_MODULES=1 to include every module with
# docs, which is noisy but shows internals that leaked into the docs. Lines
# cover:
#
#   function  Mod.fun/arity (kind), one line per default-argument arity
#   spec      Mod.fun/arity :: <spec as written>
#   type      Mod.name/arity
#   typedef   Mod.name/arity :: <type body as written>
#   callbackdef Mod.name/arity :: <callback spec as written>
#   struct    Mod defstruct [{field, default}, ...]
#   callback  Mod.name/arity
#
# Run it once per tree (the tagged worktree and the candidate) after
# `mix compile`, then `diff -u old.txt new.txt`. A removed or changed line
# is a candidate breaking change; an added line is new API that wants a
# changelog entry. It does not see behavior, only shape.

defmodule ApiSurface do
  @moduledoc false
  def run do
    Application.load(:lua)
    {:ok, modules} = :application.get_key(:lua, :modules)

    modules
    |> Enum.sort()
    |> Enum.filter(&public_module?/1)
    |> Enum.flat_map(&facts/1)
    |> Enum.sort()
    |> Enum.each(&IO.puts/1)
  end

  defp public_module?(module) do
    filter = Mix.Project.config()[:docs][:filter_modules]

    cond do
      System.get_env("ALL_MODULES") == "1" -> true
      is_function(filter, 2) -> filter.(module, %{})
      true -> true
    end
  end

  defp facts(module) do
    case Code.fetch_docs(module) do
      {:docs_v1, _anno, _lang, _fmt, :hidden, _meta, _docs} -> []
      {:docs_v1, _anno, _lang, _fmt, _moduledoc, _meta, docs} -> module_facts(module, docs)
      _ -> []
    end
  end

  defp module_facts(module, docs) do
    visible =
      for {{kind, name, arity}, _anno, _sig, doc, meta} <- docs, doc != :hidden do
        {kind, name, arity, Map.get(meta, :defaults, 0)}
      end

    # A function with default arguments is documented once, at its full
    # arity; every shorter arity it exports is part of the public surface too.
    functions =
      for {kind, name, arity, defaults} <- visible,
          kind in [:function, :macro],
          shown <- (arity - defaults)..arity do
        "function  #{inspect(module)}.#{name}/#{shown} (#{kind})"
      end

    callbacks =
      for {:callback, name, arity, _} <- visible do
        "callback  #{inspect(module)}.#{name}/#{arity}"
      end

    types =
      for {:type, name, arity, _} <- visible do
        "type      #{inspect(module)}.#{name}/#{arity}"
      end

    type_defs =
      case Code.Typespec.fetch_types(module) do
        {:ok, defs} ->
          for {kind, {name, _body, args} = type} <- defs,
              kind in [:type, :opaque],
              {:type, name, length(args)} in Enum.map(visible, fn {_k, n, a, _} -> {:type, n, a} end) do
            text = type |> Code.Typespec.type_to_quoted() |> Macro.to_string()
            "typedef   #{inspect(module)}.#{name}/#{length(args)} :: #{squash(text)}"
          end

        :error ->
          []
      end

    callback_defs =
      case Code.Typespec.fetch_callbacks(module) do
        {:ok, defs} ->
          for {{name, arity}, spec_list} <- defs,
              {:callback, name, arity} in Enum.map(visible, fn {k, n, a, _} -> {k, n, a} end),
              spec <- spec_list do
            text = name |> Code.Typespec.spec_to_quoted(spec) |> Macro.to_string()
            "callbackdef #{inspect(module)}.#{name}/#{arity} :: #{squash(text)}"
          end

        :error ->
          []
      end

    specs =
      case Code.Typespec.fetch_specs(module) do
        {:ok, specs} ->
          for {{name, arity}, spec_list} <- specs,
              {:function, name, arity} in Enum.map(visible, fn {_k, n, a, _} -> {:function, n, a} end),
              spec <- spec_list do
            text = name |> Code.Typespec.spec_to_quoted(spec) |> Macro.to_string()
            "spec      #{inspect(module)}.#{name}/#{arity} :: #{squash(text)}"
          end

        :error ->
          []
      end

    struct_facts =
      if Code.ensure_loaded?(module) and function_exported?(module, :__struct__, 0) do
        fields = module.__struct__() |> Map.from_struct() |> Enum.sort()
        ["struct    #{inspect(module)} defstruct #{inspect(fields, limit: :infinity)}"]
      else
        []
      end

    functions ++ callbacks ++ callback_defs ++ types ++ type_defs ++ specs ++ struct_facts
  end

  defp squash(text), do: String.replace(text, ~r/\s+/, " ")
end

ApiSurface.run()
