defmodule Lua.VM.BootstrapCheckReloadsTest do
  @moduledoc """
  Pins the compile-time `:check_reloads` setting of the boot templates.

  The setting is read when the module is compiled, so each test compiles the
  module's source again under another name. `async: false` because the setting
  lives in the application environment.
  """

  use ExUnit.Case, async: false

  alias Lua.VM.Bootstrap

  setup do
    previous = Application.fetch_env(:lua, :check_reloads)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:lua, :check_reloads, value)
        :error -> Application.delete_env(:lua, :check_reloads)
      end
    end)

    key = {__MODULE__, System.unique_integer()}
    on_exit(fn -> :persistent_term.erase(key) end)

    %{key: key}
  end

  test "a hit fingerprints the modules by default", %{key: key} do
    Application.delete_env(:lua, :check_reloads)
    module = compile_bootstrap()

    module.fetch(key, fn -> &String.length/1 end)

    assert {[_ | _], _} = :persistent_term.get(key)
  end

  test "check_reloads: false takes no fingerprint", %{key: key} do
    Application.put_env(:lua, :check_reloads, false)
    module = compile_bootstrap()

    assert :code.get_mode() == :interactive
    module.fetch(key, fn -> &String.length/1 end)

    assert {:static, _} = :persistent_term.get(key)
    assert module.fetch(key, fn -> flunk("a hit must not rebuild") end) == (&String.length/1)
  end

  defp compile_bootstrap do
    name = "Lua.VM.BootstrapCheckReloads#{System.unique_integer([:positive])}"
    source = File.read!(Bootstrap.module_info(:compile)[:source])

    [{module, _binary}] =
      source
      |> String.replace("defmodule Lua.VM.Bootstrap do", "defmodule #{name} do")
      |> Code.compile_string()

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    module
  end
end
