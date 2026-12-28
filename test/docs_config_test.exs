defmodule Lua.DocsConfigTest do
  use ExUnit.Case, async: true

  # ExDoc names each guide's page after its file name alone, ignoring the folder
  # and extension. Two guides with the same name are renamed `name-1.html` and
  # `name-2.html`, which breaks links to them without any warning.
  test "every guide in the docs gets its own page name" do
    names =
      for extra <- Mix.Project.config()[:docs][:extras] do
        {path, opts} = extra
        path = to_string(path)

        String.downcase(opts[:filename] || Path.basename(path, Path.extname(path)))
      end

    assert names -- Enum.uniq(names) == []
  end
end
