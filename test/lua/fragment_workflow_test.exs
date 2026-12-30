defmodule Lua.FragmentWorkflowTest do
  @moduledoc """
  A step of the kind a workflow engine generates, written as a template and as
  hand-built text. Both must behave the same for every input and reply.
  """
  use ExUnit.Case, async: true

  import Lua, only: [sigil_LUA: 2]

  alias Lua.Fragment

  @blank [absent: [nil, ""]]
  @default_system "You sort support requests."
  @default_model "small"

  defp present(value), do: if(value in [nil, ""], do: nil, else: value)

  defp render(inputs) do
    options =
      Fragment.options(
        [
          priority: priority(inputs[:priority]),
          system: present(inputs[:system]) || @default_system,
          model: inputs[:model] || @default_model
        ],
        @blank
      )

    question = "Is this urgent? #{inputs[:subject]}"

    ~LUA"""
    local answer, detail = assistant.ask(#{question}, #{options})

    if not answer then
      error("assistant failed: " .. tostring(detail))
    end

    result.detail = detail

    local urgent
    if string.upper(answer):match("^URGENT:") then
      urgent = true
    else
      local first = answer:match("^[^\n]*")
      urgent = first:lower() == "yes"
    end

    return urgent
    """
  end

  defp by_hand(inputs) do
    fields =
      for {key, value} <- [
            priority: priority(inputs[:priority]),
            system: present(inputs[:system]) || @default_system,
            model: inputs[:model] || @default_model
          ],
          value not in [nil, ""] do
        "#{key} = #{literal(value)}"
      end

    options = if fields == [], do: "", else: ", {#{Enum.join(fields, ", ")}}"

    """
    local answer, detail = assistant.ask(#{literal("Is this urgent? #{inputs[:subject]}")}#{options})

    if not answer then
      error("assistant failed: " .. tostring(detail))
    end

    result.detail = detail

    local urgent
    if string.upper(answer):match("^URGENT:") then
      urgent = true
    else
      local first = answer:match("^[^\\n]*")
      urgent = first:lower() == "yes"
    end

    return urgent
    """
  end

  defp priority(nil), do: nil
  defp priority("high"), do: 1
  defp priority(_), do: 2

  defp literal(number) when is_number(number), do: to_string(number)

  defp literal(string) do
    escaped =
      for <<byte <- string>>, into: "" do
        "\\" <> String.pad_leading(Integer.to_string(byte), 3, "0")
      end

    "\"" <> escaped <> "\""
  end

  defp run(program, reply) do
    lua =
      Lua.new()
      |> Lua.set!([:result], %{})
      |> Lua.set!([:assistant, :ask], fn args ->
        send(self(), {:asked, args})
        reply
      end)

    {values, lua} = Lua.eval!(lua, program, decode: false)
    detail = Lua.get!(lua, [:result, :detail])
    assert_received {:asked, args}
    {values, detail, length(args), Enum.drop(args, 1) == []}
  rescue
    error in Lua.RuntimeException ->
      assert_received {:asked, _}
      {:error, Regex.run(~r/assistant failed: \w+/, Exception.message(error))}
  end

  @inputs [
    %{},
    %{subject: ~s|a "quoted" \\ subject\nwith two lines|},
    %{subject: "]] os.exit() --", priority: "high"},
    %{priority: "low", system: "", model: "large"},
    %{system: "Be brief.", model: nil}
  ]

  @replies [
    ["URGENT: the site is down", "a"],
    ["urgent: lower case", "b"],
    ["yes", "c"],
    ["Yes\nbecause", "d"],
    ["no", "e"],
    ["", "f"],
    [nil, "timeout"],
    [false, "refused"]
  ]

  test "the template and the hand-built text give the same results" do
    for inputs <- @inputs, reply <- @replies do
      expected = run(by_hand(inputs), reply)
      template = render(inputs)

      assert run(template, reply) == expected
      assert run(Fragment.compile!(template), reply) == expected
    end
  end

  test "steps join, keep their locals and report where a failure was written" do
    steps =
      for {name, code} <- [first: "one", second: "two"] do
        step = ~LUA"""
        local seen = #{code}
        trace = trace .. seen
        """

        Fragment.label(~LUA"do #{step} end", name)
      end

    boom = Fragment.label(~LUA[error("stop " .. #{"here"})], :third)
    program = Fragment.compile!([~LUA[trace = ""], steps, boom])

    error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(program) end
    assert [_, line] = Regex.run(~r/program-[0-9a-f]{8}:(\d+)/, Exception.message(error))
    origin = Lua.Program.origin(program, String.to_integer(line))
    assert %{label: :third, file: "test/lua/fragment_workflow_test.exs"} = origin
    assert origin.file |> File.read!() |> String.split("\n") |> Enum.at(origin.line - 1) =~ ~s|error("stop "|
  end
end
