---
name: run-bench
description: |
  Execute the benchmark harness under benchmarks/ and produce a markdown
  report comparing this build against the recorded baseline (and optionally
  against Luerl and PUC-Lua). Flag regressions over a configurable threshold.

  Use when the user asks for a benchmark run, after any executor or codegen
  change in Direction B, or when a Direction B plan's verification calls
  for it.

  STATUS: stub. Will be filled in when Direction B begins. The benchee
  harness is already in benchmarks/ (added in PR #143).
---

# run-bench (stub)

This skill is a placeholder. It will be fleshed out when Direction B starts.

## What's already in place (don't re-build)

- `benchmarks/` directory with benchee scripts: `closures.exs`, `fibonacci.exs`,
  `oop.exs`, `string_ops.exs`, `table_ops.exs`. (PR #143)
- Comparison against Luerl and PUC-Lua via `luerl` and `luaport` deps.

## What this skill needs to add when Direction B starts

1. A standard "run all benchmarks" entry point (probably a mix task or shell
   script).
2. Output to `bench/results/<date>-<sha>.md` so we have a history.
3. A baseline stored at `bench/baseline.md` that gets updated explicitly
   (not on every run).
4. A diff renderer: takes two result sets, produces a markdown table
   showing percent change, flags regressions over a threshold (default 20%).
5. Convention for capturing PR-relevant numbers in the PR body.

## Until then

For a change, run only the scripts for the code it touches, in quick mode,
once on the merge base with main and once on the branch:

| The change touches | Scripts |
|---|---|
| the core: compiler output, the run loop | fibonacci, closures, oop, table_ops |
| function calls, `...`, `pcall` | fibonacci, closures, pcall_varargs |
| tables | table_ops, table_length |
| strings | string_ops, string_format, string_append |
| patterns | patterns (and pattern_edges if it has a row for the case) |
| metatables | metamethods, oop |
| creating a state, sandbox, library setup | vm_new |
| encode, decode, the Elixir side of the API | encode_decode_benchee |

```bash
mix lua.bench --workload fibonacci --workload closures
```

A change that fits two rows runs both; a wider one runs the core row. Run
nothing for documentation, the website, tests, CI, typespecs, development
tools, paths that run only when something fails, or the parser and lexer (no
script measures them).

A row counts if the median is more than 10% worse (15% for `oop`,
`pattern_edges` and the string scripts). Run old and new once more; report it
only if it is over both times. The PR body gets the rows over the limit, or one
line naming the scripts and saying none was.

For a release, `mix lua.bench --release <tag>` (see the `prepare-release`
skill).
