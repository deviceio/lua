defmodule Lua.VM do
  @moduledoc """
  Internal entry point for the Lua Virtual Machine — executes compiled
  prototypes.

  This module is not part of the public, stable API (it is filtered out of
  the published HexDocs) and is kept readable for source readers and IEx
  exploration only. Reach for `Lua.eval!/2` and friends instead; its shape
  may change between releases without notice.
  """

  alias Lua.Compiler.Prototype
  alias Lua.VM.Executor
  alias Lua.VM.State

  @doc """
  Executes a compiled prototype.

  Returns {:ok, results, state} on success.

  ## Options

    * `:reset_instructions` - (default `true`) reset the `:max_instructions` instruction
      tally to 0 before executing. This is internal require-reentrancy
      machinery, not user API. It is `true` at a genuine top-level evaluation
      (`Lua.eval`/`eval!`). Internal re-entries that run mid-evaluation —
      notably `require`, which loads and runs a module's chunk through this
      function — must pass `false` so the module body accumulates against the
      one per-evaluation budget instead of resetting it.
  """
  @spec execute(Prototype.t(), State.t(), keyword()) :: {:ok, list(), State.t()}
  def execute(%Prototype{} = proto, state \\ State.new(), opts \\ []) do
    # Size the register file to the prototype's honest register peak, with no
    # slack buffer — same contract as every other call frame. `max_registers`
    # covers every statically-fixed destination (codegen's `instruction_peak/1`
    # backstop); runtime-dynamic writes (multi-return result distribution,
    # unbounded varargs) grow the tuple lazily via `ensure_regs_capacity/2`.
    registers = Tuple.duplicate(nil, max(proto.max_registers, proto.param_count))

    # Reset the instruction-budget tally at the top-level evaluation
    # boundary so `:max_instructions` bounds ONE evaluation's total work rather
    # than accumulating over the whole %Lua{} lifetime. The terminals stamp
    # the per-eval tally back into `state.instruction_count`, so without this
    # reset a long-lived %Lua{} running many small evals would eventually trip
    # the budget even though no single eval came close. There is no reset while
    # the evaluation the state was taken from is still running: an evaluation
    # started from a host function that a running script called (`Lua.eval!/2`
    # inside a callback) keeps charging its tally, so a script cannot refresh
    # its own budget through a callback. `require` re-enters this function
    # mid-evaluation too, and passes `reset_instructions: false` to say so
    # explicitly.
    nested? = State.running?(state)

    state_to_run =
      cond do
        # An evaluation nested in a running one is a call: it costs one
        # instruction and one level of depth, both checked before it starts.
        nested? -> State.charge_call!(state)
        Keyword.get(opts, :reset_instructions, true) -> %{state | instruction_count: 0}
        true -> state
      end

    {entry, flag} = State.enter_evaluation(state_to_run)

    # A nested entry hands the state back to the evaluation it belongs to.
    {running, depth} = if nested?, do: {state.running, state.call_depth}, else: {nil, entry.call_depth}

    try do
      {results, _final_regs, final_state} =
        Executor.execute(proto.instructions, registers, [], proto, entry)

      {:ok, results, %{final_state | running: running, call_depth: depth}}
    after
      State.leave_evaluation(flag)
    end
  end
end
