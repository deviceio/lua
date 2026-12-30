# Composing Lua programs

Some applications write Lua for their users: a rule built from a form, a
workflow built from a list of steps. The obvious way is to paste strings
together, and then every value is a chance to run code:

```elixir
name = ~S|"; os.exit() --|
"return 'hello ' .. \"" <> name <> "\""
# return 'hello ' .. ""; os.exit() --"
```

A `~LUA` template takes values instead. `#{}` is a hole, and what goes in a
hole is a value, never source text:

```elixir
import Lua

greet = fn name -> ~LUA|return "hello " .. #{name}| end

{[greeting], _} = Lua.eval!(greet.(~S|"; os.exit() --|))
greeting
#=> "hello \"; os.exit() --"
```

The template is parsed while your Elixir module compiles, so a mistake in the
Lua stops the build. Filled templates are ordinary values: keep them in lists,
pass them to functions, put one inside another.

```elixir
step = fn amount -> ~LUA|total = total + #{amount}| end

program = ~LUA"""
local total = 0
#{Enum.map([100, 20], step)}
return total
"""

{[120], _} = Lua.eval!(program)
```

All examples assume `import Lua`.

## Choosing a delimiter

A sigil ends at the first closing delimiter, and Elixir does not look inside
`#{}` for it. `~LUA[return t[#{key}]]` ends at the first `]`, with a confusing
error. Use:

* `~LUA|...|` for one line, unless the Lua or a hole has a `|` in it, such as
  `#{a || b}`;
* `~LUA"""` ... `"""` for everything else.

`&~LUA|print(#{&1})|` does not compile, because Elixir looks for `&1` before the
sigil is expanded. Write `fn x -> ~LUA|print(#{x})| end`.

## Holes

A hole can stand for:

| Position | Example | Takes |
|---|---|---|
| a value | `total + #{n}`, `f(#{x})`, `{a = #{x}}` | any value below, or a fragment |
| a name | `local #{x} = 1`, `#{x} = 1`, `t.#{key}`, `function #{f}()` | a Lua name, as a string or atom (see "Names and text from users") |
| several names | `local #{names} = f()`, `for #{names} in pairs(t)` | a name, or a list of them |
| a function to call | `#{f}(x)` | `Lua.Fragment.var/1` |
| a record key | `{#{key} = 1}` | any string or atom |
| statements | `#{steps}` on its own line | a fragment, a list of them, or `nil` or `false` for nothing |
| part of a list | `f(a, #{rest})`, `function(#{params})` | `Lua.Fragment.splice/1` |

A hole inside a Lua string or comment is a compile error. Join with `..`:

