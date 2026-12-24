defmodule Lua.Compiler.Peephole do
  @moduledoc """
  Peephole optimiser over the instruction stream `Lua.Compiler.Codegen`
  emits, run before `Lua.Compiler.Bytecode.compile/1`.

  Codegen is deliberately naive: it allocates a fresh temporary for every
  intermediate value and copies it into place, it re-reads `_ENV` out of the
  upvalue table before every global access, and it materialises every literal
  into a register before using it. That keeps codegen simple, and leaves a
  small set of purely local rewrites on the table:

    1. **Move elision.** `{op, tmp, …}` immediately followed by
       `{:move, dst, tmp}` retargets the producer at `dst` when `tmp` is
       neither an operand of the producer nor read again.
    2. **Constant folding.** `{:load_constant, k, value}` immediately followed
       by an arithmetic or comparison op using `k` as its right operand folds
       into a `_k` variant carrying the constant inline.
    3. **Upvalue-field fusion.** `{:get_upvalue, t, i}` immediately followed by
       a field read or write through `t` fuses into
       `:get_field_upvalue` / `:set_field_upvalue`. Every global access is
       exactly this shape, so this halves their instruction count.
    4. **Unreachable-code removal** after an unconditional `return` / `break`.
    5. **Upvalue round-trip collapse.** `set_upvalue i, r` immediately
       followed by `get_upvalue d, i` reads the register directly.
    6. **Redundant `close_upvalues` removal** in functions that create no
       closures — nothing in such a function can open an upvalue cell over
       one of its own registers, so there is never anything to close.
    7. **Self-recursive call fusion.** A `local function` whose name can be
       proved to be permanently bound to itself calls itself through
       `:call_self`, which carries no callee: the engines recurse into the
       prototype they are already running instead of loading the closure
       out of its upvalue cell first.

  Both engines run the rewritten stream: the interpreter
  (`Lua.VM.Executor`) walks `instructions` directly, the dispatcher
  (`Lua.VM.Dispatcher`) walks the `Lua.Compiler.Bytecode` encoding of the
  same list. Every opcode introduced here therefore has a handler in both.

  ## Safety

  Every rewrite is gated on the rewritten temporary being *dead* — never
  read again on any path that can follow. Liveness is answered by scanning
  the instructions that may execute after the rewrite site: the rest of the
  enclosing block, then the rest of each enclosing block outward. Inside a
  loop body two continuations follow the rewrite site — one more trip
  around the loop, and the loop exiting into the code after it — and the
  register must be dead along both: a write on the back edge settles only
  the back-edge path, never the exit path. Registers read through an
  upvalue cell count: `:closure` reads every parent register its child
  prototype captures, and the open-upvalue opcodes read theirs
  syntactically.

  `reads?/3` defaults to "reads everything" for an instruction shape it does
  not recognise, so an opcode added to codegen without a clause here disables
  the optimisation rather than miscompiling it.

  Functions containing `goto` / `::label::` opt out entirely. A backward jump
  makes "the instructions that may follow" a control-flow-graph question
  rather than a lexical one, and `goto` is rare enough that the conservative
  answer costs nothing.
  """

  alias Lua.Compiler.Codegen
  alias Lua.Compiler.Prototype

  # Producers whose destination register is operand 1, that write exactly
  # that one register, and that read every operand before writing it. Only
  # these can have their destination retargeted by move elision.
  @coalescible [
    :load_constant,
    :load_boolean,
    :load_env,
    :move,
    :get_upvalue,
    :get_open_upvalue,
    :get_global,
    :new_table,
    :get_table,
    :get_field,
    :get_field_upvalue,
    :closure,
    :length,
    :not,
    :negate,
    :bitwise_not,
    :concatenate,
    :add,
    :subtract,
    :multiply,
    :divide,
    :floor_divide,
    :modulo,
    :power,
    :bitwise_and,
    :bitwise_or,
    :bitwise_xor,
    :shift_left,
    :shift_right,
    :add_k,
    :subtract_k,
    :multiply_k,
    :equal,
    :not_equal,
    :less_than,
    :less_equal,
    :greater_than,
    :greater_equal,
    :equal_k,
    :less_than_k,
    :less_equal_k
  ]

  # `{op, dest, a, b, hint_a, hint_b}` shapes.
  @binary_ops [
    :add,
    :subtract,
    :multiply,
    :divide,
    :floor_divide,
    :modulo,
    :power,
    :bitwise_and,
    :bitwise_or,
    :bitwise_xor,
    :shift_left,
    :shift_right
  ]

  # `{op, dest, a, b}` shapes.
  @compare_ops [:equal, :not_equal, :less_than, :less_equal, :greater_than, :greater_equal]

  # `{op, dest, a, constant, hint_a}` shapes produced by rule 2.
  @arith_k_ops [:add_k, :subtract_k, :multiply_k]

  # `{op, dest, a, constant}` shapes produced by rule 2.
  @compare_k_ops [:equal_k, :less_than_k, :less_equal_k]

  # How far a rewrite may look ahead for the instruction it pairs with.
  # Codegen separates a producer from its consumer by the instructions that
  # build the other operands, so the pair is rarely adjacent, but it is
  # always close.
  @window 16

  # Functions using at most this many registers answer liveness by scanning.
  @scan_registers 64

  # How many instructions one liveness question may scan in a larger function,
  # where the scans can overlap. Running out answers "still live", which only
  # leaves a rewrite undone. Without it `return x, x, x, …` and deeply nested
  # loops cost the square of their length to compile. The budget is kept in
  # units so that an instruction nested in a loop or branch, which answers for
  # less, can cost a fraction of one in the block being scanned. A higher cost
  # per step rewrites more of the same code as an unbounded scan would, and
  # costs proportionally more on the worst shapes.
  @step_cost 8
  @scan_budget 256 * @step_cost
  # More than any chunk can spend.
  @unlimited 1_000_000_000_000

  # Parent instructions walked to prove self-calls, across all the children of
  # one function; and the fewest children proved however large the parent.
  @self_call_budget 500_000
  @min_self_calls 8

  @doc """
  Optimise a prototype and every prototype nested within it.

  `max_registers` is recomputed from the rewritten stream. It only ever
  shrinks: the result is clamped to the incoming value so a shape this
  module does not model can never widen the register file, and bounded
  below by the highest register index the rewritten stream still touches.
  """
  @spec optimize(Prototype.t()) :: Prototype.t()
  def optimize(%Prototype{} = proto) do
    prototypes = Enum.map(proto.prototypes, &optimize/1)
    # Liveness looks a child up by index at every `:closure` it scans, so the
    # analyses take the children as a tuple.
    children = List.to_tuple(prototypes)
    instructions = optimize_instructions(proto.instructions, children, proto.max_registers)
    prototypes = fuse_self_calls(instructions, prototypes)

    %{
      proto
      | prototypes: prototypes,
        instructions: instructions,
        max_registers: recompute_max_registers(proto, instructions, List.to_tuple(prototypes))
    }
  end

  defp optimize_instructions(instructions, prototypes, register_count) do
    if contains_goto?(instructions) do
      instructions
    else
      instructions =
        instructions
        |> drop_redundant_closes()
        |> drop_unreachable()
        |> collapse_upvalue_roundtrip()

      fuse_block(instructions, [], {prototypes, maybe_register_readers(instructions, prototypes, register_count)})
    end
  end

  # ── Rule 6: redundant `close_upvalues` ──────────────────────────────────
  #
  # An open upvalue cell over one of this function's registers can only be
  # created by a `:closure` opcode in this function capturing it as a
  # `:parent_local`. A function that builds no closures therefore never has
  # anything to close, and every `close_upvalues` it carries is a pure
  # dispatch cost. The gate is the whole function, not the individual block:
  # `goto` closes at explicit levels and loop bodies close at iteration
  # boundaries, and neither is safe to reason about block by block.

  defp drop_redundant_closes(instructions) do
    if contains_closure?(instructions) do
      instructions
    else
      strip_closes(instructions)
    end
  end

  defp strip_closes(instructions) do
    instructions
    |> Enum.reject(&match?({:close_upvalues, _}, &1))
    |> Enum.map(fn instr -> map_bodies(instr, &strip_closes/1) end)
  end

  # ── Rule 4: unreachable code ────────────────────────────────────────────
  #
  # Nothing after an unconditional `return` / `break` in the same block can
  # run. Codegen appends a block-exit `close_upvalues` unconditionally, so
  # every `if … then return x end` carries one.

  defp drop_unreachable(instructions) do
    instructions
    |> Enum.map(fn instr -> map_bodies(instr, &drop_unreachable/1) end)
    |> truncate_after_terminator([])
  end

  defp truncate_after_terminator([], acc), do: Enum.reverse(acc)

  defp truncate_after_terminator([instr | rest], acc) do
    if terminator?(instr) do
      Enum.reverse([instr | acc])
    else
      truncate_after_terminator(rest, [instr | acc])
    end
  end

  defp terminator?({:return, _base, _count}), do: true
  defp terminator?({:return_vararg}), do: true
  defp terminator?(:break), do: true
  defp terminator?(_instr), do: false

  # ── Rule 5: upvalue round-trip ──────────────────────────────────────────
  #
  # `set_upvalue i, r` followed immediately by `get_upvalue d, i` reads back
  # the value just written. Nothing can run between the two, so the register
  # still holds it — read it directly and skip the cell map entirely. The
  # write stays: the cell is shared state other closures observe.

  defp collapse_upvalue_roundtrip(instructions) do
    instructions
    |> Enum.map(fn instr -> map_bodies(instr, &collapse_upvalue_roundtrip/1) end)
    |> collapse_roundtrip_pairs()
  end

  defp collapse_roundtrip_pairs([]), do: []

  defp collapse_roundtrip_pairs([{:set_upvalue, index, source} = set, {:get_upvalue, dest, index} | rest]) do
    [set, {:move, dest, source} | collapse_roundtrip_pairs(rest)]
  end

  defp collapse_roundtrip_pairs([instr | rest]), do: [instr | collapse_roundtrip_pairs(rest)]

  # ── Rule 7: self-recursive call fusion ──────────────────────────────────
  #
  # `local function f(…) … f(…) … end` reaches its own name through an
  # upvalue cell, so every self-call loads the closure out of the cell into
  # a scratch register before calling it. When the cell provably can only
  # ever hold the closure that is already running, the load is pure
  # overhead and the call needs no closure value at all: both engines are
  # already holding the prototype and its upvalue tuple. `:call_self` says
  # exactly that, and the load disappears.
  #
  # The proof is deliberately narrow, and every step fails closed — any
  # doubt leaves the generic `:call` in place:
  #
  #   * the parent binds the child with the shape codegen emits for
  #     `local function`: a `:closure`, the copy into the local's register,
  #     and the `set_open_upvalue` that publishes it to the body's cell;
  #   * that register is written exactly twice in the whole parent — by the
  #     binding itself — so no assignment anywhere can rebind the name;
  #   * the parent only ever reads it to call it, and the scratch register
  #     the closure passed through on its way there is overwritten before
  #     anything reads it back, so the closure value never becomes an
  #     operand of anything else;
  #   * inside the child, the self-upvalue is likewise only ever loaded to
  #     be called, is never assigned, and is captured by no nested
  #     prototype — nothing can hand the value (or the cell behind it) to
  #     `debug.setupvalue`;
  #   * the child is not vararg, and contains no `goto`.
  #
  # Mutual recursion never qualifies: each name is a separate register bound
  # to a different prototype, so the callee is never the caller. Neither does
  # `local f; f = function() … f() … end` — an assignment publishes the
  # closure to the cell without ever copying it into the local's register, so
  # it is not the binding shape, and the `local f` declaration has already
  # written that register anyway.

  defp fuse_self_calls(_instructions, []), do: []

  defp fuse_self_calls(instructions, prototypes) do
    # Walked once and shared by every child: rebuilding them per child costs
    # the number of children times the size of the parent.
    parent_blocks = blocks(instructions)
    bindings = binding_sites(parent_blocks)
    siblings = List.to_tuple(prototypes)

    # Proving one child walks the whole parent, so a chunk of thousands of
    # recursive functions would cost their number times its size. Past the
    # budget the rest keep the unfused call, which behaves the same.
    size = Enum.reduce(parent_blocks, 1, fn block, acc -> acc + length(block) end)
    allowance = max(div(@self_call_budget, size), @min_self_calls)

    prototypes
    |> Enum.with_index()
    |> Enum.map_reduce(allowance, fn {child, index}, allowance ->
      with {:ok, binding, upvalue_index} <- self_reference(bindings, child, index),
           true <- allowance > 0 do
        if self_call_only?(parent_blocks, siblings, child, index, binding, upvalue_index) do
          children = List.to_tuple(child.prototypes)
          {%{child | instructions: fuse_self_block(child.instructions, [], upvalue_index, children)}, allowance - 1}
        else
          {child, allowance - 1}
        end
      else
        _ -> {child, allowance}
      end
    end)
    |> elem(0)
  end

  # A child that names the register it is bound to, and where that happens.
  defp self_reference(bindings, child, index) do
    with false <- child.is_vararg,
         false <- contains_goto?(child.instructions),
         {:ok, {reg, _scratch, _after_binding} = binding} <- Map.fetch(bindings, index),
         {:ok, upvalue_index} <- self_descriptor(child, reg) do
      {:ok, binding, upvalue_index}
    else
      _ -> :error
    end
  end

  # Every step of the proof that the self-reference is only ever called.
  defp self_call_only?(parent_blocks, siblings, child, index, {reg, scratch, after_binding}, upvalue_index) do
    count_writes(parent_blocks, reg) == 2 and
      scratch_confined?(after_binding, scratch, siblings) and
      callee_only_register?(parent_blocks, siblings, reg, index) and
      callee_only_upvalue?(child, upvalue_index)
  end

  # The `local function` binding shape, before and after move elision, keyed
  # by the index of the child it binds. The first block holding one wins.
  # The trailing `set_open_upvalue` is what publishes the closure to the
  # cell the body reads, so a binding without it cannot be self-recursive.
  defp binding_sites(parent_blocks) do
    Enum.reduce(parent_blocks, %{}, &collect_bindings/2)
  end

  defp collect_bindings(
         [{:closure, scratch, index}, {:move, reg, scratch}, {:set_open_upvalue, reg, scratch} | rest],
         bindings
       ), do: collect_bindings(rest, Map.put_new(bindings, index, {reg, scratch, rest}))

  defp collect_bindings([{:closure, reg, index}, {:set_open_upvalue, reg, reg} | rest], bindings),
    do: collect_bindings(rest, Map.put_new(bindings, index, {reg, nil, rest}))

  defp collect_bindings([_instr | rest], bindings), do: collect_bindings(rest, bindings)
  defp collect_bindings([], bindings), do: bindings

  # The child's descriptor for the parent register it was bound to. Exactly
  # one must match: descriptors are deduplicated per function, so two hits
  # would mean a shape this analysis does not model.
  defp self_descriptor(%Prototype{upvalue_descriptors: descriptors}, reg) do
    descriptors
    |> Enum.with_index()
    |> Enum.filter(fn
      {{:parent_local, ^reg, _name}, _index} -> true
      _descriptor -> false
    end)
    |> case do
      [{_descriptor, index}] -> {:ok, index}
      _ -> :error
    end
  end

  # The closure passes through a scratch register on its way into the
  # local's. The binding is the last thing that may read it: the very next
  # write to it — and codegen reuses call bases and temporaries eagerly, so
  # there always is one — must come before any read. Running out of block
  # without finding that write leaves the question open, which counts
  # against the fusion. The move-elided shape has no scratch register.
  defp scratch_confined?(_after_binding, nil, _prototypes), do: true

  defp scratch_confined?(after_binding, scratch, prototypes) do
    scan(after_binding, scratch, prototypes, false, @unlimited) === :killed
  end

  # Every read of the bound register in the parent is either part of the
  # binding, or a load of the closure that is consumed as a callee and
  # nothing else. A `:closure` for any *other* prototype that captures the
  # register counts as a read, so a second function closing over the name
  # ends the analysis here.
  defp callee_only_register?(parent_blocks, prototypes, reg, index) do
    Enum.all?(parent_blocks, fn block ->
      callee_only_block?(block, prototypes, reg, index)
    end)
  end

  defp callee_only_block?([], _prototypes, _reg, _index), do: true

  defp callee_only_block?([instr | rest], prototypes, reg, index) do
    cond do
      binding_read?(instr, reg, index) ->
        callee_only_block?(rest, prototypes, reg, index)

      match?({:get_open_upvalue, _dest, ^reg}, instr) ->
        callee_only?(rest, :erlang.element(2, instr), prototypes) and
          callee_only_block?(rest, prototypes, reg, index)

      reads_here?(instr, reg, prototypes) ->
        false

      true ->
        callee_only_block?(rest, prototypes, reg, index)
    end
  end

  defp binding_read?({:closure, _dest, index}, _reg, index), do: true
  defp binding_read?({:set_open_upvalue, reg, _source}, reg, _index), do: true
  defp binding_read?(_instr, _reg, _index), do: false

  # The mirror image inside the child: the self-upvalue may be loaded only
  # to be called, never assigned, and never captured by a nested prototype
  # (which would put both the value and its cell within reach of code this
  # analysis cannot see).
  defp callee_only_upvalue?(%Prototype{} = child, upvalue_index) do
    children = List.to_tuple(child.prototypes)

    not captures_upvalue?(child.prototypes, upvalue_index) and
      Enum.all?(blocks(child.instructions), fn block ->
        callee_only_upvalue_block?(block, children, upvalue_index)
      end)
  end

  defp captures_upvalue?(prototypes, upvalue_index) do
    Enum.any?(prototypes, fn %Prototype{upvalue_descriptors: descriptors} ->
      Enum.any?(descriptors, &match?({:parent_upvalue, ^upvalue_index, _name}, &1))
    end)
  end

  defp callee_only_upvalue_block?([], _prototypes, _upvalue_index), do: true

  defp callee_only_upvalue_block?([{:set_upvalue, upvalue_index, _source} | _rest], _prototypes, upvalue_index), do: false

  defp callee_only_upvalue_block?([{:get_upvalue, dest, upvalue_index} | rest], prototypes, upvalue_index) do
    callee_only?(rest, dest, prototypes) and callee_only_upvalue_block?(rest, prototypes, upvalue_index)
  end

  # A field access fused against the self index (`f.x` / `f.x = v`, fused
  # by rule 3 before this analysis runs) indexes the value in the cell
  # without ever staging it in a register, so the `:get_upvalue` clause
  # above never sees it. The value is participating in something other
  # than a call, which is exactly what the proof forbids.
  defp callee_only_upvalue_block?(
         [{:get_field_upvalue, _dest, upvalue_index, _name, _hint} | _rest],
         _prototypes,
         upvalue_index
       ), do: false

  defp callee_only_upvalue_block?(
         [{:set_field_upvalue, upvalue_index, _name, _value, _hint} | _rest],
         _prototypes,
         upvalue_index
       ), do: false

  defp callee_only_upvalue_block?([_instr | rest], prototypes, upvalue_index) do
    callee_only_upvalue_block?(rest, prototypes, upvalue_index)
  end

  # True when the value just loaded into `reg` is consumed as the callee of
  # a call and by nothing else. The first instruction that touches `reg`
  # settles it: a call with `reg` as its base is the callee position, any
  # other read is the value escaping, and an overwrite means nothing ever
  # read it.
  defp callee_only?([], _reg, _prototypes), do: false

  defp callee_only?([instr | rest], reg, prototypes) do
    cond do
      match?({:call, ^reg, _arg_count, _result_count, _hint}, instr) -> true
      reads?(instr, reg, prototypes) -> false
      writes?(instr, reg) -> true
      true -> callee_only?(rest, reg, prototypes)
    end
  end

  # ── Rule 7: the rewrite ─────────────────────────────────────────────────
  #
  # The load and the call it feeds are rarely adjacent — the arguments are
  # computed in between — so the call is searched for within the same
  # bounded window `elide_move/3` uses, over instructions transparent to
  # the scratch register. Dropping the load is invisible: the register it
  # wrote is read by nothing but the call (proved above), and the load
  # itself can neither raise nor be observed.

  defp fuse_self_block([], _future, _upvalue_index, _prototypes), do: []

  defp fuse_self_block([{:get_upvalue, reg, upvalue_index} = load | rest], future, upvalue_index, prototypes) do
    case find_self_call(rest, reg, prototypes, @window, []) do
      {:ok, call, skipped, after_call} ->
        if self_call_safe?(call, reg, [after_call | future], prototypes) do
          {:call, base, arg_count, result_count, hint} = call

          Enum.reverse(skipped, [
            {:call_self, base, arg_count, result_count, hint}
            | fuse_self_block(after_call, future, upvalue_index, prototypes)
          ])
        else
          [load | fuse_self_block(rest, future, upvalue_index, prototypes)]
        end

      :error ->
        [load | fuse_self_block(rest, future, upvalue_index, prototypes)]
    end
  end

  defp fuse_self_block([instr | rest], future, upvalue_index, prototypes) do
    fused =
      case bodies(instr) do
        [] ->
          instr

        list ->
          list
          |> Enum.zip(body_futures(instr, [rest | future]))
          |> Enum.map(fn {body, body_future} -> fuse_self_block(body, body_future, upvalue_index, prototypes) end)
          |> then(&put_bodies(instr, &1))
      end

    [fused | fuse_self_block(rest, future, upvalue_index, prototypes)]
  end

  # A discarded self-call is the one shape that leaves the callee register
  # holding whatever was there before instead of the closure. Every other
  # result shape either writes the register back (`1`, `-2`, `n > 1`) or
  # returns straight through the frame (`-1`), so nothing can observe the
  # difference.
  defp self_call_safe?({:call, base, _arg_count, 0, _hint}, base, future, prototypes) do
    dead?(base, future, prototypes, @unlimited)
  end

  defp self_call_safe?(_call, _reg, _future, _prototypes), do: true

  defp find_self_call(
         [{:call, reg, arg_count, result_count, _hint} = call | after_call],
         reg,
         _prototypes,
         _budget,
         skipped
       )
       when is_integer(arg_count) and arg_count >= 0 and is_integer(result_count) and result_count >= -2 do
    {:ok, call, skipped, after_call}
  end

  defp find_self_call([instr | rest], reg, prototypes, budget, skipped) when budget > 0 do
    if transparent?(instr, reg, prototypes) do
      find_self_call(rest, reg, prototypes, budget - 1, [instr | skipped])
    else
      :error
    end
  end

  defp find_self_call(_instructions, _reg, _prototypes, _budget, _skipped), do: :error

  # ── Instruction-tree walks ──────────────────────────────────────────────

  # Every straight-line instruction list in a tree: the list itself and,
  # recursively, each nested body. Analyses that ask per-block questions
  # walk these instead of `reads?/3`'s folded-in view of nested bodies.
  # Preorder, built back to front: appending each level's blocks to its
  # parent's copies them once per level of nesting, and an `elseif` chain
  # nests one level per arm.
  defp blocks(instructions), do: collect_blocks(instructions, [])

  defp collect_blocks(instructions, rest) do
    [
      instructions
      | List.foldr(instructions, rest, fn instr, acc -> List.foldr(bodies(instr), acc, &collect_blocks/2) end)
    ]
  end

  defp count_writes(parent_blocks, reg) do
    Enum.reduce(parent_blocks, 0, fn block, acc ->
      acc + Enum.count(block, fn instr -> may_write_here?(instr, reg) end)
    end)
  end

  # `reads?/3` folds the nested bodies of a branch or loop into its answer.
  # The per-block walks above visit those bodies themselves, so here each
  # instruction is asked only about its own operands.
  defp reads_here?({:test, test_reg, _then_body, _else_body}, reg, _protos), do: test_reg === reg
  defp reads_here?({:test_and, _dest, source, _body}, reg, _protos), do: source === reg
  defp reads_here?({:test_or, _dest, source, _body}, reg, _protos), do: source === reg
  defp reads_here?({:while_loop, _cond_body, test_reg, _body}, reg, _protos), do: test_reg === reg
  defp reads_here?({:repeat_loop, _body, _cond_body, test_reg}, reg, _protos), do: test_reg === reg

  defp reads_here?({:numeric_for, _base, _loop_var, _body} = instr, reg, _protos), do: in_range?(read_range(instr), reg)
  defp reads_here?({:generic_for, _base, _var_regs, _body} = instr, reg, _protos), do: in_range?(read_range(instr), reg)
  defp reads_here?(instr, reg, protos), do: reads?(instr, reg, protos)

  # Tags whose whole write effect `writes?/2` models exactly.
  @modelled_writers [
                      :load_nil,
                      :self,
                      :load_constant,
                      :load_boolean,
                      :load_env,
                      :move,
                      :get_upvalue,
                      :get_open_upvalue,
                      :get_global,
                      :new_table,
                      :get_table,
                      :get_field,
                      :get_field_upvalue,
                      :closure,
                      :length,
                      :not,
                      :negate,
                      :bitwise_not,
                      :concatenate
                    ] ++ @binary_ops ++ @arith_k_ops ++ @compare_ops ++ @compare_k_ops

  # Tags that establish no register at all: stores write through a table,
  # an upvalue cell, or nothing.
  @non_writers [
    :set_table,
    :set_field,
    :set_field_upvalue,
    :set_upvalue,
    :set_list,
    :close_upvalues,
    :source_line,
    :return,
    :return_vararg,
    :goto,
    :label
  ]

  # "Could executing this change what `reg` holds, directly or through its
  # open-upvalue cell?" The mirror of `writes?/2`, which answers the narrow
  # "kills the value on every path" question the liveness scan needs: this
  # one over-reports, so an unrecognised shape ends the fusion rather than
  # quietly invalidating its premise.
  defp may_write_here?(:break, _reg), do: false
  defp may_write_here?({:set_open_upvalue, cell_reg, _source}, reg), do: cell_reg === reg
  defp may_write_here?({:call, base, _arg_count, _results, _hint}, reg), do: reg >= base
  defp may_write_here?({:call_self, base, _arg_count, _results, _hint}, reg), do: reg >= base
  defp may_write_here?({:vararg, base, _count}, reg), do: reg >= base

  defp may_write_here?({:numeric_for, base, loop_var, _body}, reg),
    do: (reg >= base and reg <= base + 2) or loop_var === reg

  defp may_write_here?({:generic_for, base, _var_regs, _body}, reg), do: reg >= base
  defp may_write_here?({:test_and, dest, _source, _body}, reg), do: dest === reg
  defp may_write_here?({:test_or, dest, _source, _body}, reg), do: dest === reg

  defp may_write_here?(instr, reg) when is_tuple(instr) do
    tag = :erlang.element(1, instr)

    cond do
      tag in @non_writers -> false
      tag in @modelled_writers -> writes?(instr, reg)
      bodies(instr) != [] -> false
      true -> true
    end
  end

  defp may_write_here?(_instr, _reg), do: true

  # ── Rules 1–3: fusion ───────────────────────────────────────────────────
  #
  # A single left-to-right walk. Each rewrite collapses two instructions into
  # one and the result is re-examined against its new successor, so chains
  # (`get_upvalue` → `get_field` → `move`) collapse in one pass without a
  # fixpoint loop.
  #
  # `future` is the list of instruction lists that may execute after the
  # current position, innermost first. Scanning a not-yet-optimised tail is
  # conservative: no rewrite ever adds a read, and while move elision does
  # delete a write (the copy), the retargeted producer re-establishes that
  # write earlier across instructions transparent to it — a kill the scan
  # relied on only ever moves earlier, and the temporary whose own write
  # disappears was already proven unread on every following path.

  defp fuse_block([], _future, _env), do: []

  defp fuse_block([instr], future, env) do
    [fuse_bodies(instr, future, env)]
  end

  defp fuse_block([first, second | rest] = block, future, env) do
    case fuse(first, second, [rest | future], env) do
      {:ok, fused} ->
        fuse_block([fused | rest], future, env)

      :error ->
        case elide_move(block, future, env) do
          {:ok, rewritten} ->
            fuse_block(rewritten, future, env)

          :error ->
            tail = [second | rest]
            [fuse_bodies(first, [tail | future], env) | fuse_block(tail, future, env)]
        end
    end
  end

  defp fuse_bodies(instr, future, env) do
    case bodies(instr) do
      [] ->
        instr

      list ->
        optimised =
          list
          |> Enum.zip(body_futures(instr, future))
          |> Enum.map(fn {body, body_future} -> fuse_block(body, body_future, env) end)

        put_bodies(instr, optimised)
    end
  end

  # The future of each nested body, parallel to `bodies/1`.
  #
  # A branch body simply continues into whatever follows the branch. A loop
  # body continues into one more trip around the loop first, spelled out
  # instruction by instruction so the scan can find a read on the back edge.
  # The loop instruction with its bodies emptied stands in for the header's
  # own register reads (the `for` control triple, the `while` test
  # register).
  #
  # The trip is tagged `:back_edge` because it is only one of two
  # continuations: the loop may equally exit into `future` without running
  # it. `dead?/3` therefore treats a kill inside the trip as settling the
  # back-edge path only, and still requires the register to be dead along
  # the exit path — a write at the top of every iteration must not license
  # deleting a write that the code after the loop reads.
  defp body_futures({:test, _reg, _then_body, _else_body}, future), do: [future, future]
  defp body_futures({:test_and, _dest, _source, _body}, future), do: [future]
  defp body_futures({:test_or, _dest, _source, _body}, future), do: [future]

  defp body_futures({:while_loop, cond_body, _reg, body} = instr, future) do
    header = [put_bodies(instr, [[], []])]

    [
      [{:back_edge, header ++ body ++ cond_body} | future],
      [{:back_edge, cond_body ++ header ++ body} | future]
    ]
  end

  defp body_futures({:repeat_loop, body, cond_body, _reg} = instr, future) do
    header = [put_bodies(instr, [[], []])]

    [
      [{:back_edge, cond_body ++ header ++ body} | future],
      [{:back_edge, header ++ body ++ cond_body} | future]
    ]
  end

  defp body_futures({:numeric_for, _base, _loop_var, body} = instr, future) do
    [[{:back_edge, [put_bodies(instr, [[]])] ++ body} | future]]
  end

  defp body_futures({:generic_for, _base, _var_regs, body} = instr, future) do
    [[{:back_edge, [put_bodies(instr, [[]])] ++ body} | future]]
  end

  # Rule 3: `_ENV` (or any upvalue) field access. `t` holding the table is a
  # scratch register the fused form no longer needs. When the field read
  # writes back into `t` its own write kills the value, so no liveness check
  # is needed.
  defp fuse({:get_upvalue, table_reg, index}, {:get_field, dest, table_reg, name, hint}, future, {prototypes, readers}) do
    if dest == table_reg or dead?(table_reg, future, prototypes, scan_budget(readers)) do
      {:ok, {:get_field_upvalue, dest, index, name, hint}}
    else
      :error
    end
  end

  defp fuse(
         {:get_upvalue, table_reg, index},
         {:set_field, table_reg, name, value_reg, hint},
         future,
         {prototypes, readers}
       ) do
    if value_reg != table_reg and dead?(table_reg, future, prototypes, scan_budget(readers)) do
      {:ok, {:set_field_upvalue, index, name, value_reg, hint}}
    else
      :error
    end
  end

  # Rule 2: fold a literal into the operation that consumes it. Only the
  # right operand folds, and only when the constant side carries no error
  # hint — which is the shape codegen emits for a literal, so nothing is
  # lost from `Lua.format_exception/1` output.
  defp fuse({:load_constant, k_reg, value}, {op, dest, a, k_reg, hint_a, nil}, future, {prototypes, readers}) do
    with {:ok, fused_op} <- fetch_arith_k(op),
         true <- a != k_reg,
         true <- dest == k_reg or dead_after_sole_reader?(k_reg, future, readers, prototypes) do
      {:ok, {fused_op, dest, a, value, hint_a}}
    else
      _ -> :error
    end
  end

  defp fuse({:load_constant, k_reg, value}, {op, dest, a, k_reg}, future, {prototypes, readers}) do
    with {:ok, fused_op} <- fetch_compare_k(op),
         true <- a != k_reg,
         true <- dest == k_reg or dead_after_sole_reader?(k_reg, future, readers, prototypes) do
      {:ok, {fused_op, dest, a, value}}
    else
      _ -> :error
    end
  end

  defp fuse(_first, _second, _future, _env), do: :error

  # ── Rule 1: destination coalescing ──────────────────────────────────────
  #
  # A producer writing a scratch register that is later copied into its real
  # home writes the real home directly, and the copy disappears. Codegen
  # emits the pair for every call argument and every `for` header, usually
  # but not always adjacently — `move base+1, tmp1; move base+2, tmp2`
  # separates each producer from its copy — so the copy is searched for
  # within a bounded window.
  #
  # Instructions in the window must be transparent to both registers: they
  # may not read or write `tmp` (whose write is moving later in the stream)
  # and they may not read or write `dest` (whose write is moving earlier).
  # Only straight-line shapes qualify, so no branch, loop, or `break` can
  # observe the reordering.

  defp elide_move([producer | rest], future, {prototypes, readers}) do
    with true <- coalescible?(producer),
         tmp = :erlang.element(2, producer),
         false <- reads?(producer, tmp, prototypes),
         {:ok, dest, skipped, after_move} <- find_copy(rest, tmp, prototypes, @window, []),
         true <- tmp != dest,
         false <- reads?(producer, dest, prototypes),
         true <- Enum.all?(skipped, &transparent?(&1, dest, prototypes)),
         true <- dead_after_sole_reader?(tmp, [after_move | future], readers, prototypes) do
      {:ok, [:erlang.setelement(2, producer, dest) | Enum.reverse(skipped, after_move)]}
    else
      _ -> :error
    end
  end

  defp find_copy([{:move, dest, tmp} | after_move], tmp, _prototypes, _budget, skipped) do
    {:ok, dest, skipped, after_move}
  end

  defp find_copy([instr | rest], tmp, prototypes, budget, skipped) when budget > 0 do
    if transparent?(instr, tmp, prototypes) do
      find_copy(rest, tmp, prototypes, budget - 1, [instr | skipped])
    else
      :error
    end
  end

  defp find_copy(_instructions, _tmp, _prototypes, _budget, _skipped), do: :error

  # Straight-line shapes a coalesced write may cross. Everything omitted —
  # `:test`, the loops, `:return`, `:break`, `:goto`, `:vararg` (whose
  # written range is a run-time value) — ends the window.
  @window_safe [
    :load_constant,
    :load_boolean,
    :load_nil,
    :load_env,
    :move,
    :get_upvalue,
    :set_upvalue,
    :get_open_upvalue,
    :set_open_upvalue,
    :close_upvalues,
    :get_global,
    :new_table,
    :get_table,
    :set_table,
    :get_field,
    :set_field,
    :get_field_upvalue,
    :set_field_upvalue,
    :set_list,
    :length,
    :not,
    :negate,
    :bitwise_not,
    :concatenate,
    :self,
    :call,
    :closure,
    :source_line,
    :add,
    :subtract,
    :multiply,
    :divide,
    :floor_divide,
    :modulo,
    :power,
    :bitwise_and,
    :bitwise_or,
    :bitwise_xor,
    :shift_left,
    :shift_right,
    :add_k,
    :subtract_k,
    :multiply_k,
    :equal,
    :not_equal,
    :less_than,
    :less_equal,
    :greater_than,
    :greater_equal,
    :equal_k,
    :less_than_k,
    :less_equal_k
  ]

  defp transparent?(instr, reg, prototypes) when is_tuple(instr) do
    :erlang.element(1, instr) in @window_safe and
      not reads?(instr, reg, prototypes) and
      not window_writes?(instr, reg)
  end

  defp transparent?(_instr, _reg, _prototypes), do: false

  # A call distributes its results from `base` upward, and how far is a
  # run-time property of the callee.
  defp window_writes?({:call, base, _args, _results, _hint}, reg), do: reg >= base
  defp window_writes?(instr, reg), do: writes?(instr, reg)

  defp fetch_arith_k(:add), do: {:ok, :add_k}
  defp fetch_arith_k(:subtract), do: {:ok, :subtract_k}
  defp fetch_arith_k(:multiply), do: {:ok, :multiply_k}
  defp fetch_arith_k(_op), do: :error

  defp fetch_compare_k(:equal), do: {:ok, :equal_k}
  defp fetch_compare_k(:less_than), do: {:ok, :less_than_k}
  defp fetch_compare_k(:less_equal), do: {:ok, :less_equal_k}
  defp fetch_compare_k(_op), do: :error

  defp coalescible?(instr) when is_tuple(instr) and tuple_size(instr) > 1 do
    :erlang.element(1, instr) in @coalescible and is_integer(:erlang.element(2, instr))
  end

  defp coalescible?(_instr), do: false

  # ── Sole readers ────────────────────────────────────────────────────────
  #
  # A table constructor or a long expression gives every literal a temporary
  # of its own that no later instruction writes, so proving one dead by
  # scanning runs to the end of the function, once per temporary. Counting
  # each register's readers once answers the common case directly.

  # Candidates for one register are separated by writes to it, so their scans
  # do not overlap and a function with few registers costs a few passes at most.
  # Counting is only cheaper than that once the registers run into the dozens.
  defp maybe_register_readers(instructions, prototypes, register_count) do
    if register_count > @scan_registers, do: register_readers(instructions, prototypes), else: :scan
  end

  # `{counts, open_from}`: how many instructions read each register, and the
  # lowest register that a run-time-sized or unrecognised operand may reach.
  defp register_readers(instructions, prototypes) do
    instructions
    |> blocks()
    |> Enum.reduce({%{}, :infinity}, fn block, readers ->
      Enum.reduce(block, readers, &count_reads(&1, &2, prototypes))
    end)
  end

  defp count_reads(instr, {counts, open_from}, prototypes) do
    # No register is negative, so only the reads-everything default answers.
    if reads_here?(instr, -1, prototypes) do
      {counts, 0}
    else
      {registers, open_from} =
        case read_range(instr) do
          :none -> {[], open_from}
          {first, :infinity} -> {[], min(first, open_from)}
          {first, last} -> {Enum.to_list(first..last//1), open_from}
        end

      counts =
        (registers ++ operand_registers(instr, prototypes))
        |> Enum.uniq()
        |> Enum.reduce(counts, fn reg, counts -> Map.update(counts, reg, 1, &(&1 + 1)) end)

      {counts, open_from}
    end
  end

  # The registers an instruction names one by one. Every such operand is an
  # integer element of the tuple, except the ones a `:closure` captures.
  defp operand_registers({:closure, _dest, index}, prototypes) when index < tuple_size(prototypes) do
    for {:parent_local, reg, _name} <- elem(prototypes, index).upvalue_descriptors, do: reg
  end

  defp operand_registers(instr, prototypes) when is_tuple(instr) do
    for element <- Tuple.to_list(instr), is_integer(element), reads_here?(instr, element, prototypes), do: element
  end

  defp operand_registers(_instr, _prototypes), do: []

  # `dead?/3` for a register whose value the instruction being removed is the
  # only one to read. Inside a loop the scan is left to answer: it folds a
  # nested block's reads together, the removed instruction's among them.
  defp dead_after_sole_reader?(reg, future, :scan, prototypes), do: dead?(reg, future, prototypes, @unlimited)

  defp dead_after_sole_reader?(reg, future, {counts, open_from}, prototypes) do
    sole? = reg < open_from and Map.get(counts, reg) == 1 and not Enum.any?(future, &match?({:back_edge, _}, &1))

    sole? or dead?(reg, future, prototypes, @scan_budget)
  end

  defp scan_budget(:scan), do: @unlimited
  defp scan_budget(_readers), do: @scan_budget

  # ── Liveness ────────────────────────────────────────────────────────────

  # True when nothing that can execute after the rewrite site observes the
  # current contents of `reg`.
  #
  # `future` is the enclosing blocks' remaining instructions, innermost
  # first. Each list is scanned in order: a read of `reg` settles the
  # question, an unconditional straight-line write to `reg` kills the value
  # and ends the search, and anything else moves on. Running off the end of
  # the outermost list means the frame is gone, which is the strongest form
  # of dead.
  #
  # A `{:back_edge, instructions}` entry is one more trip around an
  # enclosing loop, and the loop may exit instead of taking it. A read
  # inside the trip still settles the question, but a kill inside it only
  # settles the back-edge path — the exit continuation (the lists after it)
  # is scanned as well, so a register the code after the loop reads stays
  # live no matter what the next iteration would do to it.
  #
  # Conditional writes (a write nested inside a branch or loop body) do not
  # kill: the scan just keeps going, which can only under-report deadness.
  # A `break` reached before the killing write does suppress it, though —
  # the value would survive the block on that path and reach code the outer
  # lists cover.
  # `budget` is how many more units the scan may spend, shared by all
  # the lists. `@unlimited` never runs out.
  defp dead?(_reg, [], _prototypes, _budget), do: true

  defp dead?(reg, [{:back_edge, instructions} | outer], prototypes, budget) do
    case scan(instructions, reg, prototypes, false, budget) do
      :read -> false
      {:through, budget} -> dead?(reg, outer, prototypes, budget)
      :killed -> dead?(reg, outer, prototypes, budget)
    end
  end

  defp dead?(reg, [instructions | outer], prototypes, budget) do
    case scan(instructions, reg, prototypes, false, budget) do
      :read -> false
      :killed -> true
      {:through, budget} -> dead?(reg, outer, prototypes, budget)
    end
  end

  # `:read` also stands for running out of budget: neither lets the register
  # be called dead.
  defp scan([], _reg, _prototypes, _escaped, budget), do: {:through, budget}
  defp scan(_instructions, _reg, _prototypes, _escaped, budget) when budget <= 0, do: :read

  # An unbounded scan has nothing to count, and is most of what a chunk asks.
  defp scan([instr | rest], reg, prototypes, escaped, budget) when budget > @scan_budget do
    cond do
      reads?(instr, reg, prototypes) -> :read
      writes?(instr, reg) and not escaped -> :killed
      writes?(instr, reg) -> {:through, budget}
      true -> scan(rest, reg, prototypes, escaped or breaks?(instr), budget)
    end
  end

  defp scan([instr | rest], reg, prototypes, escaped, budget) do
    case look(instr, reg, prototypes, budget) do
      :read ->
        :read

      budget ->
        cond do
          writes?(instr, reg) and not escaped -> :killed
          writes?(instr, reg) -> {:through, budget}
          true -> scan(rest, reg, prototypes, escaped or breaks?(instr), budget - @step_cost)
        end
    end
  end

  # `reads?/3`, spending one unit of the budget on each instruction nested in
  # `instr`. A loop or branch holds a subtree of any size, and counting it as
  # one instruction lets every question walk everything nested below it.
  defp look(instr, reg, prototypes, budget) do
    case bodies(instr) do
      [] ->
        if reads?(instr, reg, prototypes), do: :read, else: budget

      bodies ->
        if reads_here?(instr, reg, prototypes),
          do: :read,
          else: Enum.reduce_while(bodies, budget, &look_block(&1, reg, prototypes, &2))
    end
  end

  defp look_block(instructions, reg, prototypes, budget) do
    case look_each(instructions, reg, prototypes, budget) do
      :read -> {:halt, :read}
      budget -> {:cont, budget}
    end
  end

  defp look_each([], _reg, _prototypes, budget), do: budget
  defp look_each(_instructions, _reg, _prototypes, budget) when budget <= 0, do: :read

  defp look_each([instr | rest], reg, prototypes, budget) do
    case look(instr, reg, prototypes, budget) do
      :read -> :read
      budget -> look_each(rest, reg, prototypes, budget - 1)
    end
  end

  # A `break` in the block (or in a nested branch of it) can leave before a
  # later write kills `reg`, so the value escapes to the enclosing block.
  # A `break` inside a nested *loop* leaves that loop, not this block.
  defp breaks?(:break), do: true
  defp breaks?({:while_loop, _cond_body, _reg, _body}), do: false
  defp breaks?({:repeat_loop, _body, _cond_body, _reg}), do: false
  defp breaks?({:numeric_for, _base, _loop_var, _body}), do: false
  defp breaks?({:generic_for, _base, _var_regs, _body}), do: false
  defp breaks?(instr), do: Enum.any?(bodies(instr), fn body -> Enum.any?(body, &breaks?/1) end)

  # True when `instr` unconditionally overwrites `reg` on every path through
  # it, discarding whatever was there. Anything with a nested body, and
  # anything whose written range is only known at run time (`:call`,
  # `:vararg`), answers false — the scan then simply continues.
  defp writes?({:load_nil, dest, count}, reg), do: reg >= dest and reg <= dest + count
  defp writes?({:self, base, _object, _name, _hint}, reg), do: reg === base or reg === base + 1
  defp writes?({:load_constant, dest, _value}, reg), do: dest === reg
  defp writes?({:load_boolean, dest, _value}, reg), do: dest === reg
  defp writes?({:load_env, dest}, reg), do: dest === reg
  defp writes?({:move, dest, _source}, reg), do: dest === reg
  defp writes?({:get_upvalue, dest, _index}, reg), do: dest === reg
  defp writes?({:get_open_upvalue, dest, _source}, reg), do: dest === reg
  defp writes?({:get_global, dest, _name}, reg), do: dest === reg
  defp writes?({:new_table, dest, _array, _hash}, reg), do: dest === reg
  defp writes?({:get_table, dest, _table, _key, _hint}, reg), do: dest === reg
  defp writes?({:get_field, dest, _table, _name, _hint}, reg), do: dest === reg
  defp writes?({:get_field_upvalue, dest, _index, _name, _hint}, reg), do: dest === reg
  defp writes?({:closure, dest, _index}, reg), do: dest === reg
  defp writes?({:length, dest, _source}, reg), do: dest === reg
  defp writes?({:not, dest, _source}, reg), do: dest === reg
  defp writes?({:negate, dest, _source, _hint}, reg), do: dest === reg
  defp writes?({:bitwise_not, dest, _source, _hint}, reg), do: dest === reg
  defp writes?({:concatenate, dest, _a, _b}, reg), do: dest === reg
  defp writes?({op, dest, _a, _b, _hint_a, _hint_b}, reg) when op in @binary_ops, do: dest === reg
  defp writes?({op, dest, _a, _constant, _hint_a}, reg) when op in @arith_k_ops, do: dest === reg
  defp writes?({op, dest, _a, _b}, reg) when op in @compare_ops, do: dest === reg
  defp writes?({op, dest, _a, _constant}, reg) when op in @compare_k_ops, do: dest === reg
  defp writes?(_instr, _reg), do: false

  defp any_reads?(instructions, reg, prototypes) do
    Enum.any?(instructions, &reads?(&1, reg, prototypes))
  end

  # True when executing `instr` can observe the current contents of `reg`.
  #
  # The clauses with a literal opcode in position 1 must precede the guarded
  # catch-alls for the arithmetic and comparison families, which match on
  # arity alone.
  defp reads?({:load_constant, _dest, _value}, _reg, _protos), do: false
  defp reads?({:load_boolean, _dest, _value}, _reg, _protos), do: false
  defp reads?({:load_nil, _dest, _count}, _reg, _protos), do: false
  defp reads?({:load_env, _dest}, _reg, _protos), do: false
  defp reads?({:move, _dest, source}, reg, _protos), do: source === reg
  defp reads?({:get_upvalue, _dest, _index}, _reg, _protos), do: false
  defp reads?({:set_upvalue, _index, source}, reg, _protos), do: source === reg
  defp reads?({:get_open_upvalue, _dest, source}, reg, _protos), do: source === reg
  defp reads?({:set_open_upvalue, cell_reg, source}, reg, _protos), do: cell_reg === reg or source === reg
  defp reads?({:get_global, _dest, _name}, _reg, _protos), do: false
  defp reads?({:new_table, _dest, _array, _hash}, _reg, _protos), do: false
  defp reads?({:get_table, _dest, table, key, _hint}, reg, _protos), do: table === reg or key === reg
  defp reads?({:set_table, table, key, value, _hint}, reg, _protos), do: table === reg or key === reg or value === reg

  defp reads?({:get_field, _dest, table, _name, _hint}, reg, _protos), do: table === reg
  defp reads?({:set_field, table, _name, value, _hint}, reg, _protos), do: table === reg or value === reg
  defp reads?({:get_field_upvalue, _dest, _index, _name, _hint}, _reg, _protos), do: false
  defp reads?({:set_field_upvalue, _index, _name, value, _hint}, reg, _protos), do: value === reg

  defp reads?({:set_list, table, _start, _count, _offset} = instr, reg, _protos),
    do: table === reg or in_range?(read_range(instr), reg)

  defp reads?({:length, _dest, source}, reg, _protos), do: source === reg
  defp reads?({:not, _dest, source}, reg, _protos), do: source === reg
  defp reads?({:negate, _dest, source, _hint}, reg, _protos), do: source === reg
  defp reads?({:bitwise_not, _dest, source, _hint}, reg, _protos), do: source === reg
  defp reads?({:concatenate, _dest, a, b}, reg, _protos), do: a === reg or b === reg
  defp reads?({:self, _base, object, _name, _hint}, reg, _protos), do: object === reg
  defp reads?({:vararg, _base, _count}, _reg, _protos), do: false
  defp reads?({:source_line, _line, _file}, _reg, _protos), do: false
  defp reads?({:return_vararg}, _reg, _protos), do: false
  defp reads?(:break, _reg, _protos), do: false

  # `close_upvalues` filters the frame's open-cell map by register index; it
  # never touches the register file.
  defp reads?({:close_upvalues, _threshold}, _reg, _protos), do: false

  # A closure reads every parent register its child prototype captures.
  defp reads?({:closure, _dest, index}, reg, prototypes), do: captures?(prototypes, index, reg)

  defp reads?({:call, _base, _arg_count, _results, _hint} = instr, reg, _protos), do: in_range?(read_range(instr), reg)
  defp reads?({:return, _base, _count} = instr, reg, _protos), do: in_range?(read_range(instr), reg)

  defp reads?({:test, test_reg, then_body, else_body}, reg, protos),
    do: test_reg === reg or any_reads?(then_body, reg, protos) or any_reads?(else_body, reg, protos)

  defp reads?({:test_and, _dest, source, body}, reg, protos), do: source === reg or any_reads?(body, reg, protos)

  defp reads?({:test_or, _dest, source, body}, reg, protos), do: source === reg or any_reads?(body, reg, protos)

  defp reads?({:while_loop, cond_body, test_reg, body}, reg, protos),
    do: test_reg === reg or any_reads?(cond_body, reg, protos) or any_reads?(body, reg, protos)

  defp reads?({:repeat_loop, body, cond_body, test_reg}, reg, protos),
    do: test_reg === reg or any_reads?(body, reg, protos) or any_reads?(cond_body, reg, protos)

  defp reads?({:numeric_for, _base, _loop_var, body} = instr, reg, protos),
    do: in_range?(read_range(instr), reg) or any_reads?(body, reg, protos)

  defp reads?({:generic_for, _base, _var_regs, body} = instr, reg, protos),
    do: in_range?(read_range(instr), reg) or any_reads?(body, reg, protos)

  defp reads?({op, _dest, a, b, _hint_a, _hint_b}, reg, _protos) when op in @binary_ops, do: a === reg or b === reg

  defp reads?({op, _dest, a, _constant, _hint_a}, reg, _protos) when op in @arith_k_ops, do: a === reg

  defp reads?({op, _dest, a, b}, reg, _protos) when op in @compare_ops, do: a === reg or b === reg

  defp reads?({op, _dest, a, _constant}, reg, _protos) when op in @compare_k_ops, do: a === reg

  # Unrecognised shape — including `:goto` / `:label`, which only reach here
  # via the register-extent scan. Assume it observes everything.
  #
  # `:call_self` also lands here *deliberately*: it is emitted by the last
  # rewrite in the pipeline, so no scan needs a precise answer today, and
  # the reads-everything default fails closed if one ever sees it. Any
  # reordering that runs another rewrite over fused instructions must give
  # it a real clause rather than quietly ride on this catch-all.
  defp reads?(_instr, _reg, _protos), do: true

  # The run of consecutive registers an instruction reads, for the shapes whose
  # operands are a base and a length rather than the registers themselves. An
  # upper bound of `:infinity` is a run-time count.
  defp read_range({:call, base, arg_count, _results, _hint}) when is_integer(arg_count) and arg_count >= 0,
    do: {base, base + arg_count}

  defp read_range({:call, base, _arg_count, _results, _hint}), do: {base, :infinity}
  defp read_range({:return, base, count}) when is_integer(count) and count > 0, do: {base, base + count - 1}
  defp read_range({:return, _base, 0}), do: :none
  defp read_range({:return, base, _count}), do: {base, :infinity}
  defp read_range({:set_list, _table, start, count, _offset}) when is_integer(count), do: {start, start + count - 1}
  defp read_range({:set_list, _table, start, _multi, _offset}), do: {start, :infinity}

  # The numeric/generic `for` header occupies `base..base + 2` (initial
  # value, limit, step / iterator, state, control).
  defp read_range({:numeric_for, base, _loop_var, _body}), do: {base, base + 2}
  defp read_range({:generic_for, base, _var_regs, _body}), do: {base, base + 2}
  defp read_range(_instr), do: :none

  defp in_range?(:none, _reg), do: false
  defp in_range?({first, :infinity}, reg), do: reg >= first
  defp in_range?({first, last}, reg), do: reg >= first and reg <= last

  defp captures?(prototypes, index, reg) when index < tuple_size(prototypes) do
    %Prototype{upvalue_descriptors: descriptors} = elem(prototypes, index)

    Enum.any?(descriptors, fn
      {:parent_local, parent_reg, _name} -> parent_reg === reg
      _descriptor -> false
    end)
  end

  defp captures?(_prototypes, _index, _reg), do: true

  # ── Register file ───────────────────────────────────────────────────────
  #
  # Move elision removes the highest-numbered temporaries first, so the
  # rewritten stream usually needs a narrower register tuple — and every
  # call frame allocates and every `setelement` copies that tuple, so the
  # narrowing is worth as much as the dropped dispatches.
  #
  # The new bound is `Codegen.instruction_peak/1` (every statically-fixed
  # destination) widened to cover every register still *read*, then clamped
  # to the incoming value. Reads come from the same table the rewrites are
  # gated on rather than a second copy of it, and its "reads everything"
  # default makes an unmodelled opcode pin the bound at the incoming value
  # instead of shrinking it.

  defp recompute_max_registers(proto, instructions, prototypes) do
    floor = max(proto.param_count, Codegen.instruction_peak(instructions))

    reads =
      case maybe_register_readers(instructions, prototypes, proto.max_registers) do
        :scan -> highest_read(instructions, prototypes, proto.max_registers)
        {_counts, open_from} when open_from < proto.max_registers -> proto.max_registers
        {counts, _open_from} -> highest_below(counts, proto.max_registers)
      end

    min(proto.max_registers, max(floor, reads))
  end

  # Probe downward from the incoming bound and stop at the first hit: in a
  # small register file the answer is normally within a slot or two of the top.
  defp highest_read(instructions, prototypes, limit) do
    Enum.find_value((limit - 1)..0//-1, 0, fn reg ->
      if any_reads?(instructions, reg, prototypes), do: reg + 1
    end)
  end

  # The same answer from one pass over a large register file, where asking
  # register by register costs registers times instructions whenever the upper
  # ones are only ever written.
  defp highest_below(counts, limit) do
    Enum.reduce(counts, 0, fn {reg, _count}, highest ->
      if reg < limit, do: max(highest, reg + 1), else: highest
    end)
  end

  # ── Nested bodies ───────────────────────────────────────────────────────

  defp bodies({:test, _reg, then_body, else_body}), do: [then_body, else_body]
  defp bodies({:test_and, _dest, _source, body}), do: [body]
  defp bodies({:test_or, _dest, _source, body}), do: [body]
  defp bodies({:while_loop, cond_body, _reg, body}), do: [cond_body, body]
  defp bodies({:repeat_loop, body, cond_body, _reg}), do: [body, cond_body]
  defp bodies({:numeric_for, _base, _loop_var, body}), do: [body]
  defp bodies({:generic_for, _base, _var_regs, body}), do: [body]
  defp bodies(_instr), do: []

  defp put_bodies({:test, reg, _then_body, _else_body}, [then_body, else_body]), do: {:test, reg, then_body, else_body}

  defp put_bodies({:test_and, dest, source, _body}, [body]), do: {:test_and, dest, source, body}
  defp put_bodies({:test_or, dest, source, _body}, [body]), do: {:test_or, dest, source, body}

  defp put_bodies({:while_loop, _cond_body, reg, _body}, [cond_body, body]), do: {:while_loop, cond_body, reg, body}

  defp put_bodies({:repeat_loop, _body, _cond_body, reg}, [body, cond_body]), do: {:repeat_loop, body, cond_body, reg}

  defp put_bodies({:numeric_for, base, loop_var, _body}, [body]), do: {:numeric_for, base, loop_var, body}

  defp put_bodies({:generic_for, base, var_regs, _body}, [body]), do: {:generic_for, base, var_regs, body}

  defp put_bodies(instr, []), do: instr

  defp map_bodies(instr, fun) do
    case bodies(instr) do
      [] -> instr
      list -> put_bodies(instr, Enum.map(list, fun))
    end
  end

  # ── Whole-function predicates ───────────────────────────────────────────

  defp contains_closure?(instructions), do: Enum.any?(instructions, &closure?/1)

  defp closure?({:closure, _dest, _index}), do: true
  defp closure?(instr), do: Enum.any?(bodies(instr), &contains_closure?/1)

  defp contains_goto?(instructions), do: Enum.any?(instructions, &goto?/1)

  defp goto?({:goto, _name, _block_path}), do: true
  defp goto?({:label, _name, _level, _block_path}), do: true
  defp goto?(instr), do: Enum.any?(bodies(instr), &contains_goto?/1)
end
