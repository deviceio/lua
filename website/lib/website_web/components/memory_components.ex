defmodule DemoWeb.MemoryComponents do
  @moduledoc "The cards of the memory page: counts, controls, heap map and history."
  use DemoWeb, :html

  alias Website.GcSession

  @columns 3
  @cell_w 84
  @cell_h 58
  @old_x 80
  @young_x 348
  @top 30
  @chart_w 600
  @chart_h 140

  attr :view, :map, default: nil

  def tiles(assigns) do
    totals =
      (assigns.view && assigns.view.totals) || %{young: 0, old: 0, dead_young: 0, dead_old: 0}

    dead = totals.dead_young + totals.dead_old

    assigns =
      assign(assigns, :tiles, [
        {"On heap", totals.young + totals.old + dead, ""},
        {"Young", totals.young, "text-(--gc-young-text)"},
        {"Old", totals.old, "text-(--gc-old-text)"},
        {"Unreachable", dead, "text-(--gc-dead-text)"},
        {"Freed so far", (assigns.view && assigns.view.freed) || 0, ""}
      ])

    ~H"""
    <dl class="mt-4 grid grid-cols-2 md:grid-cols-5 gap-3">
      <div
        :for={{label, count, color} <- @tiles}
        class="rounded-box border border-base-300/60 bg-base-200/50 px-4 py-3"
      >
        <dt class="text-xs text-base-content/60">{label}</dt>
        <dd class={["text-2xl font-bold tabular-nums", color]} data-tile={label}>{number(count)}</dd>
      </div>
    </dl>
    """
  end

  attr :example, :map, required: true
  attr :source, :string, required: true
  attr :busy?, :boolean, required: true
  attr :waiting?, :boolean, required: true
  attr :view, :map, default: nil

  def editor(assigns) do
    ~H"""
    <div class="rounded-box border border-base-300/60 bg-base-200/50 overflow-hidden">
      <div class="flex items-center justify-between px-4 py-2 border-b border-base-300/60 bg-base-300/30">
        <div class="flex items-center gap-1.5">
          <span class="size-2.5 rounded-full bg-error/70"></span>
          <span class="size-2.5 rounded-full bg-warning/70"></span>
          <span class="size-2.5 rounded-full bg-success/70"></span>
          <span class="ml-2 text-xs font-mono text-base-content/60">step.lua</span>
        </div>
        <button
          type="button"
          id="memory-share"
          phx-hook="ShareSnippet"
          phx-update="ignore"
          data-share-source="memory-source"
          data-share-path="/memory"
          class="btn btn-xs btn-ghost border border-base-300/60"
          aria-label="Copy a shareable URL for this script"
        >
          <.icon name="hero-link-micro" class="size-3.5" />
          <span data-share-label>Share</span>
        </button>
      </div>
      <form id="memory-form" phx-submit="run" phx-change="source-changed">
        <div
          id="memory-editor"
          phx-hook="LuaEditor"
          phx-update="ignore"
          data-storage-key="memory:source"
          data-example-id={@example.id}
        >
          <textarea
            name="source"
            id="memory-source"
            phx-debounce="300"
            aria-label="Lua source run at each step"
            spellcheck="false"
            rows="11"
            class="w-full bg-transparent px-4 py-3 font-mono text-sm resize-y focus:outline-2 focus:outline-primary"
          >{@source}</textarea>
        </div>
        <div class="flex flex-wrap items-center gap-2 px-4 py-3 border-t border-base-300/60">
          <button type="submit" class="btn btn-sm btn-primary" disabled={@busy?}>
            <.icon name="hero-play-micro" class="size-4" /> Run once
          </button>
          <button
            type="submit"
            name="times"
            value="10"
            class="btn btn-sm btn-outline"
            disabled={@busy?}
          >
            Run ×10
          </button>
          <button type="button" phx-click="reset" class="btn btn-sm btn-ghost">Reset</button>
          <span :if={@busy?} class="loading loading-spinner loading-xs" aria-hidden="true"></span>
          <span :if={@waiting?} class="text-xs text-base-content/70" data-waiting>
            Waiting for a free slot: the site is busy. Given up after {div(
              Website.RunGate.limits().wait_ms,
              1000
            )} seconds.
          </span>
        </div>
      </form>
      <div
        class="h-24 overflow-auto border-t border-base-300/60 px-4 py-2 font-mono text-xs"
        tabindex="0"
        aria-label="Output"
      >
        <p
          :if={is_nil(@view) or (is_nil(@view.error) and @view.output == [])}
          class="text-base-content/50"
        >
          Printed output and errors show here.
        </p>
        <pre :if={@view && @view.output != []} class="whitespace-pre-wrap">{Enum.join(@view.output, "\n")}</pre>
        <pre :if={@view && @view.error} class="whitespace-pre-wrap text-error" data-error>{@view.error}</pre>
      </div>
    </div>
    """
  end

  attr :mode, :atom, required: true
  attr :minor_after, :integer, required: true
  attr :major_pause, :integer, required: true
  attr :keep?, :boolean, required: true
  attr :disabled?, :boolean, required: true
  attr :view, :map, default: nil

  def collect_controls(assigns) do
    ~H"""
    <section
      class="rounded-box border border-base-300/60 bg-base-200/50 p-4 space-y-3"
      aria-labelledby="collect-heading"
    >
      <h2 id="collect-heading" class="font-semibold">Collect</h2>
      <form id="settings-form" phx-change="settings" class="space-y-3">
        <fieldset class="join">
          <legend class="sr-only">When to collect</legend>
          <input
            :for={{value, label} <- [manual: "By hand", auto: "Automatic (opt-in)", off: "Off"]}
            type="radio"
            name="mode"
            value={value}
            aria-label={label}
            checked={@mode == value}
            class="join-item btn btn-sm"
          />
        </fieldset>
        <div class="flex flex-wrap gap-3">
          <label class="text-xs text-base-content/70">
            Minor after (young objects)
            <select name="minor_after" class="select select-sm mt-1 block w-32">
              <option
                :for={n <- GcSession.minor_after_choices()}
                value={n}
                selected={n == @minor_after}
              >
                {number(n)}
              </option>
            </select>
          </label>
          <label class="text-xs text-base-content/70">
            Major pause (percent)
            <select name="major_pause" class="select select-sm mt-1 block w-32">
              <option
                :for={n <- GcSession.major_pause_choices()}
                value={n}
                selected={n == @major_pause}
              >
                {n}
              </option>
            </select>
          </label>
        </div>
        <p class="text-xs text-base-content/50">
          These are options of Lua.new/1, so changing one starts a new state.
        </p>
      </form>
      <div class="flex flex-wrap gap-2">
        <button
          :for={mode <- ~w(minor major)}
          type="button"
          phx-click="collect"
          phx-value-mode={mode}
          class="btn btn-sm btn-outline"
          disabled={@disabled? or @mode == :off}
        >
          {String.capitalize(mode)} now
        </button>
      </div>
      <form id="keep-form" phx-change="keep">
        <label class="flex items-start gap-2 text-sm">
          <input type="hidden" name="keep" value="false" />
          <input
            type="checkbox"
            name="keep"
            value="true"
            checked={@keep?}
            class="checkbox checkbox-sm mt-0.5"
          />
          <span>Pass the value this script returned as <code>:keep</code></span>
        </label>
      </form>
      <p class="h-8 text-xs text-base-content/60 tabular-nums">
        <span :if={@mode == :auto && @view}>
          Young: {number(@view.pacing.young)} of {number(@view.pacing.minor_after)} to a minor collection.
          Heap: {number(@view.pacing.heap)} of {number(@view.pacing.next_major_at)} to a major one
          (standard library included).
        </span>
      </p>
    </section>
    """
  end

  attr :event, :map, default: nil

  def telemetry_card(assigns) do
    ~H"""
    <section
      class="rounded-box border border-base-300/60 bg-base-200/50 p-4"
      aria-labelledby="telemetry-heading"
    >
      <h2 id="telemetry-heading" class="font-semibold">Telemetry, as your handler sees it</h2>
      <pre class="mt-2 h-52 overflow-auto font-mono text-xs" tabindex="0" data-telemetry>{event_text(@event)}</pre>
    </section>
    """
  end

  defp event_text(nil), do: "# No collection yet."

  defp event_text(event) do
    """
    [:lua, :gc, :stop]
    mode: #{inspect(event.mode)}, trigger: #{inspect(event.trigger)}
    duration: #{event.duration_us} µs
    heap_before: #{event.heap_before}
    heap_after: #{event.heap_after}
    freed: #{event.freed}
    freed_tables: #{event.freed_tables}
    freed_upvalues: #{event.freed_upvalues}
    remembered: #{event.remembered}
    next_major_at: #{event.next_major_at}
    """
  end

  # -- heap map --------------------------------------------------------------

  attr :view, :map, default: nil
  attr :freed_nodes, :list, required: true

  def heap_card(assigns) do
    ~H"""
    <section
      class="rounded-box border border-base-300/60 bg-base-200/50 overflow-hidden"
      aria-labelledby="heap-heading"
    >
      <div class="flex flex-wrap items-baseline justify-between gap-2 px-4 py-2 border-b border-base-300/60 bg-base-300/30">
        <h2 id="heap-heading" class="font-semibold">Heap</h2>
        <span class="text-xs text-base-content/60">
          <span :if={@view}>
            run {@view.runs} · {@view.totals.hidden} standard-library tables hidden
          </span>
        </span>
      </div>
      <div class="h-96 overflow-auto p-2" tabindex="0" role="region" aria-label="Heap map">
        <p :if={is_nil(@view)} class="p-4 text-sm text-base-content/60">
          Press Run once to make a state and draw its heap.
        </p>
        <.map_view :if={@view && !@view.truncated?} view={@view} freed_nodes={@freed_nodes} />
        <.waffle :if={@view && @view.truncated?} totals={@view.totals} />
      </div>
      <ul class="flex flex-wrap gap-x-4 gap-y-1 px-4 py-2 border-t border-base-300/60 text-xs text-base-content/70">
        <li><span class="text-(--gc-old-text)">▢</span> old (square)</li>
        <li><span class="text-(--gc-young-text)">○</span> young (circle)</li>
        <li><span class="text-(--gc-dead-text)">✕</span> unreachable, not yet freed</li>
        <li>grey dashed: just freed</li>
        <li>
          <span class="text-(--gc-young-text)">→</span>
          old object pointing at a young one (write barrier)
        </li>
      </ul>
    </section>
    """
  end

  defp map_view(assigns) do
    %{view: view, freed_nodes: freed} = assigns

    all =
      Enum.map(view.nodes, &Map.put(&1, :freed?, false)) ++
        Enum.map(freed, &Map.put(&1, :freed?, true))

    {old, young} = all |> Enum.sort_by(&sort_key/1) |> Enum.split_with(&(&1.generation == :old))
    placed = place(old, @old_x) ++ place(young, @young_x)
    at = Map.new(placed, &{&1.id, &1})
    height = @top + @cell_h * max(rows(old, young), 4) + 8

    edges =
      for edge <- view.edges, edge.from != edge.to do
        from = Map.fetch!(at, edge.from)
        to = Map.fetch!(at, edge.to)
        %{from: from, to: to, barrier?: from.generation == :old and to.generation == :young}
      end

    roots =
      view.roots
      |> Enum.filter(&(&1.refs != []))
      |> Enum.with_index(fn root, i ->
        %{name: root.name, y: @top + 24 + i * 40, to: Enum.map(root.refs, &Map.fetch!(at, &1))}
      end)

    height = max(height, @top + length(roots) * 40 + 16)

    assigns = assign(assigns, placed: placed, edges: edges, roots: roots, height: height)

    ~H"""
    <svg
      viewBox={"0 0 620 #{@height}"}
      class="w-full min-w-[30rem] fill-current"
      role="img"
      aria-label={map_label(@view)}
    >
      <rect x="80" y="4" width="262" height={@height - 8} rx="8" class="fill-(--gc-old) opacity-10" />
      <rect
        x="348"
        y="4"
        width="264"
        height={@height - 8}
        rx="8"
        class="fill-(--gc-young) opacity-10"
      />
      <text x="90" y="20" class="text-[10px] opacity-70">OLD (survived a collection)</text>
      <text x="358" y="20" class="text-[10px] opacity-70">YOUNG (new since then)</text>
      <text x="4" y="20" class="text-[10px] opacity-70">ROOTS</text>
      <g :for={root <- @roots}>
        <line
          :for={node <- root.to}
          x1="62"
          y1={root.y - 4}
          x2={node.x - 20}
          y2={node.y}
          class="stroke-current opacity-20"
        />
        <text x="4" y={root.y} class="text-[11px] font-mono">{short(root.name, 10)}</text>
      </g>
      <line
        :for={edge <- @edges}
        x1={edge.from.x}
        y1={edge.from.y}
        x2={edge.to.x}
        y2={edge.to.y}
        class={
          if edge.barrier?, do: "stroke-(--gc-young) stroke-2", else: "stroke-current opacity-25"
        }
      />
      <.node_mark :for={node <- @placed} node={node} />
    </svg>
    """
  end

  defp node_mark(assigns) do
    ~H"""
    <g data-node={@node.id} data-freed={@node.freed?} class={@node.freed? && "opacity-40"}>
      <title>{describe(@node)}</title>
      <rect
        :if={@node.generation == :old}
        x={@node.x - 19}
        y={@node.y - 15}
        width="38"
        height="30"
        rx="5"
        class={shape(@node)}
      />
      <circle :if={@node.generation == :young} cx={@node.x} cy={@node.y} r="17" class={shape(@node)} />
      <text x={@node.x} y={@node.y + 4} text-anchor="middle" class="text-[11px] font-mono">
        {@node.id}
      </text>
      <text
        :if={!@node.freed? && !@node.reachable?}
        x={@node.x + 18}
        y={@node.y - 10}
        class="text-[12px] fill-(--gc-dead-text)"
      >
        ✕
      </text>
      <text x={@node.x} y={@node.y + 29} text-anchor="middle" class="text-[9px] opacity-70">
        {caption(@node)}
      </text>
    </g>
    """
  end

  defp shape(%{freed?: true}), do: "fill-base-100 stroke-current [stroke-dasharray:4_3]"

  defp shape(%{reachable?: false}),
    do: "fill-base-100 stroke-(--gc-dead) stroke-2 [stroke-dasharray:4_3]"

  defp shape(%{generation: :old}), do: "fill-base-100 stroke-(--gc-old) stroke-2"
  defp shape(_node), do: "fill-base-100 stroke-(--gc-young) stroke-2"

  defp caption(%{freed?: true}), do: "freed"
  defp caption(%{remembered?: true}), do: "✎ written"
  defp caption(%{preview: [first | _]}), do: short(first, 14)
  defp caption(_node), do: ""

  # "t9" before "t10".
  defp sort_key(%{id: <<kind, digits::binary>>}),
    do: {kind != ?t, kind, String.to_integer(digits)}

  defp place(nodes, left) do
    Enum.with_index(nodes, fn node, i ->
      Map.merge(node, %{
        x: left + 45 + rem(i, @columns) * @cell_w,
        y: @top + 22 + div(i, @columns) * @cell_h
      })
    end)
  end

  defp rows(old, young), do: div(max(length(old), length(young)) + @columns - 1, @columns)

  defp map_label(%{totals: t}) do
    "Heap map: #{t.old} reachable old objects, #{t.young} reachable young objects, " <>
      "#{t.dead_old} unreachable old and #{t.dead_young} unreachable young. The same objects are listed below."
  end

  defp waffle(assigns) do
    t = assigns.totals
    per = mark_size(t.old + t.young + t.dead_old + t.dead_young)
    assigns = assign(assigns, :per, per)

    ~H"""
    <div class="p-2" data-waffle>
      <p class="text-xs text-base-content/60 mb-3">
        Too many objects to draw one by one: 1 mark = up to {number(@per)} objects.
      </p>
      <p :if={@totals.dead_old > 0} class="text-sm mb-3">
        {number(@totals.dead_old)} unreachable objects are old: only a major collection frees them.
      </p>
      <div class="grid grid-cols-2 gap-3">
        <div
          :for={
            {title, live, dead, mark} <- [
              {"Old", @totals.old, @totals.dead_old, "rounded-sm bg-(--gc-old)"},
              {"Young", @totals.young, @totals.dead_young, "rounded-full bg-(--gc-young)"}
            ]
          }
          class="rounded-lg border border-base-300/60 p-3"
        >
          <h3 class="text-xs font-semibold">{title}</h3>
          <p class="text-xs text-base-content/60">
            {number(live)} reachable, {number(dead)} unreachable
          </p>
          <div class="mt-2 flex flex-wrap gap-1" aria-hidden="true">
            <span :for={_ <- 1..marks(live, @per)//1} class={["size-3", mark]}></span>
            <span
              :for={_ <- 1..marks(dead, @per)//1}
              class="size-3 text-[10px] leading-3 text-center border border-dashed border-(--gc-dead) text-(--gc-dead-text)"
            >
              ✕
            </span>
          </div>
        </div>
      </div>
    </div>
    """
  end

  # A round number that keeps the marks to about a hundred.
  defp mark_size(total) do
    Stream.iterate(1, &(&1 * 10))
    |> Stream.flat_map(&[&1, &1 * 2, &1 * 5])
    |> Enum.find(&(total <= &1 * 100))
  end

  defp marks(count, per), do: div(count + per - 1, per)

  # -- history ---------------------------------------------------------------

  attr :view, :map, default: nil

  def history_card(assigns) do
    history = (assigns.view && assigns.view.history) || []
    top = history |> Enum.map(& &1.without) |> Enum.max(fn -> 0 end) |> max(10)
    step = @chart_w / max(length(history) - 1, 1)

    points =
      Enum.with_index(history, fn point, i ->
        Map.merge(point, %{
          x: 10 + i * step,
          y: y(point.heap, top),
          y_without: y(point.without, top)
        })
      end)

    assigns = assign(assigns, points: points, top: top)

    ~H"""
    <section
      class="rounded-box border border-base-300/60 bg-base-200/50 p-4"
      aria-labelledby="history-heading"
    >
      <div class="flex flex-wrap items-baseline justify-between gap-2">
        <h2 id="history-heading" class="font-semibold">Objects on the heap, per run</h2>
        <span class="text-xs text-base-content/60">
          ▲ minor  ◆ major · dashed: without collection
        </span>
      </div>
      <svg
        viewBox="0 0 620 170"
        class="mt-2 w-full h-40 fill-current"
        role="img"
        aria-label={chart_label(@points)}
      >
        <line x1="10" y1="160" x2="610" y2="160" class="stroke-current opacity-20" />
        <text x="10" y="12" class="text-[11px] opacity-60">{number(@top)}</text>
        <polyline
          :if={length(@points) > 1}
          points={Enum.map_join(@points, " ", &"#{&1.x},#{&1.y_without}")}
          class="fill-none stroke-current opacity-40 [stroke-dasharray:5_4]"
        />
        <polyline
          :if={length(@points) > 1}
          points={Enum.map_join(@points, " ", &"#{&1.x},#{&1.y}")}
          class="fill-none stroke-primary stroke-2"
        />
        <g :for={point <- @points}>
          <circle cx={point.x} cy={point.y} r="2.5" class="fill-primary" />
          <text
            :if={point.marks != []}
            x={point.x}
            y={point.y - 7}
            text-anchor="middle"
            class="text-[11px]"
          >
            {Enum.map_join(point.marks, &mark/1)}
          </text>
        </g>
      </svg>
    </section>
    """
  end

  defp y(value, top), do: 160 - value / top * (@chart_h - 10)

  defp mark(:minor), do: "▲"
  defp mark(:major), do: "◆"

  defp chart_label([]), do: "No runs yet."

  defp chart_label(points) do
    last = List.last(points)

    "#{length(points)} runs. After run #{last.run}: #{last.heap} objects on the heap, " <>
      "#{last.without} without collection."
  end

  # -- what holds memory -----------------------------------------------------

  attr :view, :map, default: nil

  def holding_card(assigns) do
    ~H"""
    <section
      class="rounded-box border border-base-300/60 bg-base-200/50 p-4"
      aria-labelledby="holding-heading"
    >
      <h2 id="holding-heading" class="font-semibold">What is holding memory</h2>
      <p :if={is_nil(@view)} class="mt-2 text-sm text-base-content/60">Nothing yet.</p>
      <div :if={@view}>
        <table class="table table-sm mt-2">
          <thead>
            <tr>
              <th>Root</th>
              <th class="text-right">Objects reachable</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={root <- @view.roots}>
              <td class="font-mono">{root.name}</td>
              <td class="text-right tabular-nums">
                {(root.objects && number(root.objects)) || "not counted"}
              </td>
            </tr>
            <tr>
              <td class="text-(--gc-dead-text)">unreachable</td>
              <td class="text-right tabular-nums">
                {number(@view.totals.dead_old + @view.totals.dead_young)}
              </td>
            </tr>
          </tbody>
        </table>
        <ul :if={@view.held != []} class="mt-2 text-sm" data-held>
          <li :for={held <- @view.held}>
            The host holds <code>{held.id}</code>:
            <span :if={held.alive?}>it is still on the heap.</span>
            <span :if={!held.alive?} class="text-(--gc-dead-text)">
              it was freed, so the reference dangles.
            </span>
          </li>
        </ul>
        <p :if={@view.omitted_edges > 0} class="mt-2 text-xs text-base-content/60">
          {number(@view.omitted_edges)} more references between these objects are not drawn or listed.
        </p>
        <details id="object-list" class="disclosure mt-3" phx-mounted={JS.ignore_attributes("open")}>
          <summary class="cursor-pointer text-sm">All objects as a list</summary>
          <p :if={@view.truncated?} class="mt-2 text-xs text-base-content/60">
            Too many objects to list. The counts are above.
          </p>
          <ul class="mt-2 max-h-60 overflow-auto font-mono text-xs space-y-1">
            <li :for={node <- @view.nodes}>{describe(node)}{refers(node, @view.edges)}</li>
          </ul>
        </details>
      </div>
    </section>
    """
  end

  defp describe(node) do
    state =
      cond do
        Map.get(node, :freed?, false) -> "just freed"
        node.reachable? -> "reachable"
        true -> "unreachable"
      end

    written = if node.remembered?, do: ", written since the last collection", else: ""
    entries = if node.preview == [], do: "empty", else: Enum.join(node.preview, ", ")
    more = if node.size > length(node.preview), do: ", #{node.size} entries in all", else: ""

    "#{node.id}: #{node.generation}, #{state}#{written}; #{entries}#{more}"
  end

  defp refers(node, edges) do
    case for(edge <- edges, edge.from == node.id, uniq: true, do: edge.to) do
      [] -> ""
      to -> "; refers to #{to |> Enum.take(10) |> Enum.join(", ")}"
    end
  end

  defp short(text, length) do
    if String.length(text) > length, do: String.slice(text, 0, length - 1) <> "…", else: text
  end

  defp number(n) do
    n |> Integer.to_string() |> String.replace(~r/\B(?=(\d{3})+(?!\d))/, ",")
  end
end
