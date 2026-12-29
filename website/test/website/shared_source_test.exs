defmodule Website.SharedSourceTest do
  use ExUnit.Case, async: true

  alias Website.SharedSource

  defp link(source), do: source |> :zlib.gzip() |> Base.url_encode64(padding: false)

  test "a source round trips" do
    assert SharedSource.decode(link("print(1)")) == {:ok, "print(1)"}
  end

  test "a source at the size limit is read, one byte more is not" do
    assert {:ok, _} = SharedSource.decode(link(String.duplicate("a", 20_000)))
    assert SharedSource.decode(link(String.duplicate("a", 20_001))) == :error
  end

  test "a source that does not compress at all still fits in a link" do
    :rand.seed(:exsss, 1)
    source = for _ <- 1..20_000, into: "", do: <<Enum.random(0..127)>>

    assert SharedSource.decode(link(source)) == {:ok, source}
  end

  test "a value over the size a link may be is refused before it is read" do
    # Empty gzip members unpack to nothing, so only the encoded length refuses
    # this one.
    padded = Base.url_encode64(String.duplicate(:zlib.gzip(""), 2_000), padding: false)

    assert byte_size(padded) > SharedSource.max_encoded_bytes()
    assert SharedSource.decode(padded) == :error
  end

  test "a small link that unpacks into a huge one is refused without unpacking it" do
    bomb = link(:binary.copy(<<0>>, 50_000_000))
    :erlang.garbage_collect()
    {:reductions, before} = Process.info(self(), :reductions)

    assert SharedSource.decode(bomb) == :error

    {:reductions, spent} = Process.info(self(), :reductions)
    {:binary, binaries} = Process.info(self(), :binary)
    assert Enum.all?(binaries, fn {_, size, _} -> size < 1_000_000 end)
    assert spent > before
  end

  test "a cut-off stream is refused" do
    encoded = link(String.duplicate("print(1)\n", 100))

    assert SharedSource.decode(binary_part(encoded, 0, div(byte_size(encoded), 2))) == :error
  end
end
