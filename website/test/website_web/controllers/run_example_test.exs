defmodule DemoWeb.RunExampleTest do
  # Not async: tracing the parser is node-wide.
  use DemoWeb.ConnCase, async: false

  alias Website.ClientInput
  alias Website.RunGate

  @parse {Lua.Parser, :parse_structured, :_}

  # A test of what a run hands back must not turn on how busy the machine is,
  # so its run gets far longer than a page gives one. A test of the page's own
  # deadline is tagged, and keeps it.
  setup context do
    if !context[:page_deadline] do
      Application.put_env(:website, :page_timeout_ms, 30_000)
      on_exit(fn -> Application.delete_env(:website, :page_timeout_ms) end)
    end

    :ok
  end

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

  @tag :page_deadline
  test "stops a run at the Playground's deadline", %{conn: conn} do
    assert %{"status" => "timeout", "error" => error} =
             conn |> run("print", "while true do end") |> json_response(200)

    assert error == "Execution timed out after 1500ms"
  end

  test "keeps the Playground's output limits", %{conn: conn} do
    assert %{"output" => output} =
             conn |> run("print", "for i = 1, 100000 do print(i) end") |> json_response(200)

    assert String.ends_with?(output, "\n… output truncated")
    assert byte_size(output) < 110_000
  end

  # The page's visitor holds a slot and has as many runs waiting as one visitor
  # may, so the gate turns their next one away at once. Anyone else still runs.
  test "counts a run against its visitor", %{conn: conn} do
    from = &Plug.Conn.put_req_header(conn, "fly-client-ip", &1)
    visitor = "192.0.2.1" |> from.() |> get(~p"/reference/stdlib") |> get_session("visitor")
    test = self()

    busy =
      for _ <- 0..RunGate.limits().max_waiting_per_key do
        spawn(fn ->
          :ok = RunGate.acquire(visitor)
          send(test, :held)
          receive do: (:done -> :ok)
        end)
      end

    on_exit(fn -> Enum.each(busy, &Process.exit(&1, :kill)) end)
    assert_receive :held
    wait_until(fn -> length(:sys.get_state(RunGate).waiting) == length(busy) - 1 end)

    assert %{"status" => "error", "error" => error} =
             "192.0.2.1" |> from.() |> run("print", "return 1") |> json_response(200)

    assert error =~ "busy"

    assert %{"status" => "ok", "returns" => ["1"]} =
             "192.0.2.2" |> from.() |> run("print", "return 1") |> json_response(200)
  end

  test "counts the output of io.write in bytes, not in calls", %{conn: conn} do
    drawn = "for i = 1, 20000 do io.write('#') end"

    assert %{"status" => "ok", "output" => output} =
             conn |> run("io.write", drawn) |> json_response(200)

    assert output == String.duplicate("#", 20_000)

    lines = "for i = 1, 6000 do io.write('\\n') end"

    assert %{"output" => output} = conn |> run("io.write", lines) |> json_response(200)
    assert String.ends_with?(output, "\n… output truncated")
    assert byte_size(output) < 5_100
  end

  test "keeps nothing for an empty write, and every byte of many small ones", %{conn: conn} do
    empty = "for i = 1, 200000 do io.write('') end return 1"

    assert %{"status" => "ok", "output" => "", "returns" => ["1"]} =
             conn |> run("io.write", empty) |> json_response(200)

    full = "for i = 1, 100000 do io.write('#') end"

    assert %{"status" => "ok", "output" => output} =
             conn |> run("io.write", full) |> json_response(200)

    assert byte_size(output) == 100_000
  end

  test "reports huge writes as truncated output, as print does", %{conn: conn} do
    for write <- ["io.write", "print"] do
      source = "local s = ('x'):rep(16 * 1024 * 1024) for i = 1, 10 do #{write}(s) end"

      assert %{"status" => "ok", "output" => "… output truncated"} =
               conn |> run("io.write", source) |> json_response(200),
             write
    end
  end

  test "takes no body larger than a run can need", %{conn: conn} do
    limit = DemoWeb.Router.run_max_body_bytes()

    # The longest a source within the limit can be written, and one character more.
    longest = String.duplicate(<<1>>, ClientInput.max_source_bytes() + 1)

    assert %{"error" => error} =
             conn |> run("string.rep", longest) |> json_response(200)

    assert error =~ "over"
    assert byte_size(Jason.encode!(%{name: "string.rep", source: longest})) <= limit

    for path <- ["/reference/stdlib/run", "/reference/stdlib/run/", "/reference/stdlib/%72un"] do
      refused =
        conn
        |> put_req_header("content-type", "application/json")
        |> put_req_header("content-length", Integer.to_string(limit + 1))
        |> post(path, String.duplicate(" ", limit + 1))

      assert refused.status == 413, path
    end
  end

  # Straight to the router, with no parser ahead of it, as in an endpoint that
  # has none of its own.
  test "declares its body's size on its route and parses it there" do
    path = ["reference", "stdlib", "run"]

    assert %{max_body_bytes: bytes} =
             Phoenix.Router.route_info(DemoWeb.Router, "POST", path, "localhost")

    assert bytes == DemoWeb.Router.run_max_body_bytes()

    conn =
      build_conn(:post, "/reference/stdlib/run", ~s({"name":"print","source":"return 1"}))
      |> put_req_header("content-type", "application/json")
      |> init_test_session(%{})
      |> DemoWeb.Router.call(DemoWeb.Router.init([]))

    assert %{"status" => "ok", "returns" => ["1"]} = json_response(conn, 200)
  end

  test "renders nothing of the page's body for a request", %{conn: conn} do
    :erlang.trace_pattern({DemoWeb.StdlibBody, :_, :_}, true, [])
    :erlang.trace(self(), true, [:call])
    on_exit(fn -> :erlang.trace_pattern({DemoWeb.StdlibBody, :_, :_}, false, []) end)

    assert conn |> get(~p"/reference/stdlib") |> html_response(200) =~ "data-stdlib-fn"
    refute_received {:trace, _, :call, _}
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
          {"debug.traceback", "return load('return 1')"},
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

  test "shows an example the default sandbox blocks, with no Run", %{conn: conn} do
    for name <- ["load", "require", "debug.sethook"] do
      assert example(conn, name) != ""
      assert conn |> run(name, "print(1)") |> response(400)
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

  defp wait_until(done?, tries \\ 200) do
    cond do
      done?.() -> :ok
      tries == 0 -> flunk("timed out")
      true -> Process.sleep(10) && wait_until(done?, tries - 1)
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
