defmodule Lua.BenchRelease do
  @moduledoc false

  # The release check behind `mix lua.bench --release REF`: which scripts run,
  # how much slower a row may get, and how two outputs are compared.
  #
  # Lives in `tasks/` rather than `lib/` because only contributors use it.

  @workloads ~w(
    fibonacci closures oop table_ops table_length string_ops string_format
    string_append metamethods patterns pcall_varargs vm_new encode_decode_benchee
  )

  # Scripts whose rows move more between two runs of the same code.
  @limits %{
    "oop" => 15,
    "string_ops" => 15,
    "string_format" => 15,
    "string_append" => 15,
    "pattern_edges" => 15,
    "gc_memory" => 20
  }

  # Too slow to repeat in full mode, so a second look is in quick mode too.
  @quick_reruns ~w(table_ops)

  @time_units %{"ns" => 0.001, "μs" => 1.0, "µs" => 1.0, "ms" => 1.0e3, "s" => 1.0e6, "min" => 6.0e7}
  @memory_units %{"B" => 1, "KB" => 1024, "MB" => 1024 ** 2, "GB" => 1024 ** 3, "TB" => 1024 ** 4}

  def workloads, do: @workloads

  def limit(workload), do: Map.get(@limits, workload, 10)

  @doc """
  Reads the Benchee tables a script printed.

  Returns a map from `{section, input, job}` to the median time in
  microseconds (`:time`) and the memory in bytes (`:memory`), for our own
  rows only: the Luerl and C Lua rows are controls.
  """
  def parse(output) do
    output
    |> String.split("\n")
    |> Enum.reduce({%{}, "", "", nil}, &parse_line/2)
    |> elem(0)
    |> Map.reject(fn {{_section, _input, job}, _} -> control?(job) end)
  end

  defp parse_line(line, {rows, section, input, table} = acc) do
    cond do
      match = Regex.run(~r/^=== (.*?)(?: \(mode: \w+\))? ===/u, line) ->
        {rows, Enum.at(match, 1), "", nil}

      match = Regex.run(~r/^##### With input (.*) #####/u, line) ->
        {rows, section, Enum.at(match, 1), nil}

      Regex.match?(~r/^Name\s+ips\s+average/u, line) ->
        {rows, section, input, :time}

      line =~ "Memory usage statistics" ->
        {rows, section, input, :memory_header}

      table == :memory_header and line =~ ~r/^Name\s/u ->
        {rows, section, input, :memory}

      table == :memory_header ->
        acc

      true ->
        parse_row(line, acc)
    end
  end

  defp parse_row(line, {rows, section, input, :time} = acc) do
    row =
      ~r/^(.+?)\s{2,}[\d.]+(?: [KMG])?\s+[\d.]+ (?:ns|μs|µs|ms|s|min)\s+±[\d.]+%\s+([\d.]+) (ns|μs|µs|ms|s|min)(?:\s|$)/u

    case Regex.run(row, line) do
      [_, job, value, unit] ->
        {put_row(rows, {section, input, job}, :time, number(value) * @time_units[unit]), section, input, :time}

      nil ->
        end_table(acc)
    end
  end

  defp parse_row(line, {rows, section, input, :memory} = acc) do
    case Regex.run(~r/^(.+?)\s{2,}([\d.]+) (B|KB|MB|GB|TB)(?:\s|$)/u, line) do
      [_, job, value, unit] ->
        {put_row(rows, {section, input, job}, :memory, number(value) * @memory_units[unit]), section, input, :memory}

      nil ->
        end_table(acc)
    end
  end

  defp parse_row(_line, acc), do: acc

  defp end_table({rows, section, input, _table}), do: {rows, section, input, nil}

  defp put_row(rows, key, metric, value) do
    Map.update(rows, key, %{metric => value}, &Map.put(&1, metric, value))
  end

  defp number(text) do
    {value, ""} = Float.parse(text)
    value
  end

  defp control?(job) do
    job = String.downcase(job)
    String.contains?(job, "luerl") or String.contains?(job, "c lua")
  end

  @doc """
  Compares a new run with the two old runs around it.

  A row is over when the new figure is past the limit against the slower (or
  larger) of the two old figures.
  """
  def compare(old_first, new, old_second, limit) do
    for {key, figures} <- Enum.sort(new),
        {metric, value} <- Enum.sort(figures),
        olds = old_figures(old_first, old_second, key, metric),
        olds != [],
        worst = Enum.max(olds),
        worst > 0,
        value > worst * (1 + limit / 100) do
      %{row: key, metric: metric, old: worst, new: value, change: (value / worst - 1) * 100}
    end
  end

  @doc """
  Counts the time rows on which the two old runs differ by more than the limit.
  Returns `{unsteady, total}`. Many of them means the machine was busy.
  """
  def unsteady(old_first, old_second, limit) do
    pairs =
      for {key, %{time: first}} <- old_first, %{time: second} <- [old_second[key]] do
        {min(first, second), max(first, second)}
      end

    {Enum.count(pairs, fn {low, high} -> high > low * (1 + limit / 100) end), length(pairs)}
  end

  defp old_figures(first, second, key, metric) do
    for rows <- [first, second], value = rows[key][metric], do: value
  end

  @doc """
  Checks one script: old, new, old in quick mode, and once more if a row is over.

  `run.(side, mode)` returns `{:ok, output}` or `{:error, output}`, where
  `side` is `:old_first`, `:new` or `:old_second`. Returns `{:ok, result}`,
  `{:skipped, side}` when the old tree cannot run the script, or
  `{:failed, side}` when the new tree cannot, or a run printed no rows.
  """
  def check(workload, run) do
    limit = limit(workload)

    with {:ok, first} <- measure(workload, run, "quick") do
      case first.over do
        [] ->
          {:ok, first}

        over ->
          mode = if workload in @quick_reruns, do: "quick", else: "full"

          with {:ok, second} <- measure(workload, run, mode) do
            seen = MapSet.new(over, &{&1.row, &1.metric})
            confirmed = Enum.filter(second.over, &MapSet.member?(seen, {&1.row, &1.metric}))
            {:ok, %{first | over: Enum.map(confirmed, &Map.put(&1, :limit, limit))}}
          end
      end
    end
  end

  defp measure(workload, run, mode) do
    with {:ok, old_first} <- rows(run, :old_first, mode),
         {:ok, new} <- rows(run, :new, mode),
         {:ok, old_second} <- rows(run, :old_second, mode) do
      limit = limit(workload)

      {:ok,
       %{
         over: compare(old_first, new, old_second, limit),
         unsteady: unsteady(old_first, old_second, limit)
       }}
    end
  end

  defp rows(run, side, mode) do
    case run.(side, mode) do
      {:ok, output} ->
        case parse(output) do
          rows when map_size(rows) == 0 -> {:failed, side}
          rows -> {:ok, rows}
        end

      {:error, _output} when side == :new ->
        {:failed, side}

      {:error, _output} ->
        {:skipped, side}
    end
  end

  @doc """
  Renders the results of `check/2`, one `{workload, result}` per script.
  """
  def report(results) do
    over =
      for {workload, {:ok, %{over: rows}}} <- results, row <- rows do
        "| #{workload} | #{row_name(row.row)} | #{row.metric} | #{format(row.metric, row.old)} " <>
          "| #{format(row.metric, row.new)} | +#{round(row.change)}% | #{row.limit}% |"
      end

    table =
      case over do
        [] ->
          ["No row over its limit."]

        lines ->
          [
            "Rows over their limit on both tries (old is the slower of its two runs):",
            "",
            "| Script | Row | What | Old | New | Change | Limit |",
            "|---|---|---|---|---|---|---|"
          ] ++ lines
      end

    notes =
      Enum.flat_map(results, fn
        {workload, {:skipped, _}} ->
          ["#{workload}: skipped, it does not run on the old tree."]

        {workload, {:failed, side}} ->
          ["#{workload}: FAILED, the #{side} run broke or printed no figures."]

        {workload, {:ok, %{unsteady: {unsteady, total}}}} when unsteady * 4 > total ->
          [
            "#{workload}: the two old runs disagree on #{unsteady} of #{total} rows. " <>
              "The machine was busy: run this script again."
          ]

        _ ->
          []
      end)

    names = Enum.map_join(results, ", ", &elem(&1, 0))

    advice =
      if over == [],
        do: [],
        else: ["Check a row before calling it a regression: see `mix help lua.bench`."]

    Enum.join(table ++ ["", "Scripts run: #{names}."] ++ advice ++ notes, "\n")
  end

  defp row_name({section, input, job}) do
    [section, input, job] |> Enum.reject(&(&1 == "")) |> Enum.join(", ")
  end

  defp format(:time, us) when us >= 1000, do: "#{Float.round(us / 1000, 2)} ms"
  defp format(:time, us), do: "#{Float.round(us, 2)} μs"
  defp format(:memory, bytes), do: "#{Float.round(bytes / 1024, 1)} KB"
end
