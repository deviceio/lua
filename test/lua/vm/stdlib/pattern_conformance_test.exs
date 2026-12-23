defmodule Lua.VM.Stdlib.PatternConformanceTest do
  @moduledoc """
  Pins Lua 5.3 §6.4.1 patterns: the `%f` frontier, and the errors for malformed
  patterns. Expected values are what PUC-Lua returns for the same expression.

  A malformed construct is an error only once the matcher reaches it, so a
  pattern that fails to match before that point returns no match.
  """
  use ExUnit.Case, async: true

  @prelude ~S"""
  local function all(s, p)
    local found = {}
    for a, b in string.gmatch(s, p) do
      found[#found + 1] = b and (a .. "," .. b) or a
    end
    return table.concat(found, "|")
  end
  """

  defp run(expression) do
    {results, _lua} = Lua.eval!(Lua.new(), @prelude <> "return pcall(function() return #{expression} end)")

    case results do
      [true | values] -> values
      [false, message] -> {:error, message}
    end
  end

  frontier = [
    # start of subject: the previous byte reads as "\0"
    {~S'string.find("hello world", "%f[%w]%a+")', [1, 5]},
    {~S'string.find("a", "%f[a]")', [1, 0]},
    {~S'string.find("a", "%f[%z]")', [2, 1]},
    # mid-string, and `init` does not move the start of the subject
    {~S'string.find("hello world", "%f[%w]%a+", 2)', [7, 11]},
    {~S'string.find("hello world", "%f[%w]%a+", -4)', [nil]},
    {~S'string.find("aaa", "%f[a]", 2)', [nil]},
    {~S'string.find("  x", "%f[%S]", 3)', [3, 2]},
    # end of subject: the current byte reads as "\0"
    {~S'string.find("function", "%f[%W]")', [9, 8]},
    {~S'string.find("aba", "%f[%z]")', [4, 3]},
    {~S'string.find("abc", "%f[%W]", 4)', [4, 3]},
    {~S'string.find("", "%f[%z]")', [nil]},
    {~S'string.find("", "%f[^%z]")', [nil]},
    # sets: negated, ranges, literal "[" and "]"
    {~S'string.gsub("abc  de", "%f[^%a]", "|")', ["abc|  de|", 2]},
    {~S'string.gsub("01abc45 de3x", "%f[%D]%w", ".")', ["01.bc45 de3.", 2]},
    {~S'string.gsub("[[]] [][] [[[[", "%f[[].", "x")', ["x[]] x]x] x[[[", 4]},
    {~S'string.gsub("a]b", "%f[]]", "|")', ["a|]b", 1]},
    {~S'string.gsub("xxbayz", "%f[a-c]", "|")', ["xx|bayz", 1]},
    # match, with and without captures
    {~S'string.match("THE (quick) fox", "%f[%a]%a+", 4)', ["quick"]},
    {~S'string.match(" alo aalo", "%f[%S](.-)%f[%s]")', ["alo"]},
    {~S'string.match("key=val", "()%f[%a](%a+)%f[%A]()")', [1, "key", 4]},
    {~S'string.match("foobar foo", "%f[%w]foo%f[%W]()")', [11]},
    # gmatch
    {~S'all("THE (quick) fox", "%f[%a]%a+")', ["THE|quick|fox"]},
    {~S'all("one two", "()%f[%w]")', ["1|5"]},
    {~S'all("one two", "%f[%W]")', ["|"]},
    {~S'all("a1 b2", "%f[%a](%a)(%d)")', ["a,1|b,2"]},
    # gsub
    {~S'string.gsub("THE (quick) fox", "%f[%a]%a+", "X")', ["X (X) X", 3]},
    {~S'string.gsub("hello world", "%f[%w]", "|")', ["|hello |world", 2]},
    {~S'string.gsub("hello world", "%f[%W]", "|", 1)', ["hello| world", 1]},
    {~S'string.gsub("cat concat cat", "%f[%w]cat%f[%W]", "dog")', ["dog concat dog", 2]},
    # anchors
    {~S'string.find("word", "^%f[%w]")', [1, 0]},
    {~S'string.find(" word", "^%f[%w]")', [nil]},
    {~S'string.find("ab cd", "%f[%w]%a+$")', [4, 5]},
    {~S'string.find("ab", "%f[%z]$")', [3, 2]},
    {~S'string.gsub("aaa bbb", "^%f[%a]%a", "X")', ["Xaa bbb", 1]},
    # a quantifier after a frontier, `%b` or a back-reference is a literal
    {~S'string.find("a*", "%f[a]a*")', [1, 1]},
    {~S'string.find("x?", "%f[x]?")', [nil]},
    {~S'string.find("?x", "%f[?]?x")', [1, 2]},
    {~S'string.find("()*", "%b()*")', [1, 3]},
    {~S'string.find("xx*", "(x)%1*")', [1, 3, "x"]}
  ]

  errors = [
    {~S'string.gsub("a", "(a", {a="X"})', "unfinished capture"},
    {~S'string.gsub("a", "(a)(", function() end)', "unfinished capture"},
    {~S'string.find("a", "%f")', "missing '[' after '%f' in pattern"},
    {~S'string.find("a", "%fa")', "missing '[' after '%f' in pattern"},
    {~S'string.find("a", "%f[a")', "malformed pattern (missing ']')"},
    {~S'string.find("a", "[a")', "malformed pattern (missing ']')"},
    {~S'string.find("a", "[]")', "malformed pattern (missing ']')"},
    {~S'string.find("a", "[^]")', "malformed pattern (missing ']')"},
    {~S'string.find("a", "[a%]")', "malformed pattern (missing ']')"},
    {~S'string.find("a", "[a%")', "malformed pattern (missing ']')"},
    {~S'string.find("a", "[a-%]")', "malformed pattern (missing ']')"},
    {~S'string.find("a", "%b")', "malformed pattern (missing arguments to '%b')"},
    {~S'string.find("a", "%ba")', "malformed pattern (missing arguments to '%b')"},
    {~S'string.find("a", "%")', "malformed pattern (ends with '%')"},
    {~S'string.find("a", "a%")', "malformed pattern (ends with '%')"},
    {~S'string.find("a", "(.")', "unfinished capture"},
    {~S'string.find("a", "((.)")', "unfinished capture"},
    {~S'string.find("", "(")', "unfinished capture"},
    {~S'string.match("a", "(.")', "unfinished capture"},
    {~S'all("a", "(")', "unfinished capture"},
    {~S'string.gsub("abc", "(a", "%1")', "unfinished capture"},
    {~S'string.gsub("abc", "(a", {})', "unfinished capture"},
    {~S'string.gsub("abc", "(a", function() end)', "unfinished capture"},
    {~S'string.find("a", ".)")', "invalid pattern capture"},
    {~S'string.match("a", "a)")', "invalid pattern capture"},
    {~S'all("a", ")")', "invalid pattern capture"},
    {~S'string.find("a", "%0")', "invalid capture index %0"},
    {~S'string.gsub("alo", "(%0)", "a")', "invalid capture index %0"},
    {~S'string.gsub("alo", "(%1)", "a")', "invalid capture index %1"},
    {~S'string.find("a", "%1")', "invalid capture index %1"},
    {~S'string.find("a", "%2")', "invalid capture index %2"},
    {~S'string.find("aa", "(a)%2")', "invalid capture index %2"},
    {~S'string.find("aa", "(a)%0")', "invalid capture index %0"},
    {~S'string.find("aa", "(a%1)")', "invalid capture index %1"},
    {~S'string.match("a", "%f", 2)', "missing '[' after '%f' in pattern"},
    {~S'string.gsub("a", "%", "x")', "malformed pattern (ends with '%')"}
  ]

  # `%` escapes the next byte when finding where a set closes, even where the
  # members then read it as the end of a range.
  sets = [
    {~S'string.gsub("1]1%) 1", "[a-%]-[%()[a-c]", "<%0>")', ["1]1%<)> 1", 1]},
    {~S'string.gsub("a%]-", "[a-%]]", ".")', ["a%.-", 1]},
    {~S'string.gsub("a%]b", "[a-%%]", ".")', ["a%.b", 1]},
    {~S'string.gsub("a]^-", "[]]", ".")', ["a.^-", 1]},
    {~S'string.gsub("a]^-", "[^]]", ".")', [".]..", 3]},
    {~S'string.gsub("a-b", "[a-]", ".")', ["..b", 2]}
  ]

  unreached = [
    {~S'string.find("", "a%")', [nil]},
    {~S'string.find("a", "b%")', [nil]},
    {~S'string.find("a", "b[")', [nil]},
    {~S'string.find("a", "b(")', [nil]},
    {~S'string.find("a", "bz)")', [nil]},
    {~S'string.find("", "(.")', [nil]},
    {~S'string.find("", "(a)%2")', [nil]},
    # nothing special to interpret, so `find` searches for the text
    {~S'string.find("a)", "a)")', [1, 2]},
    {~S'string.find("a", ")")', [nil]},
    # past the end, or no replacements allowed: the pattern is never run
    {~S'string.find("a", "(", 5)', [nil]},
    {~S'string.gsub("abc", "(", "x", 0)', ["abc", 0]},
    {~S'type(string.gmatch("abc", "("))', ["function"]},
    # an open capture is an error only when something reads it
    {~S'string.gsub("abc", "(a", "x")', ["xbc", 1]},
    {~S'string.gsub("abc", "(a", "<%0>")', ["<a>bc", 1]},
    {~S'string.gsub("abc", "(a)(b", "<%1>")', ["<a>c", 1]},
    # a table replacement reads the first capture only
    {~S'string.gsub("a", "(a)(", {a="X"})', ["X", 1]},
    {~S'string.gsub("abc", "(a)(b)(", {a="X"})', ["Xc", 1]},
    # a position capture never matches as a back-reference
    {~S'string.find("aa", "()a%1")', [nil]}
  ]

  for {expression, expected} <- frontier ++ sets ++ unreached do
    test "#{expression}" do
      assert run(unquote(expression)) == unquote(Macro.escape(expected))
    end
  end

  for {expression, message} <- errors do
    test "#{expression} raises" do
      assert {:error, error} = run(unquote(expression))
      assert error =~ unquote(message)
    end
  end
end
