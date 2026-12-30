defmodule UntrustedScriptsGuideTest do
  @moduledoc "Runs every `elixir` block of `guides/untrusted-scripts.md` as the guide prints it."
  use ExUnit.Case, async: true

  @moduletag :capture_log

  @guide Path.expand("../guides/untrusted-scripts.md", __DIR__)
  @external_resource @guide
  @blocks ~r/```elixir\n(.*?)\n```/s
          |> Regex.scan(File.read!(@guide), capture: :all_but_first)
          |> Enum.map(&hd/1)

  # Modules are defined once for the whole file, in the order the guide has them.
  for name <- ["tenant", "server", "telemetry", "host functions", "isolated", "tenant worker"] do
    @blocks |> Enum.find(&String.starts_with?(&1, "# #{name}\n")) |> Code.eval_string()
  end

  defp block(name), do: Enum.find(@blocks, &String.starts_with?(&1, "# #{name}\n"))

  # Gives what the block's last expression returns, and what it bound.
  defp run(name, binding \\ []) do
    {value, binding} = Code.eval_string(block(name), binding)
    {value, Map.new(binding)}
  end

  defp script, do: "script" |> run() |> elem(1) |> Map.fetch!(:tenant_script)

  # The value the guide shows after `#=>`.
  defp shown(name) do
    [_, shown] = Regex.run(~r/\n#=> (.*)\z/, block(name))
    shown |> Code.eval_string() |> elem(0)
  end

  defp assert_shown(name, binding \\ []) do
    {value, _binding} = run(name, binding)
    assert value == shown(name)
  end

  test "every block in the guide has a test here" do
    names = Enum.map(@blocks, &hd(String.split(&1, "\n")))

    assert names == [
             "# script",
             "# default sandbox",
             "# narrow sandbox",
             "# require from",
             "# print",
             "# tenant",
             "# wrong or out of budget",
             "# caught by the script",
             "# server",
             "# many events",
             "# keep",
             "# between states",
             "# telemetry",
             "# count collections",
             "# event struct",
             "# host functions",
             "# notify",
             "# report struct",
             "# isolated",
             "# run isolated",
             "# tenant worker",
             "# run tenant workers"
           ]
  end

  test "the default sandbox refuses a call" do
    assert_shown("default sandbox")
  end

  test "a narrow sandbox allows one function more" do
    assert_shown("narrow sandbox")
  end

  @tag :tmp_dir
  test "require reads from the directory named", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "greet.lua"), "return { hello = function(n) return 'hello ' .. n end }")

    assert_shown("require from", script_dir: dir)
  end

  test "print can be replaced" do
    assert ExUnit.CaptureIO.capture_io(fn -> run("print") end) == ""
  end

  test "tells a wrong script from one out of room" do
    assert_shown("wrong or out of budget", tenant_script: script())
  end

  test "a script can catch a limit error" do
    assert_shown("caught by the script")
  end

  test "the server answers many events" do
    assert_shown("many events", tenant_script: script())
  end

  test "a kept reference survives a collection" do
    assert_shown("keep")
  end

  test "data moves to another state" do
    assert_shown("between states")
  end

  test "counts collections for a tenant" do
    {_, %{collections: collections, freed: freed, stats: stats}} = run("count collections", tenant_script: script())

    :telemetry.detach({GCStats, stats})
    assert collections > 0
    assert freed > 0
  end

  # A protocol is consolidated when the tests compile, so `@derive` in a module
  # defined now would do nothing. A separate VM loads the protocol unconsolidated,
  # as `iex` does with a module typed into it.
  test "a derived struct shows the named fields only" do
    assert print_in_new_vm("event struct") == inspect(shown("event struct")) <> "\n"
  end

  # The struct is derived in the block, so it runs in a separate VM too. What it
  # shows names that struct, so it is compared as text, over several lines.
  test "a script's result is read into a struct" do
    [_, shown] = String.split(block("report struct"), "\n#=> ")

    assert print_in_new_vm("report struct") == String.replace(shown, ~r/^# /m, "") <> "\n"
  end

  defp print_in_new_vm(name) do
    paths = Enum.flat_map([Lua, :telemetry], &["-pa", &1 |> ebin() |> to_string()])
    source = inspect(block(name), limit: :infinity, printable_limit: :infinity)
    code = "{value, _} = Code.eval_string(#{source}); IO.inspect(value, limit: :infinity, width: 80)"

    assert {output, 0} = System.cmd("elixir", paths ++ ["-e", code])
    output
  end

  defp ebin(:telemetry), do: :telemetry |> :code.lib_dir() |> Path.join("ebin")
  defp ebin(module), do: module |> :code.which() |> Path.dirname()

  test "a host function collects what the script reports" do
    assert_shown("notify", tenant_script: script())
  end

  # `include_shared_binaries` is an OTP 27 option, as the guide says.
  if String.to_integer(System.otp_release()) < 27, do: @tag(:skip)

  test "a killed call leaves the state as it was" do
    assert_shown("run isolated")
  end

  describe "one process for each tenant" do
    setup do
      start_supervised!({Registry, keys: :unique, name: TenantRegistry})
      start_supervised!({DynamicSupervisor, name: TenantSupervisor})
      Process.register(self(), TenantTest)
      %{tenant: "tenant-#{System.unique_integer([:positive])}"}
    end

    # `wait()` in a script holds the worker until the test sends `:go`.
    @waiting """
    count = 0
    function handle(event)
      count = count + 1
      if event.wait then wait() end
      return count
    end
    """

    defp event(tenant, event, options \\ []) do
      new = fn ->
        lua = apply(Tenant, :new, [])

        Lua.set!(lua, [:wait], fn _ ->
          send(TenantTest, {:waiting, self()})

          receive do
            :go -> []
          end
        end)
      end

      {source, options} = Keyword.pop(options, :source, @waiting)
      apply(TenantWorker, :event, [tenant, source, event, Keyword.merge([new: new, timeout: 30_000], options)])
    end

    defp queued(pid, count) do
      case Process.info(pid, :message_queue_len) do
        {_, ^count} ->
          :ok

        _ ->
          Process.sleep(1)
          queued(pid, count)
      end
    end

    test "a request whose deadline passes in the queue is not run", %{tenant: tenant} do
      first = Task.async(fn -> event(tenant, %{wait: true}) end)
      assert_receive {:waiting, worker}, 30_000

      assert event(tenant, %{}, timeout: 50) == {:error, :out_of_time}

      send(worker, :go)
      assert Task.await(first) == {:ok, [1]}
      assert event(tenant, %{}) == {:ok, [2]}
    end

    test "a full queue is refused at once", %{tenant: tenant} do
      first = Task.async(fn -> event(tenant, %{wait: true}) end)
      assert_receive {:waiting, worker}, 30_000

      waiting = for _ <- 1..100, do: Task.async(fn -> event(tenant, %{}) end)
      queued(worker, 100)
      assert event(tenant, %{}) == {:error, :busy}

      send(worker, :go)
      assert Task.await(first) == {:ok, [1]}
      assert Enum.sort(Task.await_many(waiting, 30_000)) == Enum.map(2..101, &{:ok, [&1]})
    end

    test "a kill reaches the queue, and no other tenant", %{tenant: tenant} do
      other = tenant <> "-other"
      assert event(other, %{}) == {:ok, [1]}

      first = Task.async(fn -> event(tenant, %{wait: true}) end)
      assert_receive {:waiting, worker}, 30_000
      second = Task.async(fn -> event(tenant, %{}) end)
      queued(worker, 1)

      Process.exit(worker, :kill)

      assert Task.await(first) == {:error, :worker_killed}
      assert Task.await(second) == {:error, :worker_killed}
      assert event(other, %{}) == {:ok, [2]}
      assert event(tenant, %{}) == {:ok, [1]}
    end

    test "a worker is killed although its caller is gone", %{tenant: tenant} do
      caller = spawn(fn -> event(tenant, %{wait: true}, timeout: 1_000) end)
      assert_receive {:waiting, worker}, 30_000
      monitor = Process.monitor(worker)

      Process.exit(caller, :kill)

      assert_receive {:DOWN, ^monitor, :process, ^worker, :killed}, 30_000
    end

    test "a worker over its heap is killed, and starts again empty", %{tenant: tenant} do
      source = """
      kept = {}
      function handle()
        kept[#kept + 1] = string.rep("x", 500000) .. #kept
        return #kept
      end
      """

      replies = Enum.map(1..300, fn _ -> event(tenant, %{}, source: source) end)

      {before, [killed | later]} = Enum.split_while(replies, &match?({:ok, _}, &1))
      assert killed == {:error, :worker_killed}
      assert length(before) > 50
      assert hd(later) == {:ok, [1]}
    end

    test "a script which does not load is reported, with a bounded message", %{tenant: tenant} do
      assert {:error, :bad_script, message} = event(tenant, %{}, source: ~S[error(string.rep("x", 100000))])
      assert byte_size(message) == 1_000
      assert :binary.referenced_byte_size(message) == 1_000

      assert {:error, :bad_script, "source too large"} = event(tenant, %{}, source: String.duplicate(" ", 40_000))
      assert event(tenant, %{}) == {:ok, [1]}
    end

    test "loading counts against the deadline", %{tenant: tenant} do
      new = fn -> apply(Tenant, :new, [[max_instructions: :infinity]]) end

      assert {:error, :out_of_time, _} =
               event(tenant, %{}, source: "while true do end", new: new, timeout: 50)
    end

    test "starting the worker counts against the deadline", %{tenant: tenant} do
      :ok = :sys.suspend(TenantSupervisor)

      assert event(tenant, %{}, timeout: 50) == {:error, :out_of_time}

      :ok = :sys.resume(TenantSupervisor)
      assert event(tenant, %{}) == {:ok, [1]}
    end

    test "a stopped worker is replaced", %{tenant: tenant} do
      assert event(tenant, %{}) == {:ok, [1]}
      [{worker, _}] = Registry.lookup(TenantRegistry, tenant)
      :ok = GenServer.stop(worker)

      assert event(tenant, %{}) == {:ok, [1]}
    end
  end

  test "the tenant workers give what the guide shows" do
    assert_shown("run tenant workers")

    Enum.each([TenantSupervisor, TenantRegistry], &Supervisor.stop/1)
  end

  describe "what the guide says about" do
    setup do
      %{script: script()}
    end

    test "writes before an error are kept" do
      {:ok, lua} = run_tenant("n = 0 function handle() n = n + 1 error('no') end")
      {{:error, :script_error, _}, lua} = run_call(lua)

      assert Lua.get!(lua, [:n]) == 1
    end

    test "one decode budget covers the whole reply" do
      source = "function handle() return {1}, {2} end"

      {:ok, lua} = run_tenant(source, max_decode_nodes: 4)
      assert {{:ok, [[1], [2]]}, _} = run_call(lua)

      {:ok, lua} = run_tenant(source, max_decode_nodes: 3)
      assert {{:error, :bad_result, message}, _} = run_call(lua)
      assert message =~ ":max_decode_nodes (3)"
    end

    test "a table returned many times is refused" do
      {:ok, lua} =
        run_tenant("""
        local t = {} for i = 1, 40000 do t[i] = i end
        local all = {} for i = 1, 25 do all[i] = t end
        function handle() return table.unpack(all) end
        """)

      assert {{:error, :bad_result, message}, _} = run_call(lua)
      assert message =~ ":max_decode_nodes (100000)"
    end

    test "a reply which would be huge in a copy is refused" do
      body = String.duplicate("x = x + 1\n", 1_000)

      {:ok, lua} =
        run_tenant("""
        local function f() local x = 0
        #{body} return x end
        local kept = {}
        for i = 1, 1000 do kept[i] = f end
        function handle() return kept end
        """)

      assert {{:error, :bad_result, "reply too large"}, _} = run_call(lua)
    end

    test "a passed deadline reads as out of time" do
      {:ok, lua} = run_tenant("function handle() while true do end end", max_instructions: :infinity)

      assert {{:error, :out_of_time, _}, _} = run_call(lua)
    end

    test "building strings is charged one instruction per 16 bytes" do
      code = "local s = '' for i = 1, 1000 do s = s .. 'xxxxxxxxxx' end return #s"

      assert_raise Lua.RuntimeException, ~r/instruction budget exceeded/, fn ->
        Lua.eval!(Lua.new(max_instructions: 300_000), code)
      end

      assert {[10_000], _} = Lua.eval!(Lua.new(max_instructions: 330_000), code)
    end

    test "a table grows past :max_table_elements by assignment" do
      lua = Lua.new(max_table_elements: 10)

      assert {[1000], _} = Lua.eval!(lua, "local t = {} for i = 1, 1000 do t[i] = i end return #t")
    end

    test "a collection while loading counts for the tenant being added" do
      stats = :ets.new(:gc_stats, [:public])
      apply(GCStats, :attach, [stats])

      new = fn -> apply(Tenant, :new, [[gc_minor_after: 1]]) end
      {:ok, server} = apply(Tenants, :start_link, [[new: new]])

      for tenant <- ["first", "second"] do
        :ok = apply(Tenants, :add, [server, tenant, "local t = {} function handle() end"])
        assert [{^tenant, 1, _freed}] = :ets.lookup(stats, tenant)
      end

      :telemetry.detach({GCStats, stats})
    end

    test "an unknown tenant is refused" do
      {:ok, server} = apply(Tenants, :start_link, [])

      assert apply(Tenants, :event, [server, "nobody", %{}]) == {:error, :unknown_tenant}
    end

    defp run_tenant(source, options \\ []), do: apply(Tenant, :load, [apply(Tenant, :new, [options]), source])
    defp run_call(lua), do: apply(Tenant, :call, [lua, %{}])
  end
end
