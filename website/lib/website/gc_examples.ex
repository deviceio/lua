defmodule Website.GcExamples do
  @moduledoc "The scripts the memory page starts from. Each one is run again and again on one state."

  @examples [
    %{
      id: "cache",
      title: "Cache with churn",
      blurb:
        "Each run makes a job, keeps every second one in a small cache and drops the rest. " <>
          "Evicted jobs that are already old stay on the heap until a major collection.",
      source: """
      n = (n or 0) + 1
      cache = cache or {}
      local job = { id = n, tags = { "a" } }
      local scratch = { n, n * 2 }       -- always garbage
      if n % 2 == 1 then
        cache[(n // 2) % 3 + 1] = job    -- evicts an older job
      end
      """
    },
    %{
      id: "scratch",
      title: "Scratch tables in a loop",
      blurb:
        "Each run makes 40 tables and keeps none. Run a few times, then press Minor now. " <>
          "With Automatic on and minor after 100, every third run collects by itself.",
      source: """
      n = (n or 0) + 1
      for i = 1, 20 do
        local point = { x = i, y = i * n }
        local label = { "p" .. i, point }
      end
      """
    },
    %{
      id: "closure",
      title: "Closure holds a big table",
      blurb:
        "The first run hides 30 rows inside a function: they stay for as long as the function does. " <>
          "The second run drops the function. Collect, and the rows go with it.",
      source: """
      if not total then
        local rows = {}
        for i = 1, 30 do rows[i] = { i, i * i } end
        total = function()
          local sum = 0
          for _, row in ipairs(rows) do sum = sum + row[2] end
          return sum
        end
      else
        print(total())
        total = nil    -- the only way to the rows
      end
      """
    },
    %{
      id: "cycle",
      title: "A cycle",
      blurb:
        "Two tables that point at each other. While a global holds one, both live. " <>
          "Run twice and collect: a cycle that no root reaches is freed like anything else.",
      source: """
      n = (n or 0) + 1
      if n % 2 == 1 then
        local a, b = { name = "a" }, { name = "b" }
        a.other, b.other = b, a
        pair = a
      else
        pair = nil    -- a and b still point at each other
      end
      """
    },
    %{
      id: "barrier",
      title: "Old object, new child",
      blurb:
        "Run once and press Minor now, so that the account is old. Run again: the old log gets a young " <>
          "entry and is marked written. The next minor collection keeps the entry because of that record.",
      source: """
      if not account then
        account = { log = {} }
      else
        account.log[#account.log + 1] = { at = #account.log + 1 }
      end
      """
    },
    %{
      id: "host",
      title: "Held only by the host",
      blurb:
        "Run, then press Major now with the :keep box off: the table is freed and the reference your " <>
          "Elixir code holds dangles. Run again, tick the box, then collect: it stays.",
      source: """
      -- Nothing in Lua keeps this table. Only the host holds it.
      return { answer = 42 }
      """
    },
    %{
      id: "records",
      title: "50,000 records",
      blurb:
        "Run once for 50,000 records, then Minor now to make them old. Run again to delete every other " <>
          "one and make 2,000 scratch tables. Too many to draw, so each mark stands for many objects.",
      source: """
      if not data then
        data = {}
        for i = 1, 50000 do data[i] = { i } end
      else
        for i = 1, 50000, 2 do data[i] = nil end
        for i = 1, 2000 do local t = { i } end
      end
      """
    }
  ]

  def all, do: @examples

  def default, do: hd(@examples)

  @doc "The example with this id, or `nil`."
  def get(id), do: Enum.find(@examples, &(&1.id == id))
end
