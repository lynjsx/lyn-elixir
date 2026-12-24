defmodule Lyn.Compiler.JsxAst do
  @moduledoc "AST node structs produced by `Lyn.Compiler.JsxParser`."

  defmodule Element do
    defstruct tag: "",
              is_fragment: false,
              is_component: false,
              attributes: [],
              children: [],
              offset: 0,
              line: nil
  end

  defmodule Attribute do
    defstruct name: "",
              kind: :string,
              value: nil,
              offset: 0

    @event_aliases %{"doubleclick" => "dblclick"}

    def event_handler?(%__MODULE__{name: name}) do
      byte_size(name) > 2 and String.starts_with?(name, "on") and
        (:binary.at(name, 2) >= ?A and :binary.at(name, 2) <= ?Z)
    end

    def event_name(%__MODULE__{name: name}) do
      raw = name |> binary_part(2, byte_size(name) - 2) |> String.downcase()
      Map.get(@event_aliases, raw, raw)
    end
  end

  defmodule Text do
    defstruct value: "", offset: 0
  end

  defmodule Expr do
    # ast: the parsed code (see FileCompiler); resolved: it is what the browser computes (see Lyn.Compiler.Flow)
    defstruct code: "", offset: 0, nested_jsx: %{}, ast: nil, resolved: false
  end
end

