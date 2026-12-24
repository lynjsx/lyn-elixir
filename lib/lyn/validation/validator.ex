defmodule Lyn.Validation.Validator do
  @moduledoc """
  Hardened 27-rule declarative validator matching Lyn PHP's `Validator`.
  Returns ONLY validated keys (preventing mass assignment) and raises `ValidationError` (422) on failure.
  Meets H-23: numeric rules compare numeric value, array sizing requires `array` rule, unknown rules raise.
  """

  alias Lyn.Validation.ValidationError

  @doc "Validates `data` against `rules` and returns only the validated subset, or raises `ValidationError`."
  def validate!(data, rules, messages \\ %{}) when is_map(data) and is_map(rules) do
    {validated, errors} = check(data, rules, messages)

    if map_size(errors) > 0 do
      raise ValidationError, errors: errors
    end

    validated
  end

  @doc "Validates without raising, returning `{validated, errors}`."
  def check(data, rules, messages \\ %{}) when is_map(data) and is_map(rules) do
    data_str = normalize_keys(data)
    msg_map = normalize_keys(messages)

    Enum.reduce(rules, {%{}, %{}}, fn {field_raw, field_rules}, {validated_acc, errors_acc} ->
      field = to_string(field_raw)
      rule_list = if is_binary(field_rules), do: split_rules(field_rules), else: List.wrap(field_rules)

      is_nullable = has_rule?(rule_list, "nullable")
      is_sometimes = has_rule?(rule_list, "sometimes")
      is_required = has_rule?(rule_list, "required")

      is_numeric =
        has_rule?(rule_list, "int") or has_rule?(rule_list, "integer") or
          has_rule?(rule_list, "numeric") or has_rule?(rule_list, "float")

      is_array = has_rule?(rule_list, "array")

      {expanded, gaps} =
        if String.contains?(field, "*") do
          expand_wildcard(data_str, field)
        else
          {[field], []}
        end

      errors_acc =
        if is_required and not is_sometimes do
          Enum.reduce(gaps, errors_acc, fn {path, present?}, eacc ->
            msg =
              Map.get(msg_map, "#{path}.required") ||
                Map.get(msg_map, "#{field}.required") ||
                if(present?, do: "The #{path} field must be an array.", else: "The #{path} field is required.")

            add_error_unique(eacc, path, msg)
          end)
        else
          errors_acc
        end

      Enum.reduce(expanded, {validated_acc, errors_acc}, fn target, {vacc, eacc} ->
        {present?, value} = get_by_dot(data_str, target)

        cond do
          is_sometimes and not present? ->
            {vacc, eacc}

          true ->
            vacc = if present?, do: set_by_dot(vacc, target, value, data_str), else: vacc

            cond do
              is_nullable and (is_nil(value) or value == "") ->
                {vacc, eacc}

              not is_required and (not present? or is_nil(value) or value == "") ->
                {vacc, eacc}

              true ->
                new_eacc =
                  run_rules(rule_list, target, field, present?, value, data_str, is_numeric, is_array, msg_map, eacc)

                {vacc, new_eacc}
            end
        end
      end)
    end)
    |> then(fn {validated, errors} -> {finish(validated), errors} end)
  end

  defp run_rules([], _target, _field, _present?, _value, _data, _is_num, _is_arr, _msgs, eacc), do: eacc

  defp run_rules([rule | rest], target, field, present?, value, data, is_num, is_arr, msgs, eacc) do
    cond do
      is_function(rule) ->
        res =
          case :erlang.fun_info(rule, :arity) do
            {:arity, 2} -> rule.(target, value)
            {:arity, 3} -> rule.(target, value, data)
            _ -> rule.(value)
          end

        eacc =
          case res do
            :ok -> eacc
            true -> eacc
            nil -> eacc
            false -> add_error(eacc, target, Map.get(msgs, target) || "The #{target} field is invalid.")
            {:error, m} -> add_error(eacc, target, to_string(m))
            m when is_binary(m) -> add_error(eacc, target, m)
            _ -> eacc
          end

        run_rules(rest, target, field, present?, value, data, is_num, is_arr, msgs, eacc)

      true ->
        {rule_name, param} = parse_rule(to_string(rule))

        if rule_name in ["nullable", "sometimes"] do
          run_rules(rest, target, field, present?, value, data, is_num, is_arr, msgs, eacc)
        else
          case evaluate_rule(rule_name, param, target, present?, value, data, is_num, is_arr) do
            nil ->
              run_rules(rest, target, field, present?, value, data, is_num, is_arr, msgs, eacc)

            err ->
              custom =
                Map.get(msgs, "#{target}.#{rule_name}") ||
                  Map.get(msgs, "#{field}.#{rule_name}") ||
                  Map.get(msgs, target)

              eacc = add_error(eacc, target, custom || err)

              if rule_name == "required" do
                eacc
              else
                run_rules(rest, target, field, present?, value, data, is_num, is_arr, msgs, eacc)
              end
          end
        end
    end
  end

  # Delimiter-aware split so `regex:/^(a|b)$/i|max:5` keeps `|` inside the regex
  defp split_rules(rules) do
    split_rules_loop(rules, 0, byte_size(rules), [])
  end

  defp split_rules_loop(_rules, i, len, acc) when i >= len, do: Enum.reverse(acc)

  defp split_rules_loop(rules, i, len, acc) do
    end_pos = rule_end(rules, i, len)
    part = binary_part(rules, i, end_pos - i) |> String.trim()
    acc = if part != "", do: [part | acc], else: acc
    split_rules_loop(rules, end_pos + 1, len, acc)
  end

  defp rule_end(rules, start, len) do
    i = skip_spaces(rules, start, len)

    i =
      if i + 6 <= len and String.downcase(binary_part(rules, i, 6)) == "regex:" do
        case regex_end(rules, i + 6, len) do
          nil -> len
          close -> close + 1
        end
      else
        i
      end

    if i >= len do
      len
    else
      case :binary.match(rules, "|", scope: {i, len - i}) do
        {pos, 1} -> pos
        :nomatch -> len
      end
    end
  end

  defp skip_spaces(str, i, len) when i < len do
    if :binary.at(str, i) in [?\s, ?\t, ?\r, ?\n], do: skip_spaces(str, i + 1, len), else: i
  end

  defp skip_spaces(_str, i, _len), do: i

  defp regex_end(_rules, i, len) when i >= len, do: nil

  defp regex_end(rules, i, len) do
    open = :binary.at(rules, i)

    if (open >= ?a and open <= ?z) or (open >= ?A and open <= ?Z) or (open >= ?0 and open <= ?9) or
         open in [?\s, ?\t, ?\r, ?\n, ?\\] do
      nil
    else
      close =
        case open do
          ?( -> ?)
          ?[ -> ?]
          ?{ -> ?}
          ?< -> ?>
          other -> other
        end

      scan_regex_delim(rules, i + 1, len, open, close, 1)
    end
  end

  defp scan_regex_delim(_rules, j, len, _open, _close, _depth) when j >= len, do: nil

  defp scan_regex_delim(rules, j, len, open, close, depth) do
    ch = :binary.at(rules, j)

    cond do
      ch == ?\\ ->
        scan_regex_delim(rules, j + 2, len, open, close, depth)

      ch == close and depth == 1 ->
        j

      ch == close ->
        scan_regex_delim(rules, j + 1, len, open, close, depth - 1)

      ch == open and close != open ->
        scan_regex_delim(rules, j + 1, len, open, close, depth + 1)

      true ->
        scan_regex_delim(rules, j + 1, len, open, close, depth)
    end
  end

  defp has_rule?(rules, name) do
    Enum.any?(rules, fn
      r when is_binary(r) ->
        r |> String.split(":", parts: 2) |> hd() |> String.trim() |> String.downcase() == name

      _ ->
        false
    end)
  end

  defp parse_rule(rule) do
    case String.split(rule, ":", parts: 2) do
      [name] -> {String.downcase(String.trim(name)), nil}
      [name, param] -> {String.downcase(String.trim(name)), param}
    end
  end

  defp evaluate_rule("required", _param, field, present?, value, _data, _is_num, _is_arr) do
    empty? =
      not present? or is_nil(value) or (is_binary(value) and String.trim(value) == "") or
        value == [] or value == %{}

    if empty?, do: "The #{field} field is required.", else: nil
  end

  defp evaluate_rule("string", _param, field, _present?, value, _data, _is_num, _is_arr) do
    if is_binary(value), do: nil, else: "The #{field} field must be a string."
  end

  defp evaluate_rule(r, _param, field, _present?, value, _data, _is_num, _is_arr)
       when r in ["int", "integer"] do
    ok? = is_integer(value) or (is_binary(value) and Regex.match?(~r/^-?\d+\z/, value))
    if ok?, do: nil, else: "The #{field} field must be an integer."
  end

  defp evaluate_rule(r, _param, field, _present?, value, _data, _is_num, _is_arr)
       when r in ["float", "numeric"] do
    ok? = is_number(value) or (is_binary(value) and numeric_string?(value))
    if ok?, do: nil, else: "The #{field} field must be a number."
  end

  defp evaluate_rule(r, _param, field, _present?, value, _data, _is_num, _is_arr)
       when r in ["bool", "boolean"] do
    ok? = is_boolean(value) or value in [0, 1, "0", "1", "true", "false"]
    if ok?, do: nil, else: "The #{field} field must be a boolean."
  end

  defp evaluate_rule("array", _param, field, _present?, value, _data, _is_num, _is_arr) do
    if is_list(value) or is_map(value), do: nil, else: "The #{field} field must be an array."
  end

  defp evaluate_rule("email", _param, field, _present?, value, _data, _is_num, _is_arr) do
    ok? =
      is_binary(value) and not String.contains?(value, ["\r", "\n", <<0>>]) and
        Regex.match?(~r/^[A-Za-z0-9.!#$%&'*+\/=?^_`{|}~-]+@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+\z/, value)

    if ok?, do: nil, else: "The #{field} field must be a valid email address."
  end

  defp evaluate_rule("url", _param, field, _present?, value, _data, _is_num, _is_arr) do
    ok? =
      if is_binary(value) and Regex.match?(~r/^https?:\/\//i, value) do
        uri = URI.parse(value)
        is_binary(uri.host) and uri.host != "" and not String.contains?(value, [" ", "\r", "\n"])
      else
        false
      end

    if ok?, do: nil, else: "The #{field} field must be a valid URL."
  end

  defp evaluate_rule("uuid", _param, field, _present?, value, _data, _is_num, _is_arr) do
    ok? =
      is_binary(value) and
        Regex.match?(~r/^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i, value)

    if ok?, do: nil, else: "The #{field} field must be a valid UUID."
  end

  defp evaluate_rule("ip", _param, field, _present?, value, _data, _is_num, _is_arr) do
    ok? =
      is_binary(value) and
        match?({:ok, _}, :inet.parse_address(String.to_charlist(value)))

    if ok?, do: nil, else: "The #{field} field must be a valid IP address."
  end

  defp evaluate_rule("alpha", _param, field, _present?, value, _data, _is_num, _is_arr) do
    ok? = is_binary(value) and Regex.match?(~r/^[\p{L}\p{M}]+\z/u, value)
    if ok?, do: nil, else: "The #{field} field may only contain letters."
  end

  defp evaluate_rule("alpha_num", _param, field, _present?, value, _data, _is_num, _is_arr) do
    ok? = is_binary(value) and Regex.match?(~r/^[\p{L}\p{M}\p{N}]+\z/u, value)
    if ok?, do: nil, else: "The #{field} field may only contain letters and numbers."
  end

  defp evaluate_rule("slug", _param, field, _present?, value, _data, _is_num, _is_arr) do
    ok? = is_binary(value) and Regex.match?(~r/^[a-z0-9]+(?:-[a-z0-9]+)*\z/, value)
    if ok?, do: nil, else: "The #{field} field must be a valid slug."
  end

  defp evaluate_rule("date", _param, field, _present?, value, _data, _is_num, _is_arr) do
    ok? = is_binary(value) and valid_date_string?(value)
    if ok?, do: nil, else: "The #{field} field must be a valid date."
  end

  defp evaluate_rule("min", param, field, _present?, value, _data, is_num, is_arr) do
    min_val = parse_float(param)
    check_min(field, measure(value, is_num, is_arr), min_val)
  end

  defp evaluate_rule("max", param, field, _present?, value, _data, is_num, is_arr) do
    max_val = parse_float(param)
    check_max(field, measure(value, is_num, is_arr), max_val)
  end

  defp evaluate_rule("between", param, field, _present?, value, _data, is_num, is_arr) do
    case String.split(to_string(param || ""), ",", parts: 2) do
      [lo_s, hi_s] ->
        lo = parse_float(lo_s)
        hi = parse_float(hi_s)
        check_between(field, measure(value, is_num, is_arr), lo, hi)

      _ ->
        raise ArgumentError, "between rule requires two comma-separated values"
    end
  end

  defp evaluate_rule("in", param, field, _present?, value, _data, _is_num, _is_arr) do
    allowed = (param || "") |> String.split(",") |> Enum.map(&String.trim/1)

    if scalar?(value) and scalar_to_string(value) in allowed do
      nil
    else
      "The selected #{field} is invalid."
    end
  end

  defp evaluate_rule("not_in", param, field, _present?, value, _data, _is_num, _is_arr) do
    blocked = (param || "") |> String.split(",") |> Enum.map(&String.trim/1)

    if scalar?(value) and not (scalar_to_string(value) in blocked) do
      nil
    else
      "The selected #{field} is invalid."
    end
  end

  defp evaluate_rule("regex", param, field, _present?, value, _data, _is_num, _is_arr) do
    if is_binary(value) and is_binary(param) and match_delimited_regex?(param, value) do
      nil
    else
      "The #{field} field format is invalid."
    end
  end

  defp evaluate_rule("confirmed", _param, field, _present?, value, data, _is_num, _is_arr) do
    {_, conf} = get_by_dot(data, "#{field}_confirmation")
    if conf === value, do: nil, else: "The #{field} confirmation does not match."
  end

  defp evaluate_rule("same", param, field, _present?, value, data, _is_num, _is_arr) do
    other = to_string(param || "")
    {_, other_val} = get_by_dot(data, other)
    if other_val === value, do: nil, else: "The #{field} and #{other} must match."
  end

  defp evaluate_rule("different", param, field, _present?, value, data, _is_num, _is_arr) do
    other = to_string(param || "")
    {_, other_val} = get_by_dot(data, other)
    if other_val !== value, do: nil, else: "The #{field} and #{other} must be different."
  end

  defp evaluate_rule("unique", param, field, _present?, value, _data, _is_num, _is_arr) do
    parts = (param || "") |> String.split(",") |> Enum.map(&String.trim/1)
    table = Enum.at(parts, 0) || raise ArgumentError, "unique rule requires a table name"
    col = Enum.at(parts, 1) || field
    except_id = Enum.at(parts, 2)
    id_col = Enum.at(parts, 3) || "id"

    q = Lyn.Db.table(table) |> Lyn.Db.Query.where(col, value)

    q =
      if except_id not in [nil, ""] do
        Lyn.Db.Query.where(q, id_col, "!=", except_id)
      else
        q
      end

    if Lyn.Db.Query.exists?(q), do: "The #{field} has already been taken.", else: nil
  end

  defp evaluate_rule("alpha_dash", _param, field, _present?, value, _data, _is_num, _is_arr) do
    if is_binary(value) and Regex.match?(~r/^[A-Za-z0-9_-]+\z/, value),
      do: nil,
      else: "The #{field} may only contain letters, numbers, dashes, and underscores."
  end

  defp evaluate_rule("size", param, field, _present?, value, _data, is_num, is_arr) do
    case parse_numeric_value(param || "") do
      {:ok, target} ->
        case measure(value, is_num, is_arr) do
          {n, _unit} when n == target -> nil
          {_, :number} -> "The #{field} must be #{param}."
          {_, :array} -> "The #{field} must contain #{param} items."
          {_, :string} -> "The #{field} must be #{param} characters."
          _ -> nil
        end

      :error ->
        raise ArgumentError, "size rule requires a numeric parameter"
    end
  end

  defp evaluate_rule("json", _param, field, _present?, value, _data, _is_num, _is_arr) do
    with true <- is_binary(value),
         {:ok, _} <- JSON.decode(value) do
      nil
    else
      _ -> "The #{field} must be a valid JSON string."
    end
  end

  defp evaluate_rule("accepted", _param, field, _present?, value, _data, _is_num, _is_arr) do
    v = if is_binary(value), do: String.downcase(String.trim(value)), else: value
    if v in [true, 1, "1", "yes", "on", "true"], do: nil, else: "The #{field} must be accepted."
  end

  defp evaluate_rule("exists", param, field, _present?, value, _data, _is_num, _is_arr) do
    parts = (param || "") |> String.split(",") |> Enum.map(&String.trim/1)
    table = Enum.at(parts, 0) || raise ArgumentError, "exists rule requires a table name"
    col = Enum.at(parts, 1) || field

    if Lyn.Db.table(table) |> Lyn.Db.Query.where(col, value) |> Lyn.Db.Query.exists?() do
      nil
    else
      "The selected #{field} is invalid."
    end
  end

  defp evaluate_rule(unknown, _param, _field, _present?, _value, _data, _is_num, _is_arr) do
    raise ArgumentError, "Unknown validation rule: '#{unknown}'"
  end

  defp measure(value, _is_num, _is_arr) when is_integer(value) or is_float(value),
    do: {value, :number}

  defp measure(value, true, _is_arr) when is_binary(value) do
    case parse_numeric_value(value) do
      {:ok, n} -> {n, :number}
      :error -> {nil, :skip}
    end
  end

  defp measure(value, false, _is_arr) when is_binary(value),
    do: {String.length(value), :string}

  defp measure(value, _is_num, true) when is_list(value), do: {length(value), :array}
  defp measure(value, _is_num, true) when is_map(value), do: {map_size(value), :array}
  defp measure(_value, _is_num, _is_arr), do: nil

  defp check_min(field, nil, min_val),
    do: "The #{field} field must be a single value of at least #{fmt_num(min_val)}."

  defp check_min(_field, {_, :skip}, _min_val), do: nil
  defp check_min(_field, {sz, _}, min_val) when sz >= min_val, do: nil
  defp check_min(field, {_, :string}, min_val), do: "The #{field} field must be at least #{trunc(min_val)} characters."
  defp check_min(field, {_, :array}, min_val), do: "The #{field} field must have at least #{trunc(min_val)} items."
  defp check_min(field, _, min_val), do: "The #{field} field must be at least #{fmt_num(min_val)}."

  defp check_max(field, nil, max_val),
    do: "The #{field} field must be a single value of at most #{fmt_num(max_val)}."

  defp check_max(_field, {_, :skip}, _max_val), do: nil
  defp check_max(_field, {sz, _}, max_val) when sz <= max_val, do: nil
  defp check_max(field, {_, :string}, max_val), do: "The #{field} field may not be greater than #{trunc(max_val)} characters."
  defp check_max(field, {_, :array}, max_val), do: "The #{field} field may not have more than #{trunc(max_val)} items."
  defp check_max(field, _, max_val), do: "The #{field} field may not be greater than #{fmt_num(max_val)}."

  defp check_between(field, nil, lo, hi),
    do: "The #{field} field must be between #{fmt_num(lo)} and #{fmt_num(hi)}."

  defp check_between(_field, {_, :skip}, _lo, _hi), do: nil
  defp check_between(_field, {sz, _}, lo, hi) when sz >= lo and sz <= hi, do: nil

  defp check_between(field, {_, :string}, lo, hi),
    do: "The #{field} field must be between #{trunc(lo)} and #{trunc(hi)} characters."

  defp check_between(field, {_, :array}, lo, hi),
    do: "The #{field} field must have between #{trunc(lo)} and #{trunc(hi)} items."

  defp check_between(field, _, lo, hi),
    do: "The #{field} field must be between #{fmt_num(lo)} and #{fmt_num(hi)}."

  defp fmt_num(n) when is_float(n) do
    if n == Float.floor(n), do: Integer.to_string(trunc(n)), else: Float.to_string(n)
  end

  defp fmt_num(n), do: to_string(n)

  defp parse_float(nil), do: 0.0

  defp parse_float(s) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {f, _} -> f
      :error -> 0.0
    end
  end

  defp parse_float(n) when is_number(n), do: n * 1.0

  defp numeric_string?(s), do: match?({:ok, _}, parse_numeric_value(s))

  defp parse_numeric_value(s) do
    trimmed = trimmed(s)

    if trimmed == "" do
      :error
    else
      case Integer.parse(trimmed) do
        {i, ""} ->
          {:ok, i}

        _ ->
          case Float.parse(trimmed) do
            {f, ""} -> {:ok, f}
            _ -> :error
          end
      end
    end
  end

  # Spaces around a value are nobody's fault; a line break doesn't belong in a number or a date, and would be kept with it
  defp trimmed(s), do: if(String.contains?(s, ["\n", "\r"]), do: "", else: String.trim(s))

  defp valid_date_string?(s) do
    trimmed = trimmed(s)

    cond do
      match?({:ok, _}, Date.from_iso8601(trimmed)) ->
        true

      match?({:ok, _}, NaiveDateTime.from_iso8601(trimmed)) ->
        true

      match?({:ok, _, _}, DateTime.from_iso8601(trimmed)) ->
        true

      Regex.match?(~r/^\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}(?::\d{2})?\z/, trimmed) ->
        [d | _] = String.split(trimmed, ~r/\s+/)
        match?({:ok, _}, Date.from_iso8601(d))

      true ->
        false
    end
  end

  defp match_delimited_regex?(param, value) do
    trimmed = String.trim(param)

    {pattern, opts} =
      case regex_end(trimmed, 0, byte_size(trimmed)) do
        nil ->
          {trimmed, ""}

        close ->
          pat = binary_part(trimmed, 1, close - 1)
          mods = binary_part(trimmed, close + 1, byte_size(trimmed) - close - 1)
          {pat, mods}
      end

    case Regex.compile(pattern, opts) do
      {:ok, re} -> Regex.match?(re, value)
      {:error, _} -> false
    end
  end

  defp scalar?(v), do: is_binary(v) or is_number(v) or is_boolean(v)
  defp scalar_to_string(true), do: "1"
  defp scalar_to_string(false), do: ""
  defp scalar_to_string(v), do: to_string(v)

  defp expand_wildcard(data, pattern) do
    segments = String.split(pattern, ".")
    do_expand(data, segments, [], [], [])
  end

  defp do_expand(_cur, [], prefix, fields, gaps) do
    {[Enum.join(Enum.reverse(prefix), ".") | fields], gaps}
  end

  defp do_expand(cur, ["*" | rest], prefix, fields, gaps) do
    path = Enum.join(Enum.reverse(prefix), ".")

    cond do
      is_list(cur) and cur != [] ->
        cur
        |> Enum.with_index()
        |> Enum.reduce({fields, gaps}, fn {item, idx}, {facc, gacc} ->
          do_expand(item, rest, [Integer.to_string(idx) | prefix], facc, gacc)
        end)

      is_map(cur) and map_size(cur) > 0 ->
        Enum.reduce(cur, {fields, gaps}, fn {k, item}, {facc, gacc} ->
          do_expand(item, rest, [to_string(k) | prefix], facc, gacc)
        end)

      true ->
        present? = not is_nil(cur) and cur != [] and cur != %{}
        {fields, [{path, present?} | gaps]}
    end
  end

  defp do_expand(cur, [seg | rest], prefix, fields, gaps) do
    next =
      cond do
        is_map(cur) and Map.has_key?(cur, seg) -> {:ok, Map.get(cur, seg)}
        is_list(cur) ->
          case Integer.parse(seg) do
            {idx, ""} when idx >= 0 and idx < length(cur) -> {:ok, Enum.at(cur, idx)}
            _ -> :missing
          end
        true -> :missing
      end

    case next do
      {:ok, val} ->
        do_expand(val, rest, [seg | prefix], fields, gaps)

      :missing ->
        if "*" in rest do
          path = Enum.join(Enum.reverse([seg | prefix]), ".")
          {fields, [{path, false} | gaps]}
        else
          full = Enum.join(Enum.reverse(prefix) ++ [seg | rest], ".")
          {[full | fields], gaps}
        end
    end
  end

  defp get_by_dot(data, path) do
    segments = String.split(path, ".")
    do_get_dot(data, segments)
  end

  defp do_get_dot(cur, []), do: {true, cur}

  defp do_get_dot(cur, [seg | rest]) when is_map(cur) do
    if Map.has_key?(cur, seg) do
      do_get_dot(Map.get(cur, seg), rest)
    else
      {false, nil}
    end
  end

  defp do_get_dot(cur, [seg | rest]) when is_list(cur) do
    case Integer.parse(seg) do
      {idx, ""} when idx >= 0 and idx < length(cur) -> do_get_dot(Enum.at(cur, idx), rest)
      _ -> {false, nil}
    end
  end

  defp do_get_dot(_, _), do: {false, nil}

  # Puts a checked value where it was in the data. Lists are collected as {:list, items by index, the list} until all
  # values are in, see finish/1. Under a value that was taken whole, everything is there already.
  defp set_by_dot(map, path, value, data) do
    do_set_dot(map, String.split(path, "."), value, data)
  end

  defp do_set_dot(_acc, [], value, _data), do: value
  defp do_set_dot(acc, _segments, _value, _data) when is_list(acc), do: acc

  defp do_set_dot(acc, [seg | rest], value, data) when is_list(data) do
    index = String.to_integer(seg)
    {:list, items, _} = acc || {:list, %{}, data}
    {:list, Map.put(items, index, do_set_dot(Map.get(items, index), rest, value, Enum.at(data, index))), data}
  end

  defp do_set_dot(acc, [seg | rest], value, data) do
    base = if is_map(acc), do: acc, else: %{}
    Map.put(base, seg, do_set_dot(Map.get(base, seg), rest, value, Map.get(data, seg)))
  end

  # An item without a checked value keeps its place in the list, empty
  defp finish({:list, items, data}) do
    for {item, index} <- Enum.with_index(data) do
      case Map.fetch(items, index) do
        {:ok, value} -> finish(value)
        :error when is_map(item) -> %{}
        :error when is_list(item) -> []
        :error -> nil
      end
    end
  end

  defp finish(map) when is_map(map) and not is_struct(map), do: Map.new(map, fn {k, v} -> {k, finish(v)} end)
  defp finish(other), do: other

  defp add_error(errors, field, msg) do
    Map.update(errors, field, [msg], fn list -> list ++ [msg] end)
  end

  defp add_error_unique(errors, field, msg) do
    Map.update(errors, field, [msg], fn list ->
      if msg in list, do: list, else: list ++ [msg]
    end)
  end

  defp normalize_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), normalize_val(v)} end)
  end

  defp normalize_val(v) when is_map(v) and not is_struct(v), do: normalize_keys(v)
  defp normalize_val(v) when is_list(v), do: Enum.map(v, &normalize_val/1)
  defp normalize_val(v), do: v
end
