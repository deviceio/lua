# Upgrading to 2.0

In 2.0 `~LUA` takes values through holes written `#{}`, and it always returns a
compiled value, never the source text. A value put in a hole reaches Lua as data
and is never read as source. [Composing Lua programs](composing-lua-programs.md)
describes what that makes possible; this page is what to change.

Code which hands `~LUA` straight to `Lua.eval!`, `Lua.eval`, `Lua.load_chunk!`,
`Lua.parse_chunk` or `deflua` needs no change:

```elixir
{result, _lua} = Lua.eval!(~LUA|return 1 + 1|)
result
#=> [2]
```

## `~LUA` is not a string

Without holes it is a compiled `Lua.Chunk`, where it was the text of the script.
A comparison with a string is now false:

```elixir
~LUA|print("hi")| == ~S[print("hi")]
#=> false
```

Compare what the script does, or keep the text in a plain string (`~S`):

```elixir
{result, _lua} = Lua.eval!(~LUA|return "hi"|)
assert result == ["hi"]
```

## Joining pieces of Lua

Concatenation raises:

```elixir
"local x = 1\n" <> ~LUA|return x|
#=> ** (ArgumentError) errors were found at the given arguments
```

Put one template in a hole of another:

```elixir
setup = ~LUA|local x = 1|

{result, _lua} =
  Lua.eval!(~LUA"""
  #{setup}
  return x
  """)

result
#=> [1]
```

Or keep both halves as `~S` text and concatenate as before.

## Code that wants text

A function, database column or template which takes a string cannot take a
compiled chunk:

```elixir
String.length(~LUA|return 1|)
#=> ** (FunctionClauseError) no function clause matching in String.length/1
```

Use `~S` where you need the text:

```elixir
String.length(~S[return 1])
#=> 8
```

## The length of a table constructor

In Lua `#{1, 2}` is the length of a table. In `~LUA`, `#{` now starts an Elixir
hole, so write a space after the `#`:

```elixir
{result, _lua} = Lua.eval!(~LUA|return # {1, 2}|)
result
#=> [2]
```

## `#{` in a string or comment

A hole cannot be inside a Lua string or comment, so these no longer compile:

```elixir
~LUA|return "#{x}"|
#=> ** (Lua.CompilerException) a hole cannot be inside a Lua string.
```

```elixir
~LUA|return 1 -- #{note}|
#=> ** (Lua.CompilerException) a hole cannot be inside a comment.
```

If you meant the characters `#{`, write `\#{`. This also holds inside a Lua long
string, where `\#{` now gives `#{` without the backslash:

```elixir
{result, _lua} = Lua.eval!(~LUA|return "\#{x}", [[\#{y}]]|)
result
#=> ["\#{x}", "\#{y}"]
```

If you meant the value of `x`, join it on in Lua:

```elixir
x = "Ada"
{result, _lua} = Lua.eval!(~LUA|return "hi " .. #{x}|)
result
#=> ["hi Ada"]
```

## A `break` or `goto` on its own

In 1.x every `~LUA` was checked as a whole program. Now a template that only a
larger program completes is a fragment, so a `break` outside a loop or a `goto`
without its label compiles without complaint and fails when it is run:

```elixir
piece = ~LUA|goto done|
piece.__struct__
#=> Lua.Fragment
```

Where the template is meant to be a whole program, add `c`.

## The `c` modifier

It now checks a whole program when the module is compiled. A `break` outside a
loop, a `goto` without its label and a lone expression are compile errors:

```elixir
~LUA|goto done|c
#=> ** (Lua.CompilerException) no visible label 'done' for goto
```

A template with `c` takes no holes:

```elixir
~LUA|return #{x}|c
#=> ** (Lua.CompilerException) the c modifier checks a whole program
```

## Naming the source

A template without holes is already compiled, so the `source:` option of
`Lua.eval!` does not reach it, as it already did not with the `c` modifier:

```elixir
Lua.eval!(Lua.new(), ~LUA|error("boom")|, source: "rule.lua")
#=> ** (Lua.RuntimeException) boom (at <eval>:1)
```

Compile it with the name instead:

```elixir
program = Lua.Fragment.compile!(~LUA|error("boom")|, source: "rule.lua")
Lua.eval!(program)
#=> ** (Lua.RuntimeException) boom (at rule.lua:1)
```

## A single expression

`~LUA|1 + 1|` used to be a compile error. It is now a fragment, which goes in a
hole:

```elixir
two = ~LUA|1 + 1|
{result, _lua} = Lua.eval!(~LUA|return #{two} * 3|)
result
#=> [6]
```

## Styler

Styler rewrites `f(~LUA|x|) |> g()` into a pipeline that starts with the text of
the sigil, and `~LUA"""...""" |> run(lua)` into code that does not compile. Bind
the template to a variable first.
