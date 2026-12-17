defmodule Forum.App.Messages do
  @moduledoc """
  Private conversations between up to 9 members, with unread counts and live message polling.
  """

  alias Forum.App.{Db, Format, Forum, Markdown, Users}

  def conversation_list(user_id) do
    uid = Format.to_int(user_id)

    Db.rows(
      """
      SELECT c.*, cm.last_read_id,
             (SELECT COUNT(*) FROM messages m WHERE m.conversation_id = c.id AND m.id > cm.last_read_id AND m.user_id != ?) AS unread,
             (SELECT body FROM messages m WHERE m.conversation_id = c.id ORDER BY m.id DESC LIMIT 1) AS last_body,
             (SELECT u.display_name FROM messages m JOIN users u ON u.id = m.user_id WHERE m.conversation_id = c.id ORDER BY m.id DESC LIMIT 1) AS last_author
      FROM conversations c JOIN conversation_members cm ON cm.conversation_id = c.id AND cm.user_id = ?
      ORDER BY c.last_message_at DESC
      """,
      [uid, uid]
    )
    |> Enum.map(fn c ->
      cid = Format.to_int(c["id"])

      %{
        "id" => cid,
        "subject" => to_string(c["subject"]),
        "lastMessageAt" => Format.to_int(c["last_message_at"]),
        "unread" => Format.to_int(c["unread"]),
        "preview" => Markdown.excerpt(c["last_body"] || "", 120),
        "lastAuthor" => to_string(c["last_author"] || ""),
        "members" => conversation_members(cid, uid)
      }
    end)
  end

  def conversation_members(conversation_id, except_user_id \\ 0) do
    Db.rows(
      "SELECT u.* FROM conversation_members cm JOIN users u ON u.id = cm.user_id WHERE cm.conversation_id = ? AND u.id != ? ORDER BY u.display_name",
      [Format.to_int(conversation_id), Format.to_int(except_user_id)]
    )
    |> Enum.map(fn u -> Forum.user_ref(u["username"], u["display_name"], u["hue"]) end)
  end

  def conversation_view(conversation_id, user_id) do
    cid = Format.to_int(conversation_id)
    uid = Format.to_int(user_id)

    case Db.row(
           "SELECT c.*, cm.last_read_id FROM conversations c JOIN conversation_members cm ON cm.conversation_id = c.id AND cm.user_id = ? WHERE c.id = ?",
           [uid, cid]
         ) do
      nil ->
        nil

      c ->
        %{
          "id" => Format.to_int(c["id"]),
          "subject" => to_string(c["subject"]),
          "members" => conversation_members(cid, uid),
          "lastReadId" => Format.to_int(c["last_read_id"]),
          "messages" => messages_after(cid, 0)
        }
    end
  end

  def messages_after(conversation_id, after_id) do
    Db.rows(
      "SELECT m.*, u.username, u.display_name, u.hue FROM messages m JOIN users u ON u.id = m.user_id WHERE m.conversation_id = ? AND m.id > ? ORDER BY m.id",
      [Format.to_int(conversation_id), Format.to_int(after_id)]
    )
    |> Enum.map(fn m ->
      %{
        "id" => Format.to_int(m["id"]),
        "html" => to_string(m["html"]),
        "body" => to_string(m["body"]),
        "createdAt" => Format.to_int(m["created_at"]),
        "author" => Forum.user_ref(m["username"], m["display_name"], m["hue"]),
        "userId" => Format.to_int(m["user_id"])
      }
    end)
  end

  def mark_conversation_read(conversation_id, user_id) do
    cid = Format.to_int(conversation_id)
    uid = Format.to_int(user_id)

    Db.run(
      "UPDATE conversation_members SET last_read_id = (SELECT COALESCE(MAX(id), 0) FROM messages WHERE conversation_id = ?) WHERE conversation_id = ? AND user_id = ?",
      [cid, cid, uid]
    )

    :ok
  end

  def assert_can_message(user) do
    if Users.suspended?(user) do
      Users.fail("Suspended accounts can't send messages.", 403)
    end

    if Format.to_int(user["trust_level"]) < 1 do
      Users.fail("Private messages unlock at trust level 1 (after 3 posts).", 403)
    end

    :ok
  end

  def start_conversation(user, usernames, subject, body, at \\ nil) do
    if is_nil(at), do: assert_can_message(user)
    subject = String.trim(to_string(subject))

    if String.length(subject) < 3 or String.length(subject) > 100 do
      Users.fail("Subjects are 3 to 100 characters.")
    end

    if String.length(String.trim(to_string(body))) < 2 do
      Users.fail("Write a message.")
    end

    names =
      usernames
      |> Enum.map(fn n -> n |> to_string() |> String.trim() |> String.trim_leading("@") |> String.downcase() end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    if names == [] do
      Users.fail("Add at least one recipient.")
    end

    if length(names) > 8 do
      Users.fail("Up to 8 people per conversation.")
    end

    found = Db.rows("SELECT id, username FROM users WHERE username IN (#{Db.marks(names)})", names)
    found_names = MapSet.new(found, fn u -> String.downcase(to_string(u["username"])) end)
    missing = Enum.reject(names, &MapSet.member?(found_names, &1))

    if missing != [] do
      Users.fail("No member named @" <> Enum.join(missing, ", @") <> ".")
    end

    at = at || Db.now()

    Db.tx(fn ->
      cid =
        Db.run(
          "INSERT INTO conversations (subject, created_by, created_at, last_message_at) VALUES (?, ?, ?, ?)",
          [subject, Format.to_int(user["id"]), at, at]
        )

      ids = ([Format.to_int(user["id"])] ++ Enum.map(found, &Format.to_int(&1["id"]))) |> Enum.uniq()

      Enum.each(ids, fn id ->
        Db.run("INSERT INTO conversation_members (conversation_id, user_id) VALUES (?, ?)", [cid, id])
      end)

      add_message(user, cid, body, at)
      cid
    end)
  end

  def add_message(user, conversation_id, body, at \\ nil) do
    cid = Format.to_int(conversation_id)
    uid = Format.to_int(user["id"])

    if Db.val("SELECT 1 FROM conversation_members WHERE conversation_id = ? AND user_id = ?", [cid, uid]) == nil do
      Users.fail("Conversation not found.", 404)
    end

    body = String.trim(to_string(body))

    if body == "" or String.length(body) > 5000 do
      Users.fail("Messages are 1 to 5000 characters.")
    end

    seeding = at != nil

    if not seeding and Users.suspended?(user) do
      Users.fail("Suspended accounts can't send messages.", 403)
    end

    at = at || Db.now()

    id =
      Db.run(
        "INSERT INTO messages (conversation_id, user_id, body, html, created_at) VALUES (?, ?, ?, ?, ?)",
        [cid, uid, body, Markdown.render_markdown(body), at]
      )

    Db.run("UPDATE conversations SET last_message_at = ? WHERE id = ?", [at, cid])
    Db.run("UPDATE conversation_members SET last_read_id = ? WHERE conversation_id = ? AND user_id = ?", [id, cid, uid])
    hd(messages_after(cid, id - 1))
  end
end
