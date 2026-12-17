defmodule Forum.App.Search do
  @moduledoc """
  Full-text search over threads and posts with SQLite FTS5 (porter stemming, BM25 ranking,
  titles weighted 6x), operator parsing (author:, tag:, in:, is:, after:, phrases, -exclude, prefix*),
  highlighted snippets, header typeahead, and similar thread suggestions.
  """

  alias Forum.App.{Db, Format, Markdown, Users}

  def index_post(post_id) do
    pid = Format.to_int(post_id)

    p =
      Db.row(
        "SELECT p.*, t.title, t.first_post_id, u.username FROM posts p JOIN threads t ON t.id = p.thread_id JOIN users u ON u.id = p.user_id WHERE p.id = ?",
        [pid]
      )

    Db.run("DELETE FROM search_index WHERE post_id = ?", [pid])

    if p != nil and is_nil(p["deleted_at"]) and is_nil(p["hidden_reason"]) do
      is_first = Format.to_int(p["first_post_id"]) == pid

      Db.run(
        "INSERT INTO search_index (title, body, author, kind, post_id, thread_id) VALUES (?, ?, ?, ?, ?, ?)",
        [
          if(is_first, do: p["title"], else: ""),
          Markdown.plain_text(p["body"]),
          p["username"],
          if(is_first, do: "thread", else: "post"),
          pid,
          p["thread_id"]
        ]
      )
    end

    :ok
  end

  def unindex_thread(thread_id) do
    Db.run("DELETE FROM search_index WHERE thread_id = ?", [Format.to_int(thread_id)])
    :ok
  end

  def parse_search(q) do
    init = %{"terms" => "", "author" => "", "tag" => "", "category" => "", "is" => [], "after" => 0, "words" => []}

    tokens = Regex.scan(~r/(-?)"([^"]+)"|(\S+)/u, to_string(q))

    {out, parts_rev} =
      Enum.reduce(tokens, {init, []}, fn tok, {acc, parts} ->
        phrase_neg = Enum.at(tok, 1) || ""
        phrase_val = Enum.at(tok, 2) || ""
        bare_tok = Enum.at(tok, 3) || ""

        cond do
          phrase_val != "" ->
            phrase = "\"" <> String.replace(phrase_val, "\"", "") <> "\""
            part = if(phrase_neg == "-", do: "NOT ", else: "") <> phrase

            acc2 =
              if phrase_neg != "-" do
                Map.update!(acc, "words", &(&1 ++ String.split(phrase_val, ~r/\s+/, trim: true)))
              else
                acc
              end

            {acc2, [part | parts]}

          m = Regex.run(~r/^(author|user|by|tag|in|is|after):(.+)\z/i, bare_tok) ->
            [_, k_raw, v_raw] = m
            key = String.downcase(k_raw)
            v = String.downcase(v_raw)

            acc2 =
              case key do
                k when k in ["author", "user", "by"] -> Map.put(acc, "author", String.trim_leading(v, "@"))
                "tag" -> Map.put(acc, "tag", v)
                "in" -> Map.put(acc, "category", v)
                "is" -> Map.update!(acc, "is", &(&1 ++ [v]))
                "after" -> Map.put(acc, "after", Format.parse_date_unix(v))
                _ -> acc
              end

            {acc2, parts}

          true ->
            neg = String.starts_with?(bare_tok, "-") and byte_size(bare_tok) > 1
            raw_w = if neg, do: String.slice(bare_tok, 1, String.length(bare_tok)), else: bare_tok
            word = Regex.replace(~r/[^\p{L}\p{N}_*]/u, raw_w, "")
            word = Regex.replace(~r/\*+/, word, "*")
            prefix = String.ends_with?(word, "*")
            core = String.trim_trailing(word, "*")

            if core == "" do
              {acc, parts}
            else
              quoted = "\"" <> core <> "\"" <> if(prefix, do: "*", else: "")
              part = if(neg, do: "NOT ", else: "") <> quoted
              acc2 = if not neg, do: Map.update!(acc, "words", &(&1 ++ [core])), else: acc
              {acc2, [part | parts]}
            end
        end
      end)

    parts =
      parts_rev
      |> Enum.reverse()
      |> Enum.sort_by(fn p -> if String.starts_with?(p, "NOT "), do: 1, else: 0 end)

    terms =
      case parts do
        [first | _] -> if String.starts_with?(first, "NOT "), do: "", else: Enum.join(parts, " ")
        [] -> ""
      end

    Map.put(out, "terms", terms)
  end

  def search_forum(q, visible_category_ids, sort \\ "relevance", page \\ 1, per_page \\ 15, category_slug \\ "", author \\ "", tag \\ "") do
    t0 = System.monotonic_time(:microsecond)
    parsed = parse_search(q)
    parsed = if category_slug != "", do: Map.put(parsed, "category", category_slug), else: parsed
    parsed = if author != "", do: Map.put(parsed, "author", author), else: parsed
    parsed = if tag != "", do: Map.put(parsed, "tag", tag), else: parsed

    if parsed["terms"] == "" and parsed["author"] == "" and parsed["tag"] == "" and parsed["category"] == "" and parsed["is"] == [] do
      %{"results" => [], "total" => 0, "parsed" => parsed, "tookMs" => 0.0}
    else
      visible = if visible_category_ids == [], do: [-1], else: visible_category_ids

      base_where = [
        "t.deleted_at IS NULL",
        "p.deleted_at IS NULL",
        "p.hidden_reason IS NULL",
        "t.category_id IN (#{Db.marks(visible)})"
      ]

      {from_sql, select_sql, where, params} =
        if parsed["terms"] != "" do
          {
            "search_index s JOIN posts p ON p.id = s.post_id JOIN threads t ON t.id = p.thread_id",
            """
            p.id AS post_id, p.thread_id, p.number, p.created_at, p.score, p.body,
            snippet(search_index, 1, char(1), char(2), ' … ', 24) AS snip,
            highlight(search_index, 0, char(1), char(2)) AS tsnip,
            bm25(search_index, 6.0, 1.0) AS rank
            """,
            base_where ++ ["search_index MATCH ?"],
            visible ++ [parsed["terms"]]
          }
        else
          {
            "posts p JOIN threads t ON t.id = p.thread_id",
            "p.id AS post_id, p.thread_id, p.number, p.created_at, p.score, p.body, NULL AS snip, NULL AS tsnip, 0 AS rank",
            base_where,
            visible
          }
        end

      {where, params} =
        if parsed["author"] != "" do
          {where ++ ["p.user_id = (SELECT id FROM users WHERE username = ?)"], params ++ [parsed["author"]]}
        else
          {where, params}
        end

      {where, params} =
        if parsed["tag"] != "" do
          {where ++ ["t.id IN (SELECT tt.thread_id FROM thread_tags tt JOIN tags g ON g.id = tt.tag_id WHERE g.name = ?)"], params ++ [parsed["tag"]]}
        else
          {where, params}
        end

      {where, params} =
        if parsed["category"] != "" do
          {
            where ++ ["(t.category_id IN (SELECT id FROM categories WHERE slug = ? OR parent_id = (SELECT id FROM categories WHERE slug = ?)))"],
            params ++ [parsed["category"], parsed["category"]]
          }
        else
          {where, params}
        end

      {where, params} =
        if parsed["after"] > 0 do
          {where ++ ["p.created_at >= ?"], params ++ [parsed["after"]]}
        else
          {where, params}
        end

      where =
        Enum.reduce(parsed["is"], where, fn is_tok, acc ->
          clause =
            case is_tok do
              "solved" -> "t.solved_post_id IS NOT NULL"
              "unsolved" -> "t.solved_post_id IS NULL"
              "unanswered" -> "t.reply_count = 0"
              k when k in ["thread", "first"] -> "p.id = t.first_post_id"
              "pinned" -> "t.pinned = 1"
              _ -> "1 = 1"
            end

          acc ++ [clause]
        end)

      order =
        case sort do
          "new" -> "p.created_at DESC"
          "top" -> "p.score DESC, p.created_at DESC"
          _ -> if parsed["terms"] != "", do: "rank ASC, p.score DESC", else: "p.created_at DESC"
        end

      where_sql = Enum.join(where, " AND ")
      total = Db.val("SELECT COUNT(*) FROM #{from_sql} WHERE #{where_sql}", params) |> Format.to_int()
      page = max(1, Format.to_int(page))

      list =
        Db.rows(
          """
          SELECT #{select_sql}, t.title, t.solved_post_id, t.reply_count, t.category_id,
                 u.username, u.display_name, u.hue, c.name AS category_name, c.color AS category_color, c.slug AS category_slug
          FROM #{from_sql} JOIN users u ON u.id = p.user_id JOIN categories c ON c.id = t.category_id
          WHERE #{where_sql} ORDER BY #{order} LIMIT ? OFFSET ?
          """,
          params ++ [per_page, (page - 1) * per_page]
        )

      results =
        Enum.map(list, fn r ->
          title_html =
            if is_binary(r["tsnip"]) and r["tsnip"] != "" do
              mark_snippet(r["tsnip"])
            else
              Markdown.e(r["title"])
            end

          snippet_html =
            if is_binary(r["snip"]) do
              mark_snippet(r["snip"])
            else
              Markdown.e(String.slice(Markdown.plain_text(r["body"]), 0, 220))
            end

          %{
            "postId" => Format.to_int(r["post_id"]),
            "threadId" => Format.to_int(r["thread_id"]),
            "number" => Format.to_int(r["number"]),
            "titleHtml" => title_html,
            "snippetHtml" => snippet_html,
            "createdAt" => Format.to_int(r["created_at"]),
            "score" => Format.to_int(r["score"]),
            "solved" => r["solved_post_id"] != nil,
            "isSolution" => Format.to_int(r["solved_post_id"] || 0) == Format.to_int(r["post_id"]),
            "replies" => Format.to_int(r["reply_count"]),
            "author" => %{
              "username" => to_string(r["username"]),
              "name" => to_string(r["display_name"]),
              "hue" => Format.to_int(r["hue"])
            },
            "category" => %{
              "name" => to_string(r["category_name"]),
              "color" => to_string(r["category_color"]),
              "slug" => to_string(r["category_slug"])
            }
          }
        end)

      took_ms = Float.round((System.monotonic_time(:microsecond) - t0) / 1000.0, 1)
      %{"results" => results, "total" => total, "parsed" => parsed, "tookMs" => took_ms}
    end
  end

  def mark_snippet(s) do
    s
    |> Markdown.e()
    |> String.replace(<<1>>, "<mark>")
    |> String.replace(<<2>>, "</mark>")
  end

  def quick_suggest(q, visible_category_ids) do
    q = String.trim(to_string(q))

    if String.length(q) < 2 do
      %{"threads" => [], "users" => [], "tags" => []}
    else
      visible = if visible_category_ids == [], do: [-1], else: visible_category_ids

      words =
        Regex.replace(~r/[^\p{L}\p{N}_\s]/u, q, " ")
        |> String.split(~r/\s+/, trim: true)

      threads =
        case words do
          [] ->
            []

          list ->
            init_words = Enum.drop(list, -1)
            last_word = List.last(list)
            prefix_part = Enum.map_join(init_words, " ", &"\"#{&1}\"")
            match_expr = String.trim("#{prefix_part} \"#{last_word}\"*")

            Db.rows(
              """
              SELECT s.thread_id, highlight(search_index, 0, char(1), char(2)) AS h, t.reply_count, t.solved_post_id
              FROM search_index s JOIN threads t ON t.id = s.thread_id
              WHERE search_index MATCH ? AND s.kind = 'thread' AND t.deleted_at IS NULL AND t.category_id IN (#{Db.marks(visible)})
              ORDER BY bm25(search_index, 6.0, 1.0) LIMIT 6
              """,
              ["title : (#{match_expr})" | visible]
            )
            |> Enum.map(fn r ->
              %{
                "id" => Format.to_int(r["thread_id"]),
                "titleHtml" => mark_snippet(r["h"] || ""),
                "replies" => Format.to_int(r["reply_count"]),
                "solved" => r["solved_post_id"] != nil
              }
            end)
        end

      plain = q |> String.trim_leading("@") |> String.trim_leading("#")

      tags =
        Db.rows(
          "SELECT g.name, COUNT(tt.thread_id) AS n FROM tags g LEFT JOIN thread_tags tt ON tt.tag_id = g.id WHERE g.name LIKE ? GROUP BY g.id ORDER BY n DESC LIMIT 4",
          [String.downcase(plain) <> "%"]
        )
        |> Enum.map(fn t -> %{"name" => to_string(t["name"]), "count" => Format.to_int(t["n"])} end)

      %{
        "threads" => threads,
        "users" => Users.suggest_users(plain, 3),
        "tags" => tags
      }
    end
  end

  def similar_threads(title, visible_category_ids, limit \\ 5) do
    stop = MapSet.new(~w(what when with from that this have does there about should would which your))
    visible = if visible_category_ids == [], do: [-1], else: visible_category_ids

    words =
      Regex.replace(~r/[^\p{L}\p{N}\s]/u, to_string(title), " ")
      |> String.downcase()
      |> String.split(~r/\s+/, trim: true)
      |> Enum.filter(fn w -> String.length(w) > 3 and not MapSet.member?(stop, w) end)
      |> Enum.take(8)

    if words == [] do
      []
    else
      match_expr = "title : (" <> Enum.map_join(words, " OR ", &"\"#{&1}\"") <> ")"

      Db.rows(
        """
        SELECT s.thread_id, t.title, t.reply_count, t.solved_post_id FROM search_index s JOIN threads t ON t.id = s.thread_id
        WHERE search_index MATCH ? AND s.kind = 'thread' AND t.deleted_at IS NULL AND t.category_id IN (#{Db.marks(visible)})
        ORDER BY bm25(search_index, 6.0, 1.0) LIMIT ?
        """,
        [match_expr | visible] ++ [limit]
      )
      |> Enum.map(fn r ->
        %{
          "id" => Format.to_int(r["thread_id"]),
          "title" => to_string(r["title"]),
          "replies" => Format.to_int(r["reply_count"]),
          "solved" => r["solved_post_id"] != nil
        }
      end)
    end
  end
end
