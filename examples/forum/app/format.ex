defmodule Forum.App.Format do
  @moduledoc """
  Formatting helpers matching phpeir/examples/forum/ui/Lib/format.lyn plus UTC date formatters.
  """

  @months {"Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}
  @weekdays {"Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun"}

  def ago(ts, now) do
    d = max(0, to_int(now) - to_int(ts))

    cond do
      d < 45 -> "just now"
      d < 3600 -> "#{div(d + 30, 60)}m ago"
      d < 86_400 -> "#{div(d, 3600)}h ago"
      d < 86_400 * 30 -> "#{div(d, 86_400)}d ago"
      d < 86_400 * 365 -> "#{div(d, 86_400 * 30)}mo ago"
      true -> "#{div(d, 86_400 * 365)}y ago"
    end
  end

  def when_label(ts, now \\ System.system_time(:second)) do
    ts = to_int(ts)
    d = max(0, to_int(now) - ts)

    cond do
      d < 45 -> "just now"
      d < 3600 -> "#{div(d + 30, 60)}m ago"
      d < 86_400 -> "#{div(d, 3600)}h ago"
      d < 86_400 * 7 -> "#{div(d, 86_400)}d ago"
      d < 86_400 * 300 -> format_month_day(ts)
      true -> format_month_day_year(ts)
    end
  end

  def short_num(n) do
    n = to_int(n)

    cond do
      abs(n) >= 1_000_000 -> format_one_decimal(n / 1_000_000) <> "M"
      abs(n) >= 1_000 -> format_one_decimal(n / 1_000) <> "k"
      true -> Integer.to_string(n)
    end
  end

  defp format_one_decimal(f) do
    r = Float.round(f * 1.0, 1)
    if r == trunc(r) * 1.0, do: Integer.to_string(trunc(r)), else: :erlang.float_to_binary(r, decimals: 1)
  end

  def plural(n, word, many \\ "") do
    n = to_int(n)

    if n == 1 do
      "1 #{word}"
    else
      short_num(n) <> " " <> if(many != "", do: many, else: word <> "s")
    end
  end

  def initials(name) do
    parts = name |> to_string() |> String.trim() |> String.split(" ", trim: true)

    case parts do
      [] ->
        ""

      [one] ->
        one |> String.slice(0, 1) |> String.upcase()

      [first | rest] ->
        last = List.last(rest)
        (String.slice(first, 0, 1) <> String.slice(last, 0, 1)) |> String.upcase()
    end
  end

  def trust_name(level) do
    case to_int(level) do
      0 -> "New"
      1 -> "Basic"
      2 -> "Member"
      3 -> "Regular"
      _ -> "Leader"
    end
  end

  def percent(part, total) do
    total = to_int(total)
    if total > 0, do: round(to_int(part) * 100 / total), else: 0
  end

  def qs(s) do
    s
    |> to_string()
    |> String.replace("%", "%25")
    |> String.replace("&", "%26")
    |> String.replace("#", "%23")
    |> String.replace("+", "%2B")
    |> String.replace("?", "%3F")
    |> String.replace("=", "%3D")
    |> String.replace("\"", "%22")
    |> String.replace(" ", "+")
  end

  def format_number(n) do
    n = to_int(n)
    neg = if n < 0, do: "-", else: ""

    digits =
      n
      |> abs()
      |> Integer.to_string()
      |> String.reverse()
      |> String.graphemes()
      |> Enum.chunk_every(3)
      |> Enum.map_join(",", &Enum.join/1)
      |> String.reverse()

    neg <> digits
  end

  def format_iso8601(ts) do
    ts |> to_int() |> DateTime.from_unix!() |> DateTime.to_iso8601()
  end

  def format_month_day(ts) do
    dt = ts |> to_int() |> DateTime.from_unix!()
    mon = elem(@months, dt.month - 1)
    "#{mon} #{dt.day}"
  end

  def format_month_day_year(ts) do
    dt = ts |> to_int() |> DateTime.from_unix!()
    mon = elem(@months, dt.month - 1)
    "#{mon} #{dt.day}, #{dt.year}"
  end

  def format_utc_datetime(ts) do
    dt = ts |> to_int() |> DateTime.from_unix!()
    mon = elem(@months, dt.month - 1)
    hh = dt.hour |> Integer.to_string() |> String.pad_leading(2, "0")
    mm = dt.minute |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{mon} #{dt.day}, #{dt.year} #{hh}:#{mm}"
  end

  def format_full_utc(ts) do
    dt = ts |> to_int() |> DateTime.from_unix!()
    dow = Date.day_of_week(DateTime.to_date(dt))
    day_name = elem(@weekdays, dow - 1)
    mon = elem(@months, dt.month - 1)
    hh = dt.hour |> Integer.to_string() |> String.pad_leading(2, "0")
    mm = dt.minute |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{day_name}, #{mon} #{dt.day} #{dt.year} · #{hh}:#{mm} UTC"
  end

  def format_rss_date(ts) do
    dt = ts |> to_int() |> DateTime.from_unix!()
    dow = Date.day_of_week(DateTime.to_date(dt))
    day_name = elem(@weekdays, dow - 1)
    mon = elem(@months, dt.month - 1)
    dd = dt.day |> Integer.to_string() |> String.pad_leading(2, "0")
    hh = dt.hour |> Integer.to_string() |> String.pad_leading(2, "0")
    mm = dt.minute |> Integer.to_string() |> String.pad_leading(2, "0")
    ss = dt.second |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{day_name}, #{dd} #{mon} #{dt.year} #{hh}:#{mm}:#{ss} +0000"
  end

  def parse_date_unix(str) when is_binary(str) do
    s = String.trim(str)

    cond do
      match?({:ok, _}, Date.from_iso8601(s)) ->
        {:ok, d} = Date.from_iso8601(s)
        {:ok, dt} = DateTime.new(d, ~T[00:00:00], "Etc/UTC")
        DateTime.to_unix(dt)

      match?({:ok, _, _}, DateTime.from_iso8601(s)) ->
        {:ok, dt, _} = DateTime.from_iso8601(s)
        DateTime.to_unix(dt)

      true ->
        0
    end
  end

  def parse_date_unix(_), do: 0

  def to_int(v) when is_integer(v), do: v
  def to_int(v) when is_float(v), do: trunc(v)
  def to_int(true), do: 1
  def to_int(false), do: 0

  def to_int(v) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, _} -> n
      :error -> 0
    end
  end

  def to_int(_), do: 0
end
