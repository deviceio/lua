defmodule Lua.DecoderTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Lua.Test.Decoder.Event
  alias Lua.Test.Decoder.Failure
  alias Lua.Test.Decoder.Guarded
  alias Lua.Test.Decoder.HandWritten
  alias Lua.Test.Decoder.Hidden
  alias Lua.Test.Decoder.Locked
  alias Lua.Test.Decoder.Probe
  alias Lua.Test.Decoder.Record
  alias Lua.Test.Decoder.Strict
  alias Lua.Test.Decoder.Team
  alias Lua.Test.Decoder.Underived
  alias Lua.Test.Decoder.User

  doctest Lua.Decoder

  # What `script` returns, read as `target`.
  defp read(script, target, opts \\ []) do
    {[ref], lua} = Lua.eval!(Lua.new(opts), script, decode: false)
    Lua.decode!(lua, ref, into: target)
  end

  defp message(script, target, opts \\ []) do
    error = assert_raise Lua.RuntimeException, fn -> read(script, target, opts) end
    Exception.message(error)
  end

  describe "into a struct" do
    test "reads the struct's fields and drops other keys" do
      assert read("return {id = 1, name = 'Ada', extra = true, [1] = 2}", User) == %User{id: 1, name: "Ada"}
    end

    test "a missing field keeps the default" do
      assert read("return {id = 1}", User) == %User{id: 1, name: nil, role: "member"}
      assert read("return {}", User) == %User{}
    end

    test "false is a value, not an absence" do
      assert read("return {role = false}", User).role == false
    end

    test "nested tables are maps and lists" do
      assert read("return {name = {first = 'A', tags = {'x'}, none = {}}}", User).name ==
               %{"first" => "A", "tags" => ["x"], "none" => %{}}
    end

    test "an empty table is [] in a field whose default is a list" do
      assert %Record{tags: [], meta: %{}} = read("return {tags = {}, meta = {}}", Record)
    end

    test "a missing enforced key raises and names it" do
      message = message("return {id = 1}", Strict)

      assert message =~ "cannot decode into Lua.Test.Decoder.Strict"
      assert message =~ ":name"
      assert read("return {id = 1, name = 'n'}", Strict) == %Strict{id: 1, name: "n"}
    end

    test "reads an exception struct" do
      assert read("return {message = 'm', __exception__ = false}", Failure) == %Failure{message: "m"}
    end

    test "a script cannot choose the type" do
      script = """
      return {
        __struct__ = 'Elixir.Lua.Test.Decoder.Strict',
        ['Elixir.__struct__'] = 'x',
        __exception__ = true,
        id = 1
      }
      """

      assert read(script, User) == %User{id: 1}
      assert %{"__struct__" => "Elixir.Lua.Test.Decoder.Strict"} = read(script, :map)
    end

    test "a script key does not become an atom" do
      key = "never_an_atom_#{System.unique_integer([:positive])}"

      assert read("return {['#{key}'] = 1}", User) == %User{}
      assert_raise ArgumentError, fn -> String.to_existing_atom(key) end
    end

    test "a sequence, a scalar and nil raise" do
      assert message("return {1, 2}", User) =~ "expected a table with named fields, got a sequence"
      assert message("return 'x'", User) =~ "got a string"
      assert message("return 1.5", User) =~ "got a number"
      assert message("return true", User) =~ "got a boolean"
      assert message("return nil", User) =~ "got nil"
      assert message("return print", User) =~ "got a function"
    end
  end

  describe "which fields a script can set" do
    @forged "{id = 1, name = 'n', tags = {'t'}, role = 'admin'}"

    test "only: on the derive is the allowlist, however the struct is reached" do
      expected = %Guarded{id: 1, name: "n"}

      assert read("return #{@forged}", Guarded) == expected
      assert read("return {#{@forged}}", [Guarded]) == [expected]

      {[value], _lua} = Lua.eval!("return #{@forged}")
      assert Lua.Decoder.cast!(value, Guarded) == expected

      {[list], _lua} = Lua.eval!("return {#{@forged}}")
      assert Lua.Decoder.cast!(list, [Guarded]) == [expected]
    end

    test "except: on the derive hides the named fields" do
      assert read("return #{@forged}", Hidden) == %Hidden{id: 1}
    end

    test "a hidden enforced key raises and is not taken from the script" do
      assert message("return {id = 1, token = 'forged'}", Locked) =~ ":token"
    end

    test "a struct that does not say raises, however it is reached" do
      for module <- [Underived, HandWritten, Range],
          target <- [module, [module], [[module]]] do
        error = assert_raise ArgumentError, fn -> read("return {}", target) end

        assert error.message =~ "Derive Lua.Encoder"
        assert error.message =~ "into: {#{inspect(module)}, only: [...]}"
        assert error.message =~ "from_lua/1"
        assert_raise ArgumentError, ~r/Derive Lua.Encoder/, fn -> Lua.Decoder.cast!(%{}, target) end
      end
    end

    test "only: in the target names the fields" do
      script = "return {id = 1, role = 'admin'}"

      for module <- [Underived, HandWritten] do
        expected = struct(module, id: 1)

        assert read(script, {module, only: [:id]}) == expected
        assert read("return {{id = 1, role = 'admin'}}", [{module, only: [:id]}]) == [expected]

        {[value], _lua} = Lua.eval!(script)
        assert Lua.Decoder.cast!(value, {module, only: [:id]}) == expected
      end

      assert read(script, {Underived, only: []}) == %Underived{}
    end

    test "only: in the target replaces what the derive exposes" do
      assert read("return #{@forged}", {Guarded, only: [:id]}) == %Guarded{id: 1}
      assert read("return #{@forged}", {Guarded, only: [:role]}) == %Guarded{role: "admin"}
    end

    test "only: that cannot be honoured raises ArgumentError" do
      for {target, reason} <- [
            {{Underived, only: [:rol]}, "which the struct does not have"},
            {{Underived, only: [:__struct__]}, "which the struct does not have"},
            {{Failure, only: [:__exception__]}, "which the struct does not have"},
            {{Event, only: [:name]}, "has from_lua/1"},
            {{Underived, except: [:role]}, "expected a struct module"},
            {{String, only: []}, "expected a struct module"}
          ] do
        error = assert_raise ArgumentError, fn -> read("return {}", target) end

        assert error.message =~ reason
      end
    end

    property "a script cannot set a field outside the allowlist" do
      check all(role <- binary(), id <- integer(), name <- string(:printable)) do
        lua = Lua.set!(Lua.new(), [:user], %Guarded{id: id, name: name, role: "host only"})
        lua = Lua.set!(lua, [:forged], role)
        {[ref], lua} = Lua.eval!(lua, "user.role = forged user.tags = {forged} return user", decode: false)

        assert Lua.decode!(lua, ref, into: Guarded) == %Guarded{id: id, name: name}
      end
    end
  end

  describe "into :list and [target]" do
    test "a sequence in index order, however it was built" do
      assert read("local t = {} for i = 40, 1, -1 do t[i] = i end return t", :list) == Enum.to_list(1..40)
      assert read("return {}", :list) == []
      assert read("return {}", [User]) == []
    end

    test "a list of structs" do
      assert read("return {{id = 1}, {id = 2}}", [User]) == [%User{id: 1}, %User{id: 2}]
    end

    test "a list of lists" do
      assert read("return {{1}, {}}", [:list]) == [[1], []]
      assert read("return {{{id = 1}}}", [[User]]) == [[%User{id: 1}]]
    end

    test "says which key breaks the sequence" do
      assert message("return {1, 2, [4] = 4}", :list) =~ "cannot decode into :list: expected a sequence, but index 3"
      assert message("return {[2] = 2}", :list) =~ "index 1 is missing"
      assert message("return {[0] = 0, 1}", :list) =~ "the table has the key 0, and a sequence starts at 1"
      assert message("return {[-3] = 0}", :list) =~ "the key -3"
      assert message("return {1, name = 'n'}", :list) =~ ~s(the table has the string key "name")
      assert message("return {[1.5] = 1}", :list) =~ "the key 1.5, which is not an integer"
      assert message("return {[true] = 1}", :list) =~ "the key true, which is not an integer"
      assert message("return {id = 1}", [User]) =~ "cannot decode into [Lua.Test.Decoder.User]"
    end

    test "names the element that failed" do
      assert message("return {{id = 1}, 2}", [User]) =~ "element 2: expected a table with named fields"
      assert message("return {{{}}, {{}, 2}}", [[User]]) =~ "element 2: element 2:"
    end

    test "nil and scalars raise" do
      assert message("return nil", :list) =~ "expected a table, got nil"
      assert message("return 3", :list) =~ "expected a table, got a number"
    end
  end

  describe "into :map" do
    test "keeps every key" do
      assert read("return {10, x = 1, [1.5] = 2, [true] = 3}", :map) ==
               %{1 => 10, "x" => 1, 1.5 => 2, true => 3}
    end

    test "a sequence is keyed from 1, and the empty table is %{}" do
      assert read("return {'a', 'b'}", :map) == %{1 => "a", 2 => "b"}
      assert read("return {}", :map) == %{}
    end

    test "a scalar raises" do
      assert message("return 'x'", :map) =~ "cannot decode into :map: expected a table, got a string"
    end
  end

  describe "into a module with from_lua/1" do
    test "parses and validates" do
      assert read("return {name = 'launch', on = '2026-01-02'}", Event) ==
               %Event{name: "launch", on: ~D[2026-01-02]}

      assert message("return {name = 'launch', on = 'soon'}", Event) =~
               "cannot decode into Lua.Test.Decoder.Event: :invalid_format"

      assert message("return {}", Event) =~ "expected a name and a date"
    end

    test "nested structs are read with cast!/2" do
      assert read("return {owner = {id = 1}, members = {{id = 2}}}", Team) ==
               %Team{owner: %User{id: 1}, members: [%User{id: 2}]}

      assert read("return {owner = {id = 1}, members = {}}", Team).members == []
      assert message("return {owner = 1}", Team) =~ "cannot decode into Lua.Test.Decoder.User"
    end

    test "receives what is documented" do
      assert read("return {a = {1, 2}, b = {}, c = {x = 1.5}}", Probe) ==
               %{"a" => [1, 2], "b" => %{}, "c" => %{"x" => 1.5}}

      assert read("return {1, 2}", Probe) == [1, 2]
      assert read("return {}", Probe) == %{}
      assert read("return 'x'", Probe) == "x"
      assert read("return nil", Probe) == nil
    end

    test "as the elements of a list" do
      assert read("return {{a = 1}, {}}", [Probe]) == [%{"a" => 1}, %{}]
      assert message("return {{}, {['return'] = 'error'}}", [Probe]) =~ "element 2: {:bad, 1}"
    end

    test "every failure is a Lua.RuntimeException naming the module" do
      for {return, reason} <- [
            {"error", "{:bad, 1}"},
            {"exception", "no good"},
            {"bare", "from_lua/1 returned neither {:ok, value} nor {:error, reason}"},
            {"raise", "from_lua/1 raised ArgumentError: boom"},
            {"throw", "from_lua/1 threw"}
          ] do
        message = message("return {['return'] = '#{return}'}", Probe)

        assert message =~ "cannot decode into Lua.Test.Decoder.Probe: #{reason}"
      end
    end

    test "a failure inside a deflua is a Lua error the script can catch" do
      lua =
        Lua.set!(Lua.new(), [:take], fn [arg], state ->
          Lua.decode!(state, arg, into: Probe)
          {[], state}
        end)

      assert {[false], _} = Lua.eval!(lua, "return (pcall(take, {['return'] = 'throw'}))")

      assert_raise Lua.RuntimeException, ~r/from_lua\/1 threw/, fn ->
        Lua.eval!(lua, "take({['return'] = 'throw'})")
      end
    end
  end

  describe "options" do
    test "without :into it is decode!/2" do
      {[ref], lua} = Lua.eval!(Lua.new(), "return {1}", decode: false)

      assert Lua.decode!(lua, ref, []) == Lua.decode!(lua, ref)
    end

    test "a target that is none of the kinds raises ArgumentError" do
      for target <- [nil, :set, String, "User", [], [User, User], {User}, %User{}] do
        assert_raise ArgumentError, ~r/cannot decode into/, fn -> read("return {}", target) end
        assert_raise ArgumentError, ~r/cannot decode into/, fn -> Lua.Decoder.cast!(%{}, target) end
      end
    end

    test "an unknown option raises" do
      assert_raise ArgumentError, fn -> Lua.decode!(Lua.new(), 1, as: User) end
    end

    test "a value that is not encoded raises as decode!/2 does" do
      assert_raise Lua.RuntimeException, ~r/Failed to decode/, fn ->
        Lua.decode!(Lua.new(), %{}, into: :map)
      end
    end
  end

  describe "limits and cycles" do
    test ":max_decode_nodes applies, also to keys the struct drops" do
      script = "local t = {id = 1} for i = 1, 100 do t['k' .. i] = i end return t"

      assert message(script, User, max_decode_nodes: 50) =~ "decoded value exceeds :max_decode_nodes (50)"
      assert read(script, User, max_decode_nodes: 500) == %User{id: 1}
    end

    test "a cyclic table ends where it repeats, as with decode!/2" do
      assert %User{id: 1, name: {:tref, _}} = read("local t = {id = 1} t.name = t return t", User)
      assert [{:tref, _}] = read("local t = {} t[1] = t return t", :list)
      assert %{"other" => %{"back" => {:tref, _}}} = read("local t = {} t.other = {back = t} return t", :map)

      clique =
        "local t = {} for i = 1, 12 do t[i] = {} end for i = 1, 12 do for j = 1, 12 do t[i][j] = t[j] end end return t"

      assert message(clique, [:list], max_decode_nodes: 1_000) =~ "max_decode_nodes"
    end
  end

  describe "round trips" do
    defp scalar, do: one_of([integer(), float(), boolean(), binary()])

    defp record do
      gen all(
            id <- integer(),
            score <- float(),
            name <- binary(),
            active <- boolean(),
            tags <- list_of(scalar(), max_length: 8),
            meta <-
              map_of(
                string(:alphanumeric, min_length: 1),
                one_of([
                  scalar(),
                  list_of(integer(), min_length: 1, max_length: 4),
                  map_of(string(:alphanumeric, min_length: 1), scalar(), min_length: 1, max_length: 3)
                ]),
                max_length: 4
              )
          ) do
        %Record{id: id, score: score, name: name, active: active, tags: tags, meta: meta}
      end
    end

    property "encode! then decode! gives the struct back" do
      check all(record <- record()) do
        {ref, lua} = Lua.encode!(Lua.new(), record)

        assert Lua.decode!(lua, ref, into: Record) == record
      end
    end

    property "a list of structs comes back in order" do
      check all(records <- list_of(record(), max_length: 5)) do
        {ref, lua} = Lua.encode!(Lua.new(), records)

        assert Lua.decode!(lua, ref, into: [Record]) == records
      end
    end

    property "what a script changes is seen" do
      check all(record <- record(), name <- binary()) do
        lua = Lua.set!(Lua.new(), [:new_name], name)
        lua = Lua.set!(lua, [:record], record)

        {[ref], lua} =
          Lua.eval!(lua, "record.name = new_name record.tags[#record.tags + 1] = 'seen' return record", decode: false)

        assert Lua.decode!(lua, ref, into: Record) == %{record | name: name, tags: record.tags ++ ["seen"]}
      end
    end

    test "a nil field comes back as the default" do
      {ref, lua} = Lua.encode!(Lua.new(), %Record{tags: nil})

      assert Lua.decode!(lua, ref, into: Record).tags == []
    end
  end
end