```elixir
~LUA|return "user-" .. #{id}|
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
Lua.Fragment.to_source(~LUA|return #{function}("/status")|)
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

A charlist is a list, so it becomes a table of numbers. Functions, pids,
references and tuples raise `Lua.Fragment.Error`, which names the hole, the path
inside the value, and the file and line.

## Cookbook

### A list of steps

Write one function for each kind of step, and give the list to a hole on its own
line:

```elixir
defmodule Orders do
  import Lua

  def step({:discount, percent}), do: ~LUA|total = total - total * #{percent} // 100|
  def step({:fee, amount}), do: ~LUA|total = total + #{amount}|
  def step({:note, text}), do: ~LUA|notes[#notes + 1] = #{text}|

  def program(total, steps) do
    ~LUA"""
    local total, notes = #{total}, {}
    #{Enum.map(steps, &step/1)}
    return total, notes
    """
  end
end

{[total, _notes], _} = Lua.eval!(Orders.program(200, discount: 10, fee: 5, note: "gift"))
total
#=> 185
```

Steps which hold steps work the same way: a function calls itself and puts the
result in a hole.

```elixir
when_over = fn limit, steps -> ~LUA"if total > #{limit} then #{steps} end" end
```

### A condition from a rule

Pieces of an expression keep their own shape, so no parentheses are needed, and
`Enum.reduce/3` builds a condition of any length:

```elixir
defmodule Rule do
  import Lua

  def condition({:over, field, n}), do: ~LUA|order[#{field}] > #{n}|
  def condition({:is, field, value}), do: ~LUA|order[#{field}] == #{value}|

  def condition({:any, rules}),
    do: Enum.reduce(rules, false, fn rule, acc -> ~LUA|#{acc} or #{condition(rule)}| end)

  def condition({:all, rules}),
    do: Enum.reduce(rules, true, fn rule, acc -> ~LUA|#{acc} and #{condition(rule)}| end)
end

rule = {:all, [{:over, "total", 100}, {:any, [{:is, "country", "NZ"}, {:is, "vip", true}]}]}
check = ~LUA|return #{Rule.condition(rule)}|

lua = Lua.set!(Lua.new(), ["order"], %{"total" => 150, "country" => "NZ"})
{[allowed], _} = Lua.eval!(lua, check)
allowed
#=> true
```

Each operator has its own clause, so a rule cannot name an operator you did not
write.

### A part which is sometimes there

A statement hole takes `nil` or `false` for nothing, and
`Lua.Fragment.options/2` is a table argument which leaves out what is absent:

```elixir
query = fn table, opts ->
  limit = opts[:limit]
  options = Lua.Fragment.options(order_by: opts[:order_by], limit: limit)

  ~LUA"""
  #{opts[:trace?] && ~LUA|print("querying")|}
  return db.select(#{table}, #{options})
  """
end

Lua.Fragment.to_source(query.("users", limit: 10))
#=> "return db.select(\"users\", {limit = 10})\n"
```

### A library of functions

A function defined in a template is a piece like any other. Put the pieces a
program needs in front of it:

```elixir
defmodule Money do
  import Lua

  def cents do
    ~LUA"""
    local function cents(n)
      return math.floor(n * 100 + 0.5)
    end
    """
  end
end

{[1999], _} = Lua.eval!([Money.cents(), ~LUA|return cents(#{19.99})|])
```

The pieces of a list share their locals. A piece whose locals must stay its own
goes in `do ... end`:

```elixir
~LUA"do #{piece} end"
```

A helper which declares a variable and also takes a piece from its caller should
name it with `Lua.Fragment.fresh/1`, or the two may meet:

```elixir
repeat = fn times, body ->
  n = Lua.Fragment.fresh("n")
  ~LUA"for #{n} = 1, #{times} do #{body} end"
end

~LUA"""
local n = "outer"
#{repeat.(2, ~LUA|print(n)|)}
"""
# prints outer twice
```

### Calling Elixir from a template

Functions you give to Lua are called like any others:

```elixir
defmodule Mail do
  use Lua.API, scope: "mail"

  deflua send(to, subject), do: "sent #{subject} to #{to}"
end

lua = Lua.load_api(Lua.new(), Mail)

{[receipt], _} = Lua.eval!(lua, ~LUA|return mail.send(#{"ann@example.com"}, "hi")|)
receipt
#=> "sent hi to ann@example.com"
```

A `deflua` function which gets the state can run a template of its own:

```elixir
defmodule Math2 do
  use Lua.API, scope: "math2"
  import Lua, only: [sigil_LUA: 2]

  deflua twice(n), state do
    {values, state} = Lua.eval!(state, ~LUA|return #{n} * 2|)
    {values, state}
  end
end
```

### One program, many inputs

For a template written in a module, make the inputs holes. It is compiled with
your module, and each call only puts the values in:

```elixir
price = fn quantity, unit -> ~LUA|return #{quantity} * #{unit}| end

for {quantity, unit} <- [{2, 5}, {3, 7}] do
  {[result], _} = Lua.eval!(price.(quantity, unit))
  result
end
#=> [10, 21]
```

A program built at run time, such as a saved workflow, is best compiled once and
given its inputs as arguments. It reads them from `...`:

```elixir
steps = [~LUA|total = total - 10|, ~LUA|total = total * 2|]

{program, lua} =
  Lua.load_chunk!(Lua.new(), ~LUA"""
  local total = ...
  #{steps}
  return total
  """)

for total <- [50, 100] do
  {[result], _} = Lua.eval!(lua, program, args: [total])
  result
end
#=> [80, 180]
```

### Testing a template

Compare the text. Two fragments written on different lines are not equal, since
each remembers where it was written.

```elixir
assert Lua.Fragment.to_source(Orders.step({:fee, 5})) == "total = total + 5\n"
```

Or run it, against a state holding stand-ins for your functions.

## What runs when

| Step | When | Cost |
|---|---|---|
| parse the template | your module compiles | nothing at run time |
| compile a template whose holes are all values | your module compiles | nothing at run time |
| fill it | the line runs | putting the values in |
| compile any other filled template | each time it is run | grows with the size of the program |

A template is compiled with your module when every hole is in a value position
and is given a value: `nil`, a boolean, a number, a string, an atom, or a list,
map or struct of these. A table is still a new table every time the line that
holds it runs, as `{...}` is in Lua.

Some things cannot be put in after compiling, so a template using one is
compiled when it is run:

| In a hole | Why |
|---|---|
| a fragment or chunk, alone or inside a list or map | it is code |
| a `{:splice, ...}` of statements | it is code |
| a variable name, function name or assignment target | the compiler decides what each name refers to |
| a key: `t[#{key}]`, `{[#{key}] = 1}` | a constant key is part of the instruction, and is named in errors |
| a table or boolean that is compared or calculated with, as in `x == #{v}` | the compiler puts the constant inside that instruction, and there is none for a table or boolean |

So is every template given a label or a `source:`, one run in a state with
`:max_source_bytes`, and one whose values nest deeper than the state's
`:max_nesting_depth` allows. The result is the same either way; only the time
differs.

For a sense of scale, these are medians of one run on one busy machine, for a
five line script with one call into Elixir:

| | time |
|---|---|
| a compiled program, run with `args:` | 2 μs |
| a template of values, filled and run | 5 μs |
| a template with a table in a hole, filled and run | 5 μs |
| the same Lua pasted into a string and run | 16 μs |

So, for a program which runs often:

* Keep the values that change in holes, and large tables that do not change in
  the state, with `Lua.set!/3`, so that they are not built for every run.
* Compile a composed program once, with `Lua.load_chunk!/2` or
  `Lua.Fragment.compile/2`, keep the result, and pass what changes as `args:`.
* A chunk or program can be kept in a module attribute or `:persistent_term`,
  like any other Elixir value. So can a filled template, unless it holds a
  `Lua.Fragment.fresh/1` name.

## Running, checking and printing

`Lua.eval!/2` runs a fragment, or a list of them, directly. To check a program
before storing it, or to get its text, compile it:

```elixir
{:ok, program} = Lua.Fragment.compile(~LUA"""
local total = 0
return total
""")

program.source
#=> "local total = 0\nreturn total\n"
```

`Lua.Fragment.parse/2` reads Lua that is only known at run time, such as a
formula a user typed, as one expression or block. With `as: :expression` it takes
a formula and nothing else, and says where the text is wrong:

```elixir
{:error, error} = Lua.Fragment.parse("price = 0", as: :expression, file: "rule 4")
error.errors
#=> ["rule 4:1:7: expected one expression, got an assignment"]
```

## Where an error happened

A runtime error of a program built from templates says which template, and which
step, wrote the failing line:

```elixir
steps =
  for name <- ["load", "check"] do
    Lua.Fragment.label(~LUA|if stop == #{name} then error("boom") end|, name)
  end

start = ~LUA|stop = "check"|
Lua.eval!([start, steps])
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
with `Lua.call_function/3`. When a different program calls it, `error.origin` is
`nil` rather than a guess: two programs both called `"template"` or `"program"`
cannot be told apart by name, so where either could have failed there is no
origin. Compile a program of shared functions with a `source:` of its own, so
that the host's calls to them are not confused with another program.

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
held back, inside `do ... end` or not. It can read and assign the program's
locals and globals, `return` from the program, `break` out of your loop, `goto` a
label you wrote, and read `...`. Put it only where that is acceptable. To run a
user's formula without giving it your program, evaluate it on its own and hand it
what it needs:

```elixir
formula = Lua.Fragment.parse!("price * 1.2", as: :expression)
lua = Lua.set!(Lua.new(), [:price], 10)
{[total], _} = Lua.eval!(lua, ~LUA|return #{formula}|)
total
#=> 12.0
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
