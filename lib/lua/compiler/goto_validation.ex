defmodule Lua.Compiler.GotoValidation do
  @moduledoc """
  Static legality check for `goto` / `::label::` (Lua 5.3 §3.3.4).

  PUC-Lua rejects illegal gotos at compile time; this pass mirrors that so
  both VM engines refuse the same programs before either goto resolver runs.
  It walks the AST function by function (gotos never cross a function
  boundary) and reports the first violation as `{:error, message}`:

    * a label defined twice in the same block — `label '%s' already defined`;
    * a `goto` whose label is not visible from its block or any enclosing one
      (undefined, or hidden inside a nested/sibling block) —
      `no visible label '%s' for goto`;
    * a forward `goto` that jumps into the scope of a local — i.e. it crosses
      a local declaration that is still in scope at the target label, and the
      label is not at the end of its block — `jumps into the scope of local
      '%s'`.

  Active-local counts (`nact`) are tracked function-wide, like PUC's
  `nactvar`. When a goto leaves a block unresolved its count is clamped to the
  block's entry level (mirroring PUC's `leaveblock`), so the local-scope check
  stays sound across block boundaries.
  """

  alias Lua.AST.Block
  alias Lua.AST.Chunk
  alias Lua.AST.Expr
  alias Lua.AST.Statement

  @doc """
  Validate every function in `chunk`. Returns `:ok` or `{:error, message}`.
  """
  @spec validate(Chunk.t()) :: :ok | {:error, String.t()}
  def validate(%Chunk{block: block}) do
    with :ok <- validate_function(block) do
      block |> function_literals([]) |> Enum.reverse() |> validate_literals()
    end
  end

  # Function declarations are validated where the walk below meets them. A
  # function literal can sit in any expression, so those are collected first
  # and each body is validated as a function of its own.
  defp validate_literals([]), do: :ok

  defp validate_literals([%Expr.Function{body: body} | rest]) do
    with :ok <- validate_function(body), do: validate_literals(rest)
  end

  defp function_literals([node | rest], found), do: function_literals(rest, function_literals(node, found))
  defp function_literals([], found), do: found
  defp function_literals(nil, found), do: found
  defp function_literals(%Block{stmts: stmts}, found), do: function_literals(stmts, found)

  defp function_literals(%Expr.Function{body: body} = function, found), do: function_literals(body, [function | found])
  defp function_literals(%Expr.BinOp{left: left, right: right}, found), do: both(left, right, found)
  defp function_literals(%Expr.UnOp{operand: operand}, found), do: function_literals(operand, found)
  defp function_literals(%Expr.Call{func: func, args: args}, found), do: both(func, args, found)
  defp function_literals(%Expr.MethodCall{object: object, args: args}, found), do: both(object, args, found)
  defp function_literals(%Expr.Property{table: table}, found), do: function_literals(table, found)
  defp function_literals(%Expr.Index{table: table, key: key}, found), do: both(table, key, found)
  defp function_literals(%Expr.Table{fields: fields}, found), do: function_literals(fields, found)
  defp function_literals(%Expr.Paren{inner: inner}, found), do: function_literals(inner, found)

  defp function_literals(%Statement.Assign{targets: targets, values: values}, found), do: both(targets, values, found)
  defp function_literals(%Statement.Local{values: values}, found), do: function_literals(values, found)
  defp function_literals(%Statement.Return{values: values}, found), do: function_literals(values, found)
  defp function_literals(%Statement.CallStmt{call: call}, found), do: function_literals(call, found)
  defp function_literals(%Statement.LocalFunc{body: body}, found), do: function_literals(body, found)
  defp function_literals(%Statement.FuncDecl{body: body}, found), do: function_literals(body, found)
  defp function_literals(%Statement.Do{body: body}, found), do: function_literals(body, found)
  defp function_literals(%Statement.While{condition: condition, body: body}, found), do: both(condition, body, found)
  defp function_literals(%Statement.Repeat{body: body, condition: condition}, found), do: both(body, condition, found)
  defp function_literals(%Statement.ForIn{iterators: iterators, body: body}, found), do: both(iterators, body, found)

  defp function_literals(%Statement.ForNum{start: start, limit: limit, step: step, body: body}, found),
    do: function_literals([start, limit, step, body], found)

  defp function_literals(%Statement.If{} = statement, found),
    do: function_literals([statement.condition, statement.then_block, statement.elseifs, statement.else_block], found)

  # A table field, `{kind, value}` or `{kind, key, value}`, or an elseif.
  defp function_literals({first, second}, found), do: both(first, second, found)
  defp function_literals({_kind, key, value}, found), do: both(key, value, found)
  defp function_literals(_leaf, found), do: found

  defp both(first, second, found), do: function_literals(second, function_literals(first, found))

  # ── Per-function validation ──────────────────────────────────────────────
  #
  # A function body is the root block. We resolve all of its labels and
  # gotos; any goto that escapes the root block unresolved targets a
  # non-visible label.

  defp validate_function(%Block{} = block) do
    case check_block(block, new_ctx()) do
      {:ok, ctx} when map_size(ctx.pending) == 0 ->
        :ok

      {:ok, ctx} ->
        {name, line} = newest_pending(ctx.pending)
        {:error, "no visible label '#{name}' for goto#{at_line(line)}"}

      {:error, _} = err ->
        err
    end
  end

  defp new_ctx do
    %{
      nact: 0,
      pending: %{},
      clamps: :gb_trees.empty(),
      seq: 0,
      labels: %{},
      locals: [],
      depth: 0,
      block_seq: 0,
      block_kind: :block
    }
  end

  defp newest_pending(pending) do
    {name, [{_seq, _nact, line} | _]} = Enum.max_by(pending, fn {_name, [{seq, _nact, _line} | _]} -> seq end)

    {name, line}
  end

  defp goto_line(%{start: %{line: line}}), do: line
  defp goto_line(_meta), do: nil

  # A chunk built by hand may carry no positions.
  defp at_line(nil), do: ""
  defp at_line(line), do: " at line #{line}"

  # ── Block walk ───────────────────────────────────────────────────────────
  #
  # `ctx.nact` is the function-wide active-local count on entry. `ctx.labels`
  # accumulates every label still in scope (its own block plus enclosing
  # ones), keyed by name to `{nact, end?, depth}`; enclosing labels stay
  # visible so a goto can jump backward out to them. A block that declares a
  # name itself hides the enclosing label of that name from its first
  # statement on: a goto written before the inner label means the inner one,
  # so it waits for it like any forward goto.
  #
  # `ctx.pending` holds the forward gotos not yet matched: by name, each entry
  # `{seq, nact, line}`, newest first. `ctx.seq` orders gotos and block exits, and
  # `ctx.block_seq` is its value on entry to the current block. A label can
  # satisfy exactly the gotos written inside its block, which are those with
  # `seq >= ctx.block_seq`: they sit at the front of the list, so it takes them
  # without reading the rest.
  #
  # A goto that outlives a block has its count clamped to that block's entry
  # level. The clamps are not written into the gotos: `ctx.clamps` records
  # them by `seq`, keeping only those no later, lower one has overtaken, and
  # `effective_nact/3` reads the one that applies.
  #
  # Returns `{:ok, ctx}` with `nact`, `locals`, `depth`, and `labels` restored
  # to the block's entry state (inner locals and labels leave scope), and
  # `pending` carrying every goto still unresolved — to be matched by an
  # enclosing block's later labels.

  defp check_block(block, ctx), do: check_block(block, ctx, :block)

  defp check_block(%Block{stmts: stmts}, ctx, kind) do
    entry_nact = ctx.nact
    entry_locals = ctx.locals
    entry_labels = ctx.labels
    entry_depth = ctx.depth
    entry_seq = ctx.block_seq
    entry_kind = ctx.block_kind

    declared = for %Statement.Label{name: name} <- stmts, do: name
    inner = %{ctx | labels: Map.drop(ctx.labels, declared), depth: entry_depth + 1, block_seq: ctx.seq, block_kind: kind}

    with {:ok, ctx} <- walk(stmts, inner) do
      # Gotos still pending when this block ends leave it: their locals go out
      # of scope, so clamp each one's active-local count down to this block's
      # entry level (PUC's `leaveblock` does the same). Without the clamp a
      # later enclosing label would compare against an inflated count and miss
      # a jump into the scope of an enclosing local.
      ctx = clamp_pending(ctx, entry_nact)

      {:ok,
       %{
         ctx
         | nact: entry_nact,
           locals: entry_locals,
           labels: entry_labels,
           depth: entry_depth,
           block_seq: entry_seq,
           block_kind: entry_kind
       }}
    end
  end

  defp clamp_pending(%{pending: pending} = ctx, _nact) when map_size(pending) == 0, do: ctx

  defp clamp_pending(ctx, nact) do
    %{ctx | clamps: :gb_trees.insert(ctx.seq, nact, drop_overtaken(ctx.clamps, nact)), seq: ctx.seq + 1}
  end

  defp drop_overtaken(clamps, nact) do
    with false <- :gb_trees.is_empty(clamps),
         {_seq, value, rest} when value >= nact <- :gb_trees.take_largest(clamps) do
      drop_overtaken(rest, nact)
    else
      _ -> clamps
    end
  end

  # The active-local count of the goto recorded at `seq` with `nact` locals,
  # after every block it has since left.
  defp effective_nact(clamps, seq, nact) do
    case :gb_trees.next(:gb_trees.iterator_from(seq, clamps)) do
      {_seq, value, _iterator} -> min(nact, value)
      :none -> nact
    end
  end

  # Labels are taken a run at a time: whether one sits at the end of its block
  # (only labels follow) is the same for the whole run, and asking each label
  # separately would read the run once per label.
  defp walk([], ctx), do: {:ok, ctx}

  defp walk([%Statement.Label{} | _] = stmts, ctx) do
    {labels, rest} = Enum.split_while(stmts, &match?(%Statement.Label{}, &1))

    with {:ok, ctx} <- declare_labels(labels, at_block_end?(rest, ctx), ctx) do
      walk(rest, ctx)
    end
  end

  defp walk([stmt | rest], ctx) do
    with {:ok, ctx} <- check_statement(stmt, ctx) do
      walk(rest, ctx)
    end
  end

  # Used for the "jump over a local to the end of the block is legal"
  # exception. A `repeat` body's labels never count as end-of-block: the
  # `until` condition extends the body's local scope, so the locals are still
  # live at the label.
  defp at_block_end?(_rest, %{block_kind: :repeat}), do: false
  defp at_block_end?(rest, _ctx), do: rest == []

  defp declare_labels([], _end?, ctx), do: {:ok, ctx}

  defp declare_labels([%Statement.Label{name: name} | labels], end?, ctx) do
    case Map.get(ctx.labels, name) do
      {_nact, _end?, depth} when depth == ctx.depth ->
        {:error, "label '#{name}' already defined"}

      _ ->
        ctx = %{ctx | labels: Map.put(ctx.labels, name, {ctx.nact, end?, ctx.depth})}

        with {:ok, ctx} <- resolve_pending(name, ctx.nact, end?, ctx) do
          declare_labels(labels, end?, ctx)
        end
    end
  end

  # ── Statements that affect goto legality ─────────────────────────────────

  defp check_statement(%Statement.Goto{label: name, meta: meta}, ctx) do
    case Map.get(ctx.labels, name) do
      # Backward jump to a label already in scope (this block or an enclosing
      # one). A backward jump lands where its locals were already in scope, so
      # it can never jump into a local's scope — accept unconditionally.
      {_label_nact, _end?, _depth} ->
        {:ok, ctx}

      nil ->
        # Forward (or enclosing-but-later) reference: defer. The goto's active
        # local count and position are captured so the local-scope and
        # visibility checks can run when the label appears.
        goto = {ctx.seq, ctx.nact, goto_line(meta)}
        {:ok, %{ctx | pending: Map.update(ctx.pending, name, [goto], &[goto | &1]), seq: ctx.seq + 1}}
    end
  end

  defp check_statement(%Statement.Local{names: names}, ctx) do
    {:ok, %{ctx | nact: ctx.nact + length(names), locals: Enum.reverse(names, ctx.locals)}}
  end

  defp check_statement(%Statement.LocalFunc{name: name} = lf, ctx) do
    with {:ok, _} <- as_ok(validate_function(lf.body)) do
      {:ok, %{ctx | nact: ctx.nact + 1, locals: [name | ctx.locals]}}
    end
  end

  defp check_statement(%Statement.Do{body: body}, ctx) do
    check_block(body, ctx)
  end

  defp check_statement(%Statement.If{then_block: then_b, elseifs: elseifs, else_block: else_b}, ctx) do
    blocks = [then_b | Enum.map(elseifs, fn {_cond, blk} -> blk end)] ++ List.wrap(else_b)
    reduce_blocks(blocks, ctx)
  end

  defp check_statement(%Statement.While{body: body}, ctx), do: check_block(body, ctx)

  defp check_statement(%Statement.Repeat{body: body}, ctx), do: check_block(body, ctx, :repeat)

  defp check_statement(%Statement.ForNum{var: var, body: body}, ctx) do
    check_loop_block(body, [var], ctx)
  end

  defp check_statement(%Statement.ForIn{vars: vars, body: body}, ctx) do
    check_loop_block(body, vars, ctx)
  end

  # Function declarations open their own goto scope.
  defp check_statement(%Statement.FuncDecl{body: body}, ctx) do
    with {:ok, _} <- as_ok(validate_function(body)) do
      {:ok, ctx}
    end
  end

  # Everything else is goto-irrelevant. `validate/1` covers the function
  # literals it may contain.
  defp check_statement(_stmt, ctx), do: {:ok, ctx}

  # ── Helpers ──────────────────────────────────────────────────────────────

  # The loop variable(s) are in scope for the body. Bump `nact` accordingly
  # for the body walk, then restore. A goto that leaves the loop leaves their
  # scope too.
  defp check_loop_block(body, vars, ctx) do
    inner = %{ctx | nact: ctx.nact + length(vars), locals: Enum.reverse(vars, ctx.locals)}

    with {:ok, inner} <- check_block(body, inner) do
      {:ok, %{clamp_pending(inner, ctx.nact) | nact: ctx.nact, locals: ctx.locals}}
    end
  end

  defp reduce_blocks(blocks, ctx) do
    Enum.reduce_while(blocks, {:ok, ctx}, fn block, {:ok, ctx} ->
      case check_block(block, ctx) do
        {:ok, ctx} -> {:cont, {:ok, ctx}}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  # When a label appears, resolve the pending forward gotos it can satisfy:
  # those in its own block or one nested in it. A goto in an enclosing or a
  # sibling block cannot jump into this one, so it stays pending. A resolved
  # goto is illegal if it jumps into the scope of a local: the label sees more
  # active locals than the goto did, and the label is not at the end of its
  # block.
  defp resolve_pending(name, label_nact, label_end?, ctx) do
    {matched, rest} =
      ctx.pending
      |> Map.get(name, [])
      |> Enum.split_while(fn {seq, _nact, _line} -> seq >= ctx.block_seq end)

    case not label_end? && crossing_goto(matched, label_nact, ctx.clamps) do
      {_seq, goto_nact, line} ->
        # The crossed local is the first one in scope at the label that was not
        # in scope at the goto — index `goto_nact` in the label's live locals.
        # `locals` is newest first.
        crossed = Enum.at(ctx.locals, length(ctx.locals) - 1 - goto_nact, "?")
        {:error, "goto '#{name}'#{at_line(line)} jumps into the scope of local '#{crossed}'"}

      _ when rest == [] ->
        {:ok, %{ctx | pending: Map.delete(ctx.pending, name)}}

      _ ->
        {:ok, %{ctx | pending: Map.put(ctx.pending, name, rest)}}
    end
  end

  # The newest of the matched gotos that had fewer locals active than the
  # label has, as `{seq, nact, line}`, or nil.
  defp crossing_goto(matched, label_nact, clamps) do
    Enum.reduce(matched, nil, fn {seq, nact, line}, newest ->
      nact = effective_nact(clamps, seq, nact)

      if label_nact > nact and (newest == nil or seq > elem(newest, 0)),
        do: {seq, nact, line},
        else: newest
    end)
  end

  defp as_ok(:ok), do: {:ok, :ok}
  defp as_ok({:error, _} = err), do: err
end
