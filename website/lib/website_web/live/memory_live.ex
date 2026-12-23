defmodule DemoWeb.MemoryLive do
  @moduledoc """
  The memory page: run a script on one Lua state again and again and watch what
  the collector keeps and frees. The state lives in a `Website.GcSession`.
  """
  use DemoWeb, :live_view

  on_mount DemoWeb.CollectGarbage

  import DemoWeb.MemoryComponents

  alias Website.ClientInput
  alias Website.GcExamples
  alias Website.GcSession
  alias Website.SharedSource

  @modes %{"manual" => :manual, "auto" => :auto, "off" => :off}

  @impl true
  def mount(_params, session, socket) do
    socket =
      socket
      |> assign(:page_title, "Memory")
      |> assign(
        :page_description,
        "Run Lua on one state again and again and watch the garbage collector keep and free its objects."
      )
      |> assign(:address, Map.get(session, "visitor", "unknown"))
      |> assign(:mode, :manual)
      |> assign(:minor_after, 1_000)
      |> assign(:major_pause, 200)
      |> assign(:keep?, false)
      |> assign(:session, nil)
      |> assign(:example, GcExamples.default())
      |> assign(:source, GcExamples.default().source)
      |> clear()

    {:ok, socket}
  end

  @impl true
  def handle_params(%{"source" => encoded}, _url, socket) do
    case SharedSource.decode(encoded) do
      {:ok, source} ->
        example = %{
          id: "shared",
          title: "Shared script",
          blurb: "A script from a shared link. It has not run: read it, then press Run once.",
          source: source
        }

        {:noreply, show_example(socket, example, true)}

      :error ->
        {:noreply,
         socket
         |> put_flash(:error, "That shared link is invalid or expired.")
         |> push_patch(to: ~p"/memory")}
    end
  end

  def handle_params(params, _url, socket) do
    example = GcExamples.get(params["example"]) || GcExamples.default()

    if example.id == socket.assigns.example.id do
      {:noreply, socket}
    else
      {:noreply, show_example(socket, example, false)}
    end
  end

  @impl true
  def handle_event("source-changed", %{"source" => source}, socket) do
    {:noreply, assign(socket, :source, ClientInput.source(source))}
  end

  def handle_event("run", %{"source" => source} = params, socket) when is_binary(source) do
    times = if params["times"] == "10", do: 10, else: 1
    socket = assign(socket, :source, ClientInput.source(source))

    if ClientInput.source_too_long?(source) do
      message = "The source is over #{ClientInput.max_source_bytes()} bytes."
      {:noreply, assign(socket, :notice, {:warning, message})}
    else
      {:noreply, request(socket, &GcSession.run(&1, source, times, socket.assigns.keep?))}
    end
  end

  def handle_event("collect", %{"mode" => mode}, socket) when mode in ["minor", "major"] do
    if socket.assigns.mode == :off or is_nil(socket.assigns.session) do
      {:noreply, socket}
    else
      mode = if mode == "minor", do: :minor, else: :major
      {:noreply, request(socket, &GcSession.collect(&1, mode, socket.assigns.keep?))}
    end
  end

  def handle_event("reset", _params, socket) do
    {:noreply,
     socket
     |> end_session()
     |> clear()
     |> assign(:source, socket.assigns.example.source)
     |> set_editor(socket.assigns.example, true)}
  end

  # The settings are options of `Lua.new/1`, so changing one starts a new state.
  def handle_event("settings", params, socket) do
    settings = %{
      mode: Map.get(@modes, params["mode"], socket.assigns.mode),
      minor_after:
        choice(params["minor_after"], GcSession.minor_after_choices(), socket.assigns.minor_after),
      major_pause:
        choice(params["major_pause"], GcSession.major_pause_choices(), socket.assigns.major_pause)
    }

    socket =
      if Enum.all?(settings, fn {key, value} -> socket.assigns[key] == value end) do
        socket
      else
        had_state? = socket.assigns.session != nil
        socket = socket |> assign(settings) |> end_session() |> clear()

        if had_state?,
          do: assign(socket, :notice, {:info, "A new state was made for these settings."}),
          else: socket
      end

    {:noreply, socket}
  end

  def handle_event("keep", params, socket) do
    {:noreply, assign(socket, :keep?, params["keep"] == "true")}
  end

  @impl true
  def handle_info({:gc_session, pid, message}, %{assigns: %{session: {pid, _}}} = socket) do
    case message do
      :queued ->
        {:noreply, assign(socket, :waiting?, socket.assigns.busy?)}

      # The wait for a slot is not part of the request's time.
      :started ->
        {:noreply,
         socket
         |> assign(:waiting?, false)
         |> assign(:requested_at, System.monotonic_time(:millisecond))}

      :busy ->
        notice =
          {:warning,
           "The site is busy running other scripts, so this was not run. Try again in a moment."}

        {:noreply,
         socket |> assign(:busy?, false) |> assign(:waiting?, false) |> assign(:notice, notice)}

      {:result, view} ->
        {:noreply,
         socket
         |> assign(:freed_nodes, freed_nodes(socket.assigns.view, view))
         |> assign(:view, view)
         |> assign(:last_event, List.last(view.events) || socket.assigns.last_event)
         |> assign(:busy?, false)}

      {:ended, reason} ->
        {:noreply, socket |> end_session() |> clear() |> reset_notice(reason)}
    end
  end

  def handle_info(
        {:DOWN, ref, :process, pid, reason},
        %{assigns: %{session: {pid, ref}}} = socket
      ) do
    elapsed = System.monotonic_time(:millisecond) - socket.assigns.requested_at
    kill_ms = limit(:kill_ms)

    cause =
      cond do
        reason != :killed -> :failed
        socket.assigns.busy? and elapsed >= kill_ms - 50 -> :too_slow
        true -> :too_big
      end

    {:noreply, socket |> assign(:session, nil) |> clear() |> reset_notice(cause)}
  end

  # A message from a session this page has already dropped.
  def handle_info(_message, socket), do: {:noreply, socket}

  defp choice(value, choices, default) do
    Enum.find(choices, default, &(Integer.to_string(&1) == value))
  end

  defp clear(socket) do
    socket
    |> assign(:view, nil)
    |> assign(:freed_nodes, [])
    |> assign(:last_event, nil)
    |> assign(:busy?, false)
    |> assign(:waiting?, false)
    |> assign(:requested_at, 0)
    |> assign(:notice, nil)
  end

  defp request(%{assigns: %{busy?: true}} = socket, _fun), do: socket

  defp request(socket, fun) do
    case ensure_session(socket) do
      {:ok, socket, pid} ->
        fun.(pid)

        socket
        |> assign(:busy?, true)
        |> assign(:notice, nil)
        |> assign(:requested_at, System.monotonic_time(:millisecond))

      {:error, :busy} ->
        assign(
          socket,
          :notice,
          {:warning, "Every session is in use right now. Try again in a minute."}
        )

      {:error, :too_many_from_address} ->
        assign(
          socket,
          :notice,
          {:warning,
           "You already have #{limit(:sessions_per_address)} sessions open. Close a tab and try again."}
        )
    end
  end

  defp ensure_session(%{assigns: %{session: {pid, _}}} = socket), do: {:ok, socket, pid}

  defp ensure_session(socket) do
    opts = [
      address: socket.assigns.address,
      auto?: socket.assigns.mode == :auto,
      minor_after: socket.assigns.minor_after,
      major_pause: socket.assigns.major_pause,
      limits: overrides()
    ]

    with {:ok, pid} <- GcSession.start(opts) do
      {:ok, assign(socket, :session, {pid, Process.monitor(pid)}), pid}
    end
  end

  defp end_session(%{assigns: %{session: nil}} = socket), do: socket

  defp end_session(%{assigns: %{session: {pid, ref}}} = socket) do
    Process.demonitor(ref, [:flush])
    GcSession.stop(pid)
    assign(socket, :session, nil)
  end

  # Tests set lower limits than the site's.
  defp overrides, do: Application.get_env(:website, :gc_session_limits, [])

  defp limit(key), do: Keyword.get(overrides(), key, GcSession.limits()[key])

  defp reset_notice(socket, cause) do
    reason =
      case cause do
        :too_big -> "it used more memory than a session may."
        :too_slow -> "the request ran past its time limit."
        :idle -> "it was idle for too long."
        :expired -> "it reached the longest a session may last."
        :failed -> "it stopped unexpectedly."
      end

    assign(
      socket,
      :notice,
      {:warning, "Your session was reset: #{reason} Run again to start a new state."}
    )
  end

  defp show_example(socket, example, clear?) do
    socket
    |> end_session()
    |> clear()
    |> assign(:example, example)
    |> assign(:source, example.source)
    |> set_editor(example, clear?)
  end

  defp set_editor(socket, example, clear?) do
    push_event(socket, "lua-editor:set-source", %{
      source: example.source,
      example_id: example.id,
      clear_storage: clear?
    })
  end

  # The objects of the last picture that are gone from this one.
  defp freed_nodes(%{truncated?: false, nodes: before}, %{truncated?: false, nodes: now}) do
    present = MapSet.new(now, & &1.id)
    Enum.reject(before, &MapSet.member?(present, &1.id))
  end

  defp freed_nodes(_before, _now), do: []

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} active={:memory}>
      <div class="mx-auto max-w-7xl px-4 sm:px-6 lg:px-8 py-8">
        <h1 class="text-3xl sm:text-4xl font-bold tracking-tight">Garbage collector</h1>
        <p class="text-base-content/70 mt-2 max-w-2xl">
          One Lua state, run again and again. Watch what it keeps, what becomes garbage,
          and what a collection gives back. Collection is off unless you turn it on.
        </p>

        <nav aria-label="Examples" class="mt-6 flex flex-wrap items-center gap-2">
          <span class="text-sm text-base-content/60 mr-1">Examples</span>
          <.link
            :for={example <- GcExamples.all()}
            patch={~p"/memory/#{example.id}"}
            aria-current={@example.id == example.id && "page"}
            class={[
              "btn btn-sm whitespace-nowrap",
              (@example.id == example.id && "btn-primary") || "btn-outline"
            ]}
          >
            {example.title}
          </.link>
        </nav>

        <div class="mt-4 flex items-start gap-2.5 text-sm text-base-content/70 bg-base-200/40 border border-base-300/40 rounded-lg px-3.5 py-2.5">
          <.icon name="hero-light-bulb-micro" class="size-4 shrink-0 mt-0.5 text-primary" />
          <p>{@example.blurb}</p>
        </div>

        <div :if={@notice} role="alert" class={["alert mt-4", notice_class(@notice)]}>
          {elem(@notice, 1)}
        </div>

        <.tiles view={@view} />

        <p class="sr-only" role="status">{status(@view, @busy?, @waiting?)}</p>

        <div class="mt-4 grid gap-4 lg:grid-cols-[minmax(0,1fr)_minmax(0,1.5fr)] items-start">
          <div class="space-y-4 min-w-0">
            <.editor
              example={@example}
              source={@source}
              busy?={@busy?}
              waiting?={@waiting?}
              view={@view}
            />
            <.collect_controls
              mode={@mode}
              minor_after={@minor_after}
              major_pause={@major_pause}
              keep?={@keep?}
              disabled?={@busy? or is_nil(@session)}
              view={@view}
            />
            <.telemetry_card event={@last_event} />
          </div>
          <div class="space-y-4 min-w-0">
            <.heap_card view={@view} freed_nodes={@freed_nodes} />
            <.history_card view={@view} />
            <.holding_card view={@view} />
          </div>
        </div>

        <p class="mt-6 text-xs text-base-content/60">
          Sandbox: {div(limit(:heap_words) * 8, 1_000_000)} MB at most per session and {div(
            limit(:retained_bytes),
            1_000_000
          )} MB between runs, {limit(:deadline_ms) / 1000} s and an instruction budget per request,
          sessions end after {div(limit(:idle_ms), 60_000)} idle minutes. At most {limit(:sessions)} sessions
          are open and {Website.RunGate.limits().slots} scripts run at once across the site, one per visitor and
          at most {Website.RunGate.limits().session_slots} of them from this page. A run that finds them taken waits, and a freed slot
          goes to the visitor who has gone longest without one. The collector runs between
          evaluations only, so a long single evaluation is not collected. Counts are objects, not bytes.
        </p>
      </div>
    </Layouts.app>
    """
  end

  defp notice_class({:info, _}), do: "alert-info alert-soft"
  defp notice_class({:warning, _}), do: "alert-warning alert-soft"

  defp status(_view, _busy?, true), do: "Waiting for a free slot."
  defp status(_view, true, _waiting?), do: "Running."
  defp status(nil, _busy?, _waiting?), do: "No state yet."

  defp status(%{totals: totals, runs: runs}, _busy?, _waiting?) do
    "After run #{runs}: #{totals.young} young and #{totals.old} old objects are reachable, " <>
      "#{totals.dead_young + totals.dead_old} are unreachable."
  end
end
