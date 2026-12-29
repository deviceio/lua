defmodule DemoWeb.RunExampleTest do
  # Not async: tracing the parser is node-wide.
  use DemoWeb.ConnCase, async: false

  alias Website.ClientInput

  @parse {Lua.Parser, :parse_structured, :_}

  # A browser says how long its body is, which the site asks of every request.
  defp run(conn, name, source) do
    body = Jason.encode!(%{name: name, source: source})

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("content-length", Integer.to_string(byte_size(body)))
    |> post(~p"/reference/stdlib/run", body)
  end

  defp example(conn, name) do
    conn
    |> get(~p"/reference/stdlib")
    |> html_response(200)
    |> LazyHTML.from_document()
    |> LazyHTML.query("[data-example='#{name}'] [data-example-view]")
    |> LazyHTML.text()
  end

  test "runs an example as the page shows it", %{conn: conn} do
    source = example(conn, "string.rep")

    assert %{"status" => "ok", "output" => output, "error" => nil} =
             conn |> run("string.rep", source) |> json_response(200)

    assert %{status: :ok, output: ^output} = Website.LuaSandbox.run(source)
    assert output != ""
  end

  test "runs the edited text, not the example", %{conn: conn} do
    assert %{"status" => "ok", "output" => "edited", "returns" => ["2"]} =
             conn |> run("string.rep", "print('edited') return 1 + 1") |> json_response(200)
  end

  test "gives back the error of a script that fails", %{conn: conn} do
    assert %{"status" => "error", "output" => "before", "error" => error} =
             conn |> run("error", "print('before') error('boom')") |> json_response(200)

    assert error =~ "boom"
  end

  test "keeps the Playground's limits", %{conn: conn} do
    assert %{"status" => "timeout"} =
             conn |> run("print", "while true do end") |> json_response(200)

    assert %{"output" => output} =
             conn |> run("print", "for i = 1, 100000 do print(i) end") |> json_response(200)

    assert String.ends_with?(output, "\n… output truncated")
    assert byte_size(output) < 110_000
  end

  test "refuses a source over the limit without running it", %{conn: conn} do
    over = "print(1) --" <> String.duplicate("x", ClientInput.max_source_bytes())

    assert %{"status" => "error", "output" => "", "error" => error} =
             conn |> run("print", over) |> json_response(200)

    assert error =~ "over #{ClientInput.max_source_bytes()} bytes"
  end

  test "opens no more than the entry's example needs", %{conn: conn} do
    for {name, source} <- [
          {"string.rep", "return os.getenv('HOME')"},
          {"string.rep", "return load('return 1')"},
          {"io.write", "return os.getenv('HOME')"},
          {"load", "return os.getenv('HOME')"},
          {"debug.traceback", "return os.getenv('HOME')"}
        ] do
      assert %{"status" => "error", "error" => error} =
               conn |> run(name, source) |> json_response(200)

      assert error =~ "sandboxed", name
    end
  end

  test "gives a file system example one in memory, and catches what it writes", %{conn: conn} do
    source = """
    local f = io.open("mix.exs")
    print(f)
    io.write("a", "b\\n")
    io.stdout:write("\\xff")
    """

    assert %{"status" => "ok", "output" => "nil\nab\n\uFFFD"} =
             conn |> run("io.write", source) |> json_response(200)

    over = "local f = io.open('big', 'w') print(f:write(('x'):rep(2000000)))"

    assert %{"status" => "ok", "output" => refused} =
             conn |> run("io.write", over) |> json_response(200)

    assert refused =~ "nil"
  end

  test "gives require no directory to read a module from", %{conn: conn} do
    for source <- ["require('mix')", "package.path = './?.exs' require('mix')"] do
      assert %{"status" => "error", "error" => error} =
               conn |> run("require", source) |> json_response(200)

      assert error =~ "module 'mix' not found", error
      refute error =~ "no file", error
    end
  end

  test "has no run for what the page gives no Run button", %{conn: conn} do
    for name <- ["os.getenv", "coroutine.create", "nothing"] do
      assert conn |> run(name, "print(1)") |> response(400)
    end
  end

  test "asks for the page's token", %{conn: conn} do
    conn = Plug.Conn.put_private(conn, :plug_skip_csrf_protection, false)

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      run(conn, "print", "print(1)")
    end
  end

  describe "where source is parsed" do
    setup do
      {:module, _} = Code.ensure_loaded(Lua.Parser)
      :erlang.trace_pattern(@parse, true, [])
      :erlang.trace(:all, true, [:call])

      on_exit(fn -> :erlang.trace_pattern(@parse, false, []) end)
    end

    # Every process that parsed a source holding `marker`, since the last call.
    defp parsers(marker, found \\ []) do
      ref = :erlang.trace_delivered(:all)
      receive do: ({:trace_delivered, :all, ^ref} -> :ok)
      collect(marker, found)
    end

    defp collect(marker, found) do
      receive do
        {:trace, pid, :call, {Lua.Parser, :parse_structured, [source | _]}} ->
          collect(marker, if(source =~ marker, do: [pid | found], else: found))

        {:trace, _, _, _} ->
          collect(marker, found)
      after
        0 -> Enum.reverse(found)
      end
    end

    test "nowhere when the page is served, and only in the run's own process on Run",
         %{conn: conn} do
      :erlang.trace(self(), false, [:call])
      tracer = self()

      requester =
        spawn_link(fn ->
          receive do: (:go -> :ok)
          conn |> get(~p"/reference/stdlib") |> html_response(200)
          send(tracer, :served)
          receive do: (:run -> :ok)
          conn |> run("print", "return 'marker-77'") |> json_response(200)
          send(tracer, :ran)
        end)

      :erlang.trace(requester, true, [:call])

      send(requester, :go)
      assert_receive :served, 5_000
      assert parsers("") == []

      send(requester, :run)
      assert_receive :ran, 5_000
      assert [runner] = parsers("marker-77")
      assert runner != requester
    end
  end
end