defmodule Lyn.Compiler.JsxParser do
  @moduledoc """
  Recursive-descent JSX parser embedded directly inside Elixir `.lynx` files.
  Replaces top-level JSX elements with valid Elixir identifiers (`__LYN_JSX_0__`, ...)
  while preserving exact line numbers, nested JSX inside `{...}`, fragments `<>...</>`,
  raw `<style>`/`<script>`, HTML entity decoding, and H-25 compile-time security checks.
  """

  alias Lyn.Compiler.CompileError
  alias Lyn.Compiler.JsxAst.{Attribute, Element, Expr, Text}

  @expr_start_words MapSet.new(~w(do else end return and or not when in case cond fn after catch rescue))

  @doc """
  Extracts all top-level JSX elements from Elixir `.lynx` source.
  Returns `{template_elixir_source, nodes_map}` where `nodes_map` maps integer id -> `%Element{}`.
  """
  def extract(source, file \\ "<eval>") when is_binary(source) do
    st = %{
      src: source,
      len: byte_size(source),
      file: file,
      nodes: %{},
      next_id: 0
    }

    {out_chunks, final_st} = scan_elixir(0, :expr_start, [], st)
    {IO.iodata_to_binary(Enum.reverse(out_chunks)), final_st.nodes}
  end

  defp scan_elixir(pos, _ctx, out, %{len: len} = st) when pos >= len do
    {out, st}
  end

  defp scan_elixir(pos, ctx, out, %{src: src, len: len} = st) do
    c = :binary.at(src, pos)

    cond do
      # Line comment
      c == ?# ->
        end_pos = skip_to_eol(src, pos, len)
        scan_elixir(end_pos, ctx, [binary_part(src, pos, end_pos - pos) | out], st)

      # Heredoc """
      c == ?" and pos + 2 < len and binary_part(src, pos, 3) == "\"\"\"" ->
        end_pos = skip_heredoc(src, pos + 3, len, "\"\"\"")
        scan_elixir(end_pos, :after_value, [binary_part(src, pos, end_pos - pos) | out], st)

      # Double-quoted string (supports #{...} interpolation)
      c == ?" ->
        end_pos = skip_quoted(src, pos + 1, len, ?")
        scan_elixir(end_pos, :after_value, [binary_part(src, pos, end_pos - pos) | out], st)

      # Single-quoted charlist
      c == ?' ->
        end_pos = skip_quoted(src, pos + 1, len, ?')
        scan_elixir(end_pos, :after_value, [binary_part(src, pos, end_pos - pos) | out], st)

      # A character: ?a ?" ?\\n
      c == ?? and pos + 1 < len ->
        end_pos = skip_char(src, pos, len)
        scan_elixir(end_pos, :after_value, [binary_part(src, pos, end_pos - pos) | out], st)

      # Sigil ~r/.../ ~s(...) etc.
      c == ?~ and pos + 2 < len and is_alpha(:binary.at(src, pos + 1)) ->
        end_pos = skip_sigil(src, pos, len)
        scan_elixir(end_pos, :after_value, [binary_part(src, pos, end_pos - pos) | out], st)

      # Whitespace
      c in [?\s, ?\t, ?\r, ?\n] ->
        next_ctx = if c == ?\n and ctx == :after_value, do: :line_start, else: ctx
        scan_elixir(pos + 1, next_ctx, [<<c>> | out], st)

      # Potential JSX start!
      c == ?< and ctx in [:expr_start, :line_start] and looks_like_jsx_start?(src, pos, len) ->
        {node, next_pos, st2} = parse_element(pos, st)
        id = st2.next_id
        st3 = %{st2 | next_id: id + 1, nodes: Map.put(st2.nodes, id, node)}
        # Preserve exact newline count so Elixir AST line numbers match original .lynx!
        newlines = count_newlines(binary_part(src, pos, next_pos - pos))
        placeholder = "__LYN_JSX_#{id}__" <> String.duplicate("\n", newlines)
        scan_elixir(next_pos, :after_value, [placeholder | out], st3)

      # Multi-char operators that allow JSX right after them
      pos + 1 < len and binary_part(src, pos, 2) in ["->", "=>", "|>", "&&", "||", "==", "!=", "<=", ">=", "++", "--", "<>", "::", "<-"] ->
        op = binary_part(src, pos, 2)
        next_ctx = if op in ["->", "=>", "|>", "&&", "||", "==", "!=", "<=", ">="], do: :expr_start, else: :expr_start
        scan_elixir(pos + 2, next_ctx, [op | out], st)

      # Bitstring <<
      c == ?< and pos + 1 < len and :binary.at(src, pos + 1) == ?< ->
        scan_elixir(pos + 2, :expr_start, ["<<" | out], st)

      # Single-char expression-start punctuation
      c in [?=, ?(, ?[, ?{, ?,, ?;, ?:, ?!, ??] ->
        scan_elixir(pos + 1, :expr_start, [<<c>> | out], st)

      # Closing delimiters
      c in [?), ?], ?}] ->
        scan_elixir(pos + 1, :after_value, [<<c>> | out], st)

      # Word / identifier / keyword
      is_ident_start(c) ->
        end_pos = scan_ident(src, pos + 1, len)
        word = binary_part(src, pos, end_pos - pos)

        # Check if keyword key `do:` / `else:`
        is_kw_key = end_pos < len and :binary.at(src, end_pos) == ?: and not (end_pos + 1 < len and :binary.at(src, end_pos + 1) == ?:)

        next_ctx =
          cond do
            is_kw_key -> :expr_start
            MapSet.member?(@expr_start_words, word) -> :expr_start
            true -> :after_value
          end

        scan_elixir(end_pos, next_ctx, [word | out], st)

      # Numbers
      c >= ?0 and c <= ?9 ->
        end_pos = scan_number(src, pos + 1, len)
        scan_elixir(end_pos, :after_value, [binary_part(src, pos, end_pos - pos) | out], st)

      true ->
        scan_elixir(pos + 1, :after_value, [<<c>> | out], st)
    end
  end

  defp looks_like_jsx_start?(src, pos, len) do
    cond do
      pos + 1 >= len ->
        false

      # Fragment <>
      :binary.at(src, pos + 1) == ?> ->
        true

      # Tag <div or <Component
      is_alpha(:binary.at(src, pos + 1)) ->
        tag_end = scan_tag_name(src, pos + 1, len)

        if tag_end >= len do
          false
        else
          after_c = :binary.at(src, tag_end)
          after_c in [?\s, ?\t, ?\r, ?\n, ?>, ?/]
        end

      true ->
        false
    end
  end

  defp parse_element(start_pos, %{src: src, len: len, file: file} = st) do
    # Fragment <>...</>
    if start_pos + 1 < len and :binary.at(src, start_pos + 1) == ?> do
      {children, end_pos, st2} = parse_children(start_pos + 2, "", st)
      node = %Element{tag: "", is_fragment: true, is_component: false, attributes: [], children: children, offset: start_pos}
      {node, end_pos, st2}
    else
      tag_end = scan_tag_name(src, start_pos + 1, len)
      tag = binary_part(src, start_pos + 1, tag_end - (start_pos + 1))
      first_ch = :binary.at(tag, 0)
      is_comp = first_ch >= ?A and first_ch <= ?Z

      {attrs, after_attrs, self_closing?, st2} = parse_attributes(tag_end, tag, is_comp, st)

      # Validate html={...} + children later after children parsed
      has_html_attr = Enum.any?(attrs, &(&1.name == "html"))

      if self_closing? do
        node = %Element{
          tag: tag,
          is_fragment: false,
          is_component: is_comp,
          attributes: attrs,
          children: [],
          offset: start_pos
        }

        {node, after_attrs, st2}
      else
        {children, end_pos, st3} =
          if String.downcase(tag) in ["style", "script"] do
            parse_raw_text_children(after_attrs, tag, st2)
          else
            parse_children(after_attrs, tag, st2)
          end

        if has_html_attr and not is_comp and has_meaningful_children?(children) do
          raise CompileError.at(
                  src,
                  start_pos,
                  "<#{tag}> cannot have both html={...} and child elements",
                  file
                )
        end

        node = %Element{
          tag: tag,
          is_fragment: false,
          is_component: is_comp,
          attributes: attrs,
          children: children,
          offset: start_pos
        }

        {node, end_pos, st3}
      end
    end
  end

  defp parse_attributes(pos, tag, is_comp, st) do
    parse_attr_loop(pos, tag, is_comp, [], MapSet.new(), st)
  end

  defp parse_attr_loop(pos, tag, is_comp, acc, seen, %{src: src, len: len, file: file} = st) do
    pos = skip_ws(src, pos, len)

    cond do
      pos >= len ->
        raise CompileError.at(src, pos, "Unterminated opening tag <#{tag}>", file)

      :binary.at(src, pos) == ?> ->
        {Enum.reverse(acc), pos + 1, false, st}

      :binary.at(src, pos) == ?/ and pos + 1 < len and :binary.at(src, pos + 1) == ?> ->
        {Enum.reverse(acc), pos + 2, true, st}

      :binary.at(src, pos) == ?{ ->
        # Check for spread {...props} -> explicitly unsupported per Lyn parity
        after_brace = skip_ws(src, pos + 1, len)

        if after_brace + 2 < len and binary_part(src, after_brace, 3) == "..." do
          raise CompileError.at(
                  src,
                  pos,
                  "Spread attributes ({...}) are not supported on <#{tag}>; pass each attribute explicitly",
                  file
                )
        else
          raise CompileError.at(src, pos, "Unexpected '{' in attributes of <#{tag}>", file)
        end

      is_attr_start(:binary.at(src, pos)) ->
        name_end = scan_attr_name(src, pos + 1, len)
        name = binary_part(src, pos, name_end - pos)

        if MapSet.member?(seen, name) do
          raise CompileError.at(src, pos, "Duplicate attribute '#{name}' on <#{tag}>", file)
        end

        after_name = skip_ws(src, name_end, len)

        if after_name < len and :binary.at(src, after_name) == ?= do
          val_start = skip_ws(src, after_name + 1, len)
          {attr, next_pos, st2} = parse_attr_value(val_start, name, pos, tag, is_comp, st)
          parse_attr_loop(next_pos, tag, is_comp, [attr | acc], MapSet.put(seen, name), st2)
        else
          attr = %Attribute{name: name, kind: :bool, value: true, offset: pos}
          parse_attr_loop(after_name, tag, is_comp, [attr | acc], MapSet.put(seen, name), st)
        end

      true ->
        ch = binary_part(src, pos, 1)
        raise CompileError.at(src, pos, "Unexpected character #{inspect(ch)} in <#{tag}> attributes", file)
    end
  end

  defp parse_attr_value(pos, name, name_offset, tag, is_comp, %{src: src, len: len, file: file} = st) do
    cond do
      pos >= len ->
        raise CompileError.at(src, pos, "Expected value for attribute '#{name}' on <#{tag}>", file)

      :binary.at(src, pos) in [?", ?'] ->
        quote_ch = :binary.at(src, pos)
        end_pos = find_attr_string_end(src, pos + 1, len, quote_ch, file, name)
        raw_val = binary_part(src, pos + 1, end_pos - (pos + 1))
        decoded = decode_html_entities(raw_val)
        {%Attribute{name: name, kind: :string, value: decoded, offset: name_offset}, end_pos + 1, st}

      :binary.at(src, pos) == ?{ ->
        # H-25 compile-time security checks on HTML elements
        if not is_comp do
          lower = String.downcase(name)

          if lower == "srcdoc" do
            raise CompileError.at(
                    src,
                    name_offset,
                    "Dynamic srcdoc={...} is forbidden on <#{tag}> for security; use a literal or src",
                    file
                  )
          end

          if Regex.match?(~r/^on[a-z]/i, name) and not Attribute.event_handler?(%Attribute{name: name}) do
            suggested = "on" <> String.capitalize(binary_part(name, 2, byte_size(name) - 2))

            raise CompileError.at(
                    src,
                    name_offset,
                    "Lowercase event attribute '#{name}={...}' is forbidden on <#{tag}>; use camelCase '#{suggested}={...}'",
                    file
                  )
          end
        end

        {expr_code, next_pos, nested_map, st2} = parse_brace_expr(pos, st)

        if only_comments?(expr_code) do
          raise CompileError.at(src, pos, "Empty expression in attribute '#{name}' on <#{tag}>", file)
        end

        expr = %Expr{code: expr_code, offset: pos + 1, nested_jsx: nested_map}
        {%Attribute{name: name, kind: :expr, value: expr, offset: name_offset}, next_pos, st2}

      true ->
        raise CompileError.at(src, pos, "Attribute '#{name}' value on <#{tag}> must be quoted or wrapped in {...}", file)
    end
  end

  # Whether braces hold no code: nothing, `/* … */`, or lines that are all comments
  defp only_comments?(code), do: not (code |> strip_jsx_comments() |> String.match?(~r/^\s*[^#\s]/m))

  defp parse_children(pos, closing_tag, st) do
    parse_children_loop(pos, closing_tag, [], st)
  end

  defp parse_children_loop(pos, closing_tag, acc, %{src: src, len: len, file: file} = st) do
    cond do
      pos >= len ->
        label = if closing_tag == "", do: "<>", else: "<#{closing_tag}>"
        raise CompileError.at(src, pos, "Unclosed JSX element #{label}", file)

      # Closing tag </...>
      :binary.at(src, pos) == ?< and pos + 1 < len and :binary.at(src, pos + 1) == ?/ ->
        name_start = skip_ws(src, pos + 2, len)
        name_end = scan_tag_name(src, name_start, len)
        found = binary_part(src, name_start, name_end - name_start)
        close_gt = skip_ws(src, name_end, len)

        if close_gt >= len or :binary.at(src, close_gt) != ?> do
          raise CompileError.at(src, pos, "Malformed closing tag </#{found}>", file)
        end

        if found != closing_tag do
          expected = if closing_tag == "", do: "</>", else: "</#{closing_tag}>"
          got = if found == "", do: "</>", else: "</#{found}>"
          raise CompileError.at(src, pos, "Mismatched closing tag: expected #{expected}, got #{got}", file)
        end

        {Enum.reverse(acc), close_gt + 1, st}

      # Nested child JSX element
      :binary.at(src, pos) == ?< and looks_like_jsx_start?(src, pos, len) ->
        {child, next_pos, st2} = parse_element(pos, st)
        parse_children_loop(next_pos, closing_tag, [child | acc], st2)

      # Expression child {expr}
      :binary.at(src, pos) == ?{ ->
        {expr_code, next_pos, nested_map, st2} = parse_brace_expr(pos, st)

        acc2 =
          if only_comments?(expr_code) do
            acc
          else
            [%Expr{code: expr_code, offset: pos + 1, nested_jsx: nested_map} | acc]
          end

        parse_children_loop(next_pos, closing_tag, acc2, st2)

      # Text child
      true ->
        text_end = scan_jsx_text(src, pos, len)
        raw_text = binary_part(src, pos, text_end - pos)
        norm = normalize_jsx_text(raw_text)

        acc2 =
          if norm == "" do
            acc
          else
            [%Text{value: decode_html_entities(norm), offset: pos} | acc]
          end

        parse_children_loop(text_end, closing_tag, acc2, st)
    end
  end

  defp parse_raw_text_children(pos, tag, %{src: src, len: len, file: file} = st) do
    close_re = Regex.compile!("</#{Regex.escape(tag)}\\s*>", "i")
    parse_raw_loop(pos, tag, close_re, [], st, src, len, file)
  end

  defp parse_raw_loop(pos, tag, close_re, acc, st, src, len, file) do
    if pos >= len do
      raise CompileError.at(src, pos, "Unclosed <#{tag}> element", file)
    end

    rest = binary_part(src, pos, len - pos)

    case Regex.run(close_re, rest, return: :index) do
      nil ->
        raise CompileError.at(src, pos, "Unclosed <#{tag}> element", file)

      [{0, match_len}] ->
        {Enum.reverse(acc), pos + match_len, st}

      [{close_rel, _match_len}] ->
        # Scan up to close_rel for {expr} interpolation
        chunk = binary_part(src, pos, close_rel)

        case :binary.match(chunk, "{") do
          {brace_rel, 1} ->
            acc2 =
              if brace_rel > 0 do
                [%Text{value: binary_part(chunk, 0, brace_rel), offset: pos} | acc]
              else
                acc
              end

            {expr_code, next_pos, nested_map, st2} = parse_brace_expr(pos + brace_rel, st)
            expr = %Expr{code: expr_code, offset: pos + brace_rel + 1, nested_jsx: nested_map}
            parse_raw_loop(next_pos, tag, close_re, [expr | acc2], st2, src, len, file)

          :nomatch ->
            acc2 = if chunk != "", do: [%Text{value: chunk, offset: pos} | acc], else: acc
            [{^close_rel, mlen}] = Regex.run(close_re, rest, return: :index)
            {Enum.reverse(acc2), pos + close_rel + mlen, st}
        end
    end
  end

  # Parses balanced `{ ... }` expression, supporting nested `{...}`, strings, comments, AND nested JSX!
  defp parse_brace_expr(open_pos, %{src: src, len: len, file: file} = st) do
    scan_brace(open_pos + 1, 1, :expr_start, [], %{}, st, src, len, file)
  end

  defp scan_brace(pos, _depth, _ctx, _out, _nested, _st, src, len, file) when pos >= len do
    raise CompileError.at(src, pos, "Unterminated '{...}' JSX expression", file)
  end

  defp scan_brace(pos, depth, ctx, out, nested, st, src, len, file) do
    c = :binary.at(src, pos)

    cond do
      # Block comment /* ... */ inside JSX expression
      c == ?/ and pos + 1 < len and :binary.at(src, pos + 1) == ?* ->
        end_pos = skip_block_comment(src, pos + 2, len)
        scan_brace(end_pos, depth, ctx, [binary_part(src, pos, end_pos - pos) | out], nested, st, src, len, file)

      # Elixir # comment (not #{ inside string)
      c == ?# ->
        end_pos = skip_to_eol(src, pos, len)
        scan_brace(end_pos, depth, ctx, [binary_part(src, pos, end_pos - pos) | out], nested, st, src, len, file)

      c == ?" and pos + 2 < len and binary_part(src, pos, 3) == "\"\"\"" ->
        end_pos = skip_heredoc(src, pos + 3, len, "\"\"\"")
        scan_brace(end_pos, depth, :after_value, [binary_part(src, pos, end_pos - pos) | out], nested, st, src, len, file)

      c == ?? and pos + 1 < len ->
        end_pos = skip_char(src, pos, len)
        scan_brace(end_pos, depth, :after_value, [binary_part(src, pos, end_pos - pos) | out], nested, st, src, len, file)

      c == ?~ and pos + 2 < len and is_alpha(:binary.at(src, pos + 1)) ->
        end_pos = skip_sigil(src, pos, len)
        scan_brace(end_pos, depth, :after_value, [binary_part(src, pos, end_pos - pos) | out], nested, st, src, len, file)

      c == ?" ->
        end_pos = skip_quoted(src, pos + 1, len, ?")
        scan_brace(end_pos, depth, :after_value, [binary_part(src, pos, end_pos - pos) | out], nested, st, src, len, file)

      c == ?' ->
        end_pos = skip_quoted(src, pos + 1, len, ?')
        scan_brace(end_pos, depth, :after_value, [binary_part(src, pos, end_pos - pos) | out], nested, st, src, len, file)

      c == ?{ ->
        scan_brace(pos + 1, depth + 1, :expr_start, ["{" | out], nested, st, src, len, file)

      c == ?} ->
        if depth == 1 do
          {IO.iodata_to_binary(Enum.reverse(out)), pos + 1, nested, st}
        else
          scan_brace(pos + 1, depth - 1, :after_value, ["}" | out], nested, st, src, len, file)
        end

      c == ?< and ctx in [:expr_start, :line_start] and looks_like_jsx_start?(src, pos, len) ->
        {node, next_pos, st2} = parse_element(pos, st)
        id = st2.next_id
        st3 = %{st2 | next_id: id + 1, nodes: Map.put(st2.nodes, id, node)}
        nested2 = Map.put(nested, id, node)
        newlines = count_newlines(binary_part(src, pos, next_pos - pos))
        placeholder = "__LYN_JSX_#{id}__" <> String.duplicate("\n", newlines)
        scan_brace(next_pos, depth, :after_value, [placeholder | out], nested2, st3, src, len, file)

      c in [?\s, ?\t, ?\r, ?\n] ->
        next_ctx = if c == ?\n and ctx == :after_value, do: :line_start, else: ctx
        scan_brace(pos + 1, depth, next_ctx, [<<c>> | out], nested, st, src, len, file)

      pos + 1 < len and binary_part(src, pos, 2) in ["->", "=>", "|>", "&&", "||", "==", "!=", "<=", ">=", "++", "--", "<>"] ->
        op = binary_part(src, pos, 2)
        scan_brace(pos + 2, depth, :expr_start, [op | out], nested, st, src, len, file)

      c in [?=, ?(, ?[, ?,, ?;, ?:, ?!, ??] ->
        scan_brace(pos + 1, depth, :expr_start, [<<c>> | out], nested, st, src, len, file)

      c in [?), ?]] ->
        scan_brace(pos + 1, depth, :after_value, [<<c>> | out], nested, st, src, len, file)

      is_ident_start(c) ->
        end_pos = scan_ident(src, pos + 1, len)
        word = binary_part(src, pos, end_pos - pos)
        is_kw_key = end_pos < len and :binary.at(src, end_pos) == ?: and not (end_pos + 1 < len and :binary.at(src, end_pos + 1) == ?:)
        next_ctx = if is_kw_key or MapSet.member?(@expr_start_words, word), do: :expr_start, else: :after_value
        scan_brace(end_pos, depth, next_ctx, [word | out], nested, st, src, len, file)

      true ->
        scan_brace(pos + 1, depth, :after_value, [<<c>> | out], nested, st, src, len, file)
    end
  end

  defp has_meaningful_children?(children) do
    Enum.any?(children, fn
      %Text{value: v} -> String.trim(v) != ""
      _ -> true
    end)
  end

  defp strip_jsx_comments(code) do
    Regex.replace(~r/\/\*[\s\S]*?\*\//, code, "")
  end

  defp normalize_jsx_text(raw) do
    if not String.contains?(raw, "\n") do
      raw
    else
      lines = String.split(raw, ~r/\r?\n/)
      count = length(lines)

      lines
      |> Enum.with_index()
      |> Enum.map(fn {line, idx} ->
        line = if idx > 0, do: String.trim_leading(line, " \t"), else: line
        if idx < count - 1, do: String.trim_trailing(line, " \t"), else: line
      end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" ")
    end
  end

  defp decode_html_entities(str) do
    str
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&quot;", "\"")
    |> String.replace("&#39;", "'")
    |> String.replace("&#039;", "'")
    |> String.replace("&apos;", "'")
    |> String.replace("&nbsp;", "\u00A0")
    |> String.replace("&times;", "×")
    |> String.replace("&minus;", "−")
    |> String.replace("&rarr;", "→")
    |> String.replace("&larr;", "←")
    |> String.replace("&hellip;", "…")
    |> String.replace("&mdash;", "—")
    |> String.replace("&ndash;", "–")
    |> String.replace("&copy;", "©")
    # (last: `&amp;lt;` is the text `&lt;`)
    |> String.replace("&amp;", "&")
  end

  defp scan_jsx_text(src, pos, len) do
    scan_jsx_text_loop(src, pos, len)
  end

  defp scan_jsx_text_loop(_src, pos, len) when pos >= len, do: pos

  defp scan_jsx_text_loop(src, pos, len) do
    c = :binary.at(src, pos)

    cond do
      c == ?{ -> pos
      c == ?< and pos + 1 < len and (:binary.at(src, pos + 1) == ?/ or looks_like_jsx_start?(src, pos, len)) -> pos
      true -> scan_jsx_text_loop(src, pos + 1, len)
    end
  end

  defp find_attr_string_end(src, pos, len, quote_ch, file, name) do
    case :binary.match(src, <<quote_ch>>, scope: {pos, len - pos}) do
      {found, 1} -> found
      :nomatch -> raise CompileError.at(src, pos, "Unterminated string literal in attribute '#{name}'", file)
    end
  end

  defp skip_ws(src, pos, len) when pos < len do
    if :binary.at(src, pos) in [?\s, ?\t, ?\r, ?\n], do: skip_ws(src, pos + 1, len), else: pos
  end

  defp skip_ws(_src, pos, _len), do: pos

  defp skip_to_eol(src, pos, len) do
    case :binary.match(src, "\n", scope: {pos, len - pos}) do
      {p, 1} -> p
      :nomatch -> len
    end
  end

  defp skip_block_comment(src, pos, len) do
    case :binary.match(src, "*/", scope: {pos, len - pos}) do
      {p, 2} -> p + 2
      :nomatch -> len
    end
  end

  defp skip_heredoc(src, pos, len, delim) do
    case :binary.match(src, delim, scope: {pos, len - pos}) do
      {p, 3} -> p + 3
      :nomatch -> len
    end
  end

  defp skip_quoted(_src, pos, len, _q) when pos >= len, do: len

  defp skip_quoted(src, pos, len, q) do
    c = :binary.at(src, pos)

    cond do
      c == ?\\ ->
        skip_quoted(src, pos + 2, len, q)

      q == ?" and c == ?# and pos + 1 < len and :binary.at(src, pos + 1) == ?{ ->
        after_interp = skip_balanced_braces(src, pos + 2, len, 1)
        skip_quoted(src, after_interp, len, q)

      c == q ->
        pos + 1

      true ->
        skip_quoted(src, pos + 1, len, q)
    end
  end

  defp skip_balanced_braces(_src, pos, len, _d) when pos >= len, do: len
  defp skip_balanced_braces(_src, pos, _len, 0), do: pos

  defp skip_balanced_braces(src, pos, len, d) do
    c = :binary.at(src, pos)

    cond do
      c == ?" -> skip_balanced_braces(src, skip_quoted(src, pos + 1, len, ?"), len, d)
      c == ?? -> skip_balanced_braces(src, skip_char(src, pos, len), len, d)
      c == ?~ and pos + 2 < len and is_alpha(:binary.at(src, pos + 1)) -> skip_balanced_braces(src, skip_sigil(src, pos, len), len, d)
      c == ?{ -> skip_balanced_braces(src, pos + 1, len, d + 1)
      c == ?} -> skip_balanced_braces(src, pos + 1, len, d - 1)
      true -> skip_balanced_braces(src, pos + 1, len, d)
    end
  end

  # ?a, or ?\\n
  defp skip_char(src, pos, len) do
    size = if :binary.at(src, pos + 1) == ?\\, do: 3, else: 2
    min(pos + size, len)
  end

  defp skip_sigil(src, pos, len) do
    # (~HTML(...): a name in capitals can be longer)
    delim_pos = scan_letters(src, pos + 1, len)
    raw? = :binary.at(src, pos + 1) in ?A..?Z

    cond do
      delim_pos >= len ->
        len

      delim_pos + 2 < len and binary_part(src, delim_pos, 3) in ["\"\"\"", "'''"] ->
        end_p = skip_heredoc(src, delim_pos + 3, len, binary_part(src, delim_pos, 3))
        skip_sigil_mods(src, end_p, len)

      true ->
        open = :binary.at(src, delim_pos)

        close =
          case open do
            ?( -> ?)
            ?[ -> ?]
            ?{ -> ?}
            ?< -> ?>
            other -> other
          end

        end_p = skip_sigil_body(src, delim_pos + 1, len, close, raw?)
        skip_sigil_mods(src, end_p, len)
    end
  end

  defp scan_letters(src, pos, len) when pos < len do
    if is_alpha(:binary.at(src, pos)), do: scan_letters(src, pos + 1, len), else: pos
  end

  defp scan_letters(_src, pos, _len), do: pos

  defp skip_sigil_body(_src, pos, len, _close, _raw?) when pos >= len, do: len

  defp skip_sigil_body(src, pos, len, close, raw?) do
    c = :binary.at(src, pos)

    cond do
      c == ?\\ ->
        skip_sigil_body(src, pos + 2, len, close, raw?)

      # An interpolation can have the closing delimiter in it
      not raw? and c == ?# and pos + 1 < len and :binary.at(src, pos + 1) == ?{ ->
        skip_sigil_body(src, skip_balanced_braces(src, pos + 2, len, 1), len, close, raw?)

      c == close ->
        pos + 1

      true ->
        skip_sigil_body(src, pos + 1, len, close, raw?)
    end
  end

  defp skip_sigil_mods(src, pos, len) when pos < len do
    if is_alpha(:binary.at(src, pos)), do: skip_sigil_mods(src, pos + 1, len), else: pos
  end

  defp skip_sigil_mods(_src, pos, _len), do: pos

  defp scan_tag_name(src, pos, len) when pos < len do
    c = :binary.at(src, pos)

    if is_alpha(c) or (c >= ?0 and c <= ?9) or c in [?_, ?-, ?.] do
      scan_tag_name(src, pos + 1, len)
    else
      pos
    end
  end

  defp scan_tag_name(_src, pos, _len), do: pos

  defp scan_attr_name(src, pos, len) when pos < len do
    c = :binary.at(src, pos)

    if is_alpha(c) or (c >= ?0 and c <= ?9) or c in [?_, ?-, ?:, ?.] do
      scan_attr_name(src, pos + 1, len)
    else
      pos
    end
  end

  defp scan_attr_name(_src, pos, _len), do: pos

  defp scan_ident(src, pos, len) when pos < len do
    c = :binary.at(src, pos)

    if is_alpha(c) or (c >= ?0 and c <= ?9) or c in [?_, ??, ?!] do
      scan_ident(src, pos + 1, len)
    else
      pos
    end
  end

  defp scan_ident(_src, pos, _len), do: pos

  defp scan_number(src, pos, len) when pos < len do
    c = :binary.at(src, pos)

    if (c >= ?0 and c <= ?9) or c in [?_, ?., ?x, ?X, ?a, ?b, ?c, ?d, ?e, ?f, ?A, ?B, ?C, ?D, ?E, ?F] do
      scan_number(src, pos + 1, len)
    else
      pos
    end
  end

  defp scan_number(_src, pos, _len), do: pos

  defp is_alpha(c), do: (c >= ?a and c <= ?z) or (c >= ?A and c <= ?Z)
  defp is_ident_start(c), do: is_alpha(c) or c == ?_
  defp is_attr_start(c), do: is_alpha(c) or c == ?_ or c == ?:

  defp count_newlines(str) do
    str |> :binary.matches("\n") |> length()
  end
end
