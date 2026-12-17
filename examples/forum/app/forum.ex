defmodule Forum.App.Forum do
  @moduledoc """
  Categories, threads, posts, votes, reactions, bookmarks, subscriptions, solutions,
  polls, read tracking, view counting, revision diffs, tags, stats, and profile feeds.
  """

  alias Forum.App.{Db, Format, Markdown, Moderation, Notify, Search, Users}

  @posts_per_page 15
  @threads_per_page 20
  @reactions ["👍", "❤️", "😄", "🎉", "🤔", "🚀", "👀"]
  @edit_grace_seconds 300

  def posts_per_page, do: @posts_per_page
  def threads_per_page, do: @threads_per_page
  def reactions, do: @reactions

  # --- Categories ---

  def can_see_category(user, cat) do
    Format.to_int(cat["staff_only"]) == 0 or Users.staff?(user)
  end

  def visible_category_ids(user) do
    sql = if Users.staff?(user), do: "SELECT id FROM categories", else: "SELECT id FROM categories WHERE staff_only = 0"
    Db.rows(sql) |> Enum.map(&Format.to_int(&1["id"]))
  end

  def category_view(c) do
    %{
      "id" => Format.to_int(c["id"]),
      "parentId" => if(c["parent_id"] != nil, do: Format.to_int(c["parent_id"]), else: nil),
      "slug" => to_string(c["slug"]),
      "name" => to_string(c["name"]),
      "description" => to_string(c["description"] || ""),
      "color" => to_string(c["color"]),
      "minTrust" => Format.to_int(c["min_trust_to_post"]),
      "staffOnly" => Format.to_int(c["staff_only"]) == 1,
      "qa" => Format.to_int(c["qa"]) == 1,
      "threadCount" => Format.to_int(c["thread_count"]),
      "postCount" => Format.to_int(c["post_count"])
    }
  end

  def category_tree(user) do
    all =
      Db.rows("SELECT * FROM categories ORDER BY position, name")
      |> Enum.filter(&can_see_category(user, &1))

    latest =
      Db.rows("""
      SELECT t.id, t.title, t.category_id, t.last_post_at, u.username, u.display_name, u.hue
      FROM threads t JOIN users u ON u.id = t.last_post_user_id
      WHERE t.deleted_at IS NULL AND t.id IN (
        SELECT (SELECT id FROM threads WHERE category_id = c.id AND deleted_at IS NULL ORDER BY last_post_at DESC LIMIT 1)
        FROM categories c
      )
      """)
      |> Map.new(fn t ->
        {Format.to_int(t["category_id"]),
         %{
           "id" => Format.to_int(t["id"]),
           "title" => to_string(t["title"]),
           "at" => Format.to_int(t["last_post_at"]),
           "user" => user_ref(t["username"], t["display_name"], t["hue"])
         }}
      end)

    views =
      Enum.map(all, fn c ->
        v = category_view(c)
        v |> Map.put("latest", Map.get(latest, v["id"])) |> Map.put("children", [])
      end)

    children_by_parent =
      Enum.reduce(views, %{}, fn v, acc ->
        case v["parentId"] do
          nil -> acc
          pid -> Map.update(acc, pid, [v], &(&1 ++ [v]))
        end
      end)

    views
    |> Enum.filter(&is_nil(&1["parentId"]))
    |> Enum.map(fn parent ->
      kids = Map.get(children_by_parent, parent["id"], [])

      Enum.reduce(kids, Map.put(parent, "children", kids), fn ch, acc ->
        acc =
          acc
          |> Map.update!("threadCount", &(&1 + ch["threadCount"]))
          |> Map.update!("postCount", &(&1 + ch["postCount"]))

        if ch["latest"] != nil and (is_nil(acc["latest"]) or ch["latest"]["at"] > acc["latest"]["at"]) do
          Map.put(acc, "latest", ch["latest"])
        else
          acc
        end
      end)
    end)
  end

  def category_by_slug(slug) do
    case Db.row("SELECT * FROM categories WHERE slug = ?", [to_string(slug)]) do
      nil -> nil
      c -> category_view(c)
    end
  end

  def postable_categories(user) do
    trust = Format.to_int(user["trust_level"])

    Enum.flat_map(category_tree(user), fn parent ->
      p_entry = %{
        "id" => parent["id"],
        "label" => parent["name"],
        "allowed" => trust >= parent["minTrust"],
        "minTrust" => parent["minTrust"],
        "qa" => parent["qa"],
        "color" => parent["color"]
      }

      child_entries =
        Enum.map(parent["children"], fn ch ->
          %{
            "id" => ch["id"],
            "label" => "#{parent["name"]} › #{ch["name"]}",
            "allowed" => trust >= ch["minTrust"],
            "minTrust" => ch["minTrust"],
            "qa" => ch["qa"],
            "color" => ch["color"]
          }
        end)

      [p_entry | child_entries]
    end)
  end

  # --- Threads ---

  def user_ref(username, name, hue) do
    %{"username" => to_string(username), "name" => to_string(name), "hue" => Format.to_int(hue)}
  end

  def thread_feed(viewer, opts \\ %{}) do
    sort = Map.get(opts, :sort, Map.get(opts, "sort", "hot"))
    page = max(1, Format.to_int(Map.get(opts, :page, Map.get(opts, "page", 1))))
    per_page = Format.to_int(Map.get(opts, :perPage, Map.get(opts, "perPage", @threads_per_page)))
    visible = visible_category_ids(viewer)
    visible = if visible == [], do: [-1], else: visible

    where = ["t.deleted_at IS NULL", "t.category_id IN (#{Db.marks(visible)})"]
    params = visible

    {where, params} =
      if not Users.staff?(viewer) do
        vid = if viewer, do: Format.to_int(viewer["id"]), else: 0
        {where ++ ["(t.first_post_id NOT IN (SELECT id FROM posts WHERE hidden_reason IS NOT NULL) OR t.user_id = ?)"], params ++ [vid]}
      else
        {where, params}
      end

    cat_ids = Map.get(opts, :categoryIds, Map.get(opts, "categoryIds", []))

    {where, params} =
      if is_list(cat_ids) and cat_ids != [] do
        {where ++ ["t.category_id IN (#{Db.marks(cat_ids)})"], params ++ cat_ids}
      else
        {where, params}
      end

    tag = Map.get(opts, :tag, Map.get(opts, "tag", ""))

    {where, params} =
      if is_binary(tag) and tag != "" do
        {where ++ ["t.id IN (SELECT tt.thread_id FROM thread_tags tt JOIN tags g ON g.id = tt.tag_id WHERE g.name = ?)"], params ++ [tag]}
      else
        {where, params}
      end

    author_id = Map.get(opts, :authorId, Map.get(opts, "authorId"))

    {where, params} =
      if author_id != nil and Format.to_int(author_id) > 0 do
        {where ++ ["t.user_id = ?"], params ++ [Format.to_int(author_id)]}
      else
        {where, params}
      end

    filter = Map.get(opts, :filter, Map.get(opts, "filter", ""))

    {where, params} =
      cond do
        filter == "unanswered" ->
          {where ++ ["t.reply_count = 0 AND t.locked = 0"], params}

        filter == "solved" ->
          {where ++ ["t.solved_post_id IS NOT NULL"], params}

        filter == "unsolved" ->
          {where ++ ["t.solved_post_id IS NULL AND t.category_id IN (SELECT id FROM categories WHERE qa = 1)"], params}

        filter == "following" and viewer != nil ->
          {where ++ ["t.id IN (SELECT thread_id FROM subscriptions WHERE user_id = ? AND level IN ('watching', 'tracking'))"], params ++ [Format.to_int(viewer["id"])]}

        filter == "unread" and viewer != nil ->
          {where ++ ["t.id IN (SELECT r.thread_id FROM thread_reads r WHERE r.user_id = ? AND r.last_number < t.reply_count + 1)"], params ++ [Format.to_int(viewer["id"])]}

        true ->
          {where, params}
      end

    since = Map.get(opts, :since, Map.get(opts, "since"))

    {where, params} =
      if sort == "top" and since != nil do
        {where ++ ["t.created_at >= ?"], params ++ [Format.to_int(since)]}
      else
        {where, params}
      end

    pin_first = if Map.get(opts, :pinFirst, Map.get(opts, "pinFirst", true)), do: "t.pinned DESC, ", else: ""

    order =
      case sort do
        "new" -> "t.created_at DESC"
        "active" -> "t.last_post_at DESC"
        "top" -> "t.score DESC, t.reply_count DESC"
        "views" -> "t.view_count DESC"
        _ -> "t.hot DESC"
      end

    where_sql = Enum.join(where, " AND ")
    total = Db.val("SELECT COUNT(*) FROM threads t WHERE #{where_sql}", params) |> Format.to_int()

    list =
      Db.rows(
        """
        SELECT t.*, a.username AS a_username, a.display_name AS a_name, a.hue AS a_hue,
               l.username AS l_username, l.display_name AS l_name, l.hue AS l_hue,
               c.name AS c_name, c.slug AS c_slug, c.color AS c_color, c.qa AS c_qa,
               (SELECT body FROM posts WHERE id = t.first_post_id) AS first_body,
               (SELECT 1 FROM polls WHERE thread_id = t.id) AS has_poll
        FROM threads t
        JOIN users a ON a.id = t.user_id JOIN users l ON l.id = t.last_post_user_id JOIN categories c ON c.id = t.category_id
        WHERE #{where_sql} ORDER BY #{pin_first}#{order}, t.id DESC LIMIT ? OFFSET ?
        """,
        params ++ [per_page, (page - 1) * per_page]
      )

    pages = max(1, ceil(total / max(1, per_page)))
    %{"threads" => decorate_threads(list, viewer), "total" => total, "pages" => pages}
  end

  def decorate_threads([], _viewer), do: []

  def decorate_threads(list, viewer) do
    ids = Enum.map(list, &Format.to_int(&1["id"]))
    in_marks = Db.marks(ids)

    tags =
      Db.rows("SELECT tt.thread_id, g.name FROM thread_tags tt JOIN tags g ON g.id = tt.tag_id WHERE tt.thread_id IN (#{in_marks}) ORDER BY g.name", ids)
      |> Enum.reduce(%{}, fn r, acc ->
        Map.update(acc, Format.to_int(r["thread_id"]), [to_string(r["name"])], &(&1 ++ [to_string(r["name"])]))
      end)

    participants =
      Db.rows(
        """
        SELECT p.thread_id, u.username, u.display_name, u.hue, COUNT(*) AS n FROM posts p JOIN users u ON u.id = p.user_id
        WHERE p.thread_id IN (#{in_marks}) AND p.deleted_at IS NULL GROUP BY p.thread_id, u.id ORDER BY n DESC
        """,
        ids
      )
      |> Enum.reduce(%{}, fn r, acc ->
        tid = Format.to_int(r["thread_id"])
        cur = Map.get(acc, tid, [])

        if length(cur) < 5 do
          Map.put(acc, tid, cur ++ [user_ref(r["username"], r["display_name"], r["hue"])])
        else
          acc
        end
      end)

    reads =
      if viewer != nil do
        Db.rows("SELECT thread_id, last_number FROM thread_reads WHERE user_id = ? AND thread_id IN (#{in_marks})", [Format.to_int(viewer["id"]) | ids])
        |> Map.new(fn r -> {Format.to_int(r["thread_id"]), Format.to_int(r["last_number"])} end)
      else
        %{}
      end

    Enum.map(list, fn t ->
      id = Format.to_int(t["id"])
      posts_total = Format.to_int(t["reply_count"]) + 1
      read_pos = Map.get(reads, id)

      %{
        "id" => id,
        "title" => to_string(t["title"]),
        "excerpt" => Markdown.excerpt(t["first_body"] || "", 160),
        "createdAt" => Format.to_int(t["created_at"]),
        "lastPostAt" => Format.to_int(t["last_post_at"]),
        "replies" => Format.to_int(t["reply_count"]),
        "views" => Format.to_int(t["view_count"]),
        "score" => Format.to_int(t["score"]),
        "pinned" => Format.to_int(t["pinned"]) == 1,
        "locked" => Format.to_int(t["locked"]) == 1,
        "solved" => t["solved_post_id"] != nil,
        "hasPoll" => t["has_poll"] != nil,
        "qa" => Format.to_int(t["c_qa"]) == 1,
        "author" => user_ref(t["a_username"], t["a_name"], t["a_hue"]),
        "lastPoster" => user_ref(t["l_username"], t["l_name"], t["l_hue"]),
        "category" => %{
          "id" => Format.to_int(t["category_id"]),
          "name" => to_string(t["c_name"]),
          "slug" => to_string(t["c_slug"]),
          "color" => to_string(t["c_color"])
        },
        "tags" => Map.get(tags, id, []),
        "participants" => Map.get(participants, id, []),
        "unread" => if(is_nil(viewer) or is_nil(read_pos), do: nil, else: max(0, posts_total - read_pos)),
        "lastRead" => read_pos || 0
      }
    end)
  end

  def thread_row(id) do
    Db.row("SELECT * FROM threads WHERE id = ?", [Format.to_int(id)])
  end

  def thread_view(id, viewer) do
    tid = Format.to_int(id)

    t =
      Db.row(
        """
        SELECT t.*, c.name AS c_name, c.slug AS c_slug, c.color AS c_color, c.qa AS c_qa, c.staff_only, c.parent_id AS c_parent,
               (SELECT name FROM categories WHERE id = c.parent_id) AS c_parent_name,
               (SELECT slug FROM categories WHERE id = c.parent_id) AS c_parent_slug,
               u.username, u.display_name, u.hue
        FROM threads t JOIN categories c ON c.id = t.category_id JOIN users u ON u.id = t.user_id WHERE t.id = ?
        """,
        [tid]
      )

    if is_nil(t) or (t["deleted_at"] != nil and not Users.staff?(viewer)) or (Format.to_int(t["staff_only"]) == 1 and not Users.staff?(viewer)) do
      nil
    else
      sub = if viewer, do: Db.val("SELECT level FROM subscriptions WHERE user_id = ? AND thread_id = ?", [Format.to_int(viewer["id"]), tid]), else: nil
      last_read = if viewer, do: (Db.val("SELECT last_number FROM thread_reads WHERE user_id = ? AND thread_id = ?", [Format.to_int(viewer["id"]), tid]) || 0) |> Format.to_int(), else: 0
      poll = Db.row("SELECT * FROM polls WHERE thread_id = ?", [tid])
      post_count = (Db.val("SELECT MAX(number) FROM posts WHERE thread_id = ?", [tid]) || 0) |> Format.to_int()
      tags = Db.rows("SELECT g.name FROM thread_tags tt JOIN tags g ON g.id = tt.tag_id WHERE tt.thread_id = ? ORDER BY g.name", [tid]) |> Enum.map(&to_string(&1["name"]))

      %{
        "id" => tid,
        "title" => to_string(t["title"]),
        "createdAt" => Format.to_int(t["created_at"]),
        "lastPostAt" => Format.to_int(t["last_post_at"]),
        "replies" => Format.to_int(t["reply_count"]),
        "views" => Format.to_int(t["view_count"]),
        "score" => Format.to_int(t["score"]),
        "pinned" => Format.to_int(t["pinned"]) == 1,
        "locked" => Format.to_int(t["locked"]) == 1,
        "deleted" => t["deleted_at"] != nil,
        "solvedPostId" => if(t["solved_post_id"] != nil, do: Format.to_int(t["solved_post_id"]), else: nil),
        "firstPostId" => Format.to_int(t["first_post_id"]),
        "maxNumber" => post_count,
        "pages" => max(1, ceil(post_count / @posts_per_page)),
        "qa" => Format.to_int(t["c_qa"]) == 1,
        "author" => user_ref(t["username"], t["display_name"], t["hue"]),
        "authorId" => Format.to_int(t["user_id"]),
        "category" => %{
          "id" => Format.to_int(t["category_id"]),
          "name" => to_string(t["c_name"]),
          "slug" => to_string(t["c_slug"]),
          "color" => to_string(t["c_color"])
        },
        "parentCategory" => if(t["c_parent"] != nil, do: %{"name" => to_string(t["c_parent_name"]), "slug" => to_string(t["c_parent_slug"])}, else: nil),
        "tags" => tags,
        "subscription" => sub || "normal",
        "lastRead" => last_read,
        "pollId" => if(poll != nil, do: Format.to_int(poll["id"]), else: nil),
        "canModerate" => Users.staff?(viewer),
        "isAuthor" => viewer != nil and Format.to_int(viewer["id"]) == Format.to_int(t["user_id"])
      }
    end
  end

  def thread_posts(thread, page, viewer) do
    page = max(1, Format.to_int(page))
    from_n = (page - 1) * @posts_per_page + 1
    to_n = page * @posts_per_page

    list =
      Db.rows(
        """
        SELECT p.*, u.username, u.display_name, u.hue, u.role, u.trust_level, u.reputation, u.post_count, u.created_at AS u_created, u.suspended_until,
               rp.number AS rp_number, ru.username AS rp_username,
               (SELECT COUNT(*) FROM posts c WHERE c.reply_to_id = p.id AND c.deleted_at IS NULL) AS reply_children,
               (SELECT GROUP_CONCAT(badge) FROM user_badges b WHERE b.user_id = u.id AND badge IN ('great-answer', 'regular', 'solver')) AS flair
        FROM posts p JOIN users u ON u.id = p.user_id
        LEFT JOIN posts rp ON rp.id = p.reply_to_id LEFT JOIN users ru ON ru.id = rp.user_id
        WHERE p.thread_id = ? AND p.number BETWEEN ? AND ? ORDER BY p.number
        """,
        [thread["id"], from_n, to_n]
      )

    decorate_posts(list, viewer, thread)
  end

  def decorate_posts([], _viewer, _thread), do: []

  def decorate_posts(list, viewer, thread) do
    ids = Enum.map(list, &Format.to_int(&1["id"]))
    in_marks = Db.marks(ids)

    reactions_map =
      Db.rows("SELECT post_id, emoji, COUNT(*) AS n, GROUP_CONCAT(u.username, ', ') AS who FROM reactions r JOIN users u ON u.id = r.user_id WHERE post_id IN (#{in_marks}) GROUP BY post_id, emoji", ids)
      |> Enum.reduce(%{}, fn r, acc ->
        pid = Format.to_int(r["post_id"])
        entry = %{"n" => Format.to_int(r["n"]), "who" => to_string(r["who"] || "")}
        Map.update(acc, pid, %{r["emoji"] => entry}, &Map.put(&1, r["emoji"], entry))
      end)

    {my_votes, my_reactions, my_bookmarks} =
      if viewer != nil do
        args = [Format.to_int(viewer["id"]) | ids]

        mv =
          Db.rows("SELECT post_id, value FROM votes WHERE user_id = ? AND post_id IN (#{in_marks})", args)
          |> Map.new(fn r -> {Format.to_int(r["post_id"]), Format.to_int(r["value"])} end)

        mr =
          Db.rows("SELECT post_id, emoji FROM reactions WHERE user_id = ? AND post_id IN (#{in_marks})", args)
          |> Enum.reduce(%{}, fn r, acc ->
            Map.update(acc, Format.to_int(r["post_id"]), [r["emoji"]], &(&1 ++ [r["emoji"]]))
          end)

        mb =
          Db.rows("SELECT post_id FROM bookmarks WHERE user_id = ? AND post_id IN (#{in_marks})", args)
          |> Enum.map(&Format.to_int(&1["post_id"]))
          |> MapSet.new()

        {mv, mr, mb}
      else
        {%{}, %{}, MapSet.new()}
      end

    staff = Users.staff?(viewer)
    now = Db.now()

    Enum.map(list, fn p ->
      id = Format.to_int(p["id"])
      uid = Format.to_int(p["user_id"])
      own = viewer != nil and Format.to_int(viewer["id"]) == uid
      deleted = p["deleted_at"] != nil
      hidden = p["hidden_reason"] != nil

      post_rx = Map.get(reactions_map, id, %{})
      mine_rx = Map.get(my_reactions, id, [])

      rx =
        Enum.flat_map(@reactions, fn emoji ->
          case Map.get(post_rx, emoji) do
            nil -> []
            info -> [%{"emoji" => emoji, "n" => info["n"], "who" => info["who"], "mine" => emoji in mine_rx}]
          end
        end)

      can_see = (not deleted and not hidden) or staff or (own and not deleted)
      flair = if is_binary(p["flair"]) and p["flair"] != "", do: String.split(p["flair"], ",", trim: true), else: []

      %{
        "id" => id,
        "number" => Format.to_int(p["number"]),
        "threadId" => Format.to_int(p["thread_id"]),
        "html" => if(can_see, do: to_string(p["html"]), else: ""),
        "body" => if((own or staff) and not deleted, do: to_string(p["body"]), else: ""),
        "createdAt" => Format.to_int(p["created_at"]),
        "editedAt" => if(p["edited_at"] != nil, do: Format.to_int(p["edited_at"]), else: nil),
        "editCount" => Format.to_int(p["edit_count"]),
        "score" => Format.to_int(p["score"]),
        "myVote" => Map.get(my_votes, id, 0),
        "reactions" => rx,
        "bookmarked" => MapSet.member?(my_bookmarks, id),
        "replyTo" =>
          if(p["reply_to_id"] != nil,
            do: %{
              "id" => Format.to_int(p["reply_to_id"]),
              "number" => Format.to_int(p["rp_number"]),
              "username" => to_string(p["rp_username"])
            },
            else: nil
          ),
        "replyChildren" => Format.to_int(p["reply_children"]),
        "deleted" => deleted,
        "hiddenReason" => p["hidden_reason"],
        "isSolution" => thread["solvedPostId"] == id,
        "isFirst" => Format.to_int(p["number"]) == 1,
        "own" => own,
        "author" => %{
          "id" => uid,
          "username" => to_string(p["username"]),
          "name" => to_string(p["display_name"]),
          "hue" => Format.to_int(p["hue"]),
          "role" => to_string(p["role"]),
          "trust" => Format.to_int(p["trust_level"]),
          "reputation" => Format.to_int(p["reputation"]),
          "postCount" => Format.to_int(p["post_count"]),
          "joinedAt" => Format.to_int(p["u_created"]),
          "suspended" => Format.to_int(p["suspended_until"]) > now,
          "flair" => flair,
          "isOp" => uid == thread["authorId"]
        }
      }
    end)
  end

  def post_location(post_id) do
    case Db.row("SELECT thread_id, number FROM posts WHERE id = ?", [Format.to_int(post_id)]) do
      nil ->
        nil

      p ->
        num = Format.to_int(p["number"])
        %{"threadId" => Format.to_int(p["thread_id"]), "number" => num, "page" => ceil(num / @posts_per_page)}
    end
  end

  def normalize_tags(tags) do
    clean =
      tags
      |> Enum.map(fn t ->
        t
        |> to_string()
        |> String.trim()
        |> String.downcase()
        |> then(&Regex.replace(~r/[^a-z0-9+#.-]+/, &1, "-"))
        |> String.trim("-")
      end)
      |> Enum.filter(fn t -> t != "" and byte_size(t) <= 24 end)
      |> Enum.uniq()

    if length(clean) > 5 do
      Users.fail("Use at most 5 tags.")
    end

    clean
  end

  def set_thread_tags(thread_id, tags) do
    tid = Format.to_int(thread_id)
    Db.run("DELETE FROM thread_tags WHERE thread_id = ?", [tid])

    Enum.each(tags, fn name ->
      Db.run("INSERT OR IGNORE INTO tags (name) VALUES (?)", [name])
      Db.run("INSERT OR IGNORE INTO thread_tags (thread_id, tag_id) SELECT ?, id FROM tags WHERE name = ?", [tid, name])
    end)

    :ok
  end

  def create_thread(user, category_id, title, body, tags \\ [], poll \\ nil, at \\ nil) do
    title = title |> to_string() |> then(&Regex.replace(~r/\s+/, &1, " ")) |> String.trim()
    cat = Db.row("SELECT * FROM categories WHERE id = ?", [Format.to_int(category_id)]) || Users.fail("Pick a category.")
    tags = normalize_tags(tags)
    seeding = at != nil

    if not seeding do
      Moderation.assert_can_post(user, "thread", body, cat)
    end

    if String.length(title) < 10 or String.length(title) > 120 do
      Users.fail("Titles are 10 to 120 characters.")
    end

    if not seeding and Regex.match?(~r/[A-Z]{12,}/, title) and String.upcase(title) == title do
      Users.fail("Please don't write titles in all caps.")
    end

    if poll != nil and not seeding and Format.to_int(user["trust_level"]) < 1 do
      Users.fail("Polls unlock at trust level 1 (after 3 posts).")
    end

    at = at || Db.now()
    uid = Format.to_int(user["id"])

    Db.tx(fn ->
      thread_id =
        Db.run(
          "INSERT INTO threads (category_id, user_id, title, created_at, last_post_at, last_post_user_id) VALUES (?, ?, ?, ?, ?, ?)",
          [cat["id"], uid, title, at, at, uid]
        )

      post_id = insert_post(user, thread_id, 1, body, nil, at)
      Db.run("UPDATE threads SET first_post_id = ?, last_post_id = ? WHERE id = ?", [post_id, post_id, thread_id])
      set_thread_tags(thread_id, tags)
      if poll != nil, do: create_poll(thread_id, poll, at)
      Db.run("UPDATE categories SET thread_count = thread_count + 1, post_count = post_count + 1 WHERE id = ?", [cat["id"]])
      Db.run("UPDATE users SET thread_count = thread_count + 1, post_count = post_count + 1 WHERE id = ?", [uid])
      Db.run("INSERT OR REPLACE INTO subscriptions (user_id, thread_id, level) VALUES (?, ?, 'watching')", [uid, thread_id])
      Db.run("INSERT OR REPLACE INTO thread_reads (user_id, thread_id, last_number) VALUES (?, ?, 1)", [uid, thread_id])
      Search.index_post(post_id)
      thread = thread_row(thread_id)
      Notify.notify_new_post(Db.row("SELECT * FROM posts WHERE id = ?", [post_id]), thread, Markdown.analyze_markdown(body), at)
      recompute_hot(thread_id)
      Users.settle_user(uid)
      %{"threadId" => thread_id, "postId" => post_id}
    end)
  end

  def insert_post(user, thread_id, number, body, reply_to_id, at) do
    Db.run(
      "INSERT INTO posts (thread_id, user_id, reply_to_id, number, body, html, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
      [thread_id, Format.to_int(user["id"]), reply_to_id, number, body, Markdown.render_markdown(body), at]
    )
  end

  def create_post(user, thread_id, body, reply_to_id \\ nil, at \\ nil) do
    tid = Format.to_int(thread_id)
    thread = thread_row(tid) || Users.fail("That thread no longer exists.", 404)
    cat = Db.row("SELECT * FROM categories WHERE id = ?", [thread["category_id"]])
    seeding = at != nil

    if thread["deleted_at"] != nil do
      Users.fail("That thread was deleted.")
    end

    if Format.to_int(thread["locked"]) == 1 and not Users.staff?(user) do
      Users.fail("This thread is locked: only moderators can reply.")
    end

    if not seeding do
      Moderation.assert_can_post(user, "post", body, cat)
    end

    reply_to_id =
      if reply_to_id != nil and Db.val("SELECT 1 FROM posts WHERE id = ? AND thread_id = ?", [reply_to_id, tid]) != nil do
        reply_to_id
      else
        nil
      end

    at = at || Db.now()
    uid = Format.to_int(user["id"])

    Db.tx(fn ->
      number = ((Db.val("SELECT MAX(number) FROM posts WHERE thread_id = ?", [tid]) || 0) |> Format.to_int()) + 1
      post_id = insert_post(user, tid, number, body, reply_to_id, at)
      Db.run("UPDATE threads SET reply_count = reply_count + 1, last_post_at = ?, last_post_user_id = ?, last_post_id = ? WHERE id = ?", [at, uid, post_id, tid])
      Db.run("UPDATE categories SET post_count = post_count + 1 WHERE id = ?", [thread["category_id"]])
      Db.run("UPDATE users SET post_count = post_count + 1 WHERE id = ?", [uid])
      Db.run("INSERT OR IGNORE INTO subscriptions (user_id, thread_id, level) VALUES (?, ?, 'tracking')", [uid, tid])

      Db.run(
        "INSERT INTO thread_reads (user_id, thread_id, last_number) VALUES (?, ?, ?) ON CONFLICT (user_id, thread_id) DO UPDATE SET last_number = MAX(last_number, excluded.last_number)",
        [uid, tid, number]
      )

      Search.index_post(post_id)
      Notify.notify_new_post(Db.row("SELECT * FROM posts WHERE id = ?", [post_id]), thread, Markdown.analyze_markdown(body), at)
      recompute_hot(tid)
      Users.settle_user(uid)
      %{"postId" => post_id, "number" => number, "page" => ceil(number / @posts_per_page)}
    end)
  end

  def can_edit_post(user, post, thread) do
    Users.staff?(user) or
      (Format.to_int(post["user_id"]) == Format.to_int(user["id"]) and is_nil(post["deleted_at"]) and
         Format.to_int(thread["locked"]) == 0 and not Users.suspended?(user))
  end

  def edit_post(user, post_id, body, reason \\ "") do
    pid = Format.to_int(post_id)
    post = Db.row("SELECT * FROM posts WHERE id = ?", [pid]) || Users.fail("Post not found.", 404)
    thread = thread_row(Format.to_int(post["thread_id"]))

    if not can_edit_post(user, post, thread) do
      Users.fail("You can't edit this post.", 403)
    end

    body = String.trim(to_string(body))

    if body == post["body"] do
      %{"html" => to_string(post["html"]), "editCount" => Format.to_int(post["edit_count"])}
    else
      Moderation.assert_body_ok(user, body)

      Db.tx(fn ->
        own = Format.to_int(post["user_id"]) == Format.to_int(user["id"])
        in_grace = own and is_nil(post["edited_at"]) and Db.now() - Format.to_int(post["created_at"]) < @edit_grace_seconds

        if not in_grace do
          Db.run(
            "INSERT INTO post_revisions (post_id, editor_id, body, reason, created_at) VALUES (?, ?, ?, ?, ?)",
            [pid, user["id"], post["body"], String.slice(String.trim(to_string(reason)), 0, 140), Db.now()]
          )
        end

        html = Markdown.render_markdown(body)

        Db.run(
          "UPDATE posts SET body = ?, html = ?, edited_at = ?, edit_count = edit_count + ? WHERE id = ?",
          [body, html, if(in_grace, do: nil, else: Db.now()), if(in_grace, do: 0, else: 1), pid]
        )

        Search.index_post(pid)

        if not own do
          Moderation.mod_log(Format.to_int(user["id"]), "edit_post", "post", pid, reason)
        end

        %{"html" => html, "editCount" => Format.to_int(post["edit_count"]) + if(in_grace, do: 0, else: 1)}
      end)
    end
  end

  def delete_post(user, post_id, reason \\ "") do
    pid = Format.to_int(post_id)
    post = Db.row("SELECT * FROM posts WHERE id = ?", [pid]) || Users.fail("Post not found.", 404)
    thread = thread_row(Format.to_int(post["thread_id"]))
    own = Format.to_int(post["user_id"]) == Format.to_int(user["id"])
    staff = Users.staff?(user)

    if not staff and not own do
      Users.fail("You can only delete your own posts.", 403)
    end

    cond do
      post["deleted_at"] != nil ->
        %{"ok" => true}

      Format.to_int(post["number"]) == 1 ->
        if not staff and Format.to_int(thread["reply_count"]) > 0 do
          Users.fail("A thread with replies can only be deleted by a moderator. Flag it if it needs to go.")
        end

        delete_thread(user, Format.to_int(thread["id"]), reason)

      true ->
        Db.tx(fn ->
          tid = Format.to_int(thread["id"])
          Db.run("UPDATE posts SET deleted_at = ?, deleted_by = ? WHERE id = ?", [Db.now(), user["id"], pid])
          Db.run("UPDATE threads SET reply_count = MAX(0, reply_count - 1) WHERE id = ?", [tid])
          Db.run("UPDATE users SET post_count = MAX(0, post_count - 1) WHERE id = ?", [post["user_id"]])

          if Format.to_int(thread["solved_post_id"] || 0) == pid do
            unaccept_solution(tid)
          end

          refresh_last_post(tid)
          Search.index_post(pid)

          if not own do
            Moderation.mod_log(Format.to_int(user["id"]), "delete_post", "post", pid, reason)

            Notify.notify(
              Format.to_int(post["user_id"]),
              "mod",
              Format.to_int(user["id"]),
              tid,
              pid,
              "A moderator deleted your post" <> if(reason != "", do: ": #{reason}", else: ".")
            )
          end
        end)

        %{"ok" => true}
    end
  end

  def restore_post(user, post_id) do
    if not Users.staff?(user) do
      Users.fail("Only moderators can restore posts.", 403)
    end

    pid = Format.to_int(post_id)
    post = Db.row("SELECT * FROM posts WHERE id = ?", [pid]) || Users.fail("Post not found.", 404)

    if post["deleted_at"] != nil do
      Db.tx(fn ->
        Db.run("UPDATE posts SET deleted_at = NULL, deleted_by = NULL WHERE id = ?", [pid])

        if Format.to_int(post["number"]) > 1 do
          Db.run("UPDATE threads SET reply_count = reply_count + 1 WHERE id = ?", [post["thread_id"]])
        end

        Db.run("UPDATE users SET post_count = post_count + 1 WHERE id = ?", [post["user_id"]])
        refresh_last_post(Format.to_int(post["thread_id"]))
        Search.index_post(pid)
        Moderation.mod_log(Format.to_int(user["id"]), "restore_post", "post", pid)
      end)
    end

    :ok
  end

  def delete_thread(user, thread_id, reason \\ "") do
    tid = Format.to_int(thread_id)
    thread = thread_row(tid) || Users.fail("Thread not found.", 404)

    Db.tx(fn ->
      Db.run("UPDATE threads SET deleted_at = ? WHERE id = ?", [Db.now(), tid])
      Db.run("UPDATE categories SET thread_count = MAX(0, thread_count - 1), post_count = MAX(0, post_count - ?) WHERE id = ?", [Format.to_int(thread["reply_count"]) + 1, thread["category_id"]])
      Db.run("UPDATE users SET thread_count = MAX(0, thread_count - 1) WHERE id = ?", [thread["user_id"]])
      Search.unindex_thread(tid)

      if Format.to_int(thread["user_id"]) != Format.to_int(user["id"]) do
        Moderation.mod_log(Format.to_int(user["id"]), "delete_thread", "thread", tid, if(reason != "", do: reason, else: thread["title"]))

        Notify.notify(
          Format.to_int(thread["user_id"]),
          "mod",
          Format.to_int(user["id"]),
          nil,
          nil,
          "A moderator deleted your thread \"#{thread["title"]}\"" <> if(reason != "", do: ": #{reason}", else: ".")
        )
      end
    end)

    %{"ok" => true, "redirect" => "/"}
  end

  def refresh_last_post(thread_id) do
    tid = Format.to_int(thread_id)

    case Db.row("SELECT id, user_id, created_at FROM posts WHERE thread_id = ? AND deleted_at IS NULL ORDER BY number DESC LIMIT 1", [tid]) do
      nil -> :ok
      last -> Db.run("UPDATE threads SET last_post_id = ?, last_post_user_id = ?, last_post_at = ? WHERE id = ?", [last["id"], last["user_id"], last["created_at"], tid])
    end

    :ok
  end

  def recompute_hot(thread_id) do
    tid = Format.to_int(thread_id)

    case thread_row(tid) do
      nil ->
        :ok

      t ->
        score = Format.to_int(t["score"])
        replies = Format.to_int(t["reply_count"])
        views = Format.to_int(t["view_count"])
        engagement = max(0, score) * 3 + replies * 2 + views / 25.0
        age = 0.4 * Format.to_int(t["created_at"]) + 0.6 * Format.to_int(t["last_post_at"])
        hot = :math.log10(max(1.0, 1.0 + engagement)) + (age - 1_700_000_000) / 45_000.0 - if(score < 0, do: 1.0, else: 0.0)
        Db.run("UPDATE threads SET hot = ? WHERE id = ?", [hot, tid])
        :ok
    end
  end

  # --- Votes, reactions, bookmarks, subscriptions ---

  def vote_post(user, post_id, value, at \\ nil) do
    value = max(-1, min(1, Format.to_int(value)))
    pid = Format.to_int(post_id)
    uid = Format.to_int(user["id"])
    post = Db.row("SELECT * FROM posts WHERE id = ?", [pid]) || Users.fail("Post not found.", 404)

    if post["deleted_at"] != nil do
      Users.fail("That post was deleted.")
    end

    if Format.to_int(post["user_id"]) == uid do
      Users.fail("You can't vote on your own post.")
    end

    if is_nil(at) and Users.suspended?(user) do
      Users.fail("Suspended accounts can't vote.", 403)
    end

    if value == -1 and is_nil(at) and Format.to_int(user["trust_level"]) < 2 do
      Users.fail("Down-votes unlock at trust level 2. Flag the post if it breaks the rules.")
    end

    Db.tx(fn ->
      old = (Db.val("SELECT value FROM votes WHERE post_id = ? AND user_id = ?", [pid, uid]) || 0) |> Format.to_int()

      if old == value do
        %{"score" => Format.to_int(post["score"]), "myVote" => value}
      else
        ts = at || Db.now()

        if value == 0 do
          Db.run("DELETE FROM votes WHERE post_id = ? AND user_id = ?", [pid, uid])
        else
          Db.run("INSERT OR REPLACE INTO votes (post_id, user_id, value, created_at) VALUES (?, ?, ?, ?)", [pid, uid, value, ts])
        end

        delta = value - old
        Db.run("UPDATE posts SET score = score + ? WHERE id = ?", [delta, pid])

        if Format.to_int(post["number"]) == 1 do
          Db.run("UPDATE threads SET score = score + ? WHERE id = ?", [delta, post["thread_id"]])
        end

        author = Format.to_int(post["user_id"])

        cond do
          old == 1 ->
            Users.add_reputation(author, -10, "upvote removed", pid, uid, ts)

          old == -1 ->
            Users.add_reputation(author, 2, "downvote removed", pid, uid, ts)
            Users.add_reputation(uid, 1, "downvote cast removed", pid, nil, ts)

          true ->
            :ok
        end

        cond do
          value == 1 ->
            Users.add_reputation(author, 10, "upvote", pid, uid, ts)

          value == -1 ->
            Users.add_reputation(author, -2, "downvote", pid, uid, ts)
            Users.add_reputation(uid, -1, "downvote cast", pid, nil, ts)

          true ->
            :ok
        end

        recompute_hot(Format.to_int(post["thread_id"]))
        Users.settle_user(author)
        %{"score" => Format.to_int(post["score"]) + delta, "myVote" => value}
      end
    end)
  end

  def toggle_reaction(user, post_id, emoji, at \\ nil) do
    if emoji not in @reactions do
      Users.fail("Unknown reaction.")
    end

    pid = Format.to_int(post_id)
    uid = Format.to_int(user["id"])
    post = Db.row("SELECT * FROM posts WHERE id = ?", [pid]) || Users.fail("Post not found.", 404)

    Db.tx(fn ->
      had = Db.val("SELECT 1 FROM reactions WHERE post_id = ? AND user_id = ? AND emoji = ?", [pid, uid, emoji]) != nil

      if had do
        Db.run("DELETE FROM reactions WHERE post_id = ? AND user_id = ? AND emoji = ?", [pid, uid, emoji])
      else
        if (Db.val("SELECT COUNT(*) FROM reactions WHERE post_id = ? AND user_id = ?", [pid, uid]) |> Format.to_int()) >= 3 do
          Users.fail("Up to 3 reactions per post.")
        end

        Db.run("INSERT INTO reactions (post_id, user_id, emoji, created_at) VALUES (?, ?, ?, ?)", [pid, uid, emoji, at || Db.now()])
        Notify.notify_reaction(Format.to_int(post["user_id"]), uid, Format.to_int(post["thread_id"]), pid, emoji)
        Users.award_badges(Format.to_int(post["user_id"]))
      end
    end)

    post_reactions(pid, uid)
  end

  def post_reactions(post_id, viewer_id) do
    pid = Format.to_int(post_id)
    mine = Db.rows("SELECT emoji FROM reactions WHERE post_id = ? AND user_id = ?", [pid, Format.to_int(viewer_id)]) |> Enum.map(& &1["emoji"])

    counts =
      Db.rows("SELECT emoji, COUNT(*) AS n, GROUP_CONCAT(u.username, ', ') AS who FROM reactions r JOIN users u ON u.id = r.user_id WHERE post_id = ? GROUP BY emoji", [pid])
      |> Map.new(&{&1["emoji"], &1})

    Enum.flat_map(@reactions, fn e ->
      case Map.get(counts, e) do
        nil -> []
        r -> [%{"emoji" => e, "n" => Format.to_int(r["n"]), "who" => to_string(r["who"] || ""), "mine" => e in mine}]
      end
    end)
  end

  def toggle_bookmark(user, post_id, note \\ "") do
    pid = Format.to_int(post_id)
    uid = Format.to_int(user["id"])

    if Db.val("SELECT 1 FROM posts WHERE id = ?", [pid]) == nil do
      Users.fail("Post not found.", 404)
    end

    if Db.val("SELECT 1 FROM bookmarks WHERE user_id = ? AND post_id = ?", [uid, pid]) != nil do
      Db.run("DELETE FROM bookmarks WHERE user_id = ? AND post_id = ?", [uid, pid])
      false
    else
      Db.run("INSERT INTO bookmarks (user_id, post_id, note, created_at) VALUES (?, ?, ?, ?)", [uid, pid, String.slice(to_string(note), 0, 200), Db.now()])
      true
    end
  end

  def user_bookmarks(user_id) do
    Db.rows(
      """
      SELECT b.*, p.thread_id, p.number, p.body, p.created_at AS posted_at, t.title, u.username, u.display_name, u.hue
      FROM bookmarks b JOIN posts p ON p.id = b.post_id JOIN threads t ON t.id = p.thread_id JOIN users u ON u.id = p.user_id
      WHERE b.user_id = ? AND p.deleted_at IS NULL AND t.deleted_at IS NULL ORDER BY b.created_at DESC
      """,
      [Format.to_int(user_id)]
    )
    |> Enum.map(fn b ->
      %{
        "postId" => Format.to_int(b["post_id"]),
        "threadId" => Format.to_int(b["thread_id"]),
        "title" => to_string(b["title"]),
        "number" => Format.to_int(b["number"]),
        "excerpt" => Markdown.excerpt(b["body"], 220),
        "note" => to_string(b["note"] || ""),
        "author" => user_ref(b["username"], b["display_name"], b["hue"]),
        "createdAt" => Format.to_int(b["created_at"]),
        "postedAt" => Format.to_int(b["posted_at"])
      }
    end)
  end

  def set_subscription(user, thread_id, level) do
    if level not in ["watching", "tracking", "muted", "normal"] do
      Users.fail("Unknown notification level.")
    end

    uid = Format.to_int(user["id"])
    tid = Format.to_int(thread_id)

    if level == "normal" do
      Db.run("DELETE FROM subscriptions WHERE user_id = ? AND thread_id = ?", [uid, tid])
    else
      Db.run("INSERT OR REPLACE INTO subscriptions (user_id, thread_id, level) VALUES (?, ?, ?)", [uid, tid, level])
    end

    level
  end

  # --- Solutions ---

  def toggle_solution(user, post_id, at \\ nil) do
    pid = Format.to_int(post_id)
    post = Db.row("SELECT * FROM posts WHERE id = ?", [pid]) || Users.fail("Post not found.", 404)
    thread = thread_row(Format.to_int(post["thread_id"]))
    uid = Format.to_int(user["id"])

    if Format.to_int(thread["user_id"]) != uid and not Users.staff?(user) do
      Users.fail("Only the person who asked (or a moderator) can accept a solution.", 403)
    end

    if Format.to_int(post["number"]) == 1 do
      Users.fail("The question itself can't be its solution.")
    end

    Db.tx(fn ->
      tid = Format.to_int(thread["id"])
      current = if thread["solved_post_id"] != nil, do: Format.to_int(thread["solved_post_id"]), else: nil

      if current != nil do
        unaccept_solution(tid)
      end

      if current == pid do
        nil
      else
        Db.run("UPDATE threads SET solved_post_id = ? WHERE id = ?", [pid, tid])
        Db.run("UPDATE users SET solution_count = solution_count + 1 WHERE id = ?", [post["user_id"]])

        if Format.to_int(post["user_id"]) != Format.to_int(thread["user_id"]) do
          Users.add_reputation(Format.to_int(post["user_id"]), 15, "accepted answer", pid, uid, at)
          Users.add_reputation(Format.to_int(thread["user_id"]), 2, "accepted an answer", pid, nil, at)
        end

        Notify.notify(Format.to_int(post["user_id"]), "accepted", uid, tid, pid)
        Users.settle_user(Format.to_int(post["user_id"]))
        pid
      end
    end)
  end

  def unaccept_solution(thread_id) do
    tid = Format.to_int(thread_id)
    thread = thread_row(tid)

    if thread != nil and thread["solved_post_id"] != nil do
      post = Db.row("SELECT * FROM posts WHERE id = ?", [thread["solved_post_id"]])
      Db.run("UPDATE threads SET solved_post_id = NULL WHERE id = ?", [tid])

      if post != nil do
        Db.run("UPDATE users SET solution_count = MAX(0, solution_count - 1) WHERE id = ?", [post["user_id"]])

        if Format.to_int(post["user_id"]) != Format.to_int(thread["user_id"]) do
          Users.add_reputation(Format.to_int(post["user_id"]), -15, "accepted answer removed", Format.to_int(post["id"]))
          Users.add_reputation(Format.to_int(thread["user_id"]), -2, "unaccepted an answer", Format.to_int(post["id"]))
        end
      end
    end

    :ok
  end

  # --- Polls ---

  def create_poll(thread_id, poll, at) do
    question = poll |> Map.get("question", "") |> to_string() |> String.trim()

    options =
      poll
      |> Map.get("options", [])
      |> Enum.map(&(&1 |> to_string() |> String.trim()))
      |> Enum.reject(&(&1 == ""))

    if question == "" or String.length(question) > 200 do
      Users.fail("A poll needs a question (up to 200 characters).")
    end

    if length(options) < 2 or length(options) > 10 do
      Users.fail("A poll needs 2 to 10 options.")
    end

    if length(Enum.uniq_by(options, &String.downcase/1)) != length(options) do
      Users.fail("Poll options must be different from each other.")
    end

    days = Format.to_int(Map.get(poll, "days", 0))
    multiple = if Map.get(poll, "multiple"), do: 1, else: 0
    closes_at = if days > 0, do: at + days * 86_400, else: nil

    poll_id =
      Db.run(
        "INSERT INTO polls (thread_id, question, multiple, closes_at) VALUES (?, ?, ?, ?)",
        [thread_id, question, multiple, closes_at]
      )

    options
    |> Enum.with_index()
    |> Enum.each(fn {label, i} ->
      Db.run("INSERT INTO poll_options (poll_id, label, position) VALUES (?, ?, ?)", [poll_id, String.slice(label, 0, 100), i])
    end)

    :ok
  end

  def poll_view(poll_id, viewer_id) do
    pid = Format.to_int(poll_id)
    p = Db.row("SELECT * FROM polls WHERE id = ?", [pid]) || Users.fail("Poll not found.", 404)

    counts =
      Db.rows("SELECT option_id, COUNT(*) AS n FROM poll_votes WHERE poll_id = ? GROUP BY option_id", [pid])
      |> Map.new(fn r -> {Format.to_int(r["option_id"]), Format.to_int(r["n"])} end)

    closed = Format.to_int(p["closed"]) == 1 or (p["closes_at"] != nil and Format.to_int(p["closes_at"]) <= Db.now())

    options =
      Db.rows("SELECT * FROM poll_options WHERE poll_id = ? ORDER BY position", [pid])
      |> Enum.map(fn o ->
        oid = Format.to_int(o["id"])
        %{"id" => oid, "label" => to_string(o["label"]), "votes" => Map.get(counts, oid, 0)}
      end)

    my_votes =
      if viewer_id != nil do
        Db.rows("SELECT option_id FROM poll_votes WHERE poll_id = ? AND user_id = ?", [pid, Format.to_int(viewer_id)])
        |> Enum.map(&Format.to_int(&1["option_id"]))
      else
        []
      end

    %{
      "id" => pid,
      "question" => to_string(p["question"]),
      "multiple" => Format.to_int(p["multiple"]) == 1,
      "closed" => closed,
      "closesAt" => if(p["closes_at"] != nil, do: Format.to_int(p["closes_at"]), else: nil),
      "voters" => Db.val("SELECT COUNT(DISTINCT user_id) FROM poll_votes WHERE poll_id = ?", [pid]) |> Format.to_int(),
      "options" => options,
      "myVotes" => my_votes
    }
  end

  def cast_poll_vote(user, poll_id, option_ids) do
    pid = Format.to_int(poll_id)
    uid = Format.to_int(user["id"])
    poll = poll_view(pid, uid)

    if poll["closed"] do
      Users.fail("This poll is closed.")
    end

    valid = MapSet.new(poll["options"], & &1["id"])
    opt_ids = option_ids |> Enum.map(&Format.to_int/1) |> Enum.uniq()

    if Enum.any?(opt_ids, &(not MapSet.member?(valid, &1))) do
      Users.fail("Unknown poll option.")
    end

    if not poll["multiple"] and length(opt_ids) > 1 do
      Users.fail("Pick one option.")
    end

    Db.tx(fn ->
      Db.run("DELETE FROM poll_votes WHERE poll_id = ? AND user_id = ?", [pid, uid])

      Enum.each(opt_ids, fn oid ->
        Db.run("INSERT INTO poll_votes (poll_id, option_id, user_id) VALUES (?, ?, ?)", [pid, oid, uid])
      end)
    end)

    poll_view(pid, uid)
  end

  def set_poll_closed(user, poll_id, closed) do
    pid = Format.to_int(poll_id)
    uid = Format.to_int(user["id"])
    owner = (Db.val("SELECT t.user_id FROM polls p JOIN threads t ON t.id = p.thread_id WHERE p.id = ?", [pid]) || 0) |> Format.to_int()

    if owner != uid and not Users.staff?(user) do
      Users.fail("Only the thread's author can close its poll.", 403)
    end

    c_int = if closed, do: 1, else: 0
    Db.run("UPDATE polls SET closed = ?, closes_at = CASE WHEN ? = 0 THEN NULL ELSE closes_at END WHERE id = ?", [c_int, c_int, pid])
    poll_view(pid, uid)
  end

  # --- Reading & Pulse ---

  def mark_read(user_id, thread_id, number) do
    uid = Format.to_int(user_id)
    tid = Format.to_int(thread_id)
    num = Format.to_int(number)

    Db.run(
      "INSERT INTO thread_reads (user_id, thread_id, last_number) VALUES (?, ?, ?) ON CONFLICT (user_id, thread_id) DO UPDATE SET last_number = MAX(last_number, excluded.last_number)",
      [uid, tid, num]
    )

    Db.run(
      "UPDATE notifications SET read_at = ? WHERE user_id = ? AND thread_id = ? AND read_at IS NULL AND post_id IN (SELECT id FROM posts WHERE thread_id = ? AND number <= ?)",
      [Db.now(), uid, tid, tid, num]
    )

    :ok
  end

  def record_view(thread_id, viewer) do
    tid = Format.to_int(thread_id)

    if Db.changes("INSERT OR IGNORE INTO thread_views (thread_id, viewer) VALUES (?, ?)", [tid, to_string(viewer)]) > 0 do
      Db.run("UPDATE threads SET view_count = view_count + 1 WHERE id = ?", [tid])
      recompute_hot(tid)
      owner = (Db.val("SELECT user_id FROM threads WHERE id = ?", [tid]) || 0) |> Format.to_int()

      if owner > 0 and (Db.val("SELECT view_count FROM threads WHERE id = ?", [tid]) |> Format.to_int()) == 50 do
        Users.award_badges(owner)
      end
    end

    :ok
  end

  def thread_pulse(thread_id, after_number) do
    tid = Format.to_int(thread_id)
    after_n = Format.to_int(after_number)

    new_rows =
      Db.rows(
        "SELECT p.number, u.username, u.display_name, u.hue FROM posts p JOIN users u ON u.id = p.user_id WHERE p.thread_id = ? AND p.number > ? AND p.deleted_at IS NULL ORDER BY p.number",
        [tid, after_n]
      )

    last_n = if new_rows == [], do: after_n, else: Format.to_int(List.last(new_rows)["number"])
    authors = new_rows |> Enum.map(&to_string(&1["display_name"])) |> Enum.uniq()

    %{
      "count" => length(new_rows),
      "lastNumber" => last_n,
      "authors" => authors,
      "checkedAt" => Db.now()
    }
  end

  # --- Revisions & Word-level Diff ---

  def post_revisions(post_id) do
    pid = Format.to_int(post_id)
    post = Db.row("SELECT body, edited_at, user_id FROM posts WHERE id = ?", [pid]) || Users.fail("Post not found.", 404)
    revs = Db.rows("SELECT r.*, u.display_name FROM post_revisions r JOIN users u ON u.id = r.editor_id WHERE post_id = ? ORDER BY r.id DESC", [pid])

    {out_rev, _} =
      Enum.reduce(revs, {[], to_string(post["body"])}, fn r, {acc, newer} ->
        old_body = to_string(r["body"])

        entry = %{
          "editor" => to_string(r["display_name"]),
          "reason" => to_string(r["reason"] || ""),
          "createdAt" => Format.to_int(r["created_at"]),
          "ops" => word_diff(old_body, newer)
        }

        {[entry | acc], old_body}
      end)

    Enum.reverse(out_rev)
  end

  def word_diff(old, new) do
    a = Regex.split(~r/(\s+)/u, to_string(old), include_captures: true, trim: true)
    b = Regex.split(~r/(\s+)/u, to_string(new), include_captures: true, trim: true)

    {pre, a, b} = strip_prefix(a, b, [])
    {suf, a, b} = strip_suffix(Enum.reverse(a), Enum.reverse(b), [])
    a = Enum.reverse(a)
    b = Enum.reverse(b)

    mid_ops =
      cond do
        a == [] and b == [] ->
          []

        length(a) * length(b) > 250_000 ->
          (if a != [], do: [%{"t" => "-", "s" => Enum.join(a)}], else: []) ++
            (if b != [], do: [%{"t" => "+", "s" => Enum.join(b)}], else: [])

        true ->
          lcs_diff(a, b)
      end

    raw_ops =
      (if pre != [], do: [%{"t" => "=", "s" => Enum.join(pre)}], else: []) ++
        mid_ops ++
        (if suf != [], do: [%{"t" => "=", "s" => Enum.join(suf)}], else: [])

    merge_ops(raw_ops, [])
  end

  defp strip_prefix([h | ta], [h | tb], acc), do: strip_prefix(ta, tb, [h | acc])
  defp strip_prefix(a, b, acc), do: {Enum.reverse(acc), a, b}

  defp strip_suffix([h | ta], [h | tb], acc), do: strip_suffix(ta, tb, [h | acc])
  defp strip_suffix(a, b, acc), do: {acc, a, b}

  defp lcs_diff(a_list, b_list) do
    a = List.to_tuple(a_list)
    b = List.to_tuple(b_list)
    n = tuple_size(a)
    m = tuple_size(b)

    dp =
      Enum.reduce((n - 1)..0//-1, %{}, fn i, acc ->
        Enum.reduce((m - 1)..0//-1, acc, fn j, acc2 ->
          val =
            if elem(a, i) == elem(b, j) do
              Map.get(acc2, {i + 1, j + 1}, 0) + 1
            else
              max(Map.get(acc2, {i + 1, j}, 0), Map.get(acc2, {i, j + 1}, 0))
            end

          Map.put(acc2, {i, j}, val)
        end)
      end)

    walk_lcs(a, b, n, m, 0, 0, dp, []) |> Enum.reverse()
  end

  defp walk_lcs(_a, _b, n, m, i, j, _dp, acc) when i >= n and j >= m, do: acc
  defp walk_lcs(a, b, n, m, i, j, dp, acc) when i >= n, do: walk_lcs(a, b, n, m, i, j + 1, dp, [%{"t" => "+", "s" => elem(b, j)} | acc])
  defp walk_lcs(a, b, n, m, i, j, dp, acc) when j >= m, do: walk_lcs(a, b, n, m, i + 1, j, dp, [%{"t" => "-", "s" => elem(a, i)} | acc])

  defp walk_lcs(a, b, n, m, i, j, dp, acc) do
    cond do
      elem(a, i) == elem(b, j) ->
        walk_lcs(a, b, n, m, i + 1, j + 1, dp, [%{"t" => "=", "s" => elem(a, i)} | acc])

      Map.get(dp, {i + 1, j}, 0) >= Map.get(dp, {i, j + 1}, 0) ->
        walk_lcs(a, b, n, m, i + 1, j, dp, [%{"t" => "-", "s" => elem(a, i)} | acc])

      true ->
        walk_lcs(a, b, n, m, i, j + 1, dp, [%{"t" => "+", "s" => elem(b, j)} | acc])
    end
  end

  defp merge_ops([], acc), do: Enum.reverse(acc)

  defp merge_ops([%{"t" => t, "s" => s} | rest], [%{"t" => t, "s" => prev_s} | acc_rest]) do
    merge_ops(rest, [%{"t" => t, "s" => prev_s <> s} | acc_rest])
  end

  defp merge_ops([op | rest], acc), do: merge_ops(rest, [op | acc])

  # --- Tags, stats, profiles ---

  def all_tags(viewer) do
    visible = visible_category_ids(viewer)
    visible = if visible == [], do: [-1], else: visible

    Db.rows(
      """
      SELECT g.name, g.description, COUNT(t.id) AS n, SUM(CASE WHEN t.created_at >= ? THEN 1 ELSE 0 END) AS recent
      FROM tags g JOIN thread_tags tt ON tt.tag_id = g.id JOIN threads t ON t.id = tt.thread_id
      WHERE t.deleted_at IS NULL AND t.category_id IN (#{Db.marks(visible)})
      GROUP BY g.id ORDER BY n DESC, g.name
      """,
      [Db.now() - 14 * 86_400 | visible]
    )
    |> Enum.map(fn t ->
      %{
        "name" => to_string(t["name"]),
        "description" => to_string(t["description"] || ""),
        "count" => Format.to_int(t["n"]),
        "recent" => Format.to_int(t["recent"])
      }
    end)
  end

  def trending_tags(viewer, limit \\ 10) do
    all_tags(viewer)
    |> Enum.sort_by(fn t -> {-t["recent"], -t["count"]} end)
    |> Enum.take(limit)
  end

  def forum_stats do
    newest = Db.row("SELECT username, display_name, hue FROM users ORDER BY created_at DESC, id DESC LIMIT 1")

    %{
      "users" => Db.val("SELECT COUNT(*) FROM users") |> Format.to_int(),
      "threads" => Db.val("SELECT COUNT(*) FROM threads WHERE deleted_at IS NULL") |> Format.to_int(),
      "posts" => Db.val("SELECT COUNT(*) FROM posts WHERE deleted_at IS NULL") |> Format.to_int(),
      "solved" => Db.val("SELECT COUNT(*) FROM threads WHERE solved_post_id IS NOT NULL AND deleted_at IS NULL") |> Format.to_int(),
      "online" => Db.val("SELECT COUNT(*) FROM users WHERE last_seen_at >= ?", [Db.now() - 900]) |> Format.to_int(),
      "postsToday" => Db.val("SELECT COUNT(*) FROM posts WHERE created_at >= ? AND deleted_at IS NULL", [Db.now() - 86_400]) |> Format.to_int(),
      "newest" => if(newest != nil, do: user_ref(newest["username"], newest["display_name"], newest["hue"]), else: nil)
    }
  end

  def user_posts(user_id, viewer, sort \\ "new", limit \\ 20) do
    visible = visible_category_ids(viewer)
    visible = if visible == [], do: [-1], else: visible
    order = if sort == "top", do: "p.score DESC, p.created_at DESC", else: "p.created_at DESC"

    Db.rows(
      """
      SELECT p.*, t.title, t.solved_post_id, c.name AS c_name, c.color AS c_color, c.slug AS c_slug
      FROM posts p JOIN threads t ON t.id = p.thread_id JOIN categories c ON c.id = t.category_id
      WHERE p.user_id = ? AND p.deleted_at IS NULL AND p.hidden_reason IS NULL AND t.deleted_at IS NULL
        AND t.category_id IN (#{Db.marks(visible)}) ORDER BY #{order} LIMIT ?
      """,
      [Format.to_int(user_id) | visible] ++ [limit]
    )
    |> Enum.map(fn p ->
      %{
        "id" => Format.to_int(p["id"]),
        "threadId" => Format.to_int(p["thread_id"]),
        "title" => to_string(p["title"]),
        "number" => Format.to_int(p["number"]),
        "excerpt" => Markdown.excerpt(p["body"], 240),
        "score" => Format.to_int(p["score"]),
        "createdAt" => Format.to_int(p["created_at"]),
        "isSolution" => Format.to_int(p["solved_post_id"] || 0) == Format.to_int(p["id"]),
        "category" => %{
          "name" => to_string(p["c_name"]),
          "color" => to_string(p["c_color"]),
          "slug" => to_string(p["c_slug"])
        }
      }
    end)
  end

  def user_top_tags(user_id, limit \\ 8) do
    Db.rows(
      """
      SELECT g.name, COUNT(*) AS n, SUM(p.score) AS s FROM posts p JOIN thread_tags tt ON tt.thread_id = p.thread_id JOIN tags g ON g.id = tt.tag_id
      WHERE p.user_id = ? AND p.deleted_at IS NULL GROUP BY g.id ORDER BY s DESC, n DESC LIMIT ?
      """,
      [Format.to_int(user_id), limit]
    )
    |> Enum.map(fn r ->
      %{"name" => to_string(r["name"]), "posts" => Format.to_int(r["n"]), "score" => Format.to_int(r["s"])}
    end)
  end

  def posting_grid(user_id) do
    counts =
      Db.rows(
        "SELECT CAST(strftime('%w', created_at, 'unixepoch') AS INTEGER) AS d, CAST(strftime('%H', created_at, 'unixepoch') AS INTEGER) AS h, COUNT(*) AS n FROM posts WHERE user_id = ? AND created_at >= ? AND deleted_at IS NULL GROUP BY d, h",
        [Format.to_int(user_id), Db.now() - 120 * 86_400]
      )
      |> Map.new(fn r -> {{Format.to_int(r["d"]), Format.to_int(r["h"])}, Format.to_int(r["n"])} end)

    for d <- 0..6 do
      for h <- 0..23 do
        Map.get(counts, {d, h}, 0)
      end
    end
  end
end
