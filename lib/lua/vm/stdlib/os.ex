defmodule Lua.VM.Stdlib.Os do
  @moduledoc """
  Lua 5.3 `os` standard library (sandbox-safe subset).

  Provides time and date facilities plus a handful of environment
  helpers. Functions that would touch the filesystem or spawn
  subprocesses are intentionally absent or stubbed, since the VM runs in
  an embedded sandbox.

  ## Functions

  - `os.time([table])` - Epoch seconds, optionally from a date table.
  - `os.time_ms()` - Current epoch in milliseconds (extension; not in PUC-Lua).
  - `os.time_us()` - Current epoch in microseconds (extension; not in PUC-Lua).
  - `os.clock()` - Approximate CPU time used, in seconds.
  - `os.difftime(t2, t1)` - Difference in seconds between two times.
  - `os.date([format [, time]])` - Formats a time as a string or table.
  - `os.getenv(name)` - Value of an environment variable, or nil.
  - `os.setlocale([locale [, category]])` - Only the "C" locale is available;
    returns "C" for a query or a "C"/"" request and nil for any other locale.
  - `os.tmpname()` - A name usable for a temporary file.
  - `os.exit([code [, close]])` - Raises to unwind; sandbox cannot exit.
  """

  @behaviour Lua.VM.Stdlib.Library

  import Lua.VM.Special, only: [is_special: 1]

  alias Lua.VM.ArgumentError
  alias Lua.VM.Executor
  alias Lua.VM.Limits
  alias Lua.VM.RuntimeError
  alias Lua.VM.State
  alias Lua.VM.Stdlib.Args
  alias Lua.VM.Stdlib.Util
  alias Lua.VM.Value

  @impl true
  def lib_name, do: "os"

  @doc false
  def docs do
    utc = "Times are always UTC: the local time zone is ignored."

    [
      {"os.clock", "", "Returns a time in seconds, for measuring how long code takes.",
       differs: "It is elapsed time since the Lua library started, not processor time of the script."},
      {"os.date", "[format [, time]]", "Formats a time as a string, or as a table with the format \"*t\".", differs: utc,
       limits: "max_string_bytes"},
      {"os.difftime", "t2 [, t1]", "Returns the seconds from t1 to t2.",
       differs: "t1 may be left out, where PUC Lua requires it."},
      {"os.execute", "[command]", "Runs a shell command.", missing: true},
      {"os.exit", "[code [, close]]", "Only raises an error: a script cannot end the program.", missing: true},
      {"os.getenv", "varname", "Returns the value of an environment variable of the host, or nil.", []},
      {"os.remove", "filename", "Removes a file of the state's file system.", fs: true},
      {"os.rename", "oldname, newname", "Renames a file of the state's file system.", fs: true},
      {"os.setlocale", "[locale [, category]]", "Sets or reads the locale.",
       partial: "Only the \"C\" locale exists; asking for another returns nil."},
      {"os.time", "[table]", "Returns the current time, or the time the table describes, in seconds since 1970.",
       differs: utc <> " So there is no daylight saving time: isdst is ignored, and is written back as false."},
      {"os.time_ms", "", "Returns the current time in milliseconds since 1970.", differs: "Not part of PUC Lua."},
      {"os.time_us", "", "Returns the current time in microseconds since 1970.", differs: "Not part of PUC Lua."},
      {"os.tmpname", "", "Returns a name for a temporary file.",
       differs: "Without a file system it only returns a name and creates no file."}
    ]
  end

  @impl true
  def install(state) do
    # Seed the monotonic origin at install time so os.clock() measures from a
    # stable startup point rather than from whenever it is first called.
    boot_offset()

    os_table = %{
      "clock" => {:native_func, &os_clock/2},
      "date" => {:native_func, &os_date/2},
      "difftime" => {:native_func, &os_difftime/2},
      "exit" => {:native_func, &os_exit/2},
      "getenv" => {:native_func, &os_getenv/2},
      "setlocale" => {:native_func, &os_setlocale/2},
      "time" => {:native_func, &os_time/2},
      "time_ms" => {:native_func, &os_time_ms/2},
      "time_us" => {:native_func, &os_time_us/2},
      "tmpname" => {:native_func, &os_tmpname/2}
    }

    {tref, state} = State.alloc_table(state, os_table)
    State.set_global(state, "os", tref)
  end

  # os.clock() — approximate CPU/elapsed time used, in seconds. Reads the
  # boot offset before the current time so the elapsed value is never
  # negative on the first call (when the offset is seeded lazily).
  defp os_clock(_args, state) do
    offset = boot_offset()
    elapsed_ns = :erlang.monotonic_time(:nanosecond) - offset
    seconds = max(0, elapsed_ns) / 1_000_000_000
    {[seconds], state}
  end

  # os.difftime(t2, t1) — t2 - t1 as a float number of seconds. As PUC-Lua,
  # both times are read as integers; `t1` defaults to 0.
  defp os_difftime(args, state) do
    t2 = Args.integer(args, 1, "os.difftime")
    t1 = Args.opt_integer(args, 2, "os.difftime", 0)
    {[(t2 - t1) / 1], state}
  end

  # os.time([table]) — current epoch seconds, or seconds for the given
  # date table (fields: year, month, day, hour, min, sec, isdst).
  defp os_time([], state) do
    {[System.os_time(:second)], state}
  end

  defp os_time([nil | _], state) do
    {[System.os_time(:second)], state}
  end

  defp os_time([{:tref, _} = tref | _], state) do
    {year, state} = date_field(tref, "year", 1900, :required, state)
    {month, state} = date_field(tref, "month", 1, :required, state)
    {day, state} = date_field(tref, "day", 0, :required, state)
    {hour, state} = date_field(tref, "hour", 0, 12, state)
    {min, state} = date_field(tref, "min", 0, 0, state)
    {sec, state} = date_field(tref, "sec", 0, 0, state)

    seconds =
      date_fields_to_epoch(%{
        year: year,
        month: month,
        day: day,
        hour: hour,
        minute: min,
        second: sec
      })

    # As `mktime` does, the table is left holding the date which was meant:
    # month 14 of a year is February of the next.
    state =
      Enum.reduce(date_fields(seconds), state, fn {key, value}, state ->
        Executor.table_newindex(tref, key, value, state)
      end)

    {[seconds], state}
  end

  defp os_time([arg | _], _state) do
    raise ArgumentError.type_error("os.time", 1, "table", Util.typeof(arg))
  end

  # os.time_ms() — current epoch in milliseconds. Non-standard extension (not
  # present in PUC-Lua); use os.time() for portable, whole-second time.
  defp os_time_ms(_args, state) do
    {[System.os_time(:millisecond)], state}
  end

  # os.time_us() — current epoch in microseconds. Non-standard extension (not
  # present in PUC-Lua); use os.time() for portable, whole-second time.
  defp os_time_us(_args, state) do
    {[System.os_time(:microsecond)], state}
  end

  # os.date([format [, time]]) — formats a time.
  defp os_date(args, state) do
    format = Args.opt_string(args, 1, "os.date", "%c")
    state = Limits.charge!(state, byte_size(format))

    # The format is paid for whether or not what follows raises.
    Util.keep_charge(state, fn state ->
      # Every time is UTC, so a leading "!" changes nothing.
      format = strip_utc_flag(format)
      time = Args.opt_integer(args, 2, "os.date", nil) || System.os_time(:second)
      date = to_date(time)

      case format do
        "*t" -> date_table(time, state)
        _ -> formatted_date(format, date, state)
      end
    end)
  end

  # A directive can expand to many bytes, so the growth over the format, which
  # is already charged, is charged too, also when the format is refused partway.
  defp formatted_date(format, date, state) do
    case expand_directives(format, date, state.max_string_bytes, 0, []) do
      {:ok, result} ->
        {[result], charge_expansion!(state, byte_size(result), format)}

      {:too_large, size} ->
        state = charge_expansion!(state, size, format)
        Limits.check_string_size!(size, state.max_string_bytes, state)

      {:invalid, conversion, size} ->
        raise ArgumentError,
          function_name: "os.date",
          arg_num: 1,
          details: "invalid conversion specifier '%#{conversion}'",
          state: charge_expansion!(state, size, format)
    end
  end

  defp charge_expansion!(state, built, format), do: Limits.charge!(state, max(built - byte_size(format), 0))

  # os.getenv(name) — value of an environment variable, or nil.
  defp os_getenv(args, state) do
    {[System.get_env(Args.string(args, 1, "os.getenv"))], state}
  end

  # os.setlocale([locale [, category]]) — the sandbox only carries the default
  # "C" locale. A query (nil locale) and a request for "C" or "" all report
  # "C"; any other named locale is unavailable, so return nil like a C runtime
  # whose locale data is missing.
  @locale_categories ~w(all collate ctype monetary numeric time)

  defp os_setlocale(args, state) do
    locale = Args.opt_string(args, 1, "os.setlocale", nil)
    category = Args.opt_string(args, 2, "os.setlocale", "all")

    if category not in @locale_categories do
      # The message holds a copy of the category.
      state = Limits.charge!(state, byte_size(category))

      Util.keep_charge(state, fn _state ->
        raise ArgumentError, function_name: "os.setlocale", arg_num: 2, details: "invalid option '#{category}'"
      end)
    end

    {[if(locale in [nil, "C", ""], do: "C")], state}
  end

  # os.tmpname() — a name usable for a temporary file.
  #
  # FUTURE: this leans on the host filesystem via System.tmp_dir/0. Once the
  # VFS layer lands we want tmpname to resolve against the sandboxed virtual
  # filesystem instead of the real host, so the VM never touches host paths.
  defp os_tmpname(_args, state) do
    name = Path.join(System.tmp_dir() || "/tmp", "lua_#{:erlang.unique_integer([:positive])}")
    {[name], state}
  end

  # os.exit([code [, close]]) — the sandbox cannot terminate the host, so
  # raise to unwind the current evaluation.
  defp os_exit(_args, _state) do
    raise RuntimeError, value: "os.exit is not supported in embedded mode"
  end

  ## Helpers

  # Reads one date-table field the way PUC-Lua's `getfield` in loslib.c does:
  # the value must convert to an integer (an integral float or a numeric
  # string is accepted, anything else raises "not an integer"), and once the
  # field's `delta` (1900 for year, 1 for month) is removed it must fit a C
  # `int`, else "out-of-bound". The bound keeps the arithmetic in
  # `date_fields_to_epoch/1` small: no field can push the result past 64 bits.
  @c_int_min -2_147_483_648
  @c_int_max 2_147_483_647

  defp date_field(tref, key, delta, default, state) do
    # An `__index` metamethod may have run, so an error about what it gave
    # takes the state after it to whatever traps the error.
    {value, state} = Executor.table_index(tref, key, state)

    # A numeric string is read from end to end.
    state = if is_binary(value), do: Limits.charge!(state, byte_size(value)), else: state

    Util.keep_charge(state, &{date_value(value, key, delta, default), &1})
  end

  defp date_value(nil, key, _delta, :required),
    do: raise(RuntimeError, value: "field '#{key}' missing in date table for 'os.time'")

  defp date_value(nil, _key, _delta, default), do: default

  defp date_value(value, key, delta, _default) do
    n = field_integer(value, key)

    if n - delta < @c_int_min or n - delta > @c_int_max do
      raise RuntimeError, value: "field '#{key}' is out-of-bound"
    end

    n
  end

  defp field_integer(n, _key) when is_integer(n), do: n

  # A float converts only when it is integral and within the 64-bit range;
  # infinities and NaN do not.
  defp field_integer(n, key) when is_float(n) do
    if n == Float.floor(n) and n >= -9.223372036854776e18 and n < 9.223372036854776e18 do
      trunc(n)
    else
      not_an_integer!(key)
    end
  end

  defp field_integer(n, key) when is_special(n), do: not_an_integer!(key)

  defp field_integer(str, key) when is_binary(str) do
    case Value.parse_number(str) do
      nil -> not_an_integer!(key)
      n -> field_integer(n, key)
    end
  end

  defp field_integer(_other, key), do: not_an_integer!(key)

  defp not_an_integer!(key), do: raise(RuntimeError, value: "field '#{key}' is not an integer")

  # Lua 5.3 §6.9: date-table fields need not be within their valid ranges —
  # C mktime normalises them (day = 0 is the last day of the previous month,
  # month = 13 is January of the next year, hour = 25 rolls into the next day).
  # Fold the month into the year, anchor on the 1st of that month, then add the
  # remaining fields as a signed offset in seconds.
  defp date_fields_to_epoch(%{year: y, month: mo, day: d, hour: h, minute: mi, second: s}) do
    months = y * 12 + (mo - 1)
    first_of_month = days_from_epoch(Integer.floor_div(months, 12), Integer.mod(months, 12) + 1)

    (first_of_month + d - 1) * 86_400 + h * 3_600 + mi * 60 + s
  end

  # Days from 1970-01-01 to the first of a month, in the proleptic Gregorian
  # calendar, for any integer year. Elixir's `Date` stops at year 9999 before
  # 1.17, so it cannot be used here.
  #
  # Howard Hinnant's `days_from_civil`: the year is taken to start on March 1,
  # which puts the leap day at its end, and every 400 years hold 146 097 days.
  # 719 468 is the day number of 1970-01-01 counted from 0000-03-01.
  defp days_from_epoch(year, month) do
    year = if month <= 2, do: year - 1, else: year
    era = Integer.floor_div(year, 400)
    year_of_era = year - era * 400
    day_of_year = div(153 * Integer.mod(month - 3, 12) + 2, 5)
    day_of_era = year_of_era * 365 + div(year_of_era, 4) - div(year_of_era, 100) + day_of_year

    era * 146_097 + day_of_era - 719_468
  end

  defp strip_utc_flag("!" <> rest), do: rest
  defp strip_utc_flag(format), do: format

  # The date of a time, with the year held, as `os.time` holds it, to what a C
  # `struct tm` can: the year less 1900 is an `int`.
  defp to_date(time) do
    fields = Map.new(date_fields(time))

    %{"year" => year, "month" => month, "day" => day, "yday" => yday, "wday" => wday} = fields
    %{"hour" => hour, "min" => min, "sec" => sec} = fields

    if year - 1900 < @c_int_min or year - 1900 > @c_int_max do
      raise RuntimeError, value: "time result cannot be represented in this installation"
    end

    %{year: year, month: month, day: day, yday: yday, wday: wday, hour: hour, min: min, sec: sec}
  end

  defp date_table(time, state) do
    {tref, state} = State.alloc_table(state, Map.new(date_fields(time)))
    {[tref], state}
  end

  # The fields of a date table for a time in seconds since 1970, in the order
  # `os.time` writes them back. Done in integers, as `date_fields_to_epoch/1`
  # is, because a table may describe any year.
  defp date_fields(seconds) do
    days = Integer.floor_div(seconds, 86_400)
    time = Integer.mod(seconds, 86_400)
    {year, month, day} = civil_from_days(days)

    [
      {"sec", rem(time, 60)},
      {"min", time |> div(60) |> rem(60)},
      {"hour", div(time, 3_600)},
      {"day", day},
      {"month", month},
      {"year", year},
      # 1 is Sunday; 1970-01-01 was a Thursday.
      {"wday", Integer.mod(days + 4, 7) + 1},
      {"yday", days - days_from_epoch(year, 1) + 1},
      {"isdst", false}
    ]
  end

  # The inverse of `days_from_epoch/2`, Howard Hinnant's `civil_from_days`.
  defp civil_from_days(days) do
    days = days + 719_468
    era = Integer.floor_div(days, 146_097)
    day_of_era = days - era * 146_097

    year_of_era =
      div(day_of_era - div(day_of_era, 1460) + div(day_of_era, 36_524) - div(day_of_era, 146_096), 365)

    day_of_year = day_of_era - (365 * year_of_era + div(year_of_era, 4) - div(year_of_era, 100))
    march_month = div(5 * day_of_year + 2, 153)
    day = day_of_year - div(153 * march_month + 2, 5) + 1
    month = if march_month < 10, do: march_month + 3, else: march_month - 9
    year = year_of_era + era * 400

    {if(month <= 2, do: year + 1, else: year), month, day}
  end

  # A directive can expand well past its two format bytes (`%c` becomes 24),
  # so a long format multiplies. The format is walked one directive at a
  # time and the running size checked as each expands, so an oversized
  # result is refused partway rather than built.
  defp expand_directives(format, date, max_bytes, size, acc) do
    case :binary.split(format, "%") do
      [literal, rest] ->
        case convert_directive(rest, date) do
          {value, rest} ->
            case size + byte_size(literal) + byte_size(value) do
              size when size > max_bytes -> {:too_large, size}
              size -> expand_directives(rest, date, max_bytes, size, [acc, literal, value])
            end

          :invalid ->
            {:invalid, refused_conversion(rest), size + byte_size(literal)}
        end

      [literal] ->
        case size + byte_size(literal) do
          size when size > max_bytes -> {:too_large, size}
          _size -> {:ok, IO.iodata_to_binary([acc, literal])}
        end
    end
  end

  # The conversions of C99 `strftime`, which PUC-Lua accepts, in the "C" locale.
  # There the `E` and `O` modifiers change nothing.
  @conversions ~c"aAbBcCdDeFgGhHIjmMnprRStTuUVwWxXyYzZ%"

  defp convert_directive(<<?E, c, rest::binary>>, dt) when c in ~c"cCxXyY", do: {directive_value(c, dt), rest}
  defp convert_directive(<<?O, c, rest::binary>>, dt) when c in ~c"deHImMSuUVwWy", do: {directive_value(c, dt), rest}
  defp convert_directive(<<c, rest::binary>>, dt) when c in @conversions, do: {directive_value(c, dt), rest}

  defp convert_directive(_rest, _dt), do: :invalid

  defp refused_conversion(<<modifier, c::utf8, _::binary>>) when modifier in ~c"EO", do: <<modifier, c::utf8>>
  defp refused_conversion(<<c::utf8, _::binary>>), do: <<c::utf8>>
  defp refused_conversion(<<byte, _::binary>>), do: "\\#{byte}"
  defp refused_conversion(<<>>), do: ""

  defp directive_value(?Y, dt), do: Integer.to_string(dt.year)
  defp directive_value(?y, dt), do: pad2(Integer.mod(dt.year, 100))
  defp directive_value(?C, dt), do: pad2(Integer.floor_div(dt.year, 100))
  defp directive_value(?m, dt), do: pad2(dt.month)
  defp directive_value(?d, dt), do: pad2(dt.day)
  defp directive_value(?e, dt), do: space_pad2(dt.day)
  defp directive_value(?H, dt), do: pad2(dt.hour)
  defp directive_value(?I, dt), do: pad2(Integer.mod(dt.hour - 1, 12) + 1)
  defp directive_value(?M, dt), do: pad2(dt.min)
  defp directive_value(?S, dt), do: pad2(dt.sec)
  defp directive_value(?p, dt), do: if(dt.hour < 12, do: "AM", else: "PM")
  defp directive_value(?A, dt), do: weekday_name(dt)
  defp directive_value(?a, dt), do: binary_part(weekday_name(dt), 0, 3)
  defp directive_value(?B, dt), do: month_name(dt)
  defp directive_value(c, dt) when c in ~c"bh", do: binary_part(month_name(dt), 0, 3)
  defp directive_value(?j, dt), do: pad3(dt.yday)
  defp directive_value(?u, dt), do: Integer.to_string(weekday(dt))
  defp directive_value(?w, dt), do: Integer.to_string(dt.wday - 1)
  # Weeks of the year counted from the first Sunday, or the first Monday.
  defp directive_value(?U, dt), do: pad2(div(dt.yday + 6 - (dt.wday - 1), 7))
  defp directive_value(?W, dt), do: pad2(div(dt.yday + 7 - weekday(dt), 7))
  # The ISO 8601 week and the year that week belongs to.
  defp directive_value(?V, dt), do: dt |> iso_week() |> elem(1) |> pad2()
  defp directive_value(?G, dt), do: dt |> iso_week() |> elem(0) |> Integer.to_string()
  defp directive_value(?g, dt), do: dt |> iso_week() |> elem(0) |> Integer.mod(100) |> pad2()

  defp directive_value(?c, dt) do
    Enum.map_join([?a, ?b, ?e, ?T, ?Y], " ", &directive_value(&1, dt))
  end

  defp directive_value(c, dt) when c in ~c"xD", do: Enum.map_join([?m, ?d, ?y], "/", &directive_value(&1, dt))
  defp directive_value(c, dt) when c in ~c"XT", do: Enum.map_join([?H, ?M, ?S], ":", &directive_value(&1, dt))
  defp directive_value(?F, dt), do: Enum.map_join([?Y, ?m, ?d], "-", &directive_value(&1, dt))
  defp directive_value(?R, dt), do: Enum.map_join([?H, ?M], ":", &directive_value(&1, dt))
  defp directive_value(?r, dt), do: directive_value(?I, dt) <> ":" <> minute_second(dt) <> " " <> directive_value(?p, dt)
  # Every time is UTC.
  defp directive_value(?z, _dt), do: "+0000"
  defp directive_value(?Z, _dt), do: "UTC"
  defp directive_value(?n, _dt), do: "\n"
  defp directive_value(?t, _dt), do: "\t"
  defp directive_value(?%, _dt), do: "%"

  defp minute_second(dt), do: pad2(dt.min) <> ":" <> pad2(dt.sec)

  # 1 is Monday, 7 is Sunday.
  defp weekday(dt), do: Integer.mod(dt.wday - 2, 7) + 1

  # A week runs Monday to Sunday and belongs to the year its Thursday is in.
  defp iso_week(dt) do
    thursday = dt.yday + 4 - weekday(dt)

    cond do
      thursday < 1 -> {dt.year - 1, div(thursday + days_in_year(dt.year - 1) - 1, 7) + 1}
      thursday > days_in_year(dt.year) -> {dt.year + 1, 1}
      true -> {dt.year, div(thursday - 1, 7) + 1}
    end
  end

  defp days_in_year(year), do: days_from_epoch(year + 1, 1) - days_from_epoch(year, 1)

  @weekdays {"Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"}
  @months {"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November",
           "December"}

  defp weekday_name(dt), do: elem(@weekdays, weekday(dt) - 1)
  defp month_name(dt), do: elem(@months, dt.month - 1)

  defp pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
  defp space_pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, " ")
  defp pad3(n), do: n |> Integer.to_string() |> String.pad_leading(3, "0")

  # Monotonic clock origin so os.clock() reports elapsed seconds from a stable
  # reference. Seeded at library install (see install/1); the value lives in
  # :persistent_term, which is BEAM-global, so the first VM to install wins and
  # all later installs reuse that origin.
  defp boot_offset do
    case :persistent_term.get({__MODULE__, :boot}, nil) do
      nil ->
        now = :erlang.monotonic_time(:nanosecond)
        :persistent_term.put({__MODULE__, :boot}, now)
        now

      offset ->
        offset
    end
  end
end
