defmodule Lyn.Config.Env do
  @moduledoc """
  Zero-dependency `.env` parser, typed environment accessor, production detector (H-02),
  secret length enforcer (H-03), and secret redactor for Lyn Studio.
  """

  alias Lyn.State

  require Logger

  @ns :env
  @min_secret_bytes 32
  # Names of an environment where somebody develops or tests
  @development ["development", "dev", "local", "test", "testing"]
  @secret_patterns [
    "SECRET",
    "KEY",
    "PASSWORD",
    "PASS",
    "TOKEN",
    "AUTH",
    "PRIVATE",
    "CREDENTIAL",
    "DSN",
    "WEBHOOK",
    "REDIS"
  ]

  def min_secret_bytes, do: @min_secret_bytes

  @doc """
  Loads a `.env` file into Lyn's env store (returns `%{}` if file doesn't exist). One that is there and can't be read is an
  error, and then this is production until a setting says otherwise: nobody knows what it would have said.
  """
  def load(path, opts \\ []) do
    override = Keyword.get(opts, :override, false)

    case File.read(path) do
      {:error, reason} when reason in [:enoent, :enotdir] ->
        %{}

      {:error, reason} ->
        State.put_global(:env_unreadable, :file, path)
        raise RuntimeError, "Cannot read .env file: #{path} (#{:file.format_error(reason)})"

      {:ok, content} ->
        State.delete_global(:env_unreadable, :file)
        parsed = parse(content, override: override)

        Enum.each(parsed, fn {k, v} ->
          if override or not has_raw?(k) do
            State.put_global(@ns, k, v)
          end
        end)

        parsed
    end
  end

  @doc """
  Parses `.env` text into a map with multiline quote, escape, and `${VAR:-fallback}` interpolation support. The text is UTF-8,
  or UTF-16 with a byte order mark as some Windows programs write it. A line that is neither is read as Latin-1.
  """
  def parse(content, opts \\ []) when is_binary(content) do
    override = Keyword.get(opts, :override, false)
    lines = for line <- Regex.split(~r/\r\n|\n|\r/, without_mark(content)), do: if(String.valid?(line), do: line, else: :unicode.characters_to_binary(line, :latin1))
    {raw_map, order} = parse_lines(lines, 0, length(lines), %{}, [])

    Enum.reduce(order, %{}, fn key, acc ->
      {raw_val, interpolate?} = Map.fetch!(raw_map, key)

      val =
        if interpolate? do
          resolve_interpolation(raw_val, raw_map, acc, override, MapSet.new([key]))
        else
          raw_val
        end

      Map.put(acc, key, val)
    end)
  end

  defp without_mark(content) do
    case :unicode.bom_to_encoding(content) do
      # (that is its answer for a text without a mark too)
      {:latin1, 0} ->
        content

      {encoding, size} ->
        text = binary_part(content, size, byte_size(content) - size)
        with text when not is_binary(text) <- if(encoding == :utf8, do: text, else: :unicode.characters_to_binary(text, encoding)), do: raise(RuntimeError, "The .env file isn't whole: its text is UTF-16, and a part of a character is missing")
    end
  end

  defp parse_lines(_lines, idx, total, acc, order) when idx >= total, do: {acc, Enum.reverse(order)}

  defp parse_lines(lines, idx, total, acc, order) do
    line = Enum.at(lines, idx)
    trimmed = String.trim(line)

    cond do
      trimmed == "" or String.starts_with?(trimmed, "#") ->
        parse_lines(lines, idx + 1, total, acc, order)

      true ->
        stripped =
          cond do
            String.starts_with?(trimmed, "export ") -> String.trim_leading(String.slice(trimmed, 7..-1//1))
            String.starts_with?(trimmed, "export\t") -> String.trim_leading(String.slice(trimmed, 7..-1//1))
            true -> trimmed
          end

        case String.split(stripped, "=", parts: 2) do
          [key_raw, val_raw] ->
            key = String.trim(key_raw)

            if Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*\z/, key) do
              {val, interpolate?, next_idx} = parse_value(String.trim_leading(val_raw), lines, idx, total)
              new_order = if Map.has_key?(acc, key), do: order, else: [key | order]
              parse_lines(lines, next_idx, total, Map.put(acc, key, {val, interpolate?}), new_order)
            else
              parse_lines(lines, idx + 1, total, acc, order)
            end

          _ ->
            parse_lines(lines, idx + 1, total, acc, order)
        end
    end
  end

  defp parse_value(<<"\"", rest::binary>>, lines, idx, total) do
    {val, next_idx} = scan_double_quoted(rest, lines, idx, total, [])
    {val, true, next_idx}
  end

  defp parse_value(<<"'", rest::binary>>, lines, idx, total) do
    {val, next_idx} = scan_single_quoted(rest, lines, idx, total, [])
    {val, false, next_idx}
  end

  defp parse_value(raw, _lines, idx, _total) do
    {strip_inline_comment(raw) |> String.trim_trailing(), true, idx + 1}
  end

  defp scan_double_quoted(chunk, lines, idx, total, acc) do
    case scan_dq_chunk(chunk, []) do
      {:closed, piece} ->
        {IO.iodata_to_binary(Enum.reverse([piece | acc])), idx + 1}

      {:open, piece} ->
        if idx + 1 < total do
          next_line = Enum.at(lines, idx + 1)
          scan_double_quoted(next_line, lines, idx + 1, total, ["\n", piece | acc])
        else
          {IO.iodata_to_binary(Enum.reverse([piece | acc])), idx + 1}
        end
    end
  end

  defp scan_dq_chunk(<<>>, out), do: {:open, Enum.reverse(out)}
  defp scan_dq_chunk(<<"\"", _rest::binary>>, out), do: {:closed, Enum.reverse(out)}
  defp scan_dq_chunk(<<"\\n", rest::binary>>, out), do: scan_dq_chunk(rest, ["\n" | out])
  defp scan_dq_chunk(<<"\\r", rest::binary>>, out), do: scan_dq_chunk(rest, ["\r" | out])
  defp scan_dq_chunk(<<"\\t", rest::binary>>, out), do: scan_dq_chunk(rest, ["\t" | out])
  defp scan_dq_chunk(<<"\\\"", rest::binary>>, out), do: scan_dq_chunk(rest, ["\"" | out])
  defp scan_dq_chunk(<<"\\\\", rest::binary>>, out), do: scan_dq_chunk(rest, ["\\" | out])
  defp scan_dq_chunk(<<"\\$", rest::binary>>, out), do: scan_dq_chunk(rest, ["$" | out])
  defp scan_dq_chunk(<<"\\", c::utf8, rest::binary>>, out), do: scan_dq_chunk(rest, [<<"\\", c::utf8>> | out])
  defp scan_dq_chunk(<<c, rest::binary>>, out), do: scan_dq_chunk(rest, [<<c>> | out])

  defp scan_single_quoted(chunk, lines, idx, total, acc) do
    case :binary.match(chunk, "'") do
      {pos, 1} ->
        piece = binary_part(chunk, 0, pos)
        {IO.iodata_to_binary(Enum.reverse([piece | acc])), idx + 1}

      :nomatch ->
        if idx + 1 < total do
          next_line = Enum.at(lines, idx + 1)
          scan_single_quoted(next_line, lines, idx + 1, total, ["\n", chunk | acc])
        else
          {IO.iodata_to_binary(Enum.reverse([chunk | acc])), idx + 1}
        end
    end
  end

  defp strip_inline_comment(str), do: strip_comment_loop(str, true, [])

  defp strip_comment_loop(<<>>, _prev_space, out), do: IO.iodata_to_binary(Enum.reverse(out))

  defp strip_comment_loop(<<"#", _rest::binary>>, true, out),
    do: IO.iodata_to_binary(Enum.reverse(out))

  defp strip_comment_loop(<<c, rest::binary>>, _prev_space, out) do
    space? = c in [?\s, ?\t, ?\r, ?\n]
    strip_comment_loop(rest, space?, [<<c>> | out])
  end

  defp resolve_interpolation(str, raw_map, resolved, override, visiting) do
    Regex.replace(~r/\$\{([A-Za-z_][A-Za-z0-9_]*)(?::-([^}]*))?\}/, str, fn full, ref, fallback_raw ->
      fallback = if String.contains?(full, ":-"), do: fallback_raw, else: nil
      lookup_ref(ref, fallback, raw_map, resolved, override, visiting)
    end)
  end

  defp lookup_ref(ref, fallback, raw_map, resolved, override, visiting) do
    if MapSet.member?(visiting, ref) do
      ""
    else
      val =
        cond do
          not override and has_raw?(ref) ->
            raw(ref)

          Map.has_key?(resolved, ref) ->
            Map.fetch!(resolved, ref)

          Map.has_key?(raw_map, ref) ->
            {rv, interp?} = Map.fetch!(raw_map, ref)

            if interp? do
              resolve_interpolation(rv, raw_map, resolved, override, MapSet.put(visiting, ref))
            else
              rv
            end

          has_raw?(ref) ->
            raw(ref)

          true ->
            nil
        end

      cond do
        is_binary(val) and val != "" -> val
        is_binary(fallback) -> fallback
        is_binary(val) -> val
        true -> ""
      end
    end
  end

  @doc "Reads a raw string value from loaded `.env` or OS environment."
  def raw(key) when is_binary(key) do
    case State.get_global(@ns, key, :__missing__) do
      :__missing__ -> System.get_env(key)
      val -> val
    end
  end

  def has_raw?(key) when is_binary(key), do: raw(key) != nil

  @doc "Reads an env variable with type coercion for true/false/null/empty."
  def get(key, default \\ nil) when is_binary(key) do
    case raw(key) do
      nil ->
        default

      val ->
        case String.downcase(String.trim(val)) do
          "true" -> true
          "(true)" -> true
          "false" -> false
          "(false)" -> false
          "null" -> nil
          "(null)" -> nil
          "empty" -> ""
          "(empty)" -> ""
          _ -> val
        end
    end
  end

  def require!(key) when is_binary(key) do
    case raw(key) do
      nil -> raise RuntimeError, "Required environment variable #{key} is not set"
      "" -> raise RuntimeError, "Required environment variable #{key} is not set"
      val -> val
    end
  end

  def set(key, value) when is_binary(key) do
    State.put_global(@ns, key, to_string(value))
  end

  def delete(key) when is_binary(key) do
    State.delete_global(@ns, key)
  end

  def has?(key) when is_binary(key), do: has_raw?(key)

  def all do
    sys = System.get_env()
    loaded = State.list_global(@ns) |> Map.new()
    Map.merge(sys, loaded)
  end

  def loaded_values do
    State.list_global(@ns) |> Map.new()
  end

  def reset do
    State.clear_global(@ns)
    State.clear_global(:env_unreadable)
    State.clear_global(:env_said)
  end

  @doc """
  H-02: Explicit production detection.
  Checks `LYN_ENV` first, then `APP_ENV`. A name that isn't one of `development`, `dev`, `local`, `test` and `testing` counts
  as production (`staging`, or a misspelled `prodution`), and the log says so once. When neither is set and a `.env` file
  couldn't be read, it is production too.
  """
  def is_production? do
    case stage() do
      nil ->
        State.get_global(:env_unreadable, :file) != nil

      {_, name} ->
        if String.downcase(name) in @development do
          false
        else
          say_unknown()
          true
        end
    end
  end

  @doc "What to tell a developer when this is production only because the environment's name isn't known, or nil."
  def unknown_stage do
    with {key, name} <- stage(), false <- String.downcase(name) in ["production", "prod" | @development] do
      name = name |> String.replace_invalid() |> String.replace(~r/[^\x20-\x7e]+/, "?") |> String.slice(0, 60)
      "#{key}=#{name} counts as production. Where you develop, write local, development or test"
    else
      _ -> nil
    end
  end

  defp stage do
    Enum.find_value(["LYN_ENV", "APP_ENV"], fn key -> with(name when name != nil <- non_empty_raw(key), do: {key, String.trim(name)}) end)
  end

  defp say_unknown do
    note = unknown_stage()

    if note != nil and State.get_global(:env_said, :note) != note do
      State.put_global(:env_said, :note, note)
      Logger.warning("[lyn] #{note}")
    end
  end

  defp non_empty_raw(key) do
    case raw(key) do
      nil -> nil
      s -> if String.trim(s) == "", do: nil, else: s
    end
  end

  @doc """
  H-03: Refuses secrets shorter than 32 bytes in production.
  """
  def check_secret!(secret, what \\ "APP_KEY") do
    if not is_binary(secret) or secret == "" do
      raise RuntimeError, "#{what} is not configured"
    end

    if is_production?() do
      if byte_size(secret) < @min_secret_bytes do
        raise RuntimeError,
              "#{what} must be at least #{@min_secret_bytes} bytes in production (got #{byte_size(secret)})"
      end

      low = String.downcase(secret)

      if Enum.any?(["changeme", "replace-me", "your-secret", "example-secret"], &String.contains?(low, &1)) do
        raise RuntimeError, "#{what} appears to contain a placeholder secret in production"
      end
    end

    secret
  end

  def is_secret_key?(key) when is_binary(key) do
    upper = String.upcase(key)
    Enum.any?(@secret_patterns, &String.contains?(upper, &1))
  end

  @doc "Returns sorted loaded `.env` entries with sensitive values redacted for Studio."
  def masked do
    State.list_global(@ns)
    |> Enum.sort_by(&elem(&1, 0))
    |> Map.new(fn {k, v} ->
      if is_secret_key?(k) do
        {k, if(v == "", do: "(empty)", else: "••••••••")}
      else
        {k, v}
      end
    end)
  end

  @doc """
  The loaded variables for Studio's .env view: a secret's value has its middle hidden (`sk_l••••••••3f9a`),
  and `"masked"` says so. The full value is only sent when asked for, through `loaded/1`.
  An empty secret is shown as `"(empty)"`, as `masked/0` shows it.
  """
  def partly_masked do
    State.list_global(@ns)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {k, v} ->
      cond do
        not is_secret_key?(k) and not password_in_url?(v) -> %{"key" => k, "value" => v, "masked" => false}
        # Shown as "(empty)" as before; still marked masked, so Copy fetches the real (empty) value
        v == "" -> %{"key" => k, "value" => "(empty)", "masked" => true}
        true -> %{"key" => k, "value" => mask_middle(v), "masked" => true}
      end
    end)
  end

  # DATABASE_URL=postgres://user:password@host/app
  defp password_in_url?(value), do: value =~ ~r{://[^/\s@:]*:[^/\s@]+@}

  @doc """
  Hides the middle of a value, keeping a few characters at each end so two values can be told apart. Short
  values are hidden whole, so the ends never give most of them away. Counts characters (graphemes), not bytes.
  """
  def mask_middle(value) when is_binary(value) do
    chars = String.graphemes(value)
    length = length(chars)

    if length < 8 do
      "••••••••"
    else
      keep = if length >= 16, do: 4, else: 2
      Enum.join(Enum.take(chars, keep)) <> "••••••••" <> Enum.join(Enum.take(chars, -keep))
    end
  end

  @doc "A value loaded from a .env file (not the process environment), or nil."
  def loaded(key) when is_binary(key) do
    case State.get_global(@ns, key, :__missing__) do
      :__missing__ -> nil
      val -> val
    end
  end

  def loaded(_), do: nil
end
