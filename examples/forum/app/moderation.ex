defmodule Forum.App.Moderation do
  @moduledoc """
  Rate limits, spam screening, watched words, weighted community flagging,
  moderation queue, thread moderation, suspensions, roles, and audit log.
  """

  alias Forum.App.{Db, Format, Forum, Markdown, Notify, Search, Users}

  @flag_reasons [
    {"spam", "Spam or advertising"},
    {"rude", "Rude, abusive or harassing"},
    {"off-topic", "Off-topic or in the wrong place"},
    {"duplicate", "Duplicate of another thread"},
    {"other", "Something else (explain)"}
  ]

  @flag_reasons_map Map.new(@flag_reasons)

  @watched_words ["viagra", "casino", "crypto giveaway", "free followers", "payday loan", "airdrop"]

  @min_post_length 8
  @max_post_length 20_000

  def flag_reasons_list, do: @flag_reasons
  def flag_reasons_map, do: @flag_reasons_map
  def watched_words, do: @watched_words

  def post_interval(trust) do
    elem({30, 10, 5, 2, 0}, min(4, max(0, Format.to_int(trust))))
  end

  def daily_thread_limit(trust) do
    elem({3, 10, 30, 100, 1000}, min(4, max(0, Format.to_int(trust))))
  end

  def assert_can_post(user, kind, body, category) do
    if Users.suspended?(user) do
      until_s = Format.format_utc_datetime(user["suspended_until"])
      reason = to_string(user["suspend_reason"] || "")
      suffix = if reason != "", do: ": #{reason}", else: "."
      Users.fail("Your account is suspended until #{until_s} UTC#{suffix}", 403)
    end

    trust = Format.to_int(user["trust_level"])

    if Format.to_int(category["staff_only"]) == 1 and not Users.staff?(user) do
      Users.fail("Only staff can post in #{category["name"]}.", 403)
    end

    min_trust = Format.to_int(category["min_trust_to_post"])

    if kind == "thread" and trust < min_trust do
      Users.fail("#{category["name"]} needs trust level #{min_trust} to start threads. You are at #{trust}.", 403)
    end

    last = (Db.val("SELECT MAX(created_at) FROM posts WHERE user_id = ?", [user["id"]]) || 0) |> Format.to_int()
    wait = post_interval(trust) - (Db.now() - last)

    if wait > 0 do
      Users.fail("You're posting quickly. Please wait #{wait} s.", 429)
    end

    if kind == "thread" do
      today =
        Db.val("SELECT COUNT(*) FROM threads WHERE user_id = ? AND created_at >= ?", [user["id"], Db.now() - 86_400])
        |> Format.to_int()

      if today >= daily_thread_limit(trust) do
        Users.fail("You've started #{today} threads today, the limit at your trust level. Try again tomorrow.", 429)
      end
    end

    assert_body_ok(user, body)
  end

  def assert_body_ok(user, body) do
    trimmed = String.trim(to_string(body))
    len = String.length(trimmed)

    if len < @min_post_length do
      Users.fail("Posts need at least #{@min_post_length} characters.")
    end

    if len > @max_post_length do
      Users.fail("Posts are at most #{Format.format_number(@max_post_length)} characters (this one has #{Format.format_number(len)}).")
    end

    refs = Markdown.analyze_markdown(trimmed)
    trust = Format.to_int(user["trust_level"])

    if trust == 0 and refs["links"] > 2 do
      Users.fail("New members can include up to 2 links per post.")
    end

    if length(refs["mentions"]) > 10 do
      Users.fail("Mention at most 10 people per post.")
    end

    letters = Regex.replace(~r/[^\p{L}]/u, trimmed, "")

    if String.length(letters) > 40 and String.upcase(letters) == letters do
      Users.fail("Please don't write in all caps.")
    end

    dup =
      Db.val(
        "SELECT 1 FROM posts WHERE user_id = ? AND body = ? AND created_at >= ? AND deleted_at IS NULL",
        [user["id"], trimmed, Db.now() - 600]
      )

    if dup != nil do
      Users.fail("You posted exactly this a few minutes ago.")
    end

    :ok
  end

  def screen_post(post_id) do
    pid = Format.to_int(post_id)

    case Db.row("SELECT body FROM posts WHERE id = ?", [pid]) do
      nil ->
        false

      p ->
        lower = String.downcase(to_string(p["body"]))

        case Enum.find(@watched_words, &String.contains?(lower, &1)) do
          nil ->
            false

          w ->
            Db.run(
              "INSERT INTO reports (post_id, reporter_id, reason, detail, created_at) VALUES (?, NULL, 'spam', ?, ?)",
              [pid, "Automatic: contains the watched word \"#{w}\"", Db.now()]
            )

            Db.run("UPDATE posts SET hidden_reason = 'Held for review' WHERE id = ?", [pid])
            Search.index_post(pid)
            true
        end
    end
  end

  def flag_weight(user) do
    if Users.staff?(user) do
      3
    else
      elem({1, 1, 2, 3}, min(3, max(0, Format.to_int(user["trust_level"]))))
    end
  end

  def flag_post(user, post_id, reason, detail) do
    pid = Format.to_int(post_id)
    reason = to_string(reason)
    detail = String.trim(to_string(detail))

    if not Map.has_key?(@flag_reasons_map, reason) do
      Users.fail("Pick a reason.")
    end

    if reason == "other" and detail == "" do
      Users.fail("Tell the moderators what is wrong.")
    end

    if Format.to_int(user["trust_level"]) < 1 and not Users.staff?(user) do
      Users.fail("Flagging unlocks at trust level 1 (after 3 posts).")
    end

    post = Db.row("SELECT * FROM posts WHERE id = ?", [pid]) || Users.fail("Post not found.", 404)

    if Format.to_int(post["user_id"]) == Format.to_int(user["id"]) do
      Users.fail("You can't flag your own post.")
    end

    if Db.val("SELECT 1 FROM reports WHERE post_id = ? AND reporter_id = ? AND status = 'open'", [pid, user["id"]]) != nil do
      Users.fail("You already flagged this post. The moderators will look at it.")
    end

    Db.tx(fn ->
      Db.run(
        "INSERT INTO reports (post_id, reporter_id, reason, detail, created_at) VALUES (?, ?, ?, ?, ?)",
        [pid, user["id"], reason, String.slice(detail, 0, 500), Db.now()]
      )

      weight =
        Db.rows("SELECT u.* FROM reports r JOIN users u ON u.id = r.reporter_id WHERE r.post_id = ? AND r.status = 'open'", [pid])
        |> Enum.reduce(0, fn reporter, acc -> acc + flag_weight(reporter) end)

      if weight >= 3 and is_nil(post["hidden_reason"]) do
        Db.run("UPDATE posts SET hidden_reason = ? WHERE id = ?", [
          "Hidden after community flags (#{Map.get(@flag_reasons_map, reason, reason)})",
          pid
        ])

        Search.index_post(pid)

        Notify.notify(
          Format.to_int(post["user_id"]),
          "mod",
          nil,
          Format.to_int(post["thread_id"]),
          pid,
          "Your post was hidden after flags from the community. A moderator will review it."
        )

        %{"hidden" => true}
      else
        %{"hidden" => false}
      end
    end)
  end

  def mod_log(actor_id, action, target_type, target_id, detail \\ "") do
    Db.run(
      "INSERT INTO mod_log (actor_id, action, target_type, target_id, detail, created_at) VALUES (?, ?, ?, ?, ?, ?)",
      [actor_id, to_string(action), to_string(target_type), Format.to_int(target_id), to_string(detail), Db.now()]
    )

    :ok
  end

  def require_staff(user) do
    if not Users.staff?(user) do
      Users.fail("Moderators only.", 403)
    end

    :ok
  end

  def report_queue(status \\ "open") do
    now = Db.now()

    Db.rows(
      """
      SELECT r.post_id, GROUP_CONCAT(r.id) AS ids, GROUP_CONCAT(r.reason) AS reasons, GROUP_CONCAT(COALESCE(u.username, 'system'), ', ') AS reporters,
             GROUP_CONCAT(NULLIF(r.detail, ''), ' · ') AS details, MIN(r.created_at) AS first_at, COUNT(*) AS n,
             MAX(r.resolution) AS resolution, MAX(r.resolved_at) AS resolved_at, MAX(m.display_name) AS resolver,
             p.body, p.thread_id, p.number, p.hidden_reason, p.deleted_at, p.created_at AS posted_at, t.title,
             a.id AS author_id, a.username AS a_username, a.display_name AS a_name, a.hue AS a_hue, a.trust_level AS a_trust, a.suspended_until AS a_susp,
             (SELECT COUNT(*) FROM reports r2 JOIN posts p2 ON p2.id = r2.post_id WHERE p2.user_id = a.id AND r2.status = 'actioned') AS a_strikes
      FROM reports r JOIN posts p ON p.id = r.post_id JOIN threads t ON t.id = p.thread_id JOIN users a ON a.id = p.user_id
      LEFT JOIN users u ON u.id = r.reporter_id LEFT JOIN users m ON m.id = r.resolved_by
      WHERE r.status = ? GROUP BY r.post_id ORDER BY n DESC, first_at ASC LIMIT 100
      """,
      [to_string(status)]
    )
    |> Enum.map(fn r ->
      reasons =
        to_string(r["reasons"] || "")
        |> String.split(",", trim: true)
        |> Enum.map(&Map.get(@flag_reasons_map, &1, &1))
        |> Enum.uniq()

      %{
        "postId" => Format.to_int(r["post_id"]),
        "threadId" => Format.to_int(r["thread_id"]),
        "number" => Format.to_int(r["number"]),
        "title" => to_string(r["title"]),
        "excerpt" => Markdown.excerpt(r["body"], 400),
        "count" => Format.to_int(r["n"]),
        "reasons" => reasons,
        "reporters" => to_string(r["reporters"] || ""),
        "details" => to_string(r["details"] || ""),
        "firstAt" => Format.to_int(r["first_at"]),
        "postedAt" => Format.to_int(r["posted_at"]),
        "hidden" => r["hidden_reason"] != nil,
        "deleted" => r["deleted_at"] != nil,
        "resolution" => to_string(r["resolution"] || ""),
        "resolver" => to_string(r["resolver"] || ""),
        "resolvedAt" => Format.to_int(r["resolved_at"] || 0),
        "author" => %{
          "id" => Format.to_int(r["author_id"]),
          "username" => to_string(r["a_username"]),
          "name" => to_string(r["a_name"]),
          "hue" => Format.to_int(r["a_hue"]),
          "trust" => Format.to_int(r["a_trust"]),
          "suspended" => Format.to_int(r["a_susp"]) > now,
          "strikes" => Format.to_int(r["a_strikes"])
        }
      }
    end)
  end

  def resolve_flags(mod, post_id, action, note \\ "") do
    require_staff(mod)
    pid = Format.to_int(post_id)
    post = Db.row("SELECT * FROM posts WHERE id = ?", [pid]) || Users.fail("Post not found.", 404)
    note = String.trim(to_string(note))

    Db.tx(fn ->
      status = if action == "dismiss", do: "dismissed", else: "actioned"

      base_res =
        case action do
          "dismiss" -> "Dismissed: post restored"
          "hide" -> "Post kept hidden"
          "delete" -> "Post deleted"
          _ -> Users.fail("Unknown action.")
        end

      resolution = base_res <> if(note != "", do: " — #{note}", else: "")

      Db.run(
        "UPDATE reports SET status = ?, resolved_by = ?, resolved_at = ?, resolution = ? WHERE post_id = ? AND status = 'open'",
        [status, mod["id"], Db.now(), resolution, pid]
      )

      case action do
        "dismiss" ->
          Db.run("UPDATE posts SET hidden_reason = NULL WHERE id = ?", [pid])

        "hide" ->
          Db.run("UPDATE posts SET hidden_reason = ? WHERE id = ?", [
            "Hidden by a moderator" <> if(note != "", do: ": #{note}", else: ""),
            pid
          ])

          Notify.notify(
            Format.to_int(post["user_id"]),
            "mod",
            Format.to_int(mod["id"]),
            Format.to_int(post["thread_id"]),
            pid,
            "A moderator hid your post" <> if(note != "", do: ": #{note}", else: ".")
          )

        "delete" ->
          Forum.delete_post(mod, pid, note)
      end

      Search.index_post(pid)
      mod_log(Format.to_int(mod["id"]), "flags_#{action}", "post", pid, note)
    end)

    :ok
  end

  def set_post_hidden(mod, post_id, hidden, reason \\ "") do
    require_staff(mod)
    pid = Format.to_int(post_id)
    reason = to_string(reason)
    val = if hidden, do: if(reason != "", do: reason, else: "Hidden by a moderator"), else: nil
    Db.run("UPDATE posts SET hidden_reason = ? WHERE id = ?", [val, pid])
    Search.index_post(pid)
    mod_log(Format.to_int(mod["id"]), if(hidden, do: "hide_post", else: "unhide_post"), "post", pid, reason)
    :ok
  end

  def update_thread(user, thread_id, changes) when is_map(changes) do
    tid = Format.to_int(thread_id)
    t = Forum.thread_row(tid) || Users.fail("Thread not found.", 404)
    staff = Users.staff?(user)
    own = Format.to_int(t["user_id"]) == Format.to_int(user["id"])

    Enum.each(Map.keys(changes), fn k ->
      author_may = k in ["title", "tags"] and own and Format.to_int(t["locked"]) == 0

      if not staff and not author_may do
        Users.fail("You can't change that on this thread.", 403)
      end
    end)

    Db.tx(fn ->
      log = []

      log =
        if Map.has_key?(changes, "pinned") do
          pin = !!changes["pinned"]
          Db.run("UPDATE threads SET pinned = ? WHERE id = ?", [if(pin, do: 1, else: 0), tid])
          log ++ [if(pin, do: "pinned", else: "unpinned")]
        else
          log
        end

      log =
        if Map.has_key?(changes, "locked") do
          lck = !!changes["locked"]
          Db.run("UPDATE threads SET locked = ? WHERE id = ?", [if(lck, do: 1, else: 0), tid])
          log ++ [if(lck, do: "locked", else: "unlocked")]
        else
          log
        end

      log =
        if Map.has_key?(changes, "categoryId") and Format.to_int(changes["categoryId"]) != Format.to_int(t["category_id"]) do
          to_cat = Db.row("SELECT * FROM categories WHERE id = ?", [Format.to_int(changes["categoryId"])]) || Users.fail("Unknown category.")
          posts = Format.to_int(t["reply_count"]) + 1
          Db.run("UPDATE threads SET category_id = ? WHERE id = ?", [to_cat["id"], tid])
          Db.run("UPDATE categories SET thread_count = thread_count - 1, post_count = post_count - ? WHERE id = ?", [posts, t["category_id"]])
          Db.run("UPDATE categories SET thread_count = thread_count + 1, post_count = post_count + ? WHERE id = ?", [posts, to_cat["id"]])
          log ++ ["moved to #{to_cat["name"]}"]
        else
          log
        end

      log =
        if Map.has_key?(changes, "title") do
          title = changes["title"] |> to_string() |> then(&Regex.replace(~r/\s+/, &1, " ")) |> String.trim()

          if String.length(title) < 10 or String.length(title) > 120 do
            Users.fail("Titles are 10 to 120 characters.")
          end

          if title != t["title"] do
            Db.run("UPDATE threads SET title = ? WHERE id = ?", [title, tid])
            Search.index_post(Format.to_int(t["first_post_id"]))
            log ++ ["retitled from \"#{t["title"]}\""]
          else
            log
          end
        else
          log
        end

      log =
        if Map.has_key?(changes, "tags") do
          tags = if is_list(changes["tags"]), do: changes["tags"], else: []
          Forum.set_thread_tags(tid, Forum.normalize_tags(tags))
          log ++ ["retagged"]
        else
          log
        end

      if log != [] and staff and not own do
        mod_log(Format.to_int(user["id"]), "update_thread", "thread", tid, Enum.join(log, ", "))
      end

      Forum.thread_row(tid)
    end)
  end

  def suspend_user(mod, user_id, days, reason) do
    require_staff(mod)
    uid = Format.to_int(user_id)
    days = Format.to_int(days)
    reason = String.trim(to_string(reason))
    u = Users.user_by_id(uid) || Users.fail("User not found.", 404)

    if Users.staff?(u) and mod["role"] != "admin" do
      Users.fail("Only an admin can suspend staff.", 403)
    end

    if uid == Format.to_int(mod["id"]) do
      Users.fail("You can't suspend yourself.")
    end

    until = if days > 0, do: Db.now() + days * 86_400, else: 0
    Db.run("UPDATE users SET suspended_until = ?, suspend_reason = ? WHERE id = ?", [until, if(days > 0, do: reason, else: ""), uid])

    mod_log(
      Format.to_int(mod["id"]),
      if(days > 0, do: "suspend", else: "unsuspend"),
      "user",
      uid,
      if(days > 0, do: "#{days} days: #{reason}", else: "")
    )

    Notify.notify(
      uid,
      "mod",
      Format.to_int(mod["id"]),
      nil,
      nil,
      if(days > 0, do: "Your account is suspended for #{days} days: #{reason}", else: "Your suspension was lifted.")
    )

    :ok
  end

  def set_role(admin, user_id, role) do
    uid = Format.to_int(user_id)

    if admin["role"] != "admin" do
      Users.fail("Only admins can change roles.", 403)
    end

    if role not in ["admin", "moderator", "member"] do
      Users.fail("Unknown role.")
    end

    if Format.to_int(admin["id"]) == uid do
      Users.fail("Ask another admin to change your own role.")
    end

    Db.run("UPDATE users SET role = ? WHERE id = ?", [role, uid])
    Users.refresh_trust(uid)
    mod_log(Format.to_int(admin["id"]), "set_role", "user", uid, role)
    :ok
  end

  def mod_log_list(limit \\ 80) do
    Db.rows(
      """
      SELECT l.*, a.display_name AS actor, CASE WHEN l.target_type = 'user' THEN (SELECT username FROM users WHERE id = l.target_id) END AS target_username
      FROM mod_log l LEFT JOIN users a ON a.id = l.actor_id ORDER BY l.id DESC LIMIT ?
      """,
      [limit]
    )
    |> Enum.map(fn r ->
      tt = to_string(r["target_type"])
      tid = Format.to_int(r["target_id"])
      tuser = to_string(r["target_username"] || "")

      href =
        case tt do
          "post" -> "/p/#{tid}"
          "thread" -> "/t/#{tid}"
          "user" -> "/u/#{String.downcase(tuser)}"
          _ -> "#"
        end

      label = if tt == "user", do: "@#{if tuser != "", do: tuser, else: "?"}", else: "#{tt} ##{tid}"

      %{
        "id" => Format.to_int(r["id"]),
        "actor" => to_string(r["actor"] || "system"),
        "action" => String.replace(to_string(r["action"]), "_", " "),
        "targetType" => tt,
        "targetId" => tid,
        "href" => href,
        "targetLabel" => label,
        "detail" => to_string(r["detail"] || ""),
        "createdAt" => Format.to_int(r["created_at"])
      }
    end)
  end

  def admin_user_list(q \\ "", sort \\ "recent") do
    order =
      case sort do
        "reputation" -> "reputation DESC"
        "posts" -> "post_count DESC"
        "flags" -> "flags DESC, created_at DESC"
        _ -> "created_at DESC"
      end

    pat = "%#{to_string(q)}%"

    Db.rows(
      """
      SELECT u.*, (SELECT COUNT(*) FROM reports r JOIN posts p ON p.id = r.post_id WHERE p.user_id = u.id) AS flags
      FROM users u WHERE u.username LIKE ? OR u.display_name LIKE ? OR u.email LIKE ? ORDER BY #{order} LIMIT 60
      """,
      [pat, pat, pat]
    )
    |> Enum.map(fn u ->
      Users.public_user(u)
      |> Map.put("email", to_string(u["email"]))
      |> Map.put("flags", Format.to_int(u["flags"]))
      |> Map.put("suspendReason", to_string(u["suspend_reason"] || ""))
    end)
  end

  def mod_dashboard_counts do
    %{
      "openFlags" => Db.val("SELECT COUNT(DISTINCT post_id) FROM reports WHERE status = 'open'") |> Format.to_int(),
      "hiddenPosts" => Db.val("SELECT COUNT(*) FROM posts WHERE hidden_reason IS NOT NULL AND deleted_at IS NULL") |> Format.to_int(),
      "suspended" => Db.val("SELECT COUNT(*) FROM users WHERE suspended_until > ?", [Db.now()]) |> Format.to_int(),
      "newUsers" => Db.val("SELECT COUNT(*) FROM users WHERE created_at >= ?", [Db.now() - 7 * 86_400]) |> Format.to_int(),
      "actions7d" => Db.val("SELECT COUNT(*) FROM mod_log WHERE created_at >= ?", [Db.now() - 7 * 86_400]) |> Format.to_int()
    }
  end

  def post_volume(days \\ 30) do
    start = Db.now() - days * 86_400

    counts =
      Db.rows("SELECT (created_at - ?) / 86400 AS d, COUNT(*) AS n FROM posts WHERE created_at >= ? GROUP BY d", [start, start])
      |> Map.new(fn r -> {Format.to_int(r["d"]), Format.to_int(r["n"])} end)

    Enum.map(0..(days - 1), fn d -> Map.get(counts, d, 0) end)
  end
end
