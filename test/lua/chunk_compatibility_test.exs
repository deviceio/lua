defmodule Lua.ChunkCompatibilityTest do
  use ExUnit.Case, async: true

  # The chunk below is this source, compiled by version 1.1.0 and written with
  # `:erlang.term_to_binary/1`. Its call opcodes have the old form.
  @source """
  local seen = {}
  local function note(...) seen[#seen + 1] = select('#', ...) end
  local account = { total = 0 }
  function account:add(n) self.total = self.total + n return self.total end
  local function count(n) if n == 0 then return 0 end return count(n - 1) end
  for i = 1, 2 do note(i) end
  local i = 0
  while i < math.abs(2) do i = i + 1; note() end
  repeat i = i - 1; note(1, 2) until math.abs(i) == 0
  for _, v in ipairs({ 1 }) do note(string.rep("x", v)) end
  if math.abs(1) == 1 then account:add(math.max(1, 5, 3)) else note() end
  count(3)
  tostring(1)
  local ok, message = pcall(function() local function boom() error("boom") end boom() end)
  local name_ok, name_message = pcall(function() local x; x.field() end)
  return account.total, #seen, ok, message, name_ok, name_message
  """

  @compiled_by_1_1_0 """
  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
  """

  defp old_chunk, do: @compiled_by_1_1_0 |> Base.decode64!(ignore: :whitespace) |> :erlang.binary_to_term()

  test "a chunk compiled by 1.1.0 gives what a chunk compiled now gives" do
    {:ok, new_chunk} = Lua.parse_chunk(@source)
    {expected, _lua} = Lua.eval!(Lua.new(), new_chunk)

    assert {^expected, _lua} = Lua.eval!(Lua.new(), old_chunk())

    assert expected == [
             5,
             7,
             false,
             "-no-source-:14: boom",
             false,
             "attempt to index a nil value (local 'x')"
           ]
  end

  test "the chunk under test has no format key, as 1.1.0 wrote it" do
    refute Map.has_key?(old_chunk(), :format)
  end
end
