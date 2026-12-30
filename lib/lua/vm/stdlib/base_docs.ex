defmodule Lua.VM.Stdlib.BaseDocs do
  @moduledoc false
  # The docs of what `Lua.VM.Stdlib` implements itself: the basic functions and
  # `package`, and what Lua 5.3 has that has no module here.

  def docs do
    [
      {"_G", nil, "The table of global variables.", []},
      {"_VERSION", nil, "The version of the language: \"Lua 5.3\".", []},
      {"assert", "v [, message]", "Returns its arguments if v is true, and otherwise raises message.",
       limits: "max_string_bytes"},
      {"collectgarbage", "[opt [, arg]]", "Controls the collection of unused memory, or reports on it.",
       partial:
         ~s(Without the gc option "count" returns 0. "step", "setpause" and "setstepmul" do nothing, and "stop" does not stop.)},
      {"dofile", "[filename]", "Runs a Lua file.", missing: true},
      {"error", "message [, level]", "Raises an error with message as its value.",
       partial:
         "A level beyond a function which a library function or a metamethod other than __call, __index and __newindex ran may name the line of error itself, where PUC Lua names a line further out.",
       limits: "max_string_bytes"},
      {"getmetatable", "object", "Returns the metatable of object, or its __metatable field.", []},
      {"ipairs", "t", "Returns an iterator over t[1], t[2] and so on, up to the first nil.", []},
      {"load", "chunk [, chunkname [, mode [, env]]]", "Compiles a string or a reader function into a function.",
       differs:
         "There are no binary chunks: a mode without \"t\" loads nothing. debug.getinfo gives the source of a loaded" <>
           " chunk as error messages name it, such as cfg or [string \"...\"], not the chunkname or text as given.",
       limits: "max_source_bytes, max_string_bytes and the instruction budget"},
      {"loadfile", "[filename [, mode [, env]]]", "Compiles a Lua file.", missing: true},
      {"next", "table [, index]", "Returns the next key of a table and its value.", []},
      {"pairs", "t", "Returns an iterator over all keys and values of a table, or what its __pairs metamethod gives.",
       []},
      {"pcall", "f, ...", "Calls f and returns whether it succeeded, then its results or the error.",
       limits: "max_call_depth"},
      {"print", "...", "Writes its arguments to the output, separated by tabs.", limits: "max_string_bytes"},
      {"rawequal", "v1, v2", "Compares two values without metamethods.", []},
      {"rawget", "table, index", "Reads a table without metamethods.", []},
      {"rawlen", "v", "Returns the length of a table or string without metamethods.", []},
      {"rawset", "table, index, value", "Writes a table without metamethods.", []},
      {"require", "modname", "Loads a module once and returns its value.",
       differs: "It searches the patterns the host gave, not package.path.", limits: "max_source_bytes"},
      {"select", "index, ...", "Returns the arguments from index on, or their count for \"#\".", []},
      {"setmetatable", "table, metatable", "Sets the metatable of a table and returns the table.",
       partial: "__gc is never called, and __mode only takes effect in a state that collects (the gc option)."},
      {"tonumber", "e [, base]", "Converts e to a number, or returns nil.", []},
      {"tostring", "v", "Converts a value to a string, using its __tostring or __name metamethod.", []},
      {"type", "v", "Returns the type of v as a string.", []},
      {"unpack", "list [, i [, j]]", "The same as table.unpack.", differs: "Not a global in Lua 5.3.",
       limits: "max_table_elements"},
      {"xpcall", "f, msgh, ...", "Like pcall, with msgh called to handle the error.",
       differs: "msgh runs after the failing calls have returned, so debug.traceback in it does not show them.",
       limits: "max_call_depth"},
      {"package.config", nil, "The separators used in file patterns.", []},
      {"package.loaded", nil, "The modules already loaded, by name.", []},
      {"package.path", nil, "A list of file patterns, as in PUC Lua.",
       partial: "require does not read it: the host gives the patterns."},
      {"package.preload", nil, "Loader functions for modules, by name.", []},
      {"package.searchers", nil, "The functions require tries, in order.",
       differs: "There are two: there is no searcher for C libraries."},
      {"package.cpath", nil, "The patterns for C libraries.", missing: true},
      {"package.loadlib", "libname, funcname", "Loads a C library.", missing: true},
      {"package.searchpath", "name, path [, sep [, rep]]", "Searches for a file in a list of patterns.", missing: true},
      {"coroutine.create", "f", "Creates a coroutine.", missing: true},
      {"coroutine.isyieldable", "", "Returns whether the running coroutine can yield.", missing: true},
      {"coroutine.resume", "co [, val1, ...]", "Starts or continues a coroutine.", missing: true},
      {"coroutine.running", "", "Returns the running coroutine.", missing: true},
      {"coroutine.status", "co", "Returns the status of a coroutine.", missing: true},
      {"coroutine.wrap", "f", "Creates a coroutine and returns a function that resumes it.", missing: true},
      {"coroutine.yield", "...", "Suspends the running coroutine.", missing: true}
    ]
  end
end
