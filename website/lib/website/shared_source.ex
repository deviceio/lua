defmodule Website.SharedSource do
  @moduledoc """
  Reads the `?source=` value of a shared link: gzipped Lua, base64url encoded.
  A link only ever fills an editor, it does not run anything.
  """

  @max_bytes 20_000

  @spec decode(term()) :: {:ok, String.t()} | :error
  def decode(encoded) when is_binary(encoded) do
    with {:ok, gzipped} <- Base.url_decode64(encoded, padding: false),
         {:ok, source} <- safe_gunzip(gzipped),
         true <- byte_size(source) <= @max_bytes and String.valid?(source) do
      {:ok, source}
    else
      _ -> :error
    end
  end

  def decode(_), do: :error

  defp safe_gunzip(bin) do
    {:ok, :zlib.gunzip(bin)}
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end
end
