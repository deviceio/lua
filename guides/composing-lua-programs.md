# Composing Lua programs

Some applications write Lua for their users: a rule built from a form, a
workflow built from a list of steps. Pasting values into a string makes every
value a chance to run code. `~LUA` templates take values instead.

All examples assume `import Lua`.

## Holes

`#{}` in a `~LUA` template is a hole. The template is parsed when your module
compiles, and the hole is filled when the line runs.

```elixir
name = ~S|Robert"); os.exit()--|
script = ~LUA[return "hello " .. #{name}]

{[greeting], _} = Lua.eval!(script)
# greeting is exactly: hello Robert"); os.exit()--
```

The value arrives in Lua as a string. It is never read as source.

A hole can stand for:

| Position | Example | Takes |
|---|---|---|
| a value | `total + #{n}`, `f(#{x})`, `{a = #{x}}` | any value below, or a fragment |
| a name | `local #{x} = 1`, `t.#{key}`, `function #{f}()` | a Lua name, as a string or atom |
| a record key | `{#{key} = 1}` | a Lua name |
| statements | `#{steps}` on its own line | a fragment, a list of them, or `nil` |
| part of a list | `f(a, #{rest})`, `function(#{params})` | `Lua.Fragment.splice/1` |

A hole inside a Lua string or comment is a compile error. Join with `..`:

```elixir
~LUA["user-" .. #{id}]
```

To write `#{` as Lua, escape it: `\#{`. Note that `#{...}` used to be Lua's
length operator applied to a table constructor. Write that as `# {...}`.

## Values

| Elixir | Lua |
|---|---|
| `nil`, booleans | `nil`, `true`, `false` |
| integers, floats | numbers (integers must fit in 64 bits) |
| `:inf`, `:neg_inf`, `:nan` | the float values |
| strings | strings, byte for byte |
| other atoms | strings |
| lists | a table from 1 |
| maps, keyword lists | a table; `nil` fields are left out |
| structs | whatever their `Lua.Encoder` implementation gives |

Functions, pids, references and tuples raise `Lua.Fragment.Error`, which names
the hole, the path inside the value, and the file and line.

## Putting pieces together

A filled template is an ordinary value. Build a program with ordinary Elixir:

```elixir
step = fn {name, amount} ->
  body = ~LUA"""
  local amount = #{amount}
  total = total + amount
  """

  body |> Lua.Fragment.scope() |> Lua.Fragment.label(name)
end

steps = Enum.map([base: 100, bonus: 20], step)

script = ~LUA"""
total = 0
#{steps}
return total
"""

{[120], _} = Lua.eval!(script)
```

* Locals are shared between joined pieces. `Lua.Fragment.scope/1` keeps a
  piece's locals to itself.
* `Lua.Fragment.fresh/1` is a name that cannot collide with any other.
* `Lua.Fragment.options/2` is an options table that disappears when empty, and
  `Lua.Fragment.coalesce/3` picks a default. Only `nil` counts as absent; pass
  `absent: [nil, ""]` when blank strings should too.
* `Lua.Fragment.parse/2` reads Lua that is only known at runtime, such as a
  formula a user typed, as one expression or block. It cannot close the program
  around it. It is still that user's code, so sandbox it.

## Running, checking and printing

`Lua.eval!/2` runs a fragment directly. To check a program before storing it, or
to get its text, compile it:

```elixir
{:ok, program} = Lua.Fragment.compile(script)

program.source
# total = 0
# do
#   local amount = 100
#   ...
```

A runtime error from a program names a line of `program.source`.
`Lua.Program.origin/2` turns that line into the label, file and line of the
template it came from.

Lua run without compiling reports the template's own lines.

## When a value cannot be used

A value with no Lua form raises `Lua.Fragment.Error` as the template is filled.
It names the hole, the way to the value, and the file, line and column:

```text
cannot put #PID<0.331.0> in a Lua template: a pid has no Lua form
    hole:  \#{options}   at options.pid
    in:    lib/my_app/steps.ex:12:15

  12 │ ask("why?", \#{options})
                   ^^^^^^^^^^
```

Tables may nest 200 deep, as parsed Lua may.

## With the options of a state

A filled template runs like any other program: `:stdout`, `:sandbox`, the files
and the limits of the state apply to it. `:max_source_bytes` is measured on the
program's text.

## With Styler

Styler rewrites `f(~LUA[x]) |> g()` into a pipeline that starts with the sigil's
text, which a template with holes cannot survive. Bind the template to a
variable first.
