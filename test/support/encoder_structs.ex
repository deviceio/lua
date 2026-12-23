defmodule Lua.Test.Encoder do
  @moduledoc false
  # Protocol implementations have to be compiled with the project: protocols are
  # consolidated before the test files are.

  defmodule User do
    @moduledoc false
    @derive {Lua.Encoder, only: [:id, :name, :friends]}
    defstruct [:id, :name, :password_hash, friends: []]
  end

  defmodule Account do
    @moduledoc false
    @derive {Lua.Encoder, except: [:token]}
    defstruct [:email, :token]
  end

  defmodule Money do
    @moduledoc false
    defstruct cents: 0, currency: "USD"

    defimpl Lua.Encoder do
      def to_lua(%{cents: cents, currency: currency}), do: %{amount: cents / 100, currency: currency}
    end
  end

  defmodule Wrapper do
    @moduledoc false
    defstruct [:value]

    defimpl Lua.Encoder do
      def to_lua(%{value: value}), do: value
    end
  end

  defmodule Loop do
    @moduledoc false
    defstruct [:shape]

    defimpl Lua.Encoder do
      def to_lua(%{shape: :self} = loop), do: loop
      def to_lua(%{shape: :list} = loop), do: [loop, loop]
      def to_lua(%{shape: :map} = loop), do: %{next: loop}
    end
  end

  defmodule Broken do
    @moduledoc false
    defstruct secret: "hunter2"

    defimpl Lua.Encoder do
      def to_lua(%{secret: secret}), do: String.to_integer(secret)
    end
  end

  defmodule Raises do
    @moduledoc false
    defstruct [:how]

    defimpl Lua.Encoder do
      def to_lua(%{how: {:raise, module, argument}}), do: raise(module, argument)

      def to_lua(%{how: {:wrap, module, argument}}), do: raise(Lua.RuntimeException, module.exception(argument))

      def to_lua(%{how: {:throw, value}}), do: throw(value)

      def to_lua(%{how: {:return, value}}), do: value

      def to_lua(%{how: {:report, pid}}) do
        send(pid, :to_lua)
        "reported"
      end
    end
  end

  defmodule Secret do
    @moduledoc false
    defstruct password_hash: "hunter2"
  end
end
