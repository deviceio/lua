# Lua 5.3 official suite skip list.
#
# Loaded by `test/lua53_suite_test.exs` via `Code.eval_file/1`. Each
# key is a suite filename in `test/lua53_tests/`; each value is a list
# of skip entries. A file absent from this map runs unmodified.
#
# Entry shape:
#
#     %{
#       lines: 12..58,            # a Range, or the atom :all
#       category: :parser,        # :lexer | :parser | :codegen | :executor
#                                 # | :stdlib | :unimplemented | :semantic
#                                 # | :performance
#       reason: "one-line cause", # stands alone, no plan-id references
#       issue: 287                # optional GitHub issue number, or nil
#     }
#
# Use `lines: :all` for a file that cannot run at all. The test driver
# tags those `@tag :skip`. Files with specific ranges run with those
# lines commented out (line numbers preserved for error reporting).
#
# Run `mix lua.suite --status` for a quick conformance snapshot, or
# `mix lua.suite --audit` to find stale entries that no longer need
# to exist.
#
# The four permanently-deferred files (main.lua, files.lua,
# attrib.lua, verybig.lua) do NOT appear here — they live in
# `@deferred_permanent` in `test/lua53_suite_test.exs` because they
# exercise filesystem I/O and subprocess invocation that we will
# never support in an embedded sandboxed VM.

# Builds one entry per range for ranges that share a cause.
skip = fn ranges, category, reason ->
  Enum.map(ranges, &%{lines: &1, category: category, reason: reason, issue: nil})
end

whole_file = fn category, reason -> skip.([:all], category, reason) end

binary_chunks = "string.dump is not provided, so the binary-chunk assertions in this block cannot run"

harness_load =
  "the suite harness replaces load with one that only accepts a string chunk, not a reader function"

finalizers = "__gc finalizers never run, so nothing they would set or raise happens"
finalizer_wait = "waits for a __gc finalizer to run, which never happens, so the call never returns"
weak_tables = "weak tables are not collected from inside a script, so dead entries stay"

collector_control =
  "collectgarbage inside a script is a stub: the collector cannot be stopped or stepped"

%{
  "all.lua" =>
    skip.([137..138, 153..187], :stdlib, "loadfile and dofile are sandboxed") ++
      skip.([219..230, 251..262], :stdlib, "io.open is sandboxed"),
  "big.lua" =>
    whole_file.(
      :performance,
      "does not finish within 100 seconds; it also needs coroutine.wrap"
    ),
  "calls.lua" =>
    skip.([24..36], :stdlib, "print does not call a user-overridden _ENV.tostring") ++
      skip.([217..217], :stdlib, "math.sin rejects an extra argument that PUC-Lua ignores") ++
      skip.([238..251, 253..257, 269..273, 303..307], :unimplemented, harness_load) ++
      skip.(
        [261..266, 283..285, 287..288, 309..317, 319..348, 365..399],
        :unimplemented,
        binary_chunks
      ),
  "closure.lua" =>
    whole_file.(
      :unimplemented,
      "loops until a weak table entry is collected, which a script cannot trigger, so the file never ends"
    ),
  "constructs.lua" =>
    skip.(
      [290..299],
      :performance,
      "the load()/exec loop over every combination exceeds the 60s ExUnit default timeout; " <>
        "test/lua/vm/short_circuit_test.exs covers the lower levels"
    ) ++
      skip.(
        [303..304],
        :stdlib,
        "checkload looks for 'expected' in the syntax error message; ours spells it 'Expected'"
      ) ++
      skip.([306..311], :stdlib, "the compiler has no 'control structure too long' error"),
  "coroutine.lua" => whole_file.(:unimplemented, "coroutines are not implemented"),
  "db.lua" =>
    whole_file.(
      :unimplemented,
      "tests the debug library (hooks, stack levels, locals), which is only partly implemented"
    ),
  "errors.lua" =>
    whole_file.(
      :stdlib,
      "asserts PUC-Lua's exact error message wording throughout, which ours does not reproduce"
    ),
  "events.lua" =>
    skip.(
      [407..410, 415..415, 417..418, 423..423, 425..427],
      :unimplemented,
      "debug.setmetatable accepts a number, boolean or nil, but the VM does not consult " <>
        "that metatable for indexing, length or arithmetic"
    ),
  "gc.lua" =>
    skip.([184..195, 200..216], :unimplemented, collector_control) ++
      skip.(
        [246..248, 262..264, 277..283, 286..289, 305..305, 322..323],
        :unimplemented,
        weak_tables
      ) ++
      skip.([314..314, 320..320, 333..333, 339..339], :unimplemented, finalizer_wait) ++
      skip.([360..362, 369..370, 376..377, 441..444, 447..449], :unimplemented, finalizers) ++
      skip.([472..520], :unimplemented, "coroutines are not implemented"),
  "goto.lua" =>
    skip.(
      [169..184, 190..195],
      :stdlib,
      "asserts upvalue identity through debug.upvalueid, which is a stub returning nil"
    ),
  "literals.lua" =>
    skip.(
      [40..47],
      :semantic,
      "debug.getinfo(1).currentline reports the statement's line, not the line of the call"
    ) ++
      skip.(
        [78..91, 97..112],
        :stdlib,
        "load() syntax error messages do not match PUC-Lua's 'near ...' format"
      ) ++
      skip.([259..261], :unimplemented, "coroutines are not implemented"),
  "locals.lua" => [],
  "sort.lua" =>
    skip.(
      [207..209],
      :semantic,
      "table.sort does not raise 'invalid order function' for an inconsistent comparator"
    ) ++
      skip.(
        [306..308],
        :semantic,
        "table.sort without a comparator does not use __lt and raises 'attempt to compare table with table'"
      ),
  "strings.lua" =>
    skip.([201..201], :stdlib, "string.format %s does not call __tostring") ++
      skip.([203..204], :stdlib, "string.format %s does not use __name") ++
      skip.([206..206], :stdlib, "tostring returns a non-string __tostring result instead of raising") ++
      skip.([371..376], :unimplemented, "coroutines are not implemented")
}
