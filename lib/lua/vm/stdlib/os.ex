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
  alias Lua.VM.Limits
  alias Lua.VM.RuntimeError
  alias Lua.VM.State
  alias Lua.VM.Stdlib.Util
  alias Lua.VM.Value

  @impl true
  def lib_name, do: "os"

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

  # os.difftime(t2, t1) — t2 - t1 as a float number of seconds.
  defp os_difftime([t2, t1 | _], state) when is_number(t2) and is_number(t1) do
    {[difference(t2, t1)], state}
  end

  # PUC-Lua reads both times as integers, so infinity and NaN are refused.
  defp os_difftime([t2 | _], _state) when is_special(t2), do: not_a_time!(1)
  defp os_difftime([_, t1 | _], _state) when is_special(t1), do: not_a_time!(2)

  defp os_difftime([t2 | _], state) when is_number(t2) do
    {[t2 / 1], state}
  end

  defp os_difftime([t2 | _], _state) do
    raise ArgumentError.type_error("os.difftime", 1, "number", Util.typeof(t2))
  end

  defp os_difftime([], _state) do
    raise ArgumentError.value_expected("os.difftime", 1)
  end

  defp not_a_time!(arg_num) do
    raise ArgumentError,
      function_name: "os.difftime",
      arg_num: arg_num,
      details: "number has no integer representation"
  end

  # A float difference past the float range has no BEAM representation.
  defp difference(t2, t1) do
    (t2 - t1) / 1
  rescue
    ArithmeticError ->
      reraise ArgumentError,
              [function_name: "os.difftime", arg_num: 1, details: "number out of range"],
              __STACKTRACE__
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
    data = State.get_table(state, tref).data

    year = date_field(data, "year", 1900, :required)
    month = date_field(data, "month", 1, :required)
    day = date_field(data, "day", 0, :required)
    hour = date_field(data, "hour", 0, 12)
    min = date_field(data, "min", 0, 0)
    sec = date_field(data, "sec", 0, 0)

    seconds =
      date_fields_to_epoch(%{
        year: year,
        month: month,
        day: day,
        hour: hour,
        minute: min,
        second: sec
      })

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
  defp os_date([], state), do: os_date(["%c"], state)
  defp os_date([nil | rest], state), do: os_date(["%c" | rest], state)

  defp os_date([format | rest], state) when is_binary(format) do
    state = Limits.charge!(state, byte_size(format))
    {format, utc?} = strip_utc_flag(format)

    time =
      case rest do
        [t | _] when is_number(t) ->
          trunc(t)

        [t | _] when is_special(t) ->
          raise ArgumentError, function_name: "os.date", arg_num: 2, details: "number has no integer representation"

        _ ->
          System.os_time(:second)
      end

    dt = to_datetime(time, utc?)

    case format do
      "*t" -> date_table(dt, state)
      _ -> {[strftime(format, dt, state.max_string_bytes)], state}
    end
  end

  defp os_date([format | _], _state) do
    raise ArgumentError.type_error("os.date", 1, "string", Util.typeof(format))
  end

  # os.getenv(name) — value of an environment variable, or nil.
  defp os_getenv([name | _], state) when is_binary(name) do
    {[System.get_env(name)], state}
  end

  defp os_getenv([name | _], _state) do
    raise ArgumentError.type_error("os.getenv", 1, "string", Util.typeof(name))
  end

  defp os_getenv([], _state) do
    raise ArgumentError.value_expected("os.getenv", 1)
  end

  # os.setlocale([locale [, category]]) — the sandbox only carries the default
  # "C" locale. A query (nil locale) and a request for "C" or "" all report
  # "C"; any other named locale is unavailable, so return nil like a C runtime
  # whose locale data is missing.
  defp os_setlocale([locale | _], state) when locale not in [nil, "C", ""] do
    {[nil], state}
  end

  defp os_setlocale(_args, state), do: {["C"], state}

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

  defp date_field(data, key, delta, default) do
    case Map.get(data, key) do
      nil when default == :required ->
        raise RuntimeError, value: "field '#{key}' missing in date table for 'os.time'"

      nil ->
        default

      value ->
        n = field_integer(value, key)

        if n - delta < @c_int_min or n - delta > @c_int_max do
          raise RuntimeError, value: "field '#{key}' is out-of-bound"
        end

        n
    end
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

  defp strip_utc_flag("!" <> rest), do: {rest, true}
  defp strip_utc_flag(format), do: {format, false}

  # The sandbox has no timezone database, so local time and UTC are
  # treated as identical. The utc? flag is parsed for compatibility with
  # the leading '!' but does not change the result.
  defp to_datetime(time, _utc?) do
    case DateTime.from_unix(time, :second) do
      {:ok, datetime} -> datetime
      {:error, _reason} -> raise RuntimeError, value: "time result cannot be represented in this installation"
    end
  end

  defp date_table(%DateTime{} = dt, state) do
    yday = Date.day_of_year(DateTime.to_date(dt))
    # Lua wday: 1 = Sunday .. 7 = Saturday; Elixir: 1 = Monday .. 7 = Sunday.
    wday = rem(Date.day_of_week(DateTime.to_date(dt)), 7) + 1

    fields = %{
      "year" => dt.year,
      "month" => dt.month,
      "day" => dt.day,
      "hour" => dt.hour,
      "min" => dt.minute,
      "sec" => dt.second,
      "wday" => wday,
      "yday" => yday,
      "isdst" => false
    }

    {tref, state} = State.alloc_table(state, fields)
    {[tref], state}
  end

  # A directive can expand well past its two format bytes (`%c` becomes 24),
  # so a long format multiplies. The format is walked one directive at a
  # time and the running size checked as each expands, so an oversized
  # result is refused partway rather than built.
  defp strftime(format, %DateTime{} = dt, max_bytes), do: expand_directives(format, dt, max_bytes, 0, [])

  defp expand_directives(format, dt, max_bytes, size, acc) do
    case :binary.split(format, "%") do
      [literal, <<c, rest::binary>>] ->
        value = directive_value(<<?%, c>>, dt)
        size = size + byte_size(literal) + byte_size(value)
        Limits.check_string_size!(size, max_bytes)
        expand_directives(rest, dt, max_bytes, size, [acc, literal, value])

      # No directive left: the rest, a trailing lone `%` included, is literal.
      _no_directive ->
        Limits.check_string_size!(size + byte_size(format), max_bytes)
        IO.iodata_to_binary([acc, format])
    end
  end

  defp directive_value("%Y", dt), do: Integer.to_string(dt.year)
  defp directive_value("%y", dt), do: pad2(rem(dt.year, 100))
  defp directive_value("%m", dt), do: pad2(dt.month)
  defp directive_value("%d", dt), do: pad2(dt.day)
  defp directive_value("%H", dt), do: pad2(dt.hour)
  defp directive_value("%M", dt), do: pad2(dt.minute)
  defp directive_value("%S", dt), do: pad2(dt.second)
  defp directive_value("%p", dt), do: if(dt.hour < 12, do: "AM", else: "PM")
  defp directive_value("%A", dt), do: weekday_name(dt)
  defp directive_value("%a", dt), do: String.slice(weekday_name(dt), 0, 3)
  defp directive_value("%B", dt), do: month_name(dt)
  defp directive_value("%b", dt), do: String.slice(month_name(dt), 0, 3)
  defp directive_value("%j", dt), do: pad3(Date.day_of_year(DateTime.to_date(dt)))

  defp directive_value("%c", dt) do
    "#{String.slice(weekday_name(dt), 0, 3)} #{String.slice(month_name(dt), 0, 3)} " <>
      "#{pad2(dt.day)} #{pad2(dt.hour)}:#{pad2(dt.minute)}:#{pad2(dt.second)} #{dt.year}"
  end

  defp directive_value("%x", dt), do: "#{pad2(dt.month)}/#{pad2(dt.day)}/#{pad2(rem(dt.year, 100))}"
  defp directive_value("%X", dt), do: "#{pad2(dt.hour)}:#{pad2(dt.minute)}:#{pad2(dt.second)}"
  defp directive_value("%%", _dt), do: "%"
  defp directive_value(other, _dt), do: other

  @weekdays {"Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"}
  @months {"January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November",
           "December"}

  defp weekday_name(%DateTime{} = dt) do
    elem(@weekdays, Date.day_of_week(DateTime.to_date(dt)) - 1)
  end

  defp month_name(%DateTime{} = dt), do: elem(@months, dt.month - 1)

  defp pad2(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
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
