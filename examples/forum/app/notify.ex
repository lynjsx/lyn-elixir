defmodule Forum.App.Notify do
  @moduledoc """
  Notifications with per-post priority deduplication, mute handling, reaction collapsing,
  and unread counts for notifications and private messages.
  """

  alias Forum.App.{Db, Format, Users}

  @notify_priority %{"mention" => 5, "quote" => 4, "reply_post" => 3, "reply" => 2, "watching" => 1}

  def notify(user_id, type, actor_id, thread_id, post_id, detail \\ "") do
    uid = Format.to_int(user_id)
    aid = if actor_id != nil, do: Format.to_int(actor_id), else: nil

    if aid != nil and aid == uid do
      :ok
    else
      Db.run(
        "INSERT INTO notifications (user_id, type, actor_id, thread_id, post_id, detail, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
        [uid, to_string(type), aid, thread_id, post_id, to_string(detail), Db.now()]
      )

      :ok
    end
  end

  def notify_new_post(post, thread, refs, at \\ nil) do
    author_id = Format.to_int(post["user_id"])
    thread_id = Format.to_int(thread["id"])
    post_id = Format.to_int(post["id"])
    at = at || Db.now()

    want = fn targets, uid, type ->
      uid = Format.to_int(uid)
      cur = Map.get(targets, uid)

      if is_nil(cur) or Map.get(@notify_priority, type, 0) > Map.get(@notify_priority, cur, 0) do
        Map.put(targets, uid, type)
      else
        targets
      end
    end

    targets = %{}

    targets =
      case refs["mentions"] || [] do
        [] ->
          targets

        mentions ->
          Db.rows("SELECT id, notify_mentions FROM users WHERE username IN (#{Db.marks(mentions)})", mentions)
          |> Enum.reduce(targets, fn u, acc ->
            if Format.to_int(u["notify_mentions"]) == 1, do: want.(acc, u["id"], "mention"), else: acc
          end)
      end

    targets =
      case refs["quotes"] || [] do
        [] ->
          targets

        quotes ->
          Db.rows("SELECT user_id FROM posts WHERE id IN (#{Db.marks(quotes)})", quotes)
          |> Enum.reduce(targets, fn p, acc -> want.(acc, p["user_id"], "quote") end)
      end

    targets =
      if post["reply_to_id"] != nil do
        case Db.row("SELECT user_id FROM posts WHERE id = ?", [post["reply_to_id"]]) do
          nil -> targets
          parent -> want.(targets, parent["user_id"], "reply_post")
        end
      else
        targets
      end

    targets =
      if Format.to_int(post["number"]) > 1 do
        want.(targets, thread["user_id"], "reply")
      else
        targets
      end

    targets =
      Db.rows("SELECT user_id FROM subscriptions WHERE thread_id = ? AND level = 'watching'", [thread_id])
      |> Enum.reduce(targets, fn s, acc -> want.(acc, s["user_id"], "watching") end)

    muted =
      Db.rows("SELECT user_id FROM subscriptions WHERE thread_id = ? AND level = 'muted'", [thread_id])
      |> Enum.map(&Format.to_int(&1["user_id"]))
      |> MapSet.new()

    Enum.each(targets, fn {uid, type} ->
      if uid != author_id and (not MapSet.member?(muted, uid) or type == "mention") do
        Db.run(
          "INSERT INTO notifications (user_id, type, actor_id, thread_id, post_id, created_at) VALUES (?, ?, ?, ?, ?, ?)",
          [uid, type, author_id, thread_id, post_id, at]
        )
      end
    end)

    :ok
  end

  def notify_reaction(post_owner, actor_id, thread_id, post_id, emoji) do
    owner_id = Format.to_int(post_owner)
    aid = Format.to_int(actor_id)

    if owner_id == aid do
      :ok
    else
      owner = Db.row("SELECT notify_reactions FROM users WHERE id = ?", [owner_id])

      if is_nil(owner) or Format.to_int(owner["notify_reactions"]) != 1 do
        :ok
      else
        existing =
          Db.row(
            "SELECT id, detail FROM notifications WHERE user_id = ? AND type = 'reaction' AND post_id = ? AND read_at IS NULL",
            [owner_id, Format.to_int(post_id)]
          )

        if existing != nil do
          emojis =
            existing["detail"]
            |> to_string()
            |> String.split(" ", trim: true)
            |> Kernel.++([emoji])
            |> Enum.uniq()

          Db.run(
            "UPDATE notifications SET actor_id = ?, detail = ?, created_at = ? WHERE id = ?",
            [aid, Enum.join(emojis, " "), Db.now(), existing["id"]]
          )

          :ok
        else
          notify(owner_id, "reaction", aid, thread_id, post_id, emoji)
        end
      end
    end
  end

  def unread_counts(user_id) do
    uid = Format.to_int(user_id)

    %{
      "notifications" =>
        Db.val("SELECT COUNT(*) FROM notifications WHERE user_id = ? AND read_at IS NULL", [uid])
        |> Format.to_int(),
      "messages" =>
        Db.val(
          """
          SELECT COUNT(*) FROM conversation_members cm JOIN messages m ON m.conversation_id = cm.conversation_id
          WHERE cm.user_id = ? AND m.id > cm.last_read_id AND m.user_id != ?
          """,
          [uid, uid]
        )
        |> Format.to_int()
    }
  end

  def notification_list(user_id, filter \\ "all", limit \\ 60) do
    uid = Format.to_int(user_id)
    badges = Users.badges()

    where_extra =
      case filter do
        "unread" -> "AND n.read_at IS NULL"
        "replies" -> "AND n.type IN ('reply', 'reply_post', 'quote', 'watching')"
        "mentions" -> "AND n.type = 'mention'"
        "other" -> "AND n.type IN ('reaction', 'accepted', 'badge', 'trust', 'mod')"
        _ -> ""
      end

    my_username =
      (Db.val("SELECT username FROM users WHERE id = ?", [uid]) || "")
      |> to_string()
      |> String.downcase()

    Db.rows(
      """
      SELECT n.*, a.username AS actor_username, a.display_name AS actor_name, a.hue AS actor_hue, t.title
      FROM notifications n LEFT JOIN users a ON a.id = n.actor_id LEFT JOIN threads t ON t.id = n.thread_id
      WHERE n.user_id = ? #{where_extra} ORDER BY n.id DESC LIMIT ?
      """,
      [uid, limit]
    )
    |> Enum.map(fn n ->
      detail =
        if n["type"] == "badge" do
          {bname, _bdesc, _btier, bicon} = Map.get(badges, n["detail"], {n["detail"], "", "bronze", "🏅"})
          "#{bicon} #{bname}"
        else
          to_string(n["detail"] || "")
        end

      href =
        cond do
          n["post_id"] != nil -> "/p/#{Format.to_int(n["post_id"])}"
          n["thread_id"] != nil -> "/t/#{Format.to_int(n["thread_id"])}"
          n["type"] in ["badge", "trust"] -> "/u/#{my_username}?tab=badges"
          true -> "/notifications"
        end

      actor =
        if n["actor_username"] != nil do
          %{
            "username" => to_string(n["actor_username"]),
            "name" => to_string(n["actor_name"]),
            "hue" => Format.to_int(n["actor_hue"])
          }
        else
          nil
        end

      %{
        "id" => Format.to_int(n["id"]),
        "type" => to_string(n["type"]),
        "actor" => actor,
        "threadId" => if(n["thread_id"] != nil, do: Format.to_int(n["thread_id"]), else: nil),
        "postId" => if(n["post_id"] != nil, do: Format.to_int(n["post_id"]), else: nil),
        "title" => to_string(n["title"] || ""),
        "detail" => detail,
        "createdAt" => Format.to_int(n["created_at"]),
        "read" => n["read_at"] != nil,
        "href" => href
      }
    end)
  end

  def mark_notifications_read(user_id, ids \\ []) do
    uid = Format.to_int(user_id)

    if ids == [] do
      Db.run("UPDATE notifications SET read_at = ? WHERE user_id = ? AND read_at IS NULL", [Db.now(), uid])
    else
      clean_ids = Enum.map(ids, &Format.to_int/1)

      Db.run(
        "UPDATE notifications SET read_at = ? WHERE user_id = ? AND read_at IS NULL AND id IN (#{Db.marks(clean_ids)})",
        [Db.now(), uid | clean_ids]
      )
    end

    :ok
  end
end
