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

  # Each of these was also compiled by 1.1.0, under the name "stored.lua". The
  # calls sit inside functions, where compiled bytecode runs, and inside the
  # blocks that have bytecode of their own.
  @nested [
    nested_calls: {
      ~S"""
      local function run()
        local i, total = 0, 0
        repeat i = i + 1 until math.max(i, 0) >= 3
        for k, v in ipairs({ 4, 5 }) do total = total + math.max(v, k) end
        return i, total
      end
      return run()
      """,
      """
      g1AAAAlreJytVk2P0zAQbRI7H91WAi0SJzggcYMe4M4FVuKAECeu1jT1Num6cbCdevn1MHbSkKa72+6KXhw58/nmvUnNZDIJ7ZQxbVST
      G8bssytR3pZq8a2BxeeiqW5sVitppPldc4PWczsrq9a6lJUWeEWL0KZCworxageTIrIXWjYq50yUFYdgizZTbaTiq4VoAN8nuZC6URzC
      Y/NkbE4tyUEIZ7v8gz/MRoXEK2cYqaba2LgNMPI86OvVsC+5rUvB1eLHvjOMiLl1EUIAiZ1v4ZYpvi614UoDFliDgi3LZVMZmNjLpt6B
      aDhbcZ2rssaMemOzUrMd2qm1JZiV22kPnIcpuAe+l2MEwmPA5h7eHD0MYAnEwza6pP6SbOWOwwRI/xwAHWeIxhmIvVC85mCYkLJ2VUUn
      failsFqxG5cYgoOpBOWgErpx8RK0f77mhl2XXKxYh6DzdQ5kC6bAEPFayGUbo72iNuudsG3qZ47jucv2CJF4gIhDZ88kglwK8A31YR8V
      kkKEYM3XyF3kBuO/GhCYByvbQDyGjBxDdgcESQtBXNZQKn1Yxf6S2KzilhlYCg5ZJ5tRaVM/89HlBQ6f2lRjVoF0Rt9p593CkkLWw5Ig
      VaK78+/NCSQDRNP+OcYwyKE1r7gqc3YtFZCbSRhGbvTp03DJHkMN7OPhObZ1ZhD1zwhE33p6NiNiGyHrMVCA7Q85T1HqIGxUlWIgvWwz
      bp4eq3uP7ZCtrppYcdOoyvH1v+64EOh4x83O2XF+i2FdMzTlldsV2Hs3JXb1/efBDqTXIPTBEtzYdPnb8FyueHFZRIiOb9ktKH+Sdm3h
      6VYWgQ+oKBwRfLpnw3gHWuBmgS+nFwnO+NT+wLxxV4mriMBXL6mTpHCk8l3gboAX7TrwRZ0j7RBeo3icvxcwnl6z8OafVjGe02kM7x/Q
      aAedV6hvIPWnUyaFj/jWzT3q0DqpLUx4SlIY3MsJTyclh1Z6FloEO8lOKcizIOub2k8F6QfvnCDsbI28wo2ocAlo92md2PmesxVsu2/u
      gJtJS0y9GfIQsezY99Zj7TC+948G/jV4eta/nODRAA==
      """
    },
    error_in_repeat_condition: {
      ~S"""
      local function check(n) error("boom " .. n) end
      local function run()
        local i = 0
        repeat i = i + 1 until check(i)
      end
      run()
      """,
      """
      g1AAAAbTeJytlE2P0zAQhhMnaXe7rQTijMRlr0XiB3CBFQKhFSeu1jSZbZI6cWQ79e6/Z+ykoU1bWqE99ND4nQ8/845NEATMzjjXRrWp
      4dy+eRDFc6GWP1tYfsnbemNvGyWNNC8NGlIv7LyoO3Uhay3o0zRn9kZIyDjWWwjyyN5p2aoUuShqhLAizUwbqTBbihbofJoKqVtFZ8dy
      9g95BOFYPhnLExunIARpA0rObCIk/XeqSLV1aSdd9CjsgMH7fQayagqBavlrR4EyUmGdM+p+YhcVPHOF60IbVBpie9eAgoqnsq0NBPZd
      22xBtMgz1KkqGqqoS3tbaL4lnVrbmKqinQ2QPVJ2BnVyEW5i367R8KcCRcb72g6z0yWolFTEZLIWctVB6b9FduEnmFIhA9R55A9XUlYf
      croUfU/BYE0/YI7twDn0QzyR85VRhxdQhydRO2jOM3OSYm24N0NHI+YPj78PRpE8gdAHsyjtzerFYCozzOM8ga/XoCTNAT342COL4QcZ
      +EQMNT9fU01uqA002k0/sIvdfWqoOluEe31Pu6Z1ea1VouPFGs2828a4kluk5TlatXicgCagsEFwWGXjikYXYxKbQJbxDSEJPIy/+xkW
      e9VZOeRzft5z8iBiIxe6bNNe6NmmOaabEsJXdWJExhs5Mbpm6U87Mdxr9HorRt5kngXEnmMMn9z9yaKfz5D1QuZDJ0Mo8678dgYd3fR6
      W+4uMfjycHcYJL7mfV/73j/mMXyH6OiRpmf1/9fhD9mmJ2w=
      """
    },
    traceback_in_nested_blocks: {
      ~S"""
      local function where() return debug.traceback() end
      local function run()
        local seen = {}
        repeat until where() ~= nil
        for _, v in ipairs({ 1 }) do seen[v] = where() end
        return seen[1]
      end
      return run()
      """,
      """
      g1AAAAnneJytVk2P2jAQzYedBHaRtmrVS9UPVdpjObQ/od2eqqqnXq0heElYE6e2g3d/fTt2AguBdNEKDhA5bzwzb948YYIgiOyYMW1U
      kxvG7NWNKO9LNf3RwPRr0VR3dlQraaR5qLlB9MRellWLLmWlBR6lRWQzIWHOeLWGoIjthZaNyjkTZcUhXCFmrI1UfD4VDeD7NBdSNwrf
      HcKj/8BjCPvwrA+nluQgBGKD2V/8YHFUSDxywFg11dIm7QW9yD0a3u7SIFd1Kbia/toQgTdibl1E2EBmJyu4Z4ovSm240kDsRQ0KViyX
      TWUgsC+beg2i4WzOda7KGjPqpR2Vmq0RpxaWYFZux1uePavRANvkSX6pfbHght2WXMxZl9sx7XB0zmfNAjlJFkLOWlK6M2pH2zAI2mtH
      RkHOZ5DfDYS0XAcbrmNLffzTsWeeQtifQnTKFByfTlGXCOWVYV4nLVGE3fz8vTclegtC741pabPZg+G5nPMiLih8O4VlyE4kN4FPzyEW
      qbhcYIXMYNHcaCejwE423VewavUV7nSZti3q5YDmXvU1F/c1R+yo4hZzzoRb08DvNVnJNcfnuB9ODsMvFK85uBHIernVuRPkRsF46+5y
      oxVENu1e+vZtwRUOwk68F+VYuwEcPbFxVQpfoTSM/2lwxBRvIEug/cLoSbuUtPNLyhpKpfeHsDncIyTrjK5X2Qh7oDbTmECgbBE26oAt
      cylk244xJ/J4NNUGHkOyfSaQbp9Rco7gBa+4KnN2KxXEd0EURkft5ICC3hjSnTGkw2NAN3F9tf0HEEG6Z8REc14t+7mTw9w9ymJPmTeq
      9mri9XVwNUYmiptGVYgIz2o2SHPfbManmk10YDbhnnTPYERXWOI7t3IdNQQ+o86DAgeNInJLROC7p+xwauBA4XZj4HW7KN7aThG9y5z5
      K7y04eOjpJ0i8Z0ztWEpu4VEoBcy/noR47cTMIUvLghDkUPfStq1kh5vhWLIhyHl+URhqyZ4PyiiCN4gGSfZafSY+pix7k6I4L3Uc3Ld
      cXPtK3HcDP5rwf8Zz7f1fyXTGAQ=
      """
    },
    error_in_for_in_body: {
      ~S"""
      local function check(n) error("boom " .. n) end
      local function run()
        for _, v in ipairs({ 7 }) do check(v) end
      end
      run()
      """,
      """
      g1AAAAereJytVctu2zAQlKiHH4mBFj23KArkWPfQT2hzaBEUPfVKrOWNRYcSBZIyk7/vkpJVy3ESo8jBoEwOubszs6SNooi5OefG6raw
      nLs311LcC728aWH5rWzrOzdrtLLKPjRoCb1wl6Lu0ELVRtLUpGRuKhWsOdY7iMrEXRjV6gK5FDVCXBFmbqzSuF7KFmh9UkhlWk1rj+Hs
      GXgC8TE8O4ZnLi1ASsJGdDhzmVT036MS3dZbl3e7j7aNOHh/yIGqGiFRL3/vWaATKbApGWWfuUUF91zjRhiL2kDqLhrQUPFCtbWFyL1r
      mx3IFvkaTaFFQxHN1s2E4TvC6Y1LKSq6+UByoJQ9QXX2IrmZe7tBy28FyjXvY3uaPS5DrZUmTvKNVKuOlH4ucYugYEGBLFDmSVhcKVV9
      LKkomi/AYk0/YJ7bgec4iHjizFemOn6B6vgk1Z4075lLgmJteTBDx0bKr3/9GUmR3YI0Iy22brp6sFioNZZpmcH3c6gkzIg9+NJTlsJP
      MvCJPZT85YZicktpoDVe/cgt9vXUUHW2iA/ynnRJm+0TVrk4tkpyllWyrr5cNCC0GSe7n0zdrEZHya4kwqRv4iP/TGFCAaaGAkgSjGDT
      HphWaoeQh/XOQpln7HSoPZxBNnwnkA/fKR1DRthgjVoU/Ja4ZHcRi2JPQfoiBYnfaofi83C/dCdTXUOCee/xSQ8MyhUlFnfbV3V5Asmx
      y2fnXCjhynjG5Y+W4oMKzu+AeeiAcxzC4AMJ4zsh+AA+/dOfJPPa5/D5Gd1p2gOD6jQGxWlMw2FfgVGAyGtFs3mnml+j0bdYflKpQO5Z
      XcYG3g5ZGvptfCcwzweFv+qruwqPVAo/QmXjx4eei/9v87+0BGO7
      """
    }
  ]

  for {name, {source, encoded}} <- @nested do
    test "a chunk compiled by 1.1.0 behaves as a new one: #{name}" do
      {:ok, ast} = Lua.Parser.parse_structured(unquote(source))
      {:ok, prototype} = Lua.Compiler.compile(ast, source: "stored.lua")
      old_chunk = unquote(encoded) |> Base.decode64!(ignore: :whitespace) |> :erlang.binary_to_term()

      expected = outcome(%Lua.Chunk{prototype: prototype})

      assert outcome(old_chunk) == expected
      assert inspect(expected) =~ "stored.lua" or match?({:ok, [3, 9]}, expected)
    end
  end

  # What a script gives back, or what a host can read from its error.
  defp outcome(chunk) do
    {values, _lua} = Lua.eval!(Lua.new(), chunk)
    {:ok, values}
  rescue
    error in [Lua.RuntimeException] -> {:error, Exception.message(error), error.call_stack}
  end
end
