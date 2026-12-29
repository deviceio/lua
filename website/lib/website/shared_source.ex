defmodule Website.SharedSource do
  @moduledoc """
  Reads the `?source=` value of a shared link: gzipped Lua, base64url encoded.
  A link only ever fills an editor, it does not run anything.
  """

  @max_bytes 20_000

  # Room for the longest source there is even when it does not compress at all:
  # gzip then adds a few dozen bytes, and base64 a third.
  @max_encoded_bytes 28_000

  @doc "The longest `?source=` value that is read at all."
  def max_encoded_bytes, do: @max_encoded_bytes

  @doc "The `?source=` value that `decode/1` reads back as `source`."
  @spec encode(String.t()) :: String.t()
  def encode(source), do: source |> :zlib.gzip() |> Base.url_encode64(padding: false)

  @spec decode(term()) :: {:ok, String.t()} | :error
  def decode(encoded) when is_binary(encoded) and byte_size(encoded) <= @max_encoded_bytes do
    with {:ok, gzipped} <- Base.url_decode64(encoded, padding: false),
         {:ok, source} <- safe_gunzip(gzipped),
         true <- byte_size(source) <= @max_bytes and String.valid?(source) do
      {:ok, source}
    else
      _ -> :error
    end
  end

  def decode(_), do: :error

  # Inflated a piece at a time, so a small link cannot unpack into a large
  # binary before its size is looked at. `inflateEnd` raises on a cut-off stream.
  defp safe_gunzip(bin) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 16 + 15)
      result = inflate(z, :zlib.safeInflate(z, bin), [], 0)
      with {:ok, _} <- result, do: :ok = :zlib.inflateEnd(z)
      result
    rescue
      _ -> :error
    catch
      _, _ -> :error
    after
      :zlib.close(z)
    end
  end

  defp inflate(z, {status, output}, acc, size) do
    size = size + IO.iodata_length(output)

    cond do
      size > @max_bytes -> :error
      status == :finished -> {:ok, IO.iodata_to_binary([acc, output])}
      true -> inflate(z, :zlib.safeInflate(z, []), [acc, output], size)
    end
  end
end
