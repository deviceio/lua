defmodule Lua.Compiler.GotoResolution do
  @moduledoc """
  Resolves `goto` / `::label::` ahead of interpreter execution.

  The list interpreter walks an instruction tree and, by the time it reaches
  a `:goto`, has already consumed the head of the current block — so it can
  neither scan backward nor reach an enclosing block at run time. This pass
  resolves every goto up front, rewriting `{:goto, name}` to `{:goto, id}`
  and recording in `proto.goto_targets` an entry
  `id => {depth, level, target_tail, direction}`:

    * `depth` — the number of `cont` entries the interpreter drops to leave
      the blocks between the goto and its target. A `:test` branch pushes one
      `cont` entry, each loop body pushes two (a CPS marker plus a
      `:loop_exit`); `depth` is the sum across the boundaries crossed, so
      after dropping it the remaining `cont` is exactly what was active when
      the destination block was first entered.

    * `level` — the target label's scope register level (recorded by codegen
      on the `{:label, name, level}` instruction). The goto closes any open
      upvalue cell at or above this register, so locals in the blocks it
      leaves or re-enters get fresh cells (Lua 5.3 §3.3.4 block-exit).

    * `target_tail` — the instruction sublist immediately after the matching
      `{:label, name, level}` in its owning block.

    * `direction` — `:backward` when the label precedes the goto, a loop
      back-edge that ticks `:max_instructions`; otherwise `:forward`.

  Label scope (Lua 5.3 §3.3.4): a goto targets a label in its own block or an
  enclosing one, never inside a nested block or a sibling block. `do` blocks
  are flattened by codegen into the parent's instruction list, so several
  blocks' labels can share one flat list. Each `{:label, name, level, path}`
  and `{:goto, name, path}` carries the lexical block `path` recorded by scope
  resolution (innermost-first, unique per `do` block). A label is visible to a
  goto only when the label's path is a suffix of the goto's path — i.e. the
  label sits in the goto's own block or one enclosing it. Among visible
  candidates the nearest after the goto (else the nearest before) is chosen,
  matching the forward `continue` / `break` idioms and the backward-jump loop.

  Gotos never cross a function boundary, so each prototype is resolved
  independently against its own instruction tree.
  """

  alias Lua.Compiler.LabelIndex
  alias Lua.Compiler.Prototype

  # `cont` entries pushed when the interpreter enters a nested block.
  @test_weight 1
  @loop_weight 2

  @doc """
  Resolve gotos in `proto` and every nested prototype, returning the proto
  with rewritten `instructions` and a populated `goto_targets` map.
  """
  @spec resolve(Prototype.t()) :: Prototype.t()
  def resolve(%Prototype{} = proto) do
    proto = %{proto | prototypes: Enum.map(proto.prototypes, &resolve/1)}

    {tree, _next, id_to_name} = assign_ids(proto.instructions, 0, %{})

    targets =
      if map_size(id_to_name) == 0,
        do: %{},
        else: collect_targets(tree, [], %{}, id_to_name)

    %{proto | instructions: tree, goto_targets: targets}
  end

  # ── Pass 1: assign each goto a unique id ────────────────────────────────
  #
  # Rewriting `{:goto, name}` to `{:goto, id}` keeps the instruction a single
  # element, so block structure and label positions are unchanged — pass 2
  # can compute target tails directly against this tree.

  defp assign_ids(list, counter, names) when is_list(list) do
    {acc, counter, names} =
      Enum.reduce(list, {[], counter, names}, fn instr, {acc, c, n} ->
        {instr, c, n} = assign_instr(instr, c, n)
        {[instr | acc], c, n}
      end)

    {Enum.reverse(acc), counter, names}
  end

  defp assign_instr({:goto, name, block_path}, c, names), do: {{:goto, c}, c + 1, Map.put(names, c, {name, block_path})}

  defp assign_instr({:test, reg, then_body, else_body}, c, names) do
    {then_body, c, names} = assign_ids(then_body, c, names)
    {else_body, c, names} = assign_ids(else_body, c, names)
    {{:test, reg, then_body, else_body}, c, names}
  end

  defp assign_instr({:numeric_for, base, loop_var, body}, c, names) do
    {body, c, names} = assign_ids(body, c, names)
    {{:numeric_for, base, loop_var, body}, c, names}
  end

  defp assign_instr({:while_loop, cond_body, test_reg, body}, c, names) do
    {body, c, names} = assign_ids(body, c, names)
    {{:while_loop, cond_body, test_reg, body}, c, names}
  end

  defp assign_instr({:repeat_loop, body, cond_body, test_reg}, c, names) do
    {body, c, names} = assign_ids(body, c, names)
    {{:repeat_loop, body, cond_body, test_reg}, c, names}
  end

  defp assign_instr({:generic_for, base, var_regs, body}, c, names) do
    {body, c, names} = assign_ids(body, c, names)
    {{:generic_for, base, var_regs, body}, c, names}
  end

  defp assign_instr(other, c, names), do: {other, c, names}

  # ── Pass 2: resolve each goto to {depth, target_tail} ───────────────────
  #
  # `ancestors` is a stack of `{parent_labels, child_index, weight}` from the
  # innermost enclosing block outward, where `weight` is the number of `cont`
  # entries crossing from the inner block into the parent costs.

  defp collect_targets(block, ancestors, targets, names) do
    labels = index_labels(block, 0, [])

    block
    |> Enum.with_index()
    |> Enum.reduce(targets, fn {instr, idx}, targets ->
      resolve_instr(instr, idx, labels, ancestors, targets, names)
    end)
  end

  # Each label carries its codegen-recorded scope `level` and the instructions
  # that follow it, which are the tail a goto to it resumes at.
  defp index_labels([{:label, name, level, block_path} | rest], position, found),
    do: index_labels(rest, position + 1, [{name, block_path, position, {level, rest}} | found])

  defp index_labels([_instr | rest], position, found), do: index_labels(rest, position + 1, found)
  defp index_labels([], _position, found), do: found |> Enum.reverse() |> LabelIndex.new()

  defp resolve_instr({:goto, id}, idx, labels, ancestors, targets, names) do
    {name, block_path} = Map.fetch!(names, id)

    case resolve_target(name, block_path, labels, idx, ancestors) do
      {:ok, depth, level, tail, direction} ->
        Map.put(targets, id, {depth, level, tail, direction})

      # Unresolved gotos are rejected up front by `Lua.Compiler.GotoValidation`
      # as a compile error, so this branch is unreachable in practice; leaving
      # the goto unresolved would surface as the interpreter's runtime
      # "goto target not found".
      :error ->
        targets
    end
  end

  defp resolve_instr({:test, _reg, then_body, else_body}, idx, labels, ancestors, targets, names) do
    ancestors = [{labels, idx, @test_weight} | ancestors]

    targets = collect_targets(then_body, ancestors, targets, names)
    collect_targets(else_body, ancestors, targets, names)
  end

  defp resolve_instr({:numeric_for, _base, _loop_var, body}, idx, labels, ancestors, targets, names) do
    collect_targets(body, [{labels, idx, @loop_weight} | ancestors], targets, names)
  end

  defp resolve_instr({:while_loop, _cond_body, _test_reg, body}, idx, labels, ancestors, targets, names) do
    collect_targets(body, [{labels, idx, @loop_weight} | ancestors], targets, names)
  end

  defp resolve_instr({:repeat_loop, body, _cond_body, _test_reg}, idx, labels, ancestors, targets, names) do
    collect_targets(body, [{labels, idx, @loop_weight} | ancestors], targets, names)
  end

  defp resolve_instr({:generic_for, _base, _var_regs, body}, idx, labels, ancestors, targets, names) do
    collect_targets(body, [{labels, idx, @loop_weight} | ancestors], targets, names)
  end

  defp resolve_instr(_other, _idx, _labels, _ancestors, targets, _names), do: targets

  # Search the current block, then each enclosing block, summing `cont`
  # weights along the way. Returns `{:ok, depth, level, target_tail,
  # direction}` where `level` is the target label's scope register level (the
  # goto's close threshold). `goto_path` is the goto's lexical block path.
  defp resolve_target(name, goto_path, labels, idx, ancestors) do
    case LabelIndex.nearest(labels, name, goto_path, idx) do
      {:ok, pos, {level, tail}} -> {:ok, 0, level, tail, direction(pos, idx)}
      :error -> resolve_in_ancestors(name, goto_path, ancestors, 0)
    end
  end

  defp resolve_in_ancestors(_name, _goto_path, [], _depth), do: :error

  defp resolve_in_ancestors(name, goto_path, [{labels, child_idx, weight} | rest], depth) do
    depth = depth + weight

    case LabelIndex.nearest(labels, name, goto_path, child_idx) do
      {:ok, pos, {level, tail}} -> {:ok, depth, level, tail, direction(pos, child_idx)}
      :error -> resolve_in_ancestors(name, goto_path, rest, depth)
    end
  end

  defp direction(label_pos, from) when label_pos < from, do: :backward
  defp direction(_label_pos, _from), do: :forward
end
