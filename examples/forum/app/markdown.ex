defmodule Forum.App.Markdown do
  @moduledoc """
  Agora's safe server-side Markdown renderer: code fences, nested balanced [quote=user#post],
  headings (h3-h5), rules, blockquotes, lists with checkboxes, tables with alignment, inline code,
  safe links, bare URLs, bold, italic, strike, spoilers, @mentions, and emoji shortcodes.
  """

  @emoji %{
    ":+1:" => "👍",
    ":thumbsup:" => "👍",
    ":-1:" => "👎",
    ":heart:" => "❤️",
    ":smile:" => "😄",
    ":laughing:" => "😆",
    ":tada:" => "🎉",
    ":rocket:" => "🚀",
    ":eyes:" => "👀",
    ":thinking:" => "🤔",
    ":fire:" => "🔥",
    ":100:" => "💯",
    ":warning:" => "⚠️",
    ":bulb:" => "💡",
    ":check:" => "✅",
    ":x:" => "❌",
    ":wave:" => "👋",
    ":pray:" => "🙏",
    ":bug:" => "🐛",
    ":sparkles:" => "✨",
    ":coffee:" => "☕",
    ":shrug:" => "🤷",
    ":sweat_smile:" => "😅",
    ":clap:" => "👏"
  }

  def emoji_map, do: @emoji

  def render_markdown(text) do
    text
    |> to_string()
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
    |> String.split("\n")
    |> render_blocks(0)
  end

  def render_blocks(lines, depth) do
    do_blocks(lines, depth, [], [])
    |> Enum.reverse()
    |> Enum.join("\n")
  end

  defp flush_para([], out), do: out

  defp flush_para(para_rev, out) do
    html =
      para_rev
      |> Enum.reverse()
      |> Enum.map_join("<br>", &render_inline/1)

    ["<p>#{html}</p>" | out]
  end

  defp do_blocks([], _depth, para, out), do: flush_para(para, out)

  defp do_blocks([line | rest], depth, para, out) do
    trim = String.trim(line)

    cond do
      # Fenced code
      m = Regex.run(~r/^```\s*([\w+#.-]*)\s*\z/, trim) ->
        out = flush_para(para, out)
        [_, lang_raw] = m
        {code_lines, after_fence} = take_until_fence(rest, [])
        lang = if lang_raw != "", do: " class=\"lang-#{e(lang_raw)}\" data-lang=\"#{e(lang_raw)}\"", else: ""
        block = "<pre><code#{lang}>#{e(Enum.join(code_lines, "\n"))}</code></pre>"
        do_blocks(after_fence, depth, [], [block | out])

      # [quote=user#123] ... [/quote]
      depth < 4 and Regex.match?(~r/^\[quote(?:=([A-Za-z0-9_]{1,30})(?:#(\d+))?)?\]\z/i, trim) ->
        out = flush_para(para, out)
        m = Regex.run(~r/^\[quote(?:=([A-Za-z0-9_]{1,30})(?:#(\d+))?)?\]\z/i, trim)
        who = Enum.at(m, 1) || ""
        post_id = case Enum.at(m, 2) do
          nil -> 0
          "" -> 0
          s -> String.to_integer(s)
        end

        {inner, after_quote} = take_balanced_quote(rest, 1, [])

        cite =
          if who != "" do
            jump =
              if post_id > 0 do
                " <a class=\"quote-jump\" href=\"/p/#{post_id}\" title=\"Jump to the quoted post\">said ↑</a>"
              else
                " said"
              end

            "<cite class=\"quote-cite\"><a href=\"/u/#{e(String.downcase(who))}\">@#{e(who)}</a>#{jump}</cite>"
          else
            ""
          end

        dp = if post_id > 0, do: " data-post=\"#{post_id}\"", else: ""
        block = "<blockquote class=\"post-quote\"#{dp}>#{cite}#{render_blocks(inner, depth + 1)}</blockquote>"
        do_blocks(after_quote, depth, [], [block | out])

      trim == "" ->
        do_blocks(rest, depth, [], flush_para(para, out))

      # Heading
      m = Regex.run(~r/^(\#{1,3})\s+(.+)\z/, trim) ->
        out = flush_para(para, out)
        [_, hashes, content] = m
        level = byte_size(hashes) + 2
        do_blocks(rest, depth, [], ["<h#{level}>#{render_inline(content)}</h#{level}>" | out])

      # Rule
      Regex.match?(~r/^(-{3,}|\*{3,})\z/, trim) ->
        out = flush_para(para, out)
        do_blocks(rest, depth, [], ["<hr>" | out])

      # Blockquote
      String.starts_with?(trim, ">") ->
        out = flush_para(para, out)
        {bq_lines, after_bq} = take_blockquote([line | rest], [])
        inner_html = if depth < 4, do: render_blocks(bq_lines, depth + 1), else: e(Enum.join(bq_lines, " "))
        do_blocks(after_bq, depth, [], ["<blockquote>#{inner_html}</blockquote>" | out])

      # Lists
      m = Regex.run(~r/^([-*+]|\d+[.)])\s+/, trim) ->
        out = flush_para(para, out)
        [_, marker] = m
        ordered = Regex.match?(~r/^\d/, marker)
        {items, after_list} = take_list_items([line | rest], [])
        tag = if ordered, do: "ol", else: "ul"

        start_attr =
          if ordered do
            start_n = case Integer.parse(marker) do {n, _} -> n; _ -> 1 end
            if start_n > 1, do: " start=\"#{start_n}\"", else: ""
          else
            ""
          end

        do_blocks(after_list, depth, [], ["<#{tag}#{start_attr}>#{Enum.join(items, "")}</#{tag}>" | out])

      # Table
      String.starts_with?(trim, "|") and rest != [] and
          Regex.match?(~r/^\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)*\|?\z/, String.trim(hd(rest))) ->
        out = flush_para(para, out)
        [sep_line | body_rest] = rest

        aligns =
          sep_line
          |> table_cells()
          |> Enum.map(fn c ->
            ct = String.trim(c)

            cond do
              String.starts_with?(ct, ":") and String.ends_with?(ct, ":") -> "center"
              String.ends_with?(ct, ":") -> "right"
              true -> ""
            end
          end)

        head_cells =
          line
          |> table_cells()
          |> Enum.with_index()
          |> Enum.map_join("", fn {c, k} ->
            al = Enum.at(aligns, k, "")
            st = if al != "", do: " style=\"text-align:#{al}\"", else: ""
            "<th#{st}>#{render_inline(c)}</th>"
          end)

        {body_rows, after_table} = take_table_rows(body_rest, aligns, [])
        html = "<div class=\"md-table\"><table><thead><tr>#{head_cells}</tr></thead><tbody>#{Enum.join(body_rows, "")}</tbody></table></div>"
        do_blocks(after_table, depth, [], [html | out])

      true ->
        do_blocks(rest, depth, [trim | para], out)
    end
  end

  defp take_until_fence([], acc), do: {Enum.reverse(acc), []}

  defp take_until_fence([line | rest], acc) do
    if String.trim(line) == "```" do
      {Enum.reverse(acc), rest}
    else
      take_until_fence(rest, [line | acc])
    end
  end

  defp take_balanced_quote([], _level, acc), do: {Enum.reverse(acc), []}

  defp take_balanced_quote([line | rest], level, acc) do
    t = String.trim(line)

    cond do
      Regex.match?(~r/^\[quote(=[^\]]*)?\]\z/i, t) ->
        take_balanced_quote(rest, level + 1, [line | acc])

      String.downcase(t) == "[/quote]" and level == 1 ->
        {Enum.reverse(acc), rest}

      String.downcase(t) == "[/quote]" ->
        take_balanced_quote(rest, level - 1, [line | acc])

      true ->
        take_balanced_quote(rest, level, [line | acc])
    end
  end

  defp take_blockquote([], acc), do: {Enum.reverse(acc), []}

  defp take_blockquote([line | rest] = all, acc) do
    if String.starts_with?(String.trim(line), ">") do
      stripped = Regex.replace(~r/^\s*>\s?/, line, "")
      take_blockquote(rest, [stripped | acc])
    else
      {Enum.reverse(acc), all}
    end
  end

  defp take_list_items([], acc), do: {Enum.reverse(acc), []}

  defp take_list_items([line | rest] = all, acc) do
    case Regex.run(~r/^\s*([-*+]|\d+[.)])\s+(.*)\z/, line) do
      [_, _marker, item_raw] ->
        {checkbox, item} =
          case Regex.run(~r/^\[( |x|X)\]\s+(.*)\z/, item_raw) do
            [_, mark, rest_item] ->
              checked = if mark != " ", do: " checked", else: ""
              {"<input type=\"checkbox\" disabled#{checked}> ", rest_item}

            nil ->
              {"", item_raw}
          end

        take_list_items(rest, ["<li>#{checkbox}#{render_inline(item)}</li>" | acc])

      nil ->
        {Enum.reverse(acc), all}
    end
  end

  defp take_table_rows([], _aligns, acc), do: {Enum.reverse(acc), []}

  defp take_table_rows([line | rest] = all, aligns, acc) do
    if String.starts_with?(String.trim(line), "|") do
      cells =
        line
        |> table_cells()
        |> Enum.with_index()
        |> Enum.map_join("", fn {c, k} ->
          al = Enum.at(aligns, k, "")
          st = if al != "", do: " style=\"text-align:#{al}\"", else: ""
          "<td#{st}>#{render_inline(c)}</td>"
        end)

      take_table_rows(rest, aligns, ["<tr>#{cells}</tr>" | acc])
    else
      {Enum.reverse(acc), all}
    end
  end

  defp table_cells(line) do
    line
    |> String.trim()
    |> String.replace(~r/^\||\|\z/, "")
    |> String.split("|")
    |> Enum.map(&String.trim/1)
  end

  def render_inline(text) do
    text = to_string(text)

    # 1. Code spans -> slots
    {text, slots} =
      replace_to_slots(text, ~r/`([^`\n]+)`/, [], fn [_, code] ->
        "<code>#{e(code)}</code>"
      end)

    # 2. Markdown links [text](url) -> slots
    {text, slots} =
      replace_to_slots(text, ~r/\[([^\]\n]{1,200})\]\(([^)\s]{1,500})\)/, slots, fn [full, label, raw_url] ->
        case safe_url(raw_url) do
          nil ->
            {:keep, full}

          url ->
            ext = if not String.starts_with?(url, "/"), do: " rel=\"nofollow ugc noopener\" target=\"_blank\"", else: ""
            "<a href=\"#{e(url)}\"#{ext}>#{render_inline(label)}</a>"
        end
      end)

    # 3. Bare URLs -> slots
    {text, slots} =
      replace_to_slots(text, ~r/\bhttps?:\/\/[^\s<>"\x01\x02]+[^\s<>"\x01\x02.,;:!?)\]]/i, slots, fn [url] ->
        label = if String.length(url) > 60, do: String.slice(url, 0, 57) <> "…", else: url
        "<a href=\"#{e(url)}\" rel=\"nofollow ugc noopener\" target=\"_blank\">#{e(label)}</a>"
      end)

    text =
      text
      |> e()
      |> then(&Regex.replace(~r/\*\*(.+?)\*\*/s, &1, "<strong>\\1</strong>"))
      |> then(&Regex.replace(~r/(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])/s, &1, "<em>\\1</em>"))
      |> then(&Regex.replace(~r/(?<![\w])_(?!\s)(.+?)(?<!\s)_(?![\w])/s, &1, "<em>\\1</em>"))
      |> then(&Regex.replace(~r/~~(.+?)~~/s, &1, "<del>\\1</del>"))
      |> then(&Regex.replace(~r/\|\|(.+?)\|\|/s, &1, "<span class=\"spoiler\" tabindex=\"0\" title=\"Spoiler: click to reveal\">\\1</span>"))
      |> then(&Regex.replace(~r/(^|[^\w@\/])@([A-Za-z0-9_]{2,30})\b/, &1, "\\1<a class=\"mention\" href=\"/u/\\2\">@\\2</a>"))
      |> replace_emoji()

    slots_tuple = List.to_tuple(Enum.reverse(slots))

    Regex.replace(~r/\x01(\d+)\x02/, text, fn _, idx_s ->
      elem(slots_tuple, String.to_integer(idx_s))
    end)
  end

  defp replace_to_slots(text, regex, slots_rev, fun) do
    matches = Regex.scan(regex, text, return: :index)

    if matches == [] do
      {text, slots_rev}
    else
      {chunks, pos, slots2} =
        Enum.reduce(matches, {[], 0, slots_rev}, fn [{start, len} | _], {acc, last_pos, sl} ->
          before = binary_part(text, last_pos, start - last_pos)
          segment = binary_part(text, start, len)
          caps = Regex.run(regex, segment)

          case fun.(caps) do
            {:keep, original} ->
              {[original, before | acc], start + len, sl}

            html ->
              idx = length(sl)
              marker = <<1>> <> Integer.to_string(idx) <> <<2>>
              {[marker, before | acc], start + len, [html | sl]}
          end
        end)

      tail = binary_part(text, pos, byte_size(text) - pos)
      {IO.iodata_to_binary(Enum.reverse([tail | chunks])), slots2}
    end
  end

  def replace_emoji(text) do
    Enum.reduce(@emoji, text, fn {code, glyph}, acc ->
      if String.contains?(acc, code), do: String.replace(acc, code, glyph), else: acc
    end)
  end

  def safe_url(url) do
    url = decode_entities(to_string(url))

    cond do
      Regex.match?(~r/^(https?:\/\/|mailto:)/i, url) -> url
      String.starts_with?(url, "/") and not String.starts_with?(url, "//") -> url
      true -> nil
    end
  end

  def e(s) do
    s
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#039;")
  end

  def e_xml(s) do
    s
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end

  def decode_entities(s) do
    s
    |> to_string()
    |> String.replace("&quot;", "\"")
    |> String.replace("&#039;", "'")
    |> String.replace("&#39;", "'")
    |> String.replace("&apos;", "'")
    |> String.replace("&lt;", "<")
    |> String.replace("&gt;", ">")
    |> String.replace("&amp;", "&")
  end

  def strip_tags(html) do
    Regex.replace(~r/<[^>]*>/, to_string(html), "")
  end

  def analyze_markdown(text) do
    text = to_string(text)
    no_code = Regex.replace(~r/```.*?```/s, text, "")
    no_code = Regex.replace(~r/`[^`\n]+`/, no_code, "")

    mentions =
      Regex.scan(~r/(?:^|[^\w@\/])@([A-Za-z0-9_]{2,30})\b/, no_code)
      |> Enum.map(fn [_, name] -> String.downcase(name) end)
      |> Enum.uniq()

    quotes =
      Regex.scan(~r/\[quote=[A-Za-z0-9_]+#(\d+)\]/i, text)
      |> Enum.map(fn [_, id] -> String.to_integer(id) end)
      |> Enum.uniq()

    links = length(Regex.scan(~r/https?:\/\//i, no_code))
    fences = length(String.split(text, "```")) - 1

    %{
      "mentions" => mentions,
      "quotes" => quotes,
      "links" => links,
      "codeBlocks" => div(fences, 2)
    }
  end

  def plain_text(markdown) do
    markdown
    |> to_string()
    |> then(&Regex.replace(~r/\[quote[^\]]*\].*?\[\/quote\]/is, &1, " "))
    |> then(&Regex.replace(~r/```[\w+#.-]*\n?/, &1, " "))
    |> then(&Regex.replace(~r/\[([^\]]+)\]\([^)]+\)/, &1, "\\1"))
    |> then(&Regex.replace(~r/[*~`#>|]+/, &1, " "))
    |> then(&Regex.replace(~r/\s+/, &1, " "))
    |> String.trim()
  end

  def excerpt(markdown, len \\ 180) do
    t = markdown |> plain_text() |> replace_emoji()

    if String.length(t) > len do
      (t |> String.slice(0, len - 1) |> String.trim_trailing()) <> "…"
    else
      t
    end
  end
end
