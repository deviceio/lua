defmodule DemoWeb.PageControllerTest do
  use DemoWeb.ConnCase

  alias Website.Benchmarks

  test "GET / renders the Lua showcase landing page", %{conn: conn} do
    body = conn |> get(~p"/") |> html_response(200)
    assert body =~ "Lua, on the"
    assert body =~ "Playground"
    assert body =~ "Tour"
  end

  describe "GET /reference/stdlib" do
    test "shows every entry the docs API returns", %{conn: conn} do
      page = conn |> get(~p"/reference/stdlib") |> html_response(200) |> LazyHTML.from_document()

      shown = page |> LazyHTML.query("[data-stdlib-fn]") |> LazyHTML.attribute("id")

      documented =
        for doc <- Lua.docs(Lua.new()), doc.source == :stdlib do
          "fn-" <> String.replace(doc.name, ":", "-")
        end

      assert Enum.sort(shown) == Enum.sort(documented)
    end

    test "shows each entry's compatibility notes", %{conn: conn} do
      page = conn |> get(~p"/reference/stdlib") |> html_response(200) |> LazyHTML.from_document()
      docs = Map.new(Lua.docs(Lua.new()), &{&1.name, &1.compatibility})

      for {name, keys} <- [
            {"string.format", [:differs, :limits]},
            {"lfs.attributes", [:differs, :partial]}
          ] do
        card = LazyHTML.query(page, "[id='fn-#{name}']")
        text = card |> LazyHTML.query("[data-note]") |> LazyHTML.text()

        for key <- keys do
          assert text =~ Map.fetch!(Map.fetch!(docs, name), key)
        end
      end
    end

    test "has a target for every anchor link", %{conn: conn} do
      page = conn |> get(~p"/reference/stdlib") |> html_response(200) |> LazyHTML.from_document()
      ids = page |> LazyHTML.query("#stdlib [id]") |> LazyHTML.attribute("id") |> MapSet.new()

      for "#" <> id <-
            page |> LazyHTML.query("#stdlib a[href^='#']") |> LazyHTML.attribute("href") do
        assert id in ids, "nothing has the id #{id}"
      end
    end

    test "has Playground links that carry a script", %{conn: conn} do
      page = conn |> get(~p"/reference/stdlib") |> html_response(200) |> LazyHTML.from_document()

      links =
        page |> LazyHTML.query("#stdlib a[href^='/playground']") |> LazyHTML.attribute("href")

      assert links != []

      for "/playground?source=" <> encoded <- links do
        assert {:ok, _source} = Website.SharedSource.decode(encoded)
      end
    end

    test "is reachable from the site navigation", %{conn: conn} do
      body = conn |> get(~p"/") |> html_response(200)

      assert body =~ ~s(href="/reference/stdlib")
    end
  end

  describe "GET /benchmarks" do
    test "renders a column per recorded version", %{conn: conn} do
      body = conn |> get(~p"/benchmarks") |> html_response(200)

      for version <- Benchmarks.versions() do
        assert body =~ version
      end
    end

    test "renders every row's recorded value rather than a placeholder", %{conn: conn} do
      body = conn |> get(~p"/benchmarks") |> html_response(200)

      for row <- Benchmarks.rows(), version <- Benchmarks.versions() do
        value = Benchmarks.value(row, version)

        assert value, "#{row.label} has no value for #{version}"
        assert body =~ value, "#{row.label}/#{version} (#{value}) missing from the page"
      end
    end

    test "links the campaign report it was written from", %{conn: conn} do
      body = conn |> get(~p"/benchmarks") |> html_response(200)

      assert body =~ "bench_results/#{Benchmarks.report()}"
    end

    test "is reachable from the site navigation", %{conn: conn} do
      body = conn |> get(~p"/") |> html_response(200)

      assert body =~ ~p"/benchmarks"
    end
  end

  describe "Device.io branding" do
    test "home and about show both logo variants and the new name", %{conn: conn} do
      home = conn |> get(~p"/") |> html_response(200)
      about = conn |> get(~p"/about") |> html_response(200)

      assert home =~ ~p"/images/device-io-logo-light.svg"
      assert home =~ ~p"/images/device-io-logo-dark.svg"
      assert home =~ ~s(href="https://device.io")

      assert about =~ "(then TV Labs)"
      refute home =~ "TV Labs"
      assert length(String.split(about, "TV Labs")) == 2
    end
  end

  describe "recorded results" do
    test "every row resolves against every recorded version" do
      for row <- Benchmarks.rows(), version <- Benchmarks.versions() do
        assert is_binary(Benchmarks.value(row, version)),
               "#{row.label} did not resolve for #{version} — check the case-name normalisation"
      end
    end

    test "ratios are taken against the same-run control" do
      for row <- Benchmarks.rows(), version <- Benchmarks.versions() do
        assert is_float(Benchmarks.ratio(row, version)),
               "#{row.label}/#{version} has no ratio — control job #{row.vs} missing?"
      end
    end

    test "versions are ordered oldest to newest" do
      assert Benchmarks.versions() ==
               Enum.sort(Benchmarks.versions(), &(Version.compare(&1, &2) != :gt))

      assert Benchmarks.latest() == List.last(Benchmarks.versions())
    end
  end
end
