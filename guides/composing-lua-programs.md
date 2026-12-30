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
| a name | `local #{x} = 1`, `#{x} = 1`, `t.#{key}`, `function #{f}()` | a Lua name, as a string or atom (see "Names and text from users") |
| several names | `local #{names} = f()`, `for #{names} in pairs(t)` | a name, or a list of them |
| a function to call | `#{f}(x)` | `Lua.Fragment.var/1` |
| a record key | `{#{key} = 1}` | any string or atom |
| statements | `#{steps}` on its own line | a fragment, a list of them, or `nil` |
| part of a list | `f(a, #{rest})`, `function(#{params})` | `Lua.Fragment.splice/1` |

A hole inside a Lua string or comment is a compile error. Join with `..`:

```elixir
~LUA["user-" .. #{id}]
```

To write `#{` as Lua, escape it: `\#{`. Note that `#{...}` used to be Lua's
length operator applied to a table constructor. Write that as `# {...}`.

Inside a Lua long string (`[[...]]`) there is no way to write exactly one
backslash before `#{`: `[[\#{]]` is the text `#{`, and `[[\\#{]]` is a backslash
followed by a hole. Use a quoted string for that text.

## Names, paths and lists of names

A string in a name position is one name. A path to something inside a table is
`Lua.Fragment.var/1` with a list, so that a dot in a value never splits it:

```elixir
function = Lua.Fragment.var(["http", "get"])
Lua.Fragment.to_source(~LUA[return #{function}("/status")])
#=> "return http.get(\"/status\")\n"
```

A string where a function is called is refused, because `#{name}()` with
`name = "total"` would otherwise call the string. Write
`#{Lua.Fragment.var(name)}()`.

A list of names makes several targets or variables, and `:...` at the end of a
list of parameters makes the function take any number of arguments:

```elixir
keys = ["first", "second"]
~LUA"local #{keys} = 1, 2"
~LUA|return function(#{["n", :...]}) return ... end|
```

## Which values go where

Every hole either takes a value or raises `Lua.Fragment.Error` saying why. A
pid, function, reference or tuple is refused everywhere.

| Hole | nil | boolean | number | string | list | map | expression | `var` | path | call | statements | splice |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| `return #{}` | yes | yes | yes | yes | yes | yes | yes | yes | yes | yes |   | yes |
| `f(#{})` | yes | yes | yes | yes | yes | yes | yes | yes | yes | yes |   | yes |
| `{#{}}` | yes | yes | yes | yes | yes | yes | yes | yes | yes | yes |   | yes |
| `{k = #{}}` | yes | yes | yes | yes | yes | yes | yes | yes | yes | yes |   |   |
| `{#{} = 1}` |   |   |   | yes |   |   |   |   |   |   |   |   |
| `{[#{}] = 1}` | yes | yes | yes | yes | yes | yes | yes | yes | yes | yes |   |   |
| `#{} on its own line` | yes |   |   |   |   |   |   |   |   | yes | yes |   |
| `local #{} = 1` |   |   |   | yes | yes |   |   | yes |   |   |   | yes |
| `local a, b = #{}` | yes | yes | yes | yes | yes | yes | yes | yes | yes | yes |   | yes |
| `#{} = 1` |   |   |   | yes | yes |   |   | yes | yes |   |   | yes |
| `a, b = #{}` | yes | yes | yes | yes | yes | yes | yes | yes | yes | yes |   | yes |
| `#{}()` |   |   |   |   |   |   | yes | yes | yes | yes |   |   |
| `t.#{}` |   |   |   | yes |   |   |   | yes |   |   |   |   |
| `t:#{}()` |   |   |   | yes |   |   |   | yes |   |   |   |   |
| `function(#{})` |   |   |   | yes | yes |   |   | yes |   |   |   | yes |
| `function #{}()` |   |   |   | yes |   |   |   | yes |   |   |   |   |
| `for #{} in x` |   |   |   | yes | yes |   |   | yes |   |   |   | yes |
| `for k in #{}` | yes | yes | yes | yes | yes | yes | yes | yes | yes | yes |   | yes |
| `for #{} = 1, 2` |   |   |   | yes |   |   |   | yes |   |   |   |   |
| `goto #{}` |   |   |   | yes |   |   |   | yes |   |   |   |   |

