defmodule Lua.ReturnedErrorValueTest do
  @moduledoc """
  A host function returning `{:error, reason}` hands `reason` to the script's
  `pcall`, a reference of the calling state included.
  """
  use ExUnit.Case, async: true

  defmodule API do
    @moduledoc false
    use Lua.API, scope: "api"

    deflua(fail(value), do: {:error, value})
    deflua(fail_with(value), state, do: {:error, value, state})
    deflua(fail_state(value), _state, do: {:error, value})
    deflua(either(a), do: {:error, a})
    deflua(either(_a, b), do: {:error, b})

    @variadic true
    deflua(last(args), do: {:error, List.last(args)})

    deflua through(function), state do
      Lua.call_function!(state, function, [])
    end

    deflua forward(function), state do
      case Lua.call_function(state, function, []) do
        {:ok, values, state} -> {values, state}
        {:error, exception, state} -> {:error, exception.value, state}
      end
    end

    deflua(compare(a, _b), do: {:error, a})
    deflua(replace(_match), state, do: {:error, state |> Lua.get!([:subject], decode: false) |> Lua.unwrap()})
    deflua(index(t, _key), do: {:error, t})
    deflua(mine(a), do: {:error, a})
    deflua(mine(a, _b), do: {:error, a})
    deflua(mine(a, _b, _c), do: {:error, a})

    deflua made(), state do
      {ref, _discarded} = Lua.encode!(state, %{"code" => 1})
      {:error, ref}
    end

    deflua made_userdata(), state do
      {ref, _discarded} = Lua.encode!(state, {:userdata, :thing})
      {:error, ref}
    end
  end

  @modes [off: [], auto: [gc: :auto, gc_minor_after: 1, gc_major_pause: 100]]

  defp lua(opts), do: Lua.load_api(Lua.new(opts), API)

  for {mode, opts} <- @modes do
    describe "with gc #{mode}" do
      @describetag opts: opts

      test "the script gets the value it passed in", %{opts: opts} do
        script = """
        local function check(value, f, ...)
          local ok, e = pcall(f, ...)
          local fill = {{}, {}, {}}
          assert(not ok)
          assert(rawequal(e, value), tostring(e))
        end

        for _, value in ipairs({{code = 9}, function() end, print, coroutine or "none"}) do
          check(value, api.fail, value)
          check(value, api.fail_with, value)
          check(value, api.fail_state, value)
          check(value, api.either, value)
          check(value, api.either, 1, value)
          check(value, api.last, 1, 2, value)
          check(value, api.through, function() api.fail(value) end)
          check(value, api.through, function() api.through(function() api.fail(value) end) end)
          check(value, api.forward, function() api.fail(value) end)
        end

        local _, x = xpcall(api.fail, function(e) return e end, {code = 9})
        return x.code
        """

        assert {[9], _} = Lua.eval!(lua(opts), script)
      end

      test "the script gets the value from a callback a library function ran", %{opts: opts} do
        script = """
        local first, second = {2}, {1}
        local _, sorted = pcall(table.sort, {first, second}, api.compare)

        subject = {code = 9}
        local _, replaced = pcall(string.gsub, "a", "a", api.replace)

        local proxy = setmetatable({}, {__index = api.index})
        local _, indexed = pcall(function() return proxy.name end)

        return sorted == first or sorted == second, replaced == subject, indexed == proxy
        """

        assert {[true, true, true], _} = Lua.eval!(lua(opts), script)
      end

      test "the script gets the value from a metamethod", %{opts: opts} do
        events = [
          __index: "return mt.name",
          __newindex: "mt.name = 1",
          __add: "return mt + 1",
          __unm: "return -mt",
          __len: "return #mt",
          __concat: "return mt .. 'x'",
          __lt: "return mt < mt",
          __le: "return mt <= mt",
          __eq: "return mt == setmetatable({}, getmetatable(mt))",
          __call: "return mt()",
          __tostring: "return tostring(mt)"
        ]

        for {event, body} <- events do
          script = """
          mt = setmetatable({}, {#{event} = api.mine})
          local ok, e = pcall(function() #{body} end)
          return ok, rawequal(e, mt)
          """

          {values, _} = Lua.eval!(lua(opts), script)
          assert {event, values} == {event, [false, true]}
        end
      end

      test "userdata comes back as it went in", %{opts: opts} do
        {userdata, lua} = Lua.encode!(lua(opts), {:userdata, :thing})
        lua = Lua.set!(lua, [:thing], userdata)

        assert {[true], _} = Lua.eval!(lua, "local _, e = pcall(api.fail, thing) return e == thing")
      end

      test "the host finds the value on the exception", %{opts: opts} do
        {[table], lua} = Lua.eval!(lua(opts), "kept = {code = 9} return kept", decode: false)
        table = Lua.unwrap(table)

        assert {:error, exception, lua} = Lua.call_function(lua, [:api, :fail], [table])
        assert exception.value == table
        assert exception.original.value == table
        assert exception.state == nil
        assert [{"code", 9}] = Lua.decode!(lua, exception.value)

        exception = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "api.fail(kept)") end
        assert exception.value == table
      end

      test "a reference that is not in the calling state is refused", %{opts: opts} do
        for {name, kind} <- [made: "a table", made_userdata: "userdata"] do
          script = """
          local ok, e = pcall(api.#{name})
          local one, two = {}, {}
          return e
          """

          message = "error value is #{kind} that is not in this Lua state"
          assert {[^message], _} = Lua.eval!(lua(opts), script)
        end
      end

      test "a value returned in another state is not handed to pcall", %{opts: opts} do
        for code <- ["api.fail({})", "api.fail(function() end)", "api.fail(print)"] do
          run = fn -> Lua.eval!(lua(opts), code) end

          for callback <- [fn _ -> run.() end, fn _, _ -> run.() end] do
            lua = Lua.set!(Lua.new(opts), [:cb], callback)

            assert {[false, "error value was raised without the Lua state" <> _], _} =
                     Lua.eval!(lua, "local mine = {} return pcall(cb)")
          end
        end
      end

      test "a two-argument function set with set!/3 returns the value with its state", %{opts: opts} do
        lua = Lua.set!(Lua.new(opts), [:fail], fn [value], state -> {:error, value, state} end)

        assert {[true], _} = Lua.eval!(lua, "local t = {} local _, e = pcall(fail, t) return e == t")
      end
    end
  end
end
