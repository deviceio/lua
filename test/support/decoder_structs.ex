defmodule Lua.Test.Decoder do
  @moduledoc false
  # Structs the decoder tests read into. The ones that are also encoded have to
  # be compiled with the project: protocols are consolidated before the test
  # files are.

  defmodule Record do
    @moduledoc false
    @derive {Lua.Encoder, only: [:id, :score, :name, :active, :tags, :meta]}
    defstruct [:id, :score, :name, :active, tags: [], meta: %{}]
  end

  defmodule User do
    @moduledoc false
    @derive {Lua.Encoder, only: [:id, :name, :role]}
    defstruct [:id, :name, role: "member"]
  end

  defmodule Strict do
    @moduledoc false
    @derive {Lua.Encoder, only: [:id, :name, :note]}
    @enforce_keys [:id, :name]
    defstruct [:id, :name, :note]
  end

  defmodule Failure do
    @moduledoc false
    @derive {Lua.Encoder, except: [:code]}
    defexception [:message, code: 0]
  end

  defmodule Guarded do
    @moduledoc false
    @derive {Lua.Encoder, only: [:id, :name]}
    defstruct [:id, :name, tags: [], role: "member"]
  end

  defmodule Hidden do
    @moduledoc false
    @derive {Lua.Encoder, except: [:role]}
    defstruct [:id, role: "member"]
  end

  defmodule Locked do
    @moduledoc false
    @derive {Lua.Encoder, only: [:id]}
    @enforce_keys [:token]
    defstruct [:id, :token]
  end

  defmodule Underived do
    @moduledoc false
    defstruct [:id, role: "member"]
  end

  defmodule HandWritten do
    @moduledoc false
    defstruct [:id, role: "member"]

    defimpl Lua.Encoder do
      def to_lua(%{id: id}), do: %{id: id}
    end
  end

  defmodule Event do
    @moduledoc false
    @behaviour Lua.Decoder

    defstruct [:name, :on]

    @impl Lua.Decoder
    def from_lua(%{"name" => name, "on" => on}) when is_binary(on) do
      with {:ok, date} <- Date.from_iso8601(on) do
        {:ok, %__MODULE__{name: name, on: date}}
      end
    end

    def from_lua(_), do: {:error, "expected a name and a date"}
  end

  defmodule Team do
    @moduledoc false
    @behaviour Lua.Decoder

    defstruct [:owner, members: []]

    @impl Lua.Decoder
    def from_lua(%{"owner" => owner} = team) do
      {:ok,
       %__MODULE__{
         owner: Lua.Decoder.cast!(owner, User),
         members: Lua.Decoder.cast!(Map.get(team, "members", %{}), [User])
       }}
    end

    def from_lua(_), do: {:error, "a team needs an owner"}
  end

  # Returns whatever the test asks for, and shows what it was given.
  defmodule Probe do
    @moduledoc false
    @behaviour Lua.Decoder

    @impl Lua.Decoder
    def from_lua(%{"return" => "bare"}), do: :bare
    def from_lua(%{"return" => "error"}), do: {:error, {:bad, 1}}
    def from_lua(%{"return" => "exception"}), do: {:error, %ArgumentError{message: "no good"}}
    def from_lua(%{"return" => "raise"}), do: raise(ArgumentError, "boom")
    def from_lua(%{"return" => "throw"}), do: throw(:boom)
    def from_lua(data), do: {:ok, data}
  end
end
