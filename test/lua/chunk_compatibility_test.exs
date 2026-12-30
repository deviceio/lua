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

  describe "a chunk in an unknown format" do
    # The first statement calls the host, so a test sees whether anything ran.
    defp unknown_format_chunk(format) do
      {:ok, chunk} = Lua.parse_chunk("charge() return 1")
      %{chunk | format: format}
    end

    defp lua_with_charge do
      test = self()

      Lua.set!(Lua.new(), [:charge], fn _args ->
        send(test, :charged)
        []
      end)
    end

    defmodule InstallsUnknownFormat do
      @moduledoc false
      use Lua.API

      @impl Lua.API
      def install(_lua, _scope, chunk), do: chunk
    end

    for format <- [1, 3, "next", nil] do
      test "is refused by every function that takes a chunk: #{inspect(format)}" do
        lua = lua_with_charge()
        chunk = unknown_format_chunk(unquote(format))

        for run <- [
              fn -> Lua.eval!(chunk) end,
              fn -> Lua.eval!(chunk, decode: false) end,
              fn -> Lua.eval!(lua, chunk) end,
              fn -> Lua.eval!(lua, chunk, decode: false) end,
              fn -> Lua.eval(lua, chunk) end,
              fn -> Lua.load_chunk!(lua, chunk) end,
              fn -> Lua.load_api(lua, InstallsUnknownFormat, data: chunk) end
            ] do
          error = assert_raise ArgumentError, run

          assert Exception.message(error) ==
                   "cannot run this %Lua.Chunk{}: it is in format #{inspect(unquote(format))}, " <>
                     "and this version of :lua reads only format 2 and the chunks without a format " <>
                     "that 1.1.0 and earlier compiled. Nothing was run. Compile it again from its " <>
                     "source with Lua.parse_chunk/1, or run it with the version of :lua that compiled it."
        end

        refute_received :charged
      end
    end

    test "format 2 runs, and so does the same chunk loaded first" do
      lua = lua_with_charge()
      {chunk, lua} = Lua.load_chunk!(lua, unknown_format_chunk(2))

      assert {[1], _lua} = Lua.eval!(lua, chunk)
      assert {:ok, [1], _lua} = Lua.eval(lua, chunk)
      assert_received :charged
    end

    test "a chunk compiled by 1.1.0 passes through every function" do
      {chunk, lua} = Lua.load_chunk!(Lua.new(), old_chunk())

      assert {[5 | _], _lua} = Lua.eval!(lua, chunk)
      assert {:ok, [5 | _], _lua} = Lua.eval(lua, chunk)
    end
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
    },
    traceback_in_while_condition: {
      ~S"""
      local seen
      local function where() seen = debug.traceback() return true end
      local function run()
        local n = 0
        local function more() where() return n < 1 end
        while more() do n = n + 1 end
        return seen
      end
      return run()
      """,
      """
      g1AAAAsmeJy1lt9v0zAQxxPnR3+t0xCPiMcBL1RC4hkJwSYhIcQTr9Y1MU06N65sp97+ejg7TdamTZuh0UpVY9/Zdx/f92LteR4xY0qV
      lmWiKTVXNzy/z+XsewmzL1lZ3JnRWgot9MOaabSemou8qKxzUSiOQ6OMmCEXkFJWbMDLAjNRopQJozwvGPgrtBkrLSRLZ7wEnJ866wT9
      NRQafBMUOW/7kUO/QcKFKiXOHW4TnDAPwW+bj9rmkQkT4Bxtvfkf/GBSERc4ZA0DWRZLE1cLtDz38L3exSdW65wzOftZA8QVcW+VEfBh
      ZKYruKeSLXKlmVQQmckaJKyQS4lQPDNuwDvMpAP/8Cy4yLxYME1/54yntFxvgJd4LOBZuyhl83KBycYLLuZVttuxyIwaN/CqcxxpCQmb
      Q3LX4VJB9Kw9xhU55x6ONgXcaye4HuVw4cpoLgRnUCCwELkwHI8l06UsbAzPemj4bR8aOXFoSzOcP2iWiJRlcRbB1z7MYdgTdQi3DlJf
      xECyAN5UZK1+trQIvML/L7fgacpUIvM1cqpqzlLGBFmhqRNDlUBIb378OphyUYeKMZTKtF6wgNW2fBvHHbNRrugG+ckF5gFcMXOxQHxU
      4wjTyla8ZwaVhVp2CGDSLpXwbMfxDusrOttuwpXY2NIkbde47RqascmwihCMWNccK3eUfqMS4lSy22fQRrIlEOsTn90mMFdWoGLNikY5
      AYYamQjSlN5BhI/7G/hFE4kHkV1BtVew48Rc2txZPYiFvjw22A5xcBjiZLGja+K6Qq1P8sz6DGHQ1md8pqn6HTU16FEee5l5jvtj9/MQ
      12A76URoMibZ01f1sZgmnClFdQYFninZttb/BTHCF1ELYtCzyWE9QexyD+FbBwGojTAx+FxLAJsQOdmELredpgGzx/RIi/K7m1DlVhs9
      rQXtpos1Ytupa6jXVY+wNw1URQgf8Je4Z+IyvbXPbaFD7JC9rUQLnzr0aq8kDtu7Spvw0S7mfi1K0gvgPiJyAl+PNv5I8J/6+H7N2JLz
      HMr6HtjQvHY3txjed9/K8B51LO1jofvNG2gvYPcePBnvX/WOiLA=
      """
    },
    traceback_in_while_body: {
      ~S"""
      local seen
      local function where() seen = debug.traceback() return true end
      local function run()
        local n = 0
        while n < 1 do where() n = n + 1 end
        return seen
      end
      return run()
      """,
      """
      g1AAAAiTeJytlU1vEzEQhvfD3iZpI4E4Io5wIxJ/AAlBkZAqxImrNdk1u5s69sr2xu2vh7G9iZJt06SoySGRPTOeeWZe2yZJkrkZY8bq
      vrSMuVfXor1r9eKmh8XXppe3btppZZW977hF67m7amW0bpU0ApemTeYmQkHFuNxA0uTu0qhel5yJVnJI12gzM1ZpXi1ED7g/D9Yl+luQ
      FlKXy1aM/bKHfhelUKbXuPfwmPwJcwLp2HwyNqeOlCAE2ibLv/jBoqhQuOQNc93LlStigJHnAb53+/jUumsF14tfW4AYEc82TQYpTNx8
      DXdM87o1lmsD1F12oGGNXHqEkrjZDnzAnB3BPzkJjrrXNbfsT8tFxfpuA6LHtkDi7WjFl32NxRa1UMtY7bBG3XTnBkns49RqKPkSytsj
      LhFi4u0xLxqcz3D0JeBZe8mdMQ5XYYyWSgkOEoER5MJxvdDc9lr6HF60afgdNy17omkrN1neW16qijdFQ+HbOcxhciZqAt8DpHMRQ9bk
      8CGS9foZaGXwFv+/GcCziptStx1yijPnKWOBXFoWxBALIOz65+8HWyFrYjhHqcy3ASWsh/HdOe6ZTVvDNshP11gHCMPdVY34mMUVbo2f
      +MRdRAuzOlcA5PSNE9CRtdrwYVIPAtBxAOJmrsGxwEpV589McelScGOYbUCyW08Upw0yv1mcjIf79d6455jOVjq5Fw828GLYDB10Ddf8
      ZFTqKFQVJkNCUfsXWCr36iWrcajiRIJpYLTVVfrCuiJQPOcy3NcVxWFOh6GOVRP4hKPuf7/EpjQE94rAmMAPyB9lCxSl9/kIuLAco3gQ
      XjLpMySTHbTw2ZqJnv8tmkNaGdDAKt09uvA+vqb465/JAj4efwLx0Xqs7MdST3dyP0g4XDpP5vsPjOC3zA==
      """
    },
    traceback_in_numeric_for_body: {
      ~S"""
      local seen
      local function where() seen = debug.traceback() return true end
      local function run()
        for i = 1, 1 do where() end
        return seen
      end
      return run()
      """,
      """
      g1AAAAgMeJytld9v0zAQx9PEaZt2lUA8It6AN/pPwJCQEOKJV+ua3pJ0rl35x7z99XC229Jl3RYm2odE57vz3cffi22WZbmfcW6sdrXl
      3L+6FN1tp5ffHSw/t05e+2qnlVX2boeWvBf+opPJu1PSCDJVbe6nQsGao7yBrC383Cina+SikwijLfnMjFUa10vhgNYX0bumeAvSwsgX
      shP9uPxh3KQWyjhNaw+3KZ5wZzDqu0/67qVnNQhBvtnqN/2oqVIoMgXHQju58eOUoBd5D9+7U3xqu+sE6uXPA0DKSHubNocRTPxiC7dc
      Y9MZi9pA6ec70LAlLo6gZH52BB8x54/gnz4LrvSvG7T8qkOx5m53A8LRsUAW/Mo1rlxDzY4boVap272t9NUxDLJ0jpXVUOMK6utHQhLE
      LPhTXWUMHhAYWqC9ToobIIeLKKOVUgJBEjBGXJDsY43WaRlq+K+HRv/+oeVPHNrGT1d3Fmu1xnbclvBlCHOYDkTN4GuENBQx5G0BHxPZ
      MD97Wjm8pfc3e/B8jabW3Y44Jc0FytQgSsvjMKQGGL/88evBUqyaGUQalcUhoYTtXr7HwBO3qjP8hvjphvoAYdBfNISPW7KgNUHxmZ8k
      D7MZOgDs2S9OEdXZM7JzxpKMzM+l26Luan6lNAVnYdtiwLbz5kTUFaE/DEgVRoSOabJfjOfkW9S46actn0mbejlovvjPmmf0XeppfjZY
      81RMKo+ebP+MQOF9oNgGSY4jFwbfoDrLA1h0CmmCVot/0Gr+N8tLxJoiX6zWUxQl1V7GyRsdbzv4kK4xegY2Y/j0+N1Dt8W5ts+VPjrO
      2b2C47Q/We8fblCT3A==
      """
    },
    traceback_in_else_branch: {
      ~S"""
      local seen
      local function where() seen = debug.traceback() return true end
      local function run(flag)
        if flag then return "then" else where() end
        return seen
      end
      return run(false)
      """,
      """
      g1AAAAg3eJytVU1v2zAMtfyVpG2ADbsMGHbcbsuf2DpgwDD0tKvA2KztVJECSa7aX79RspMlzueKJofE1CNNPj6KNoqi2F1xbqxuC8u5
      e3MrmqdGz362MPtat/LBTVZaWWWfV2gJPXU3jezQjZJGkOmqjt1YKCg5ykeI6sRdG9XqArloJAJbeoyxSmM5Ey3Q+TSgC/K3IC0wl8hG
      DP3ifb9RIZRpNZ3tvyY5AU+BDeGjffhNyGqulECQkLnsHoTBOnNpAUL4IPM/9KFqM6HI5CMkupULl3eRByF3eP24zatarhqBena3ZpYi
      UlKmjoHByE2X8MQ1Vo2xqA3k7noFGpZEWEtsRe5q05HAf3ykL+OzjGbubYWW3zcoSt6uHkG01C+IPC4rcd5WVGxeCTXvqu1tmZts3CDq
      GjyxGgqcQ/FwxKUjMfJ4yisLzhc4+hLoXVvJXaCT3U5GLiVekOy5Rttq6XN41abRd9i0+ETTFm48f7ZYqBLrvM7g2yWcw/hCqlP4Hki6
      lGKI6wQ+d8z6werZiuED/X/XE89LNIVuVsRTpznPMhWI0vIwDF0BKb/99XvvKGSdGkQalek6oIRlL9+N4xZs0hj+SPzpqh9Dd1MRfdyS
      Ba3xio/cqEOYxZEByIZSSYdSSalYpEso8vDkLHz/5gop2xrllroYqevSeNfVQNzrQWF+VKhdo/4w9MvVqHExDJudDcsG2b2m9lO6KU9r
      nx3TfkJafe+rJOGxbS699lgw54GUFH745wNkQNqDWOf0H4KN/0V5iWI7zxdLdvcOiCEL48c2uxA+dUuOfsP2oqfNRsrhy/FtRPvjEAeH
      6mCbydvJPsz/yeT/AoGkn7Y=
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
