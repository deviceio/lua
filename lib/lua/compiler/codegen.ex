defmodule Lua.Compiler.Codegen do
  @moduledoc false

  alias Lua.AST.Block
  alias Lua.AST.Chunk
  alias Lua.AST.Expr
  alias Lua.AST.Statement
  alias Lua.Compiler.Instruction
  alias Lua.Compiler.Prototype
  alias Lua.Compiler.Scope
  alias Lua.VM.Limits

  @doc """
  Generates instructions from a scope-resolved AST.
  """
  @spec generate(Chunk.t(), Scope.State.t(), keyword()) :: {:ok, Prototype.t()} | {:error, term()}
  def generate(%Chunk{block: block}, scope_state, opts \\ []) do
    source = Keyword.get(opts, :source, <<"-no-source-">>)

    # Generate instructions for the chunk body
    # Start next_reg at the max_register from scope to account for locals
    func_scope = scope_state.functions[:chunk]
    start_reg = func_scope.max_register

    {body_instructions, ctx} =
      gen_block(block, %{
        next_reg: start_reg,
        source: source,
        scope: scope_state,
        prototypes: [],
        prototype_count: 0,
        line: nil,
        current_function: :chunk
      })

    # Plan A16: chunk-level `_ENV` is bound at register 0. Emit a `load_env`
    # at the very start so it holds `_G` before user code runs.
    instructions = [Instruction.load_env(0) | flatten(body_instructions)]

    # Compute line range from block statements
    lines = compute_line_range(block)

    # Wrap in a prototype
    proto = %Prototype{
      instructions: instructions,
      # Reverse to maintain order
      prototypes: Enum.reverse(ctx.prototypes),
      upvalue_descriptors: [],
      # The chunk's implicit `_ENV` is its sole upvalue (Lua 5.3 §3.3.1). It has
      # no descriptor (it is bound as register 0, not captured from a parent),
      # so name it explicitly here for `debug.getupvalue`/`setupvalue`.
      upvalue_names: ["_ENV"],
      param_count: 0,
      is_vararg: func_scope.is_vararg,
      max_registers:
        Enum.max([
          func_scope.max_register,
          ctx.next_reg,
          Map.get(ctx, :peak_reg, 0),
          instruction_peak(instructions)
        ]),
      source: source,
      lines: lines
    }

    {:ok, proto}
  end

  defp gen_block(%Block{stmts: stmts}, ctx) do
    {chunks, ctx} =
      Enum.reduce(stmts, {[], ctx}, fn stmt, {chunks, ctx} ->
        # Save next_reg before each statement so temp registers are recycled.
        # Scope-assigned locals use fixed registers below this base; codegen temps
        # are allocated above it and don't need to persist across statements.
        saved_next_reg = ctx.next_reg
        # Emit source_line before each statement
        line_instr = emit_source_line(stmt, ctx)
        ctx = %{ctx | line: line_of(stmt)}
        {new_instructions, ctx} = gen_statement(stmt, ctx)
        # Track peak for max_registers, then reset for next statement.
        # `record_peak/1` (called at every internal reset of next_reg —
        # e.g. inside `gen_expr` for `Expr.Call` after the callee is
        # evaluated) keeps `peak_reg` honest across the statement; the
        # `max` here picks up any tail allocation that wasn't reset.
        peak = max(Map.get(ctx, :peak_reg, 0), ctx.next_reg)
        ctx = %{ctx | next_reg: saved_next_reg}
        ctx = Map.put(ctx, :peak_reg, peak)
        {[new_instructions, line_instr | chunks], ctx}
      end)

    {Enum.reverse(chunks), ctx}
  end

  # While a statement or expression is being generated its instructions are a
  # nested list: `[prefix, instruction]` costs the same however long `prefix`
  # is, where `prefix ++ [instruction]` copies it, and code that grows that way
  # costs the square of its length. A list is flattened once, where it becomes
  # the body of an instruction or a prototype. `List.flatten/1` does not look
  # inside tuples, so the bodies already nested in it are not walked again.
  defp flatten(instructions), do: List.flatten(instructions)

  # Capture the current `ctx.next_reg` as a peak before a downward reset.
  # Each `gen_expr` site that lowers `next_reg` (typically after a callee
  # has been evaluated into a base register and the temp registers used
  # to load it are about to be recycled) calls this first so the peak
  # information survives the reset.
  defp record_peak(ctx) do
    Map.put(ctx, :peak_reg, max(Map.get(ctx, :peak_reg, 0), ctx.next_reg))
  end

  # Honest peak-register guarantee for `max_registers`.
  #
  # `peak_reg`/`next_reg` tracking can undercount in deeply nested
  # constructs (e.g. a concat chain inside a list-field of a table
  # constructor nested in several `for` bodies). Undercounting is benign
  # only as long as a fixed register buffer absorbs the slack; the
  # executor and dispatcher both run buffer-free, so `max_registers` must
  # cover every statically-fixed destination register actually emitted.
  #
  # This walks the emitted instruction stream (including nested loop /
  # short-circuit bodies) and returns the number of register slots needed
  # — i.e. the highest fixed destination index plus one. Dynamic-range
  # writers (`:call`, `:vararg`) are grown lazily at runtime via
  # `ensure_regs_capacity/2`, so only their fixed `base` contributes here.
  #
  # Exposed (`@doc false`) so the backstop's completeness can be pinned
  # directly: every statically-fixed destination opcode codegen emits must
  # be counted here, independent of whether `peak_reg` happens to cover it.
  @doc false
  def instruction_peak(instructions) do
    Enum.reduce(instructions, 0, fn instr, acc ->
      max(acc, instruction_size(instr))
    end)
  end

  # Returns the register-slot count an instruction proves is needed (its
  # highest written register index + 1), recursing into nested bodies.
  # `load_nil` clears `count + 1` registers, `dest..dest + count`.
  defp instruction_size({:load_nil, dest, count}), do: dest + count + 1
  defp instruction_size({:vararg, base, count}) when is_integer(count) and count > 0, do: base + count
  defp instruction_size({:vararg, base, _}), do: base + 1
  defp instruction_size({:self, base, _obj, _name, _hint}), do: base + 2
  defp instruction_size({:call, base, _ac, _rc, _hint}), do: base + 1

  # `Lua.Compiler.Peephole` emits this: same register extent as `:call`,
  # minus the callee the fused form no longer loads.
  defp instruction_size({:call_self, base, _ac, _rc, _hint}), do: base + 1
  defp instruction_size({:source_line, _line, _src}), do: 0
  defp instruction_size({:close_upvalues, _threshold}), do: 0
  defp instruction_size({:label, _name, _level, _block_path}), do: 0
  defp instruction_size({:set_list, _table, start, count, _offset}) when is_integer(count), do: start + count
  defp instruction_size({:set_list, _table, start, {:multi, init}, _offset}), do: start + init
  defp instruction_size({:numeric_for, base, _loop_var, body}), do: max(base + 3, instruction_peak(body))
  defp instruction_size({:generic_for, base, _var_regs, body}), do: max(base + 3, instruction_peak(body))

  defp instruction_size({:while_loop, cond_body, _reg, body}),
    do: max(instruction_peak(cond_body), instruction_peak(body))

  defp instruction_size({:repeat_loop, body, cond_body, _reg}),
    do: max(instruction_peak(body), instruction_peak(cond_body))

  defp instruction_size({:test, _reg, then_body, else_body}),
    do: max(instruction_peak(then_body), instruction_peak(else_body))

  defp instruction_size({:test_and, dest, _src, body}), do: max(dest + 1, instruction_peak(body))
  defp instruction_size({:test_or, dest, _src, body}), do: max(dest + 1, instruction_peak(body))

  # Stores, control flow, and debug annotations establish no fresh
  # destination register. Stores write through an existing table / upvalue
  # (the register they read was already counted by whatever wrote it);
  # returns, breaks, and gotos write no register; labels and source lines
  # are annotations. Reads of an existing register never raise the peak, so
  # all of these contribute nothing.
  defp instruction_size(:break), do: 0
  defp instruction_size({:goto, _label, _block_path}), do: 0
  defp instruction_size({:return, _base, _count}), do: 0
  defp instruction_size({:return_vararg}), do: 0
  defp instruction_size({:set_table, _table, _key, _value, _hint}), do: 0
  defp instruction_size({:set_field, _table, _name, _value, _hint}), do: 0
  defp instruction_size({:set_upvalue, _index, _source}), do: 0
  defp instruction_size({:set_open_upvalue, _reg, _source}), do: 0

  # `Lua.Compiler.Peephole` emits this: operand 1 is an *upvalue* index, not
  # a register, so it must not reach the default clause below.
  defp instruction_size({:set_field_upvalue, _index, _name, _value, _hint}), do: 0

  # Everything that reaches here is an ordinary value-producing opcode —
  # `{tag, dest, ...}` whose destination is operand 1. That is the rule for
  # every load / move / arithmetic / comparison / bitwise / table-read /
  # closure opcode, so it is the default rather than an enumerated allowlist:
  # a new opcode of that shape needs no change here. The clauses above carve
  # out the only exceptions — opcodes that write a range or a fixed offset
  # off a base, recurse into nested bodies, or write no register at all.
  #
  # This default cannot reintroduce the #312 undercount: every value-less
  # opcode whose operand 1 is a register index is listed above (a missing
  # one would only ever *over*-count by a slot — benign slack, never a
  # crash), and any instruction without an integer operand 1 falls through
  # to zero.
  defp instruction_size(instr) when is_tuple(instr) and tuple_size(instr) > 1 and is_integer(elem(instr, 1)) do
    elem(instr, 1) + 1
  end

  defp instruction_size(_instr), do: 0

  defp emit_source_line(%{meta: %{start: %{line: line}}}, ctx) when is_integer(line) do
    [Instruction.source_line(line, ctx.source)]
  end

  defp emit_source_line(_, _), do: []

  # The line of an expression which can raise: its operator, or the token which
  # makes it a call or an index.
  defp line_of(%{meta: %{metadata: %{at: line}}}), do: line
  defp line_of(%{meta: %{start: %{line: line}}}), do: line
  defp line_of(_node), do: nil

  # The part of a method call which looks the method up.
  defp method_name(%{meta: %{metadata: %{name_at: line} = metadata} = meta} = call) do
    %{call | meta: %{meta | metadata: %{metadata | at: line}}}
  end

  defp method_name(call), do: call

  # A runtime error names the line of the last `:source_line` before it. A
  # statement emits one, so only an instruction on some other line needs its
  # own: a statement which spans lines, or a condition. `ctx.line` is the line
  # in force, or nil after code which may or may not have run.
  defp at_line(node, ctx) do
    line = line_of(node)

    if is_nil(line) or line == ctx.line do
      {[], ctx}
    else
      {[Instruction.source_line(line, ctx.source)], %{ctx | line: line}}
    end
  end

  defp compute_line_range(%Block{stmts: stmts}) do
    lines =
      Enum.flat_map(stmts, fn
        %{meta: %{start: %{line: start_line}, stop: %{line: stop_line}}} ->
          [start_line, stop_line]

        %{meta: %{start: %{line: line}}} ->
          [line]

        _ ->
          []
      end)

    case lines do
      [] -> {1, 1}
      _ -> {Enum.min(lines), Enum.max(lines)}
    end
  end

  defp gen_statement(%Statement.Return{values: [%Expr.Vararg{}]}, ctx) do
    {[Instruction.return_vararg()], ctx}
  end

  defp gen_statement(%Statement.Return{values: [%Expr.Call{} = call]}, ctx) do
    # return f(...) — forward all results from the call
    {call_instructions, _result_reg, ctx} = gen_expr(call, ctx)
    call_instructions = patch_call_result_count(call_instructions, -1)
    {call_instructions, ctx}
  end

  defp gen_statement(%Statement.Return{values: [%Expr.MethodCall{} = call]}, ctx) do
    # return obj:method(...) — forward all results
    {call_instructions, _result_reg, ctx} = gen_expr(call, ctx)
    call_instructions = patch_call_result_count(call_instructions, -1)
    {call_instructions, ctx}
  end

  defp gen_statement(%Statement.Return{values: values}, ctx) do
    case values do
      [] ->
        # return with no values
        {[Instruction.return_instr(0, 0)], ctx}

      [value] ->
        # return single value
        {value_instructions, result_reg, ctx} = gen_expr(value, ctx)
        {[value_instructions, Instruction.return_instr(result_reg, 1)], ctx}

      [_, _ | _] = multiple ->
        # Check if last value is vararg - needs special handling
        {init_values, last_value} = Enum.split(multiple, -1)
        [last] = last_value

        case last do
          %Expr.Vararg{} when init_values != [] ->
            # return a, b, ... - load a,b then all varargs
            base_reg = ctx.next_reg

            {init_instructions, ctx} =
              init_values
              |> Enum.with_index()
              |> Enum.reduce({[], ctx}, fn {value, i}, {instructions, ctx} ->
                target_reg = base_reg + i
                # Ensure next_reg is past target so gen_expr doesn't overwrite previous results
                ctx = %{ctx | next_reg: max(ctx.next_reg, target_reg + 1)}
                {value_instructions, value_reg, ctx} = gen_expr(value, ctx)

                move =
                  if value_reg == target_reg do
                    []
                  else
                    [Instruction.move(target_reg, value_reg)]
                  end

                {[instructions, value_instructions, move], ctx}
              end)

            # Load all varargs starting after the init values
            vararg_base = base_reg + length(init_values)
            vararg_instruction = Instruction.vararg(vararg_base, 0)

            # Return with negative count: -(init_count + 1) to encode fixed + variable
            init_count = length(init_values)
            {[init_instructions, vararg_instruction, Instruction.return_instr(base_reg, -(init_count + 1))], ctx}

          call_expr when is_struct(call_expr, Expr.Call) or is_struct(call_expr, Expr.MethodCall) ->
            # return a, b, f() - load a,b then expand all results of f()
            base_reg = ctx.next_reg
            fixed_count = length(init_values)

            {init_instructions, ctx} =
              init_values
              |> Enum.with_index()
              |> Enum.reduce({[], ctx}, fn {value, i}, {instructions, ctx} ->
                target_reg = base_reg + i
                ctx = %{ctx | next_reg: max(ctx.next_reg, target_reg + 1)}
                {value_instructions, value_reg, ctx} = gen_expr(value, ctx)

                move =
                  if value_reg == target_reg do
                    []
                  else
                    [Instruction.move(target_reg, value_reg)]
                  end

                {[instructions, value_instructions, move], ctx}
              end)

            # Compile the tail call
            ctx = %{ctx | next_reg: base_reg + fixed_count}
            {call_instructions, _call_reg, ctx} = gen_expr(call_expr, ctx)
            call_instructions = patch_call_result_count(call_instructions, -2)

            # Return with {:multi_return, fixed_count} to indicate fixed + expanded results
            {[init_instructions, call_instructions, Instruction.return_instr(base_reg, {:multi_return, fixed_count})],
             ctx}

          _ ->
            # Normal multi-value return
            base_reg = ctx.next_reg

            {all_instructions, ctx} =
              multiple
              |> Enum.with_index()
              |> Enum.reduce({[], ctx}, fn {value, i}, {instructions, ctx} ->
                target_reg = base_reg + i
                # Ensure next_reg is past target so gen_expr doesn't overwrite previous results
                ctx = %{ctx | next_reg: max(ctx.next_reg, target_reg + 1)}
                {value_instructions, value_reg, ctx} = gen_expr(value, ctx)

                move =
                  if value_reg == target_reg do
                    []
                  else
                    [Instruction.move(target_reg, value_reg)]
                  end

                {[instructions, value_instructions, move], ctx}
              end)

            {[all_instructions, Instruction.return_instr(base_reg, length(multiple))], ctx}
        end
    end
  end

  defp gen_statement(%Statement.Assign{targets: targets, values: values}, ctx) do
    case {targets, values} do
      {[target], [value]} ->
        {value_instructions, value_reg, ctx} = gen_expr(value, ctx)

        {store_instructions, ctx} = gen_assign_target(target, value_reg, ctx)

        {[value_instructions, store_instructions], ctx}

      _ ->
        # Multi-assignment: a, b, c = x, y, z
        # Evaluate ALL right-hand values first into temp registers, then assign
        num_targets = length(targets)
        num_values = length(values)

        # Check if last value is a call or vararg (for multiple-return expansion)
        {init_values, last_value, last_kind} =
          if num_values > 0 do
            [last | _] = Enum.reverse(values)

            case last do
              %Expr.Call{} -> {Enum.slice(values, 0..-2//1), last, :call}
              %Expr.MethodCall{} -> {Enum.slice(values, 0..-2//1), last, :call}
              %Expr.Vararg{} -> {Enum.slice(values, 0..-2//1), last, :vararg}
              _ -> {values, nil, :none}
            end
          else
            {[], nil, :none}
          end

        # Evaluate init values into temp registers
        {init_instructions, init_regs, ctx} =
          Enum.reduce(init_values, {[], [], ctx}, fn value, {instructions, regs, ctx} ->
            {value_instructions, value_reg, ctx} = gen_expr(value, ctx)
            {[instructions, value_instructions], [value_reg | regs], ctx}
          end)

        init_regs = Enum.reverse(init_regs)
        init_count = length(init_regs)

        # If last value is a call or vararg, expand multiple returns
        {multi_instructions, multi_base, ctx} =
          case last_kind do
            :call ->
              needed = num_targets - length(init_values)
              {call_instr, call_reg, ctx} = gen_expr(last_value, ctx)

              call_instr = patch_call_result_count(call_instr, max(needed, 1))

              # Reserve register slots for all of the call's expanded
              # results so subsequent temp-register allocations (e.g.
              # `_ENV` loads when assigning to a free name) don't clobber
              # them. The call writes results into [call_reg, call_reg +
              # needed - 1].
              ctx = %{ctx | next_reg: max(ctx.next_reg, call_reg + max(needed, 1))}

              {call_instr, call_reg, ctx}

            :vararg ->
              # With the targets already covered by the earlier values there is
              # nothing to load: `...` has no effect to keep, and a count of
              # zero would mean "all of them".
              case num_targets - length(init_values) do
                needed when needed > 0 ->
                  vararg_base = ctx.next_reg
                  ctx = %{ctx | next_reg: vararg_base + needed}
                  {[Instruction.vararg(vararg_base, needed)], vararg_base, ctx}

                _ ->
                  {[], nil, ctx}
              end

            :none ->
              {[], nil, ctx}
          end

        # Build the list of value registers for each target
        value_regs =
          if num_targets <= init_count do
            Enum.take(init_regs, num_targets)
          else
            init_regs ++
              Enum.map(init_count..(num_targets - 1), fn i ->
                # Value comes from the multi-return call or vararg, if any
                if last_kind != :none, do: multi_base + i - init_count
              end)
          end

        {copy_instructions, value_regs, ctx} = copy_overwritten_values(targets, value_regs, ctx)

        {operand_instructions, targets, ctx} = evaluate_target_operands(targets, ctx)

        # Generate assignment instructions for each target
        {assign_instructions, ctx} =
          targets
          |> Enum.zip(value_regs)
          |> Enum.reduce({[], ctx}, fn {target, value_reg}, {instructions, ctx} ->
            if is_nil(value_reg) do
              # No value for this target — assign nil
              nil_reg = ctx.next_reg
              ctx = %{ctx | next_reg: nil_reg + 1}
              nil_instr = [Instruction.load_constant(nil_reg, nil)]
              {store_instr, ctx} = gen_assign_target(target, nil_reg, ctx)
              {[instructions, nil_instr, store_instr], ctx}
            else
              {store_instr, ctx} = gen_assign_target(target, value_reg, ctx)
              {[instructions, store_instr], ctx}
            end
          end)

        {[init_instructions, multi_instructions, copy_instructions, operand_instructions, assign_instructions], ctx}
    end
  end

  defp gen_statement(%Statement.Local{names: names, values: values} = local_stmt, ctx) do
    # Get per-statement register assignments from var_map
    reg_list = Map.get(ctx.scope.var_map, Scope.node_key(local_stmt), [])
    num_names = length(names)
    num_values = length(values)

    # Check if last value is a call or vararg (for multiple-return expansion)
    {init_values, last_value, last_kind} =
      if num_values > 0 do
        [last | _] = Enum.reverse(values)

        case last do
          %Expr.Call{} when num_names > num_values ->
            {Enum.slice(values, 0..-2//1), last, :call}

          %Expr.MethodCall{} when num_names > num_values ->
            {Enum.slice(values, 0..-2//1), last, :call}

          %Expr.Vararg{} when num_names > num_values ->
            {Enum.slice(values, 0..-2//1), last, :vararg}

          _ ->
            {values, nil, :none}
        end
      else
        {[], nil, :none}
      end

    # Generate code for init values
    {value_instructions, value_regs, ctx} =
      Enum.reduce(init_values, {[], [], ctx}, fn value, {instructions, regs, ctx} ->
        {new_instructions, reg, ctx} = gen_expr(value, ctx)
        {[instructions, new_instructions], [reg | regs], ctx}
      end)

    value_regs = Enum.reverse(value_regs)
    value_count = length(value_regs)

    # If last value is a call or vararg, generate it requesting multiple returns
    {multi_instructions, multi_base, ctx} =
      case last_kind do
        :call ->
          needed = num_names - length(init_values)
          {call_instr, call_reg, ctx} = gen_expr(last_value, ctx)

          call_instr = patch_call_result_count(call_instr, max(needed, 1))

          {call_instr, call_reg, ctx}

        :vararg ->
          needed = num_names - length(init_values)
          vararg_base = ctx.next_reg
          ctx = %{ctx | next_reg: vararg_base + needed}
          {[Instruction.vararg(vararg_base, needed)], vararg_base, ctx}

        :none ->
          {[], nil, ctx}
      end

    # Generate move instructions to copy values to their assigned registers
    move_instructions = gen_local_moves(names, reg_list, value_regs, value_count, last_kind, multi_base)

    {[value_instructions, multi_instructions, move_instructions], ctx}
  end

  defp gen_statement(
         %Statement.If{condition: condition, then_block: then_block, elseifs: elseifs, else_block: else_block},
         ctx
       ) do
    # Generate code for the condition
    {condition_instructions, cond_reg, ctx} = gen_expr(condition, ctx)

    # Generate code for the then block
    {then_instructions, ctx} = gen_block(then_block, ctx)
    then_instructions = append_block_close(then_instructions, then_block, ctx)

    # Generate code for elseifs and else by building nested if-else
    {else_instructions, ctx} = gen_elseifs_and_else(elseifs, else_block, ctx)

    # Create the test instruction
    test_instruction = Instruction.test(cond_reg, flatten(then_instructions), flatten(else_instructions))

    {[condition_instructions, test_instruction], ctx}
  end

  defp gen_statement(%Statement.While{condition: condition, body: body}, ctx) do
    # Generate code for the condition. It runs again after the body, so it says
    # where it is.
    {condition_instructions, cond_reg, ctx} = gen_expr(condition, %{ctx | line: nil})

    # Generate code for the body
    {body_instructions, ctx} = gen_block(body, ctx)
    body_instructions = append_block_close(body_instructions, body, ctx)

    # Create while loop instruction
    loop_instruction =
      Instruction.while_loop(flatten(condition_instructions), cond_reg, flatten(body_instructions))

    {append_block_close([loop_instruction], body, ctx), ctx}
  end

  defp gen_statement(%Statement.Repeat{body: body, condition: condition}, ctx) do
    # Generate code for the body
    {body_instructions, ctx} = gen_block(body, ctx)

    # Generate code for the condition
    {condition_instructions, cond_reg, ctx} = gen_expr(condition, %{ctx | line: nil})

    # The repeat-until condition is part of the body's scope (Lua 5.3 §3.3.4),
    # so it may read body locals; close the body's open-upvalue cells only
    # after the condition has run — i.e. at the tail of the condition body,
    # which executes on every iteration boundary and at loop exit.
    condition_instructions = append_block_close(condition_instructions, body, ctx)

    # Create repeat loop instruction
    loop_instruction =
      Instruction.repeat_loop(flatten(body_instructions), flatten(condition_instructions), cond_reg)

    {append_block_close([loop_instruction], body, ctx), ctx}
  end

  defp gen_statement(
         %Statement.ForNum{var: var, start: start_expr, limit: limit_expr, step: step_expr, body: body} = for_stmt,
         ctx
       ) do
    # Get the loop variable's register. Prefer the per-statement binding
    # captured during scope resolution so consecutive `for` loops with the
    # same variable name use distinct registers (issue #146).
    loop_var_reg =
      Map.get(ctx.scope.var_map, {:for_num_var_reg, Scope.node_key(for_stmt)}, ctx.scope.locals[var])

    # Allocate 3 internal registers for: counter, limit, step
    base = ctx.next_reg
    ctx = %{ctx | next_reg: ctx.next_reg + 3}

    # Generate code for start, limit, step
    {start_instructions, start_reg, ctx} = gen_expr(start_expr, ctx)
    {limit_instructions, limit_reg, ctx} = gen_expr(limit_expr, ctx)

    {step_instructions, step_reg, ctx} =
      if step_expr do
        gen_expr(step_expr, ctx)
      else
        # Default step is 1
        reg = ctx.next_reg
        ctx = %{ctx | next_reg: reg + 1}
        {[Instruction.load_constant(reg, 1)], reg, ctx}
      end

    # Move start/limit/step to internal registers
    init_instructions = [
      # internal counter = start
      Instruction.move(base, start_reg),
      # limit
      Instruction.move(base + 1, limit_reg),
      # step
      Instruction.move(base + 2, step_reg)
    ]

    # Generate body
    {body_instructions, ctx} = gen_block(body, ctx)
    body_instructions = append_block_close(body_instructions, body, ctx)

    # Create numeric for instruction
    # The VM will handle: copying base to loop_var_reg, incrementing, checking limit
    loop_instruction = Instruction.numeric_for(base, loop_var_reg, flatten(body_instructions))

    {[
       start_instructions,
       limit_instructions,
       step_instructions,
       init_instructions,
       loop_instruction,
       Instruction.close_upvalues(loop_var_reg)
     ], ctx}
  end

  defp gen_statement(%Statement.ForIn{vars: vars, iterators: iterators, body: body} = for_stmt, ctx) do
    # Look up loop variable registers from scope. Prefer the per-statement
    # bindings captured during scope resolution so consecutive `for` loops
    # with the same variable names use distinct registers (issue #146).
    var_regs =
      Map.get(
        ctx.scope.var_map,
        {:for_in_var_regs, Scope.node_key(for_stmt)},
        Enum.map(vars, fn name -> ctx.scope.locals[name] end)
      )

    # Allocate 3 internal registers for: iterator function, invariant state, control variable
    base = ctx.next_reg
    ctx = %{ctx | next_reg: base + 3}

    # Evaluate the explist and adjust it to exactly three values (Lua 5.3
    # §3.3.5): the iterator function, the invariant state and the control value.
    {iter_instructions, ctx} = gen_for_in_explist(iterators, base, ctx)

    # Generate body
    {body_instructions, ctx} = gen_block(body, ctx)
    body_instructions = append_block_close(body_instructions, body, ctx)

    # Emit generic_for instruction with var_regs as a list of register indices
    loop_instruction = Instruction.generic_for(base, var_regs, flatten(body_instructions))

    {[iter_instructions, loop_instruction, Instruction.close_upvalues(hd(var_regs))], ctx}
  end

  defp gen_statement(%Statement.CallStmt{call: call}, ctx) do
    # Compile the call expression, but discard the result (0 result count)
    {call_instructions, _result_reg, ctx} = gen_expr(call, ctx)

    # Patch the last instruction to request 0 results
    call_instructions = patch_call_result_count(call_instructions, 0)

    {call_instructions, ctx}
  end

  # FuncDecl: function name(params) body end
  defp gen_statement(%Statement.FuncDecl{name: name} = decl, ctx) do
    {closure_instructions, closure_reg, ctx} = gen_closure_from_node(decl, ctx)

    case name do
      [_single_name] ->
        # Per Lua 5.3: `function name(...) end` is sugar for `name = function(...) end`.
        # Use the var_map entry resolved by scope analysis.
        {store_instructions, ctx} =
          case Map.get(ctx.scope.var_map, {:func_decl_target, Scope.node_key(decl)}) do
            {:register, local_reg} ->
              instrs = if local_reg == closure_reg, do: [], else: [Instruction.move(local_reg, closure_reg)]
              {instrs, ctx}

            {:captured_local, local_reg} ->
              # Write the register as well: set_open_upvalue is a no-op until a
              # cell exists, and a later closure captures the register's value.
              instrs =
                if local_reg == closure_reg do
                  [Instruction.set_open_upvalue(local_reg, closure_reg)]
                else
                  [
                    Instruction.move(local_reg, closure_reg),
                    Instruction.set_open_upvalue(local_reg, closure_reg)
                  ]
                end

              {instrs, ctx}

            {:upvalue, index} ->
              {[Instruction.set_upvalue(index, closure_reg)], ctx}

            {:env_field, env_ref, fname} ->
              gen_env_field_set(env_ref, fname, closure_reg, ctx)

            nil ->
              # Should never happen after scope analysis (single-name FuncDecl
              # always populates the `{:func_decl_target, _}` entry).
              raise "codegen: missing var_map entry for FuncDecl target #{inspect(name)}"
          end

        {[closure_instructions, store_instructions], ctx}

      [_first | rest] ->
        # Dotted name: load the head value via the var_map entry resolved
        # by scope analysis, then walk the field chain and set the leaf.
        {get_instructions, table_reg, ctx} = gen_func_decl_head(decl, ctx)

        {final_instructions, final_table_reg, ctx} =
          Enum.reduce(Enum.slice(rest, 0..-2//1), {get_instructions, table_reg, ctx}, fn field, {instrs, reg, ctx} ->
            field_reg = ctx.next_reg
            ctx = %{ctx | next_reg: field_reg + 1}
            {[instrs, Instruction.get_field(field_reg, reg, field)], field_reg, ctx}
          end)

        last_field = List.last(rest)

        {[closure_instructions, final_instructions, Instruction.set_field(final_table_reg, last_field, closure_reg)], ctx}
    end
  end

  # LocalFunc: local function name(params) body end
  defp gen_statement(%Statement.LocalFunc{name: name} = local_func, ctx) do
    # Generate closure for the function
    {closure_instructions, closure_reg, ctx} = gen_closure_from_node(local_func, ctx)

    # Get the local variable's register from var_map (per-statement, handles redefinitions)
    dest_reg = Map.get(ctx.scope.var_map, {:local_func_reg, Scope.node_key(local_func)}, ctx.scope.locals[name])

    # Move closure to the local's register
    move_instructions =
      if closure_reg == dest_reg do
        []
      else
        [Instruction.move(dest_reg, closure_reg)]
      end

    # If this local function captures itself (recursive local function),
    # update the open upvalue cell so the closure can reference its final value.
    # The cell is created by the closure instruction above (executor.ex closure
    # handler creates a cell on capture). We must NOT emit set_open_upvalue
    # based on whether the name is captured by *any* sibling/descendant
    # closure -- those closures will create their own cells later when they
    # run, reading the current register value at that point.
    update_upvalue =
      if captures_self?(local_func, name, ctx) do
        [Instruction.set_open_upvalue(dest_reg, closure_reg)]
      else
        []
      end

    {[closure_instructions, move_instructions, update_upvalue], ctx}
  end

  # Do: do...end block
  defp gen_statement(%Statement.Do{body: body} = do_stmt, ctx) do
    {body_instructions, ctx} = gen_block(body, ctx)

    # Close any open-upvalue cells over registers the block's locals occupied
    # before the slots are reused by the next statement (Lua 5.3 §3.4.10).
    # The threshold is the `next_register` watermark stashed by scope analysis
    # at block entry; emitting unconditionally is cheap — the executor's
    # close helper short-circuits when `open_upvalues` is empty, which is the
    # overwhelming common case.
    threshold = Map.fetch!(ctx.scope.var_map, {:do_close_threshold, Scope.node_key(do_stmt)})
    {[body_instructions, Instruction.close_upvalues(threshold)], ctx}
  end

  # Break statement
  defp gen_statement(%Statement.Break{}, ctx) do
    {[Instruction.break_instr()], ctx}
  end

  # Goto statement
  #
  # Carries the lexical block path recorded by scope resolution so goto
  # resolution (both engines) can bind the goto only to a label visible from
  # its own block or an enclosing one, never a nested or sibling block
  # (Lua 5.3 §3.3.4).
  defp gen_statement(%Statement.Goto{label: label} = goto, ctx) do
    block_path = Map.fetch!(ctx.scope.var_map, {:goto_block, Scope.node_key(goto)})
    {[{:goto, label, block_path}], ctx}
  end

  # Label statement
  #
  # The label carries the live-local register level recorded by scope
  # resolution (`next_register` counts locals only, excluding temps) so a
  # `goto` targeting it knows the close threshold: jumping to the label closes
  # any open upvalue cell for a local allocated beyond this level (a local
  # declared deeper in the block being re-entered or exited). See
  # `Lua.Compiler.GotoResolution`.
  defp gen_statement(%Statement.Label{name: name} = label, ctx) do
    level = Map.fetch!(ctx.scope.var_map, {:label_level, Scope.node_key(label)})
    block_path = Map.fetch!(ctx.scope.var_map, {:label_block, Scope.node_key(label)})
    {[{:label, name, level, block_path}], ctx}
  end

  # Stub for other statements
  defp gen_statement(_stmt, ctx), do: {[], ctx}

  # Adjusts a generic `for` explist to three values in base, base+1, base+2
  # (Lua 5.3 §3.3.5): extra expressions are evaluated and dropped, missing
  # values are nil. Only a bare call or `...` in last position expands to
  # several values; a parenthesised call is one value (§3.4.11).
  defp gen_for_in_explist(iterators, base, ctx) do
    last_index = length(iterators) - 1

    {instructions, filled, ctx} =
      iterators
      |> Enum.with_index()
      |> Enum.reduce({[], 0, ctx}, fn {expr, index}, {acc, filled, ctx} ->
        {instrs, count, ctx} = gen_for_in_value(expr, index, index == last_index, base, ctx)
        {[acc, instrs], max(filled, index + count), ctx}
      end)

    padding = for slot <- filled..2//1, do: Instruction.load_constant(base + slot, nil)
    {[instructions, padding], ctx}
  end

  # Returns the instructions, how many slots from `index` they filled, and ctx.
  defp gen_for_in_value(%Expr.Vararg{}, index, true, base, ctx) when index < 3 do
    wanted = 3 - index
    vararg_base = ctx.next_reg
    ctx = %{ctx | next_reg: vararg_base + wanted}

    {[Instruction.vararg(vararg_base, wanted) | gen_for_in_moves(vararg_base, base + index, wanted)], wanted, ctx}
  end

  defp gen_for_in_value(%call{} = expr, index, true, base, ctx) when index < 3 and call in [Expr.Call, Expr.MethodCall] do
    wanted = 3 - index
    {instrs, reg, ctx} = gen_expr(expr, ctx)

    # A call leaves its results from `reg`, the register it was called in.
    instrs = patch_call_result_count(instrs, wanted)
    {[instrs, gen_for_in_moves(reg, base + index, wanted)], wanted, ctx}
  end

  defp gen_for_in_value(expr, index, _last?, base, ctx) do
    {instrs, reg, ctx} = gen_expr(expr, ctx)

    if index < 3 do
      {[instrs, gen_for_in_moves(reg, base + index, 1)], 1, ctx}
    else
      {instrs, 0, ctx}
    end
  end

  defp gen_for_in_moves(source, dest, count) do
    for j <- 0..(count - 1)//1, source + j != dest + j, do: Instruction.move(dest + j, source + j)
  end

  # Append a `:close_upvalues` to a control-flow block's instruction list so
  # any open-upvalue cell over a register the block's locals occupied is
  # detached when the block exits (Lua 5.3 §3.4.10). The threshold is the
  # pre-block `next_register` watermark stashed by scope analysis under
  # `{:block_close_threshold, block}`; registers below it belong to
  # enclosing scopes and are left intact. Emitting unconditionally is cheap —
  # the executor's close helper short-circuits when `open_upvalues` is empty.
  #
  # If/elseif/else branches, while/repeat bodies, and for bodies all key on
  # the block's node id. A loop body runs this close at its tail, so cells
  # persist within an iteration and close between iterations.
  #
  # The tail is not the only way out of a loop: `break` skips it, and it
  # leaves a `for` loop's own variables open because the engines close those
  # when the next iteration starts. Every loop instruction is therefore
  # followed by a close as well. Both engines resume there after a normal exit
  # and after `break`, so it covers each. (`goto` closes to its label's level
  # and `return` drops the frame's cells.)
  defp append_block_close(instructions, block, ctx) do
    case Map.fetch(ctx.scope.var_map, {:block_close_threshold, Scope.node_key(block)}) do
      {:ok, threshold} -> [instructions, Instruction.close_upvalues(threshold)]
      :error -> instructions
    end
  end

  # Emit instructions that load the head value of a multi-name FuncDecl
  # (`function a.b.c(...)`) into a register, using the var_map entry
  # populated by scope analysis. Mirrors the four cases of `gen_expr` on
  # `%Expr.Var{}` — local register, captured-local cell, parent upvalue,
  # or free name read through `_ENV`.
  defp gen_func_decl_head(decl, ctx) do
    case Map.get(ctx.scope.var_map, {:func_decl_head, Scope.node_key(decl)}) do
      {:register, reg} ->
        {[], reg, ctx}

      {:captured_local, reg} ->
        dest = ctx.next_reg
        ctx = %{ctx | next_reg: dest + 1}
        {[Instruction.get_open_upvalue(dest, reg)], dest, ctx}

      {:upvalue, index} ->
        dest = ctx.next_reg
        ctx = %{ctx | next_reg: dest + 1}
        {[Instruction.get_upvalue(dest, index)], dest, ctx}

      {:env_field, env_ref, name} ->
        gen_env_field_get(env_ref, name, ctx)

      nil ->
        raise "codegen: missing var_map entry for FuncDecl head #{inspect(decl.name)}"
    end
  end

  # Lua 5.3 §3.3.3: every value is evaluated before any assignment. A value
  # that names a plain local stays in that local's register, so if an earlier
  # target in the list writes the same local, the later store would read the
  # new value (`a, b = b, a`). Copy such values to a fresh register before
  # the first store.
  defp copy_overwritten_values(targets, value_regs, ctx) do
    {copies, regs, ctx, _written} =
      targets
      |> Enum.zip(value_regs)
      |> Enum.reduce({[], [], ctx, MapSet.new()}, fn {target, value_reg}, {copies, regs, ctx, written} ->
        {copies, value_reg, ctx} =
          if MapSet.member?(written, value_reg) do
            temp = ctx.next_reg
            {[Instruction.move(temp, value_reg) | copies], temp, %{ctx | next_reg: temp + 1}}
          else
            {copies, value_reg, ctx}
          end

        written = Enum.reduce(local_target_regs(target, ctx), written, &MapSet.put(&2, &1))
        {copies, [value_reg | regs], ctx, written}
      end)

    {Enum.reverse(copies), Enum.reverse(regs), ctx}
  end

  defp local_target_regs(%Expr.Var{} = target, ctx) do
    case Map.get(ctx.scope.var_map, Scope.node_key(target)) do
      {:register, reg} -> [reg]
      {:captured_local, reg} -> [reg]
      _ -> []
    end
  end

  defp local_target_regs(_target, _ctx), do: []

  # Lua 5.3 §3.3.3: the table and key expressions of an indexed target are
  # evaluated before any assignment. They are otherwise worked out when the
  # target is stored, after the targets before it were written, so
  # `i, a[i] = i+1, 20` would write `a[i]` with the new `i`. An operand that
  # an earlier target of the same statement could change is evaluated here
  # into registers no store writes, and the store reads those. Operands that
  # no earlier target can change, which is the usual case (`t[i], t[j] =
  # t[j], t[i]`, `a.x, a.y = 1, 2`), are left to the store and compile as
  # before. Targets are still stored left to right.
  defp evaluate_target_operands(targets, ctx) do
    # Operands are evaluated left to right, so once a target needs its
    # operands evaluated early, the indexed targets before it are evaluated
    # early too, or a call in a key would run out of order.
    {_earlier, needed} =
      targets
      |> Enum.with_index(1)
      |> Enum.reduce({new_earlier(), 0}, fn {target, position}, {earlier, needed} ->
        needed = if operands_changed?(target, earlier, ctx), do: position, else: needed
        {note_target(earlier, target, ctx), needed}
      end)

    {instructions, targets, ctx, _earlier} =
      targets
      |> Enum.with_index(1)
      |> Enum.reduce({[], [], ctx, new_earlier()}, fn {target, position}, {instructions, acc, ctx, earlier} ->
        {target_instructions, evaluated, ctx} =
          evaluate_target_operand(target, position <= needed, earlier, ctx)

        {[target_instructions | instructions], [evaluated | acc], ctx, note_target(earlier, target, ctx)}
      end)

    {Enum.reverse(instructions), Enum.reverse(targets), ctx}
  end

  # The scope entries of the targets seen so far, the registers and global
  # names among them, and what else they can change.
  defp new_earlier do
    %{vars: MapSet.new(), registers: MapSet.new(), globals: MapSet.new(), tables?: false, env?: false, any?: false}
  end

  defp operands_changed?(%Expr.Property{table: table}, earlier, ctx), do: changed_by_earlier?(table, earlier, ctx)

  defp operands_changed?(%Expr.Index{table: table, key: key}, earlier, ctx),
    do: changed_by_earlier?(table, earlier, ctx) or changed_by_earlier?(key, earlier, ctx)

  defp operands_changed?(_target, _earlier, _ctx), do: false

  defp evaluate_target_operand(%Expr.Property{table: table_expr} = target, true, earlier, ctx) do
    hint = name_hint(table_expr, ctx)
    {instructions, table_reg, ctx} = gen_stable_operand(table_expr, earlier, ctx)
    {instructions, {:evaluated, target, table_reg, nil, hint}, ctx}
  end

  defp evaluate_target_operand(%Expr.Index{table: table_expr, key: key_expr} = target, true, earlier, ctx) do
    hint = name_hint(table_expr, ctx)
    {table_instructions, table_reg, ctx} = gen_stable_operand(table_expr, earlier, ctx)
    {key_instructions, key_reg, ctx} = gen_stable_operand(key_expr, earlier, ctx)
    {[table_instructions, key_instructions], {:evaluated, target, table_reg, key_reg, hint}, ctx}
  end

  defp evaluate_target_operand(target, _early?, _earlier, ctx), do: {[], target, ctx}

  # Evaluate an operand so that its register is not a local that an earlier
  # target writes. A plain local is read in place, so copy it.
  defp gen_stable_operand(expr, earlier, ctx) do
    first_free = ctx.next_reg
    {instructions, reg, ctx} = gen_expr(expr, ctx)

    if reg < first_free and MapSet.member?(earlier.registers, reg) do
      temp = ctx.next_reg
      {[instructions, Instruction.move(temp, reg)], temp, %{ctx | next_reg: temp + 1}}
    else
      {instructions, reg, ctx}
    end
  end

  # What the targets before this one can change: the variables they assign
  # (as scope resolved them), whether any stores into a table, and whether
  # any assigns `_ENV`.
  defp note_target(earlier, %Expr.Var{name: name} = target, ctx) do
    entry = Map.get(ctx.scope.var_map, Scope.node_key(target))
    earlier = %{earlier | vars: MapSet.put(earlier.vars, entry), env?: earlier.env? or name == "_ENV", any?: true}

    case entry do
      {kind, reg} when kind in [:register, :captured_local] ->
        %{earlier | registers: MapSet.put(earlier.registers, reg)}

      {:env_field, _env_ref, global} ->
        %{earlier | globals: MapSet.put(earlier.globals, global)}

      _ ->
        earlier
    end
  end

  defp note_target(earlier, _target, _ctx), do: %{earlier | tables?: true, any?: true}

  # An operand is unchanged by earlier targets when it is a constant, or a
  # variable none of them assigns. A global is also changed by a store into a
  # table (`_G.x`) and by assigning `_ENV`. Anything else (a call, an index,
  # an operator, which may run a metamethod) is evaluated early whenever an
  # earlier target exists.
  # The first target has nothing before it.
  defp changed_by_earlier?(_expr, %{any?: false}, _ctx), do: false
  defp changed_by_earlier?(%Expr.Number{}, _earlier, _ctx), do: false
  defp changed_by_earlier?(%Expr.String{}, _earlier, _ctx), do: false
  defp changed_by_earlier?(%Expr.Bool{}, _earlier, _ctx), do: false
  defp changed_by_earlier?(%Expr.Nil{}, _earlier, _ctx), do: false

  defp changed_by_earlier?(%Expr.Var{} = var, earlier, ctx) do
    case Map.get(ctx.scope.var_map, Scope.node_key(var)) do
      {:env_field, _env_ref, name} ->
        earlier.tables? or earlier.env? or MapSet.member?(earlier.globals, name)

      entry ->
        MapSet.member?(earlier.vars, entry)
    end
  end

  defp changed_by_earlier?(_expr, _earlier, _ctx), do: true

  # Helpers for assignment target code generation
  defp gen_assign_target({:evaluated, %Expr.Property{field: field} = node, table_reg, nil, hint}, value_reg, ctx) do
    {line_instructions, ctx} = at_line(node, ctx)
    {[line_instructions, Instruction.set_field(table_reg, field, value_reg, hint)], ctx}
  end

  defp gen_assign_target({:evaluated, %Expr.Index{} = node, table_reg, key_reg, hint}, value_reg, ctx) do
    {line_instructions, ctx} = at_line(node, ctx)
    {[line_instructions, Instruction.set_table(table_reg, key_reg, value_reg, hint)], ctx}
  end

  defp gen_assign_target(%Expr.Var{} = target_var, value_reg, ctx) do
    case Map.get(ctx.scope.var_map, Scope.node_key(target_var)) do
      {:register, local_reg} ->
        instrs = if local_reg == value_reg, do: [], else: [Instruction.move(local_reg, value_reg)]
        {instrs, ctx}

      {:captured_local, local_reg} ->
        # Update both the register and any existing cell. The register is
        # the source of truth before a closure has captured the local
        # (set_open_upvalue is a no-op until a cell exists, per
        # executor.ex). Emitting the move first ensures pre-capture writes
        # are observed by the cell once a closure later captures this slot.
        instrs =
          if local_reg == value_reg do
            [Instruction.set_open_upvalue(local_reg, value_reg)]
          else
            [
              Instruction.move(local_reg, value_reg),
              Instruction.set_open_upvalue(local_reg, value_reg)
            ]
          end

        {instrs, ctx}

      {:upvalue, index} ->
        {[Instruction.set_upvalue(index, value_reg)], ctx}

      {:env_field, env_ref, name} ->
        {line_instructions, ctx} = at_line(target_var, ctx)
        {instructions, ctx} = gen_env_field_set(env_ref, name, value_reg, ctx)
        {[line_instructions, instructions], ctx}

      nil ->
        # Should never happen after scope analysis.
        raise "codegen: missing var_map entry for assign target #{inspect(target_var.name)}"
    end
  end

  defp gen_assign_target(%Expr.Property{table: table_expr, field: field} = node, value_reg, ctx) do
    hint = name_hint(table_expr, ctx)
    {table_instructions, table_reg, ctx} = gen_expr(table_expr, ctx)
    {line_instructions, ctx} = at_line(node, ctx)
    {[table_instructions, line_instructions, Instruction.set_field(table_reg, field, value_reg, hint)], ctx}
  end

  defp gen_assign_target(%Expr.Index{table: table_expr, key: key_expr} = node, value_reg, ctx) do
    hint = name_hint(table_expr, ctx)
    {table_instructions, table_reg, ctx} = gen_expr(table_expr, ctx)
    {key_instructions, key_reg, ctx} = gen_expr(key_expr, ctx)

    {line_instructions, ctx} = at_line(node, ctx)
    set_table = Instruction.set_table(table_reg, key_reg, value_reg, hint)

    {[table_instructions, key_instructions, line_instructions, set_table], ctx}
  end

  # Helper functions for if statement code generation
  defp gen_elseifs_and_else([], nil, ctx) do
    # No elseifs, no else - empty else branch
    {[], ctx}
  end

  defp gen_elseifs_and_else([], else_block, ctx) do
    # No elseifs, just else block
    {else_instructions, ctx} = gen_block(else_block, ctx)
    {append_block_close(else_instructions, else_block, ctx), ctx}
  end

  defp gen_elseifs_and_else([{elseif_cond, elseif_block} | rest_elseifs], else_block, ctx) do
    # Generate condition for this elseif
    {condition_instructions, cond_reg, ctx} = gen_expr(elseif_cond, %{ctx | line: nil})

    # Generate body for this elseif
    {then_instructions, ctx} = gen_block(elseif_block, ctx)
    then_instructions = append_block_close(then_instructions, elseif_block, ctx)

    # Generate remaining elseifs and else
    {else_instructions, ctx} = gen_elseifs_and_else(rest_elseifs, else_block, ctx)

    # Create nested test instruction
    test_instruction = Instruction.test(cond_reg, flatten(then_instructions), flatten(else_instructions))

    {[condition_instructions, test_instruction], ctx}
  end

  # Generate code for an expression, returning {instructions, result_register, context}
  defp gen_expr(%Expr.Number{value: n}, ctx) do
    reg = ctx.next_reg
    ctx = %{ctx | next_reg: reg + 1}
    {[Instruction.load_constant(reg, n)], reg, ctx}
  end

  defp gen_expr(%Expr.String{value: s}, ctx) do
    reg = ctx.next_reg
    ctx = %{ctx | next_reg: reg + 1}
    {[Instruction.load_constant(reg, s)], reg, ctx}
  end

  defp gen_expr(%Expr.Bool{value: b}, ctx) do
    reg = ctx.next_reg
    ctx = %{ctx | next_reg: reg + 1}
    {[Instruction.load_boolean(reg, b)], reg, ctx}
  end

  defp gen_expr(%Expr.Nil{}, ctx) do
    reg = ctx.next_reg
    ctx = %{ctx | next_reg: reg + 1}
    {[Instruction.load_constant(reg, nil)], reg, ctx}
  end

  defp gen_expr(%Expr.BinOp{} = binop, ctx), do: gen_binop(binop, ctx)

  defp gen_expr(%Expr.UnOp{op: op, operand: operand} = unop, ctx) do
    hint = name_hint(operand, ctx)

    # Generate code for operand
    {operand_instructions, operand_reg, ctx} = gen_expr(operand, ctx)

    # Allocate destination register
    dest_reg = ctx.next_reg
    ctx = %{ctx | next_reg: dest_reg + 1}

    # Generate the operation instruction
    {line_instructions, ctx} = if op == :not, do: {[], ctx}, else: at_line(unop, ctx)

    operation_instruction =
      case op do
        :neg -> Instruction.negate(dest_reg, operand_reg, hint)
        :not -> Instruction.logical_not(dest_reg, operand_reg)
        :len -> Instruction.length(dest_reg, operand_reg)
        :bnot -> Instruction.bitwise_not(dest_reg, operand_reg, hint)
      end

    {[operand_instructions, line_instructions, operation_instruction], dest_reg, ctx}
  end

  defp gen_expr(%Expr.Var{} = var, ctx) do
    # Look up variable classification from scope
    case Map.get(ctx.scope.var_map, Scope.node_key(var)) do
      {:register, reg} ->
        # Local variable - already in a register, just return it
        {[], reg, ctx}

      {:captured_local, reg} ->
        # Local captured by a closure - read from open upvalue cell
        dest = ctx.next_reg
        ctx = %{ctx | next_reg: dest + 1}
        {[Instruction.get_open_upvalue(dest, reg)], dest, ctx}

      {:upvalue, index} ->
        # Upvalue - load from upvalue list
        reg = ctx.next_reg
        ctx = %{ctx | next_reg: reg + 1}
        {[Instruction.get_upvalue(reg, index)], reg, ctx}

      {:env_field, env_ref, name} ->
        # Free name -> _ENV.name (Plan A16: Lua 5.3 _ENV semantics).
        {line_instructions, ctx} = at_line(var, ctx)
        {instructions, reg, ctx} = gen_env_field_get(env_ref, name, ctx)
        {[line_instructions, instructions], reg, ctx}

      nil ->
        # Variable not in scope (shouldn't happen after scope resolution)
        reg = ctx.next_reg
        ctx = %{ctx | next_reg: reg + 1}
        {[Instruction.load_constant(reg, nil)], reg, ctx}
    end
  end

  defp gen_expr(%Expr.Function{} = func, ctx) do
    gen_closure_from_node(func, ctx)
  end

  defp gen_expr(%Expr.Call{func: func_expr, args: args} = call, ctx) do
    # Allocate base register for the call
    base_reg = ctx.next_reg

    # Classify the callee expression so the executor can name it in
    # "attempt to call a nil value (global 'foo')"-style runtime errors.
    name_hint = name_hint(func_expr, ctx)

    # Generate code for the function expression
    {function_instructions, func_reg, ctx} = gen_expr(func_expr, ctx)

    # Move function to base register if needed
    move_function =
      if func_reg == base_reg do
        []
      else
        [Instruction.move(base_reg, func_reg)]
      end

    # Record the peak before resetting next_reg — `func_expr` may have
    # used temp registers above `base_reg + 1` to load the callee
    # (e.g. `_ENV.string.upper` chains through two `:get_field`
    # opcodes). Without this, those high-water register indices are
    # invisible to `max_registers` and downstream executors have to
    # over-size their register tuples to compensate.
    ctx = record_peak(ctx)
    ctx = %{ctx | next_reg: base_reg + 1}

    # Check what the last argument is — determines calling convention
    last_arg_type =
      case args do
        [] ->
          :normal

        _ ->
          case List.last(args) do
            %Expr.Vararg{} -> :vararg
            %Expr.Call{} -> :multi_call
            %Expr.MethodCall{} -> :multi_call
            _ -> :normal
          end
      end

    {instructions, ctx} =
      case last_arg_type do
        :vararg ->
          # f(a, b, ...) - load a, b then all varargs
          init_args = Enum.slice(args, 0..-2//1)
          arg_count = length(init_args)
          ctx = %{ctx | next_reg: base_reg + 1 + arg_count}

          {arg_instructions, arg_regs, ctx} =
            gen_args(init_args, ctx)

          move_instructions = gen_move_args(arg_regs, base_reg + 1)

          vararg_base = base_reg + 1 + arg_count
          vararg_instruction = Instruction.vararg(vararg_base, 0)
          call_instruction = Instruction.call(base_reg, -(arg_count + 1), 1, name_hint)
          {line_instructions, ctx} = at_line(call, ctx)

          {[
             [
               function_instructions,
               move_function,
               arg_instructions,
               move_instructions,
               vararg_instruction,
               line_instructions
             ],
             call_instruction
           ], ctx}

        :multi_call ->
          # f(a, b, g()) - load a, b then expand all results of g()
          init_args = Enum.slice(args, 0..-2//1)
          last_call = List.last(args)
          fixed_count = length(init_args)

          ctx = %{ctx | next_reg: base_reg + 1 + fixed_count}

          {arg_instructions, arg_regs, ctx} =
            gen_args(init_args, ctx)

          move_instructions = gen_move_args(arg_regs, base_reg + 1)

          # Ensure next_reg is positioned for the inner call
          ctx = %{ctx | next_reg: base_reg + 1 + fixed_count}

          # Compile the inner call — its results will be placed at base+1+fixed_count
          {inner_call_instructions, _inner_base, ctx} = gen_expr(last_call, ctx)

          # Patch the inner call's result_count to -2 (expand all results)
          inner_call_instructions = patch_call_result_count(inner_call_instructions, -2)

          # Outer call uses {:multi, fixed_count} to collect fixed + expanded args
          call_instruction = Instruction.call(base_reg, {:multi, fixed_count}, 1, name_hint)
          {line_instructions, ctx} = at_line(call, ctx)

          {[
             [
               function_instructions,
               move_function,
               arg_instructions,
               move_instructions,
               inner_call_instructions,
               line_instructions
             ],
             call_instruction
           ], ctx}

        :normal ->
          # Normal function call
          arg_count = length(args)
          ctx = %{ctx | next_reg: base_reg + 1 + arg_count}

          {arg_instructions, arg_regs, ctx} =
            gen_args(args, ctx)

          move_instructions = gen_move_args(arg_regs, base_reg + 1)

          call_instruction = Instruction.call(base_reg, arg_count, 1, name_hint)
          {line_instructions, ctx} = at_line(call, ctx)

          {[
             [function_instructions, move_function, arg_instructions, move_instructions, line_instructions],
             call_instruction
           ], ctx}
      end

    # A single-result call leaves its result in `base_reg`; the callee,
    # argument, and vararg temp registers above it are dead. Record the
    # peak so `max_registers` still covers that transient spread (the
    # `instruction_size` backstop scans the emitted writes regardless),
    # then reclaim everything above the result so sibling subexpressions
    # — e.g. the second call in `fib(n-1) + fib(n-2)` — reuse the same
    # registers instead of stacking fresh ones on top.
    ctx = record_peak(ctx)
    ctx = %{ctx | next_reg: base_reg + 1}

    {instructions, base_reg, ctx}
  end

  # Fields are evaluated in the order written. A named or keyed field is stored
  # at once; positional values wait in registers and are stored
  # `Limits.constructor_batch/0` at a time, as PUC-Lua does. So when both write
  # one key, the positional value wins unless its group was stored before the
  # keyed field was reached. A register per value for the whole constructor would
  # make the register tuple as long as it is, and each write copies that tuple.
  defp gen_expr(%Expr.Table{fields: fields}, ctx) do
    dest = ctx.next_reg
    start_reg = dest + 1
    ctx = %{ctx | next_reg: start_reg}

    array_hint = Enum.count(fields, &match?({:list, _}, &1))
    hash_hint = length(fields) - array_hint

    new_table_instruction = Instruction.new_table(dest, array_hint, hash_hint)

    # A call or `...` gives all its values only as the last field of all.
    {fields, tail} =
      case Enum.split(fields, -1) do
        {init, [{:list, %struct{} = last}]} when struct in [Expr.Vararg, Expr.Call, Expr.MethodCall] -> {init, last}
        _ -> {fields, nil}
      end

    groups = constructor_groups(fields)

    # A trailing `...` or call is stored together with the last group.
    {groups, last_group} =
      case {tail, Enum.split(groups, -1)} do
        {nil, _} -> {groups, []}
        {_, {full, [last]}} -> {full, last}
        {_, {[], []}} -> {[], []}
      end

    {chunks, {offset, ctx}} =
      Enum.map_reduce(groups, {0, ctx}, fn group, {offset, ctx} ->
        {instructions, count, ctx} = gen_constructor_group(group, dest, start_reg, ctx)

        set_list =
          if count == 0, do: [], else: Instruction.set_list(dest, start_reg, count, offset)

        {[instructions, set_list], {offset + count, ctx}}
      end)

    {tail_chunk, ctx} = gen_constructor_tail(tail, last_group, dest, start_reg, offset, ctx)

    {[new_table_instruction, chunks, tail_chunk], dest, %{record_peak(ctx) | next_reg: start_reg}}
  end

  defp gen_expr(%Expr.Property{table: table_expr, field: field} = node, ctx) do
    hint = name_hint(table_expr, ctx)
    {table_instructions, table_reg, ctx} = gen_expr(table_expr, ctx)
    dest = ctx.next_reg
    ctx = %{ctx | next_reg: dest + 1}
    {line_instructions, ctx} = at_line(node, ctx)

    {[table_instructions, line_instructions, Instruction.get_field(dest, table_reg, field, hint)], dest, ctx}
  end

  defp gen_expr(%Expr.Index{table: table_expr, key: key_expr} = node, ctx) do
    hint = name_hint(table_expr, ctx)
    {table_instructions, table_reg, ctx} = gen_expr(table_expr, ctx)
    {key_instructions, key_reg, ctx} = gen_expr(key_expr, ctx)
    dest = ctx.next_reg
    ctx = %{ctx | next_reg: dest + 1}

    {line_instructions, ctx} = at_line(node, ctx)
    get_table = Instruction.get_table(dest, table_reg, key_reg, hint)

    {[table_instructions, key_instructions, line_instructions, get_table], dest, ctx}
  end

  defp gen_expr(%Expr.MethodCall{object: obj_expr, method: method, args: args} = method_call, ctx) do
    # Method call: obj:method(a, b)
    # Layout: R[base] = obj["method"], R[base+1] = obj (self), R[base+2..] = args
    base_reg = ctx.next_reg

    # Hint for "attempt to index a nil value (...)" if `obj` is nil/non-table.
    obj_hint = name_hint(obj_expr, ctx)
    call_hint = {:method, method, obj_hint}

    # Compile the object expression
    {object_instructions, obj_reg, ctx} = gen_expr(obj_expr, ctx)

    {self_line, ctx} = at_line(method_name(method_call), ctx)

    # self instruction: R[base+1] = obj, R[base] = obj["method"]
    self_instruction = Instruction.self_instr(base_reg, obj_reg, method, obj_hint)

    # Same peak-capture as `Expr.Call`: the object expression may have
    # used temp registers above the call's base that we're about to
    # discard, so promote them to `peak_reg` first.
    ctx = record_peak(ctx)
    ctx = %{ctx | next_reg: base_reg + 2}

    # Classify the last argument — same calling conventions as `Expr.Call`,
    # offset by one register for `self`.
    last_arg_type =
      case args do
        [] ->
          :normal

        _ ->
          case List.last(args) do
            %Expr.Vararg{} -> :vararg
            %Expr.Call{} -> :multi_call
            %Expr.MethodCall{} -> :multi_call
            _ -> :normal
          end
      end

    case last_arg_type do
      :vararg ->
        # obj:m(a, b, ...) — load a, b then all varargs
        init_args = Enum.slice(args, 0..-2//1)
        arg_count = length(init_args)
        ctx = %{ctx | next_reg: base_reg + 2 + arg_count}

        {arg_instructions, arg_regs, ctx} =
          gen_args(init_args, ctx)

        move_instructions = gen_move_args(arg_regs, base_reg + 2)

        vararg_base = base_reg + 2 + arg_count
        vararg_instruction = Instruction.vararg(vararg_base, 0)
        # Fixed slots above R[base]: self (1) + arg_count.
        call_instruction = Instruction.call(base_reg, -(arg_count + 2), 1, call_hint)
        {call_line, ctx} = at_line(method_call, ctx)

        head = [object_instructions, self_line, self_instruction, arg_instructions, move_instructions]
        prefix = [head, vararg_instruction, call_line]
        {[prefix, call_instruction], base_reg, ctx}

      :multi_call ->
        # obj:m(a, b, g()) — load a, b then expand all results of g()
        init_args = Enum.slice(args, 0..-2//1)
        last_call = List.last(args)
        fixed_count = length(init_args)

        ctx = %{ctx | next_reg: base_reg + 2 + fixed_count}

        {arg_instructions, arg_regs, ctx} =
          gen_args(init_args, ctx)

        move_instructions = gen_move_args(arg_regs, base_reg + 2)

        # Position next_reg for the inner call so its base lands at base+2+fixed_count.
        ctx = %{ctx | next_reg: base_reg + 2 + fixed_count}

        {inner_call_instructions, _inner_base, ctx} = gen_expr(last_call, ctx)

        # Patch the inner call's result_count to -2 (expand all results into place).
        inner_call_instructions = patch_call_result_count(inner_call_instructions, -2)

        # Fixed slots above R[base]: self (1) + fixed_count.
        call_instruction = Instruction.call(base_reg, {:multi, 1 + fixed_count}, 1, call_hint)
        {call_line, ctx} = at_line(method_call, ctx)

        head = [object_instructions, self_line, self_instruction, arg_instructions, move_instructions]
        prefix = [head, inner_call_instructions, call_line]
        {[prefix, call_instruction], base_reg, ctx}

      :normal ->
        arg_count = length(args)
        ctx = %{ctx | next_reg: base_reg + 2 + arg_count}

        {arg_instructions, arg_regs, ctx} =
          gen_args(args, ctx)

        move_instructions = gen_move_args(arg_regs, base_reg + 2)

        call_instruction = Instruction.call(base_reg, arg_count + 1, 1, call_hint)
        {call_line, ctx} = at_line(method_call, ctx)

        prefix = [object_instructions, self_line, self_instruction, arg_instructions, move_instructions, call_line]
        {[prefix, call_instruction], base_reg, ctx}
    end
  end

  defp gen_expr(%Expr.Vararg{}, ctx) do
    reg = ctx.next_reg
    ctx = %{ctx | next_reg: reg + 1}
    {[Instruction.vararg(reg, 1)], reg, ctx}
  end

  defp gen_expr(%Expr.Paren{inner: inner}, ctx), do: gen_expr(inner, ctx)

  # Stub for other expressions
  defp gen_expr(_expr, ctx) do
    reg = ctx.next_reg
    ctx = %{ctx | next_reg: reg + 1}
    {[Instruction.load_constant(reg, nil)], reg, ctx}
  end

  # Emit a `_ENV` lookup followed by a `get_field` for `name`.
  defp gen_env_field_get(env_ref, name, ctx) do
    {load_instrs, env_reg, ctx} = gen_load_env(env_ref, ctx)
    dest = ctx.next_reg
    ctx = %{ctx | next_reg: dest + 1}
    {[load_instrs, Instruction.get_field(dest, env_reg, name, {:global, name})], dest, ctx}
  end

  # Emit a `_ENV` lookup followed by a `set_field` writing `value_reg` into
  # `_ENV[name]`.
  defp gen_env_field_set(env_ref, name, value_reg, ctx) do
    {load_instrs, env_reg, ctx} = gen_load_env(env_ref, ctx)
    {[load_instrs, Instruction.set_field(env_reg, name, value_reg, {:global, name})], ctx}
  end

  # Load `_ENV` into a register based on its `var_ref`. Returns the
  # instructions that produce `_ENV` and the register holding it.
  defp gen_load_env({:register, reg}, ctx), do: {[], reg, ctx}

  defp gen_load_env({:captured_local, reg}, ctx) do
    dest = ctx.next_reg
    ctx = %{ctx | next_reg: dest + 1}
    {[Instruction.get_open_upvalue(dest, reg)], dest, ctx}
  end

  defp gen_load_env({:upvalue, index}, ctx) do
    dest = ctx.next_reg
    ctx = %{ctx | next_reg: dest + 1}
    {[Instruction.get_upvalue(dest, index)], dest, ctx}
  end

  # Shared helper: generates a closure from a function node (Expr.Function, Statement.FuncDecl, etc.)
  # Returns {instructions, dest_reg, ctx} like gen_expr.
  defp gen_closure_from_node(node, ctx) do
    func_key = Map.get(ctx.scope.var_map, Scope.node_key(node))
    func_scope = ctx.scope.functions[func_key]

    # Generate the function body in a fresh context with function-scoped locals
    func_locals_scope = %{ctx.scope | locals: func_scope.locals}

    {body_instructions, body_ctx} =
      gen_block(node.body, %{
        next_reg: max(func_scope.param_count, func_scope.max_register),
        source: ctx.source,
        scope: func_locals_scope,
        prototypes: [],
        prototype_count: 0,
        line: nil,
        current_function: func_key
      })

    # Compute line range from function body
    lines = compute_line_range(node.body)

    body_instructions = flatten(body_instructions)

    # Create the nested prototype (include nested prototypes from body)
    nested_proto = %Prototype{
      instructions: body_instructions,
      prototypes: Enum.reverse(body_ctx.prototypes),
      upvalue_descriptors: func_scope.upvalue_descriptors,
      # Each descriptor carries its source name as the third element
      # ({:parent_local, reg, name} | {:parent_upvalue, idx, name}); surface
      # them in declaration order for the debug library.
      upvalue_names: Enum.map(func_scope.upvalue_descriptors, &elem(&1, 2)),
      param_count: func_scope.param_count,
      is_vararg: func_scope.is_vararg,
      max_registers:
        Enum.max([
          func_scope.max_register,
          body_ctx.next_reg,
          Map.get(body_ctx, :peak_reg, 0),
          instruction_peak(body_instructions)
        ]),
      source: ctx.source,
      lines: lines
    }

    # Add to prototypes list and get its index
    proto_index = ctx.prototype_count
    ctx = %{ctx | prototypes: [nested_proto | ctx.prototypes], prototype_count: proto_index + 1}

    # Generate closure instruction
    dest_reg = ctx.next_reg
    ctx = %{ctx | next_reg: dest_reg + 1}

    {[Instruction.closure(dest_reg, proto_index)], dest_reg, ctx}
  end

  # Returns true when the closure for `local_func` captures its own name as a
  # parent_local upvalue -- i.e. the recursive case
  # `local function f() ... f() ... end`. We use the closure's own
  # upvalue_descriptors (not the surrounding scope's captured_locals set) so
  # that sibling captures of the same name don't trigger a spurious
  # set_open_upvalue against a cell that doesn't exist yet.
  defp captures_self?(local_func, name, ctx) do
    with {:ok, func_key} <- Map.fetch(ctx.scope.var_map, Scope.node_key(local_func)),
         {:ok, func_scope} <- Map.fetch(ctx.scope.functions, func_key) do
      Enum.any?(func_scope.upvalue_descriptors, fn
        {:parent_local, _reg, captured_name} -> captured_name == name
        _ -> false
      end)
    else
      _ -> false
    end
  end

  # Splits a constructor's fields after every `Limits.constructor_batch/0`th
  # positional one, where the values held so far are stored.
  defp constructor_groups(fields) do
    batch = Limits.constructor_batch()

    Enum.chunk_while(
      fields,
      {[], 0},
      fn
        {:list, _} = field, {group, count} when count + 1 == batch -> {:cont, Enum.reverse(group, [field]), {[], 0}}
        {:list, _} = field, {group, count} -> {:cont, {[field | group], count + 1}}
        field, {group, count} -> {:cont, {[field | group], count}}
      end,
      fn
        {[], _} = acc -> {:cont, acc}
        {group, _} = acc -> {:cont, Enum.reverse(group), acc}
      end
    )
  end

  # The fields of one group, in order. Returns the instructions and the number of
  # positional values left in the registers from `start_reg` for `set_list`.
  defp gen_constructor_group(fields, dest, start_reg, ctx) do
    count = Enum.count(fields, &match?({:list, _}, &1))

    {chunks, {_index, ctx}} =
      Enum.map_reduce(fields, {0, ctx}, fn
        {:list, val_expr}, {index, ctx} ->
          # Temporaries go above the group's slots, filled or not.
          {instructions, ctx} = gen_list_field(val_expr, start_reg + index, start_reg + count, ctx)
          {instructions, {index + 1, ctx}}

        {:record, key_expr, val_expr}, {index, ctx} ->
          # Above the values waiting to be stored; the field is stored at once,
          # so what follows reuses these registers.
          ctx = %{ctx | next_reg: start_reg + index}
          {instructions, ctx} = gen_record_field(key_expr, val_expr, dest, ctx)
          {instructions, {index, record_peak(ctx)}}
      end)

    {chunks, count, ctx}
  end

  defp gen_record_field(%Expr.String{value: name}, val_expr, dest, ctx) do
    {value_instructions, val_reg, ctx} = gen_expr(val_expr, ctx)
    {[value_instructions, Instruction.set_field(dest, name, val_reg)], ctx}
  end

  defp gen_record_field(key_expr, val_expr, dest, ctx) do
    {key_instructions, key_reg, ctx} = gen_expr(key_expr, ctx)
    {value_instructions, val_reg, ctx} = gen_expr(val_expr, ctx)

    # A captured local used as a key is read when the field is stored, after the
    # value, as PUC-Lua reads a local's register.
    evaluation =
      if captured_local?(key_expr, key_instructions),
        do: [value_instructions, key_instructions],
        else: [key_instructions, value_instructions]

    {[evaluation, Instruction.set_table(dest, key_reg, val_reg)], ctx}
  end

  # Only a name is looked into: flattening the code of every key would make
  # nested constructor keys quadratic to compile.
  defp captured_local?(%Expr.Var{}, instructions), do: match?([{:get_open_upvalue, _, _}], List.flatten(instructions))
  defp captured_local?(_key_expr, _instructions), do: false

  defp gen_constructor_tail(nil, _group, _dest, _start_reg, _offset, ctx), do: {[], ctx}

  defp gen_constructor_tail(tail, group, dest, start_reg, offset, ctx) do
    {group_instructions, count, ctx} = gen_constructor_group(group, dest, start_reg, ctx)
    tail_reg = start_reg + count
    ctx = %{ctx | next_reg: tail_reg}

    {tail_instructions, ctx} =
      case tail do
        %Expr.Vararg{} ->
          {[Instruction.vararg(tail_reg, 0)], ctx}

        call ->
          {call_instructions, _call_reg, ctx} = gen_expr(call, ctx)
          {patch_call_result_count(call_instructions, -2), ctx}
      end

    # `{:multi, count}`: the fixed values plus `state.multi_return_count` more.
    set_list = Instruction.set_list(dest, start_reg, {:multi, count}, offset)
    {[group_instructions, tail_instructions, set_list], ctx}
  end

  # Evaluates a positional field into the register `set_list` will read it from.
  defp gen_list_field(val_expr, target_reg, first_temp, ctx) do
    ctx = %{ctx | next_reg: first_temp}
    {value_instructions, val_reg, ctx} = gen_expr(val_expr, ctx)
    ctx = record_peak(ctx)

    move =
      if val_reg == target_reg do
        []
      else
        [Instruction.move(target_reg, val_reg)]
      end

    {[value_instructions, move], ctx}
  end

  defp gen_operand(%Expr.BinOp{} = binop, ctx), do: gen_binop(binop, ctx)
  defp gen_operand(expr, ctx), do: gen_expr(expr, ctx)

  defp gen_binop(%Expr.BinOp{op: :and, left: left, right: right}, ctx) do
    # Short-circuit AND: if left is falsy, return left, else evaluate and return right
    # Generate code for left operand
    {left_instructions, left_reg, ctx} = gen_operand(left, ctx)

    # Allocate destination register
    dest_reg = ctx.next_reg
    ctx = %{ctx | next_reg: dest_reg + 1}

    # Generate code for right operand (to be executed conditionally)
    {right_instructions, right_reg, ctx} = gen_expr(right, ctx)

    # Move right result to destination
    move_instruction =
      if dest_reg == right_reg do
        []
      else
        [Instruction.move(dest_reg, right_reg)]
      end

    # test_and: if falsy(left_reg) then dest=left else execute right_body
    and_instruction =
      Instruction.test_and(dest_reg, left_reg, flatten([right_instructions, move_instruction]))

    {[left_instructions, and_instruction], dest_reg, %{ctx | line: nil}}
  end

  defp gen_binop(%Expr.BinOp{op: :or, left: left, right: right}, ctx) do
    # Short-circuit OR: if left is truthy, return left, else evaluate and return right
    # Generate code for left operand
    {left_instructions, left_reg, ctx} = gen_operand(left, ctx)

    # Allocate destination register
    dest_reg = ctx.next_reg
    ctx = %{ctx | next_reg: dest_reg + 1}

    # Generate code for right operand (to be executed conditionally)
    {right_instructions, right_reg, ctx} = gen_expr(right, ctx)

    # Move right result to destination
    move_instruction =
      if dest_reg == right_reg do
        []
      else
        [Instruction.move(dest_reg, right_reg)]
      end

    # test_or: if truthy(left_reg) then dest=left else execute right_body
    or_instruction =
      Instruction.test_or(dest_reg, left_reg, flatten([right_instructions, move_instruction]))

    {[left_instructions, or_instruction], dest_reg, %{ctx | line: nil}}
  end

  defp gen_binop(%Expr.BinOp{op: op, left: left, right: right} = binop, ctx) do
    # Resolve operand origin hints before codegen consumes them so the
    # executor can render PUC-Lua-style `(field 'huge')` / `(global 'x')`
    # suffixes on arithmetic / bitwise type errors. Only meaningful for
    # ops that can raise on operand type — comparisons and concat go
    # through different raise paths.
    hint_a = name_hint(left, ctx)
    hint_b = name_hint(right, ctx)

    # Generate code for left operand
    {left_instructions, left_reg, ctx} = gen_operand(left, ctx)

    # Generate code for right operand
    {right_instructions, right_reg, ctx} = gen_operand(right, ctx)

    # Allocate destination register
    dest_reg = ctx.next_reg
    ctx = %{ctx | next_reg: dest_reg + 1}

    {line_instructions, ctx} = at_line(binop, ctx)

    # Generate the operation instruction
    operation_instruction =
      case op do
        :add -> Instruction.add(dest_reg, left_reg, right_reg, hint_a, hint_b)
        :sub -> Instruction.subtract(dest_reg, left_reg, right_reg, hint_a, hint_b)
        :mul -> Instruction.multiply(dest_reg, left_reg, right_reg, hint_a, hint_b)
        :div -> Instruction.divide(dest_reg, left_reg, right_reg, hint_a, hint_b)
        :floordiv -> Instruction.floor_divide(dest_reg, left_reg, right_reg, hint_a, hint_b)
        :mod -> Instruction.modulo(dest_reg, left_reg, right_reg, hint_a, hint_b)
        :pow -> Instruction.power(dest_reg, left_reg, right_reg, hint_a, hint_b)
        :band -> Instruction.bitwise_and(dest_reg, left_reg, right_reg, hint_a, hint_b)
        :bor -> Instruction.bitwise_or(dest_reg, left_reg, right_reg, hint_a, hint_b)
        :bxor -> Instruction.bitwise_xor(dest_reg, left_reg, right_reg, hint_a, hint_b)
        :shl -> Instruction.shift_left(dest_reg, left_reg, right_reg, hint_a, hint_b)
        :shr -> Instruction.shift_right(dest_reg, left_reg, right_reg, hint_a, hint_b)
        :concat -> Instruction.concatenate(dest_reg, left_reg, right_reg)
        :eq -> Instruction.equal(dest_reg, left_reg, right_reg)
        :ne -> {:not_equal, dest_reg, left_reg, right_reg}
        :lt -> Instruction.less_than(dest_reg, left_reg, right_reg)
        :le -> Instruction.less_equal(dest_reg, left_reg, right_reg)
        :gt -> {:greater_than, dest_reg, left_reg, right_reg}
        :ge -> {:greater_equal, dest_reg, left_reg, right_reg}
        _ -> raise "Unsupported binary operator: #{op}"
      end

    {[left_instructions, right_instructions, line_instructions, operation_instruction], dest_reg, ctx}
  end

  # Copies each `local`'s value into its register, or clears it when the
  # statement has no value for it.
  defp gen_local_moves(names, regs, value_regs, value_count, last_kind, multi_base) do
    sources =
      cond do
        length(names) <= value_count -> value_regs
        last_kind == :none -> value_regs
        true -> value_regs ++ Enum.to_list(multi_base..(multi_base + length(names) - value_count - 1))
      end

    move_locals(names, regs, sources)
  end

  defp move_locals([], _regs, _sources), do: []

  defp move_locals([_ | names], [dest | regs], []),
    do: [Instruction.load_constant(dest, nil) | move_locals(names, regs, [])]

  defp move_locals([_ | names], [dest | regs], [dest | sources]), do: move_locals(names, regs, sources)

  defp move_locals([_ | names], [dest | regs], [source | sources]),
    do: [Instruction.move(dest, source) | move_locals(names, regs, sources)]

  # Evaluates a call's arguments in order, returning the register each landed in.
  defp gen_args(args, ctx) do
    {chunks, regs, ctx} =
      Enum.reduce(args, {[], [], ctx}, fn arg, {chunks, regs, ctx} ->
        {arg_instructions, arg_reg, ctx} = gen_expr(arg, ctx)
        {[arg_instructions | chunks], [arg_reg | regs], ctx}
      end)

    {Enum.reverse(chunks), Enum.reverse(regs), ctx}
  end

  # Move argument values to their expected contiguous positions (base_start+i)
  defp gen_move_args(arg_regs, base_start) do
    arg_regs
    |> Enum.with_index()
    |> Enum.flat_map(fn {arg_reg, i} ->
      expected_reg = base_start + i

      if arg_reg == expected_reg do
        []
      else
        [Instruction.move(expected_reg, arg_reg)]
      end
    end)
  end

  # Patch the result_count of the call that ends a call expression. `gen_expr`
  # returns a call's instructions as `[prefix, call]`.
  defp patch_call_result_count([prefix, {:call, base, arg_count, _old_result_count, name_hint}], new_result_count) do
    [prefix, {:call, base, arg_count, new_result_count, name_hint}]
  end

  # Classify an expression for use as the `name_hint` on `:call` /
  # `:get_field` / `:set_field` / `:get_table` / `:set_table` instructions.
  # The executor formats the hint into "attempt to call/index ... (global 'foo')"
  # runtime errors, mirroring PUC-Lua. `nil` means "no useful name" (e.g.
  # anonymous callee like `(f or g)()`).
  defp name_hint(%Expr.Var{} = var, ctx) do
    case Map.get(ctx.scope.var_map, Scope.node_key(var)) do
      {:env_field, _env_ref, name} -> {:global, name}
      {:upvalue, _index} -> {:upvalue, var.name}
      {:register, _reg} -> {:local, var.name}
      {:captured_local, _reg} -> {:local, var.name}
      _ -> nil
    end
  end

  defp name_hint(%Expr.Property{table: table_expr, field: field}, ctx) do
    {:field, field, receiver_hint(table_expr, ctx)}
  end

  defp name_hint(%Expr.Index{table: table_expr, key: %Expr.String{value: name}}, ctx) do
    {:field, name, receiver_hint(table_expr, ctx)}
  end

  defp name_hint(_, _ctx), do: nil

  # A message names a field's receiver but nothing further out, so the hint
  # stops there. Carrying the whole chain would cost the square of its length
  # for `a.b.c.d...`, as each access holds the hint for its own table.
  defp receiver_hint(%Expr.Property{field: field}, _ctx), do: {:field, field, nil}
  defp receiver_hint(%Expr.Index{key: %Expr.String{value: name}}, _ctx), do: {:field, name, nil}
  defp receiver_hint(expr, ctx), do: name_hint(expr, ctx)
end
