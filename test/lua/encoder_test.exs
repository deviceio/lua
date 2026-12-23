defmodule Lua.EncoderTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Lua.Test.Encoder.Account
  alias Lua.Test.Encoder.Broken
  alias Lua.Test.Encoder.Loop
  alias Lua.Test.Encoder.Money
  alias Lua.Test.Encoder.Secret
  alias Lua.Test.Encoder.User
  alias Lua.Test.Encoder.Wrapper
  alias Lua.VM.Limits
  alias Lua.VM.State
  alias Lua.VM.Value

  @user %User{id: 1, name: "Ada", password_hash: "hunter2"}

  defp round_trip(value) do
    {encoded, lua} = Lua.encode!(Lua.new(), value)
    lua |> Lua.decode!(encoded) |> normalize()
  end

  defp normalize(list) when is_list(list), do: list |> Enum.map(fn {k, v} -> {k, normalize(v)} end) |> Enum.sort()
  defp normalize(other), do: other

  describe "Lua.encode!/2 with structs" do
    test "only: shows the named fields" do
      assert round_trip(@user) == [{"friends", []}, {"id", 1}, {"name", "Ada"}]
    end

    test "except: hides the named fields" do
      assert round_trip(%Account{email: "a@b.c", token: "hunter2"}) == [{"email", "a@b.c"}]
    end

    test "a hand-written implementation chooses the shape" do
      assert round_trip(%Money{cents: 150}) == [{"amount", 1.5}, {"currency", "USD"}]
    end

    test "structs nested in lists, maps, keyword lists and other structs" do
      friend = %User{id: 2, name: "Grace"}
      user = %{@user | friends: [friend]}
      shown = [{"friends", []}, {"id", 2}, {"name", "Grace"}]

      assert [{1, outer}] = round_trip([user])
      assert {"friends", [{1, shown}]} in outer
      assert round_trip(%{"f" => friend}) == [{"f", shown}]
      assert round_trip(f: friend) == [{"f", shown}]
    end

    test "an implementation may return any value encode!/2 accepts" do
      for value <- [nil, true, 1, 1.5, "s", :inf, :neg_inf, :nan] do
        assert {^value, _} = Lua.encode!(Lua.new(), %Wrapper{value: value})
      end

      assert {"atom", _} = Lua.encode!(Lua.new(), %Wrapper{value: :atom})
      assert {{:udref, _}, _} = Lua.encode!(Lua.new(), %Wrapper{value: {:userdata, @user}})
      assert {{:native_func, _}, _} = Lua.encode!(Lua.new(), %Wrapper{value: fn args -> args end})
      assert {2, _} = Lua.encode!(Lua.new(), %Wrapper{value: %Wrapper{value: 2}})

      {ref, lua} = Lua.encode!(Lua.new(), %{a: 1})
      assert {^ref, _} = Lua.encode!(lua, %Wrapper{value: ref})
    end

    test "standard date and time structs become ISO 8601 strings" do
      for {value, string} <- [
            {~D[2026-03-01], "2026-03-01"},
            {~T[12:30:00], "12:30:00"},
            {~N[2026-03-01 12:30:00], "2026-03-01T12:30:00"},
            {~U[2026-03-01 12:30:00Z], "2026-03-01T12:30:00Z"}
          ] do
        assert {^string, _} = Lua.encode!(Lua.new(), value)
      end
    end

    test "a struct in userdata is left alone" do
      {ref, lua} = Lua.encode!(Lua.new(), {:userdata, %Secret{}})
      assert Lua.decode!(lua, ref) == {:userdata, %Secret{}}
    end

    test "a struct without an implementation raises and leaves its fields out" do
      for value <- [%Secret{}, %{a: [%Secret{}]}] do
        error = assert_raise Lua.RuntimeException, fn -> Lua.encode!(Lua.new(), value) end
        message = Exception.message(error)

        assert message =~ "Lua.Test.Encoder.Secret struct"
        assert message =~ "@derive {Lua.Encoder, only: [...]}"
        assert message =~ "defimpl Lua.Encoder, for: Lua.Test.Encoder.Secret"
        refute message =~ "hunter2"
      end

      assert_raise Lua.RuntimeException, ~r/MapSet struct/, fn -> Lua.encode!(Lua.new(), MapSet.new()) end
      assert_raise Lua.RuntimeException, ~r/Range struct/, fn -> Lua.encode!(Lua.new(), 1..3) end
    end

    test "an implementation which loops raises" do
      for shape <- [:self, :list, :map] do
        assert_raise Lua.RuntimeException, ~r/more than 10000 structs inside one another/, fn ->
          Lua.encode!(Lua.new(), %Loop{shape: shape})
        end
      end
    end

    test "structs up to the depth limit are encoded" do
      nest = fn depth -> Enum.reduce(1..depth, 1, fn _, inner -> %Wrapper{value: inner} end) end

      assert {1, _} = Lua.encode!(Lua.new(), nest.(Limits.max_encoder_depth()))

      assert_raise Lua.RuntimeException, fn ->
        Lua.encode!(Lua.new(), nest.(Limits.max_encoder_depth() + 1))
      end
    end

    test "an error raised inside an implementation is reported as itself" do
      error = assert_raise Lua.RuntimeException, fn -> Lua.encode!(Lua.new(), %Broken{}) end

      assert %ArgumentError{} = error.original
      refute Exception.message(error) =~ "Failed to encode"
    end

    test "a struct as a key in what an implementation returns raises" do
      assert_raise Lua.RuntimeException, ~r/Secret struct as a table key/, fn ->
        Lua.encode!(Lua.new(), %Wrapper{value: %{%Secret{} => 1}})
      end
    end

    test "Lua.set!/3 and Lua.encode_list!/2 use the protocol" do
      lua = Lua.set!(Lua.new(), [:user], @user)
      assert {["Ada", nil], _} = Lua.eval!(lua, "return user.name, user.password_hash")

      assert {[{:tref, _}, "2026-03-01"], _} = Lua.encode_list!(Lua.new(), [@user, ~D[2026-03-01]])
    end
  end

  describe "deriving" do
    test "needs :only or :except" do
      for derive <- ["Lua.Encoder", "{Lua.Encoder, []}", "{Lua.Encoder, only: [:a], except: [:a]}"] do
        assert_raise ArgumentError, ~r/needs either :only or :except/, fn -> derive(derive) end
      end
    end

    test "refuses a field the struct does not have" do
      for option <- ["only", "except"] do
        assert_raise ArgumentError, ~r/names \[:passwrd\], which the struct does not have/, fn ->
          derive("{Lua.Encoder, #{option}: [:passwrd]}")
        end
      end
    end

    defp derive(derive) do
      Code.compile_string("""
      defmodule Lua.EncoderTest.Derived#{System.unique_integer([:positive])} do
        @derive #{derive}
        defstruct [:a]
      end
      """)
    end
  end

  defmodule Api do
    @moduledoc false
    use Lua.API, scope: "api"

    @user %User{id: 1, name: "Ada", password_hash: "hunter2"}

    deflua(map, do: %{name: "Ada"})
    deflua(maps, do: [[%{id: 1}, %{id: 2}]])
    deflua(two_maps, do: [%{id: 1}, %{id: 2}])
    deflua(user, do: @user)
    deflua(users, do: [[@user]])
    deflua(date, do: ~D[2026-03-01])
    deflua(atom, do: :ok)
    deflua(userdata, do: {:userdata, @user})
    deflua(userdata_list, do: [{:userdata, 1}, {:userdata, 2}])
    deflua(nothing, do: nil)
    deflua(mixed(table), do: [table, %{a: 1}])
    deflua(helpers, do: %{double: fn [n] -> [%{result: n * 2}] end})
    deflua(secret, do: %{owner: %Secret{}})
    deflua(secret_key, do: %{%Secret{} => 1})
    deflua(userdata_key, do: %{{:userdata, "hunter2"} => 1})
    deflua(tuple, do: %{token: "hunter2", at: {1, 2}})
    deflua(state_alone(), state, do: state)

    deflua with_state(), state do
      {ref, state} = Lua.encode!(state, %{n: 1})
      {[ref, @user], state}
    end

    deflua map_with_state(), state do
      {%{id: 7}, Lua.set!(state, [:seen], true)}
    end

    deflua(map_with_state_alone(), _state, do: %{id: 8})

    @variadic true
    deflua(pack(args), do: %{n: length(args)})
  end

  describe "returns of deflua and Lua.set!/3 functions" do
    setup do
      %{lua: Lua.load_api(Lua.new(), Api)}
    end

    for {code, expected} <- [
          {"return api.map().name", ["Ada"]},
          {"local t = api.maps() return #t, t[2].id", [2, 2]},
          {"local a, b = api.two_maps() return a.id, b.id", [1, 2]},
          {"local u = api.user() return u.name, u.password_hash", ["Ada", nil]},
          {"return api.users()[1].name", ["Ada"]},
          {"return api.date()", ["2026-03-01"]},
          {"return api.atom()", ["ok"]},
          {"return type(api.userdata())", ["userdata"]},
          {"local a, b = api.userdata_list() return type(a), type(b)", ["userdata", "userdata"]},
          {"return select('#', api.nothing())", [0]},
          {"local t = {} local a, b = api.mixed(t) return a == t, b.a", [true, 1]},
          {"return api.helpers().double(4).result", [8]},
          {"local t, u = api.with_state() return t.n, u.name", [1, "Ada"]},
          {"local t = api.map_with_state() return t.id, seen", [7, true]},
          {"return api.map_with_state_alone().id", [8]},
          {"return api.pack(1, 2, 3).n", [3]}
        ] do
      test code, %{lua: lua} do
        assert {unquote(Macro.escape(expected)), _} = Lua.eval!(lua, unquote(code))
      end
    end

    test "Lua.set!/3 functions of both arities return the same shapes" do
      lua =
        Lua.new()
        |> Lua.set!([:one], fn _ -> @user end)
        |> Lua.set!([:two], fn _, state -> {[%{id: 2}], state} end)
        |> Lua.set!([:three], fn _, _ -> %{id: 3} end)
        |> Lua.set!([:nested], %{f: fn _ -> %{id: 4} end})

      assert {["Ada", 2, 3, 4], _} = Lua.eval!(lua, "return one().name, two().id, three().id, nested.f().id")
    end

    test "Lua.call_function!/3 sees the encoded value", %{lua: lua} do
      assert {[{:tref, _} = ref], lua} = Lua.call_function!(lua, [:api, :map], [])
      assert Lua.decode!(lua, ref) == [{"name", "Ada"}]
    end

    for {name, message} <- [
          {"secret", "cannot encode Lua.Test.Encoder.Secret struct"},
          {"secret_key", "cannot encode a Lua.Test.Encoder.Secret struct as a table key"},
          {"userdata_key", "cannot encode a term that is not a Lua value as a table key"},
          {"tuple", "deflua functions must return encoded data"},
          {"state_alone", "return {values, lua}"}
        ] do
      test "#{name} raises for the host and is hidden from the script", %{lua: lua} do
        error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "return api.#{unquote(name)}()") end
        message = Exception.message(error)

        assert message =~ "api.#{unquote(name)}() failed, "
        assert message =~ unquote(message)
        refute message =~ "hunter2"

        assert {[false, "error in host function"], _} = Lua.eval!(lua, "return pcall(api.#{unquote(name)})")
      end
    end

    test "a returned function is measured as one the callback encodes itself" do
      big = Enum.to_list(1..100)
      callback = fn _ -> [length(big)] end

      returned = fn _ -> %{g: callback} end

      encoded = fn _, state ->
        {table, state} = Lua.encode!(state, %{g: callback})
        {[table], state}
      end

      outcomes =
        for limit <- [50, 150, 250, 1000, 100_000] do
          [a, b] =
            for f <- [returned, encoded] do
              lua = [max_function_terms: limit] |> Lua.new() |> Lua.set!([:f], f)

              try do
                {[100], _} = Lua.eval!(lua, "return f().g()")
                :ok
              rescue
                Lua.RuntimeException -> :refused
              end
            end

          assert a == b, "limit #{limit}: returned #{a}, encoded #{b}"
          a
        end

      assert :ok in outcomes
      assert :refused in outcomes
    end

    # Measuring first would charge a state which the encoding error then drops.
    test "nothing is measured when another returned value cannot be encoded" do
      big = Enum.to_list(1..100)
      callback = fn _ -> [length(big)] end
      lua = [max_function_terms: 50] |> Lua.new() |> Lua.set!([:f], fn _ -> [%{g: callback}, %URI{}] end)

      error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "return f()") end

      assert Exception.message(error) =~ "cannot encode URI struct"
    end

    test "an implementation may return a table reference as decode: false gives it" do
      {[table], lua} = Lua.eval!(Lua.new(), "return {7}", decode: false)

      {encoded, lua} = Lua.encode!(lua, %Wrapper{value: table})

      assert Lua.decode!(lua, encoded) == [{1, 7}]
    end

    test "a returned function which is too large to measure keeps its own error" do
      big = Enum.to_list(1..100)
      lua = Lua.new(max_function_terms: 50)
      lua = Lua.set!(lua, [:f], fn _ -> %{g: fn _ -> big end} end)

      error = assert_raise Lua.RuntimeException, fn -> Lua.eval!(lua, "return f()") end

      assert Exception.message(error) =~ "f() failed, the function captures more than :max_function_terms (50) terms"
    end
  end

  describe "values Lua.encode!/2 accepted before" do
    defp scalar do
      one_of([
        constant(nil),
        boolean(),
        integer(),
        float(),
        string(:printable),
        atom(:alphanumeric),
        member_of([:inf, :neg_inf, :nan])
      ])
    end

    defp key, do: one_of([integer(), string(:printable), atom(:alphanumeric), boolean(), tuple({integer()})])

    defp any_term do
      tree(scalar(), fn child ->
        one_of([
          list_of(child, max_length: 4),
          map_of(key(), child, max_length: 4),
          list_of(tuple({atom(:alphanumeric), child}), max_length: 4),
          tuple({constant(:userdata), child})
        ])
      end)
    end

    # What `Lua.VM.Value.encode/3` built before there was a protocol.
    defp expected(v, state) when is_nil(v) or is_boolean(v) or is_number(v) or is_binary(v), do: {v, state}
    defp expected(v, state) when v in [:inf, :neg_inf, :nan], do: {v, state}
    defp expected(v, state) when is_atom(v), do: {Atom.to_string(v), state}
    defp expected({:userdata, v}, state), do: State.alloc_userdata(state, v)
    defp expected(map, state) when is_map(map), do: expected_table(map, state)

    defp expected(list, state) when is_list(list) do
      if Enum.all?(list, &match?({k, _} when is_atom(k), &1)),
        do: expected_table(list, state),
        else: expected_table(Enum.with_index(list, fn v, i -> {i + 1, v} end), state)
    end

    defp expected_table(pairs, state) do
      {data, state} =
        Enum.reduce(pairs, {%{}, state}, fn {k, v}, {data, state} ->
          {value, state} = expected(v, state)
          key = if is_atom(k) and not is_boolean(k) and k not in [:inf, :neg_inf], do: Atom.to_string(k), else: k
          {Map.put(data, key, value), state}
        end)

      State.alloc_table(state, data)
    end

    property "encode to the same value" do
      check all(value <- any_term(), not match?({:ok, _}, decoded_pairs(value))) do
        state = Lua.new().state
        assert Value.encode(value, state) == expected(value, state)
      end
    end

    # A list of `{key, value}` pairs with string or number keys was refused.
    defp decoded_pairs(value) do
      Value.encode(value, Lua.new().state)
      :error
    rescue
      error in [Lua.RuntimeException] ->
        if Exception.message(error) =~ "list of {key, value} pairs",
          do: {:ok, value},
          else: reraise(error, __STACKTRACE__)
    end
  end
end