A name position takes only a string that is a Lua name; reserved words are
refused.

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

  Lua.Fragment.label(~LUA"do #{body} end", name)
end

steps = Enum.map([base: 100, bonus: 20], step)

script = ~LUA"""
total = 0
#{steps}
return total
"""

{[120], _} = Lua.eval!(script)
```

* A list is a piece: a hole on its own line takes one, and so do
  `Lua.eval!/2` and `Lua.Fragment.compile/2`. `nil` and `false` are nothing, so
  `#{debug? && ~LUA|trace(x)|}` works.
* Locals are shared between the pieces of a list. `~LUA"do #{piece} end"` keeps a
  piece's locals to itself. It is for tidiness, and contains nothing else.
* `Lua.Fragment.fresh/1` is a name that cannot collide with any other.
* `Lua.Fragment.options/2` is an options table that disappears when empty. Only
  `nil` counts as absent; pass `absent: [nil, ""]` when blank strings should too.
* `Lua.Fragment.parse/2` reads Lua that is only known at runtime, such as a
  formula a user typed, as one expression or block. It cannot close the program
  around it. With `as: :expression` it takes a formula and nothing else. It is
  still that user's code: see "Names and text from users".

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

## Where an error happened

A runtime error of a program built from templates says which template, and which
step, wrote the failing line:

```elixir
steps =
  for name <- ["load", "check"] do
    Lua.Fragment.label(~LUA[if stop == #{name} then error("boom") end], name)
  end

Lua.eval!([~LUA[stop = "check"] | steps])
#=> ** (Lua.RuntimeException) Lua runtime error: boom (at program:6)
#=>     written at lib/my_app/flow.ex:3, step "check"
```

The same is in `error.origin`, as `%{file: ..., line: ..., label: ...}`.

Lua code never sees a file of yours. Through `pcall` and `debug` the program is
called `"template"`, `"program"` or the name you gave with `source:`, and that is
`error.source` too. When the templates are all in one file and each line stands
for one step, the name is `"template"` and `error.line` counts the lines of the
template that failed. Otherwise (several files, one template run for several
steps, or your own `source:`) it counts the lines of the program's text, which
`Lua.Fragment.compile/2` returns. In both cases `error.origin` has your file and
line.

A function the program defined keeps its origin when the host calls it later
with `Lua.call_function/3` or `Lua.call_function!/3`. When another script calls
it, the error has `error.source` and `error.line` without an origin.

## Names and text from users

A name is code. `local #{field} = #{value}` with a `field` that came from a form
lets the sender choose which of your variables is replaced. A string or atom is
refused as a variable name when it is `_ENV` or a name the template itself
writes, but do not rely on that: put a user's word in a key, which is data,

```elixir
~LUA"fields.#{key} = #{value}"
~LUA"local fields = {[#{key}] = #{value}}"
```

or give the variable a name that cannot collide with `Lua.Fragment.fresh/1`. When
you do mean one of the template's variables, say so with `Lua.Fragment.var/1`.

`Lua.Fragment.parse/2` turns a user's text into Lua that runs as part of your
program. It cannot break out of the hole it is put in, but it is not otherwise
held back, inside `do ... end` or not. It can read and assign the
program's locals and globals, `return` from the program, `break` out of your
loop, `goto` a label you wrote, and read `...`. Put it only where that is
acceptable. To run a user's formula without giving it your program, evaluate it
on its own and hand it what it needs:

```elixir
formula = Lua.Fragment.parse!("price * 1.2")
lua = Lua.set!(Lua.new(), [:price], 10)
{[total], _} = Lua.eval!(lua, formula)
```

## When a value cannot be used

A value with no Lua form raises `Lua.Fragment.Error` as the template is filled.
`Lua.eval!/3` lets that exception through, while `Lua.eval/3`, which returns its
errors, gives a `Lua.CompilerException` with the same message.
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
and the limits of the state apply to it. `:max_source_bytes` and
`:max_nesting_depth` are measured on the program's text, as for a script given as
a string, so a value that nests deeply takes its levels too.

## With Styler

Styler rewrites `f(~LUA[x]) |> g()` into a pipeline that starts with the sigil's
text, which a template with holes cannot survive. It also rewrites
`~LUA"""...""" |> run(lua)` into code that does not compile. Bind the template
to a variable first.
