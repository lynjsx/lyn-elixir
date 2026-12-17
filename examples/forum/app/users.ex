defmodule Forum.App.Users do
  @moduledoc """
  Members, reputation (daily cap 200), trust levels (0-4), badges, leaderboard, and profile updates.
  """

  alias Lyn.Auth
  alias Lyn.Runtime.RpcError
  alias Forum.App.{Db, Format, Notify}

  @rep_daily_cap 200
  @hash_iterations 100_000

  @badges %{
    "first-post" => {"First Post", "Wrote a first reply or thread", "bronze", "✍️"},
    "conversationalist" => {"Conversationalist", "Wrote 25 posts", "silver", "💬"},
    "nice-answer" => {"Nice Answer", "A post scored 3 or more", "bronze", "👍"},
    "great-answer" => {"Great Answer", "A post scored 10 or more", "gold", "🏆"},
    "solver" => {"Solver", "A reply was accepted as the solution", "silver", "✅"},
    "popular" => {"Popular Thread", "Started a thread with 50 views", "bronze", "🔥"},
    "pollster" => {"Pollster", "Started a thread with a poll", "bronze", "📊"},
    "appreciated" => {"Appreciated", "Received 10 reactions", "bronze", "❤️"},
    "regular" => {"Regular", "Reached trust level 3", "gold", "⭐"},
    "welcome" => {"Welcome", "Joined Agora", "bronze", "👋"}
  }

  def badges, do: @badges
  def rep_daily_cap, do: @rep_daily_cap
  def hash_iterations, do: @hash_iterations

  def fail(message, status \\ 422) do
    raise RpcError.new(message, status)
  end

  def user_by_id(id) do
    Db.row("SELECT * FROM users WHERE id = ?", [Format.to_int(id)])
  end

  def user_by_name(username) do
    Db.row("SELECT * FROM users WHERE username = ?", [to_string(username)])
  end

  def public_user(u) do
    %{
      "id" => Format.to_int(u["id"]),
      "username" => to_string(u["username"]),
      "name" => to_string(u["display_name"]),
      "role" => to_string(u["role"]),
      "reputation" => Format.to_int(u["reputation"]),
      "trust" => Format.to_int(u["trust_level"]),
      "hue" => Format.to_int(u["hue"]),
      "bio" => to_string(u["bio"] || ""),
      "location" => to_string(u["location"] || ""),
      "postCount" => Format.to_int(u["post_count"]),
      "threadCount" => Format.to_int(u["thread_count"]),
      "solutionCount" => Format.to_int(u["solution_count"]),
      "createdAt" => Format.to_int(u["created_at"]),
      "lastSeenAt" => Format.to_int(u["last_seen_at"]),
      "suspendedUntil" => Format.to_int(u["suspended_until"])
    }
  end

  def staff?(nil), do: false
  def staff?(u), do: to_string(u["role"]) in ["admin", "moderator"]

  def suspended?(u), do: Format.to_int(u["suspended_until"]) > Db.now()

  def valid_username?(username) do
    Regex.match?(~r/^[A-Za-z][A-Za-z0-9_]{2,19}\z/, to_string(username))
  end

  def valid_email?(email) do
    Regex.match?(~r/^[^\s@]+@[^\s@]+\.[^\s@]+\z/, to_string(email))
  end

  def create_user(username, display_name, email, password, opts \\ []) do
    role = Keyword.get(opts, :role, "member")
    created_at = Keyword.get(opts, :created_at)
    pre_hash = Keyword.get(opts, :hash)

    username = String.trim(to_string(username))
    dn_trim = String.trim(to_string(display_name))
    display_name = if dn_trim != "", do: dn_trim, else: username
    email = String.trim(to_string(email))
    password = to_string(password)

    if not valid_username?(username) do
      fail("Usernames are 3 to 20 letters, digits or _, starting with a letter.")
    end

    if String.downcase(username) in ["admin", "system", "agora", "moderator", "everyone", "here"] do
      fail("That username is reserved.")
    end

    if not valid_email?(email) do
      fail("Enter a valid email address.")
    end

    if is_nil(pre_hash) and String.length(password) < 8 do
      fail("Passwords need at least 8 characters.")
    end

    if String.length(display_name) > 40 do
      fail("Display names are at most 40 characters.")
    end

    if Db.val("SELECT 1 FROM users WHERE username = ?", [username]) != nil do
      fail("That username is taken.")
    end

    if Db.val("SELECT 1 FROM users WHERE email = ?", [email]) != nil do
      fail("An account with that email already exists.")
    end

    at = created_at || Db.now()
    pw_hash = pre_hash || Auth.hash(password, iterations: @hash_iterations)
    hue = rem(:erlang.crc32(username), 360)
    trust = if role == "member", do: 0, else: 4

    id =
      Db.run(
        "INSERT INTO users (username, display_name, email, password_hash, role, hue, created_at, last_seen_at, trust_level) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        [username, display_name, email, pw_hash, role, hue, at, at, trust]
      )

    Db.run("INSERT INTO user_badges (user_id, badge, awarded_at) VALUES (?, ?, ?)", [id, "welcome", at])
    id
  end

  def verify_login(login, password) do
    trimmed = String.trim(to_string(login))
    password = to_string(password)
    u = Db.row("SELECT * FROM users WHERE username = ? OR email = ?", [trimmed, trimmed])

    if is_nil(u) do
      _ = Auth.verify(password, dummy_hash())
      nil
    else
      if Auth.verify(password, to_string(u["password_hash"] || "")) do
        u
      else
        nil
      end
    end
  end

  defp dummy_hash do
    case Lyn.State.get_global(:forum_auth, :dummy_hash) do
      nil ->
        h = Auth.hash("agora-dummy-timing-guard", iterations: @hash_iterations)
        Lyn.State.put_global(:forum_auth, :dummy_hash, h)
        h

      h ->
        h
    end
  end

  def touch_user(u) do
    if Db.now() - Format.to_int(u["last_seen_at"]) > 60 do
      Db.run("UPDATE users SET last_seen_at = ? WHERE id = ?", [Db.now(), u["id"]])
    end

    :ok
  end

  def add_reputation(user_id, delta, reason, post_id \\ nil, actor_id \\ nil, at \\ nil) do
    at = at || Db.now()
    uid = Format.to_int(user_id)
    delta = Format.to_int(delta)

    delta =
      if delta > 0 and String.starts_with?(reason, "upvote") do
        day_start = at - rem(at, 86_400)

        today =
          Db.val(
            "SELECT COALESCE(SUM(delta), 0) FROM reputation_events WHERE user_id = ? AND reason LIKE 'upvote%' AND created_at >= ?",
            [uid, day_start]
          )
          |> Format.to_int()

        max(0, min(delta, @rep_daily_cap - today))
      else
        delta
      end

    Db.run(
      "INSERT INTO reputation_events (user_id, delta, reason, post_id, actor_id, created_at) VALUES (?, ?, ?, ?, ?, ?)",
      [uid, delta, reason, post_id, actor_id, at]
    )

    if delta != 0 do
      Db.run("UPDATE users SET reputation = MAX(1, reputation + ?) WHERE id = ?", [delta, uid])
    end

    :ok
  end

  def refresh_trust(user_id) do
    uid = Format.to_int(user_id)

    case user_by_id(uid) do
      nil ->
        0

      u ->
        posts = Format.to_int(u["post_count"])
        rep = Format.to_int(u["reputation"])
        cur = Format.to_int(u["trust_level"])

        level =
          cond do
            staff?(u) -> 4
            posts >= 50 and rep >= 250 -> 3
            posts >= 15 and rep >= 50 -> 2
            posts >= 3 -> 1
            true -> 0
          end

        if level != cur do
          Db.run("UPDATE users SET trust_level = ? WHERE id = ?", [level, uid])

          if level > cur do
            Notify.notify(uid, "trust", nil, nil, nil, "You reached trust level #{level}. New abilities are unlocked.")
          end
        end

        level
    end
  end

  def award_badges(user_id) do
    uid = Format.to_int(user_id)

    case user_by_id(uid) do
      nil ->
        []

      u ->
        has =
          Db.rows("SELECT badge FROM user_badges WHERE user_id = ?", [uid])
          |> Enum.map(& &1["badge"])
          |> MapSet.new()

        checks = [
          {"first-post", fn -> Format.to_int(u["post_count"]) >= 1 end},
          {"conversationalist", fn -> Format.to_int(u["post_count"]) >= 25 end},
          {"nice-answer", fn -> Db.val("SELECT 1 FROM posts WHERE user_id = ? AND score >= 3 AND deleted_at IS NULL", [uid]) != nil end},
          {"great-answer", fn -> Db.val("SELECT 1 FROM posts WHERE user_id = ? AND score >= 10 AND deleted_at IS NULL", [uid]) != nil end},
          {"solver", fn -> Format.to_int(u["solution_count"]) >= 1 end},
          {"popular", fn -> Db.val("SELECT 1 FROM threads WHERE user_id = ? AND view_count >= 50 AND deleted_at IS NULL", [uid]) != nil end},
          {"pollster", fn -> Db.val("SELECT 1 FROM polls p JOIN threads t ON t.id = p.thread_id WHERE t.user_id = ?", [uid]) != nil end},
          {"appreciated", fn -> (Db.val("SELECT COUNT(*) FROM reactions r JOIN posts p ON p.id = r.post_id WHERE p.user_id = ? AND r.user_id != ?", [uid, uid]) |> Format.to_int()) >= 10 end},
          {"regular", fn -> Format.to_int(u["trust_level"]) >= 3 and not staff?(u) end}
        ]

        Enum.reduce(checks, [], fn {badge, check_fn}, acc ->
          if not MapSet.member?(has, badge) and check_fn.() do
            Db.run("INSERT OR IGNORE INTO user_badges (user_id, badge, awarded_at) VALUES (?, ?, ?)", [uid, badge, Db.now()])
            Notify.notify(uid, "badge", nil, nil, nil, badge)
            acc ++ [badge]
          else
            acc
          end
        end)
    end
  end

  def settle_user(user_id) do
    refresh_trust(user_id)
    award_badges(user_id)
    :ok
  end

  def user_badges(user_id) do
    Db.rows("SELECT * FROM user_badges WHERE user_id = ? ORDER BY awarded_at DESC", [Format.to_int(user_id)])
    |> Enum.map(fn r ->
      {name, desc, tier, icon} = Map.get(@badges, r["badge"], {r["badge"], "", "bronze", "🏅"})

      %{
        "badge" => r["badge"],
        "name" => name,
        "description" => desc,
        "tier" => tier,
        "icon" => icon,
        "awardedAt" => Format.to_int(r["awarded_at"])
      }
    end)
  end

  def reputation_series(user_id, days \\ 60) do
    uid = Format.to_int(user_id)
    start = Db.now() - days * 86_400

    before =
      Db.val("SELECT COALESCE(SUM(delta), 0) FROM reputation_events WHERE user_id = ? AND created_at < ?", [uid, start])
      |> Format.to_int()

    by_day =
      Db.rows("SELECT (created_at - ?) / 86400 AS d, SUM(delta) AS s FROM reputation_events WHERE user_id = ? AND created_at >= ? GROUP BY d", [start, uid, start])
      |> Map.new(fn r -> {Format.to_int(r["d"]), Format.to_int(r["s"])} end)

    {series_rev, _} =
      Enum.reduce(0..(days - 1), {[], 1 + before}, fn d, {acc, total} ->
        t2 = total + Map.get(by_day, d, 0)
        {[max(1, t2) | acc], t2}
      end)

    Enum.reverse(series_rev)
  end

  def reputation_history(user_id, limit \\ 15) do
    Db.rows(
      """
      SELECT e.*, p.thread_id, t.title FROM reputation_events e
      LEFT JOIN posts p ON p.id = e.post_id LEFT JOIN threads t ON t.id = p.thread_id
      WHERE e.user_id = ? ORDER BY e.created_at DESC, e.id DESC LIMIT ?
      """,
      [Format.to_int(user_id), limit]
    )
    |> Enum.map(fn r ->
      %{
        "reason" => to_string(r["reason"]),
        "delta" => Format.to_int(r["delta"]),
        "createdAt" => Format.to_int(r["created_at"]),
        "postId" => if(r["post_id"] != nil, do: Format.to_int(r["post_id"]), else: nil),
        "threadId" => if(r["thread_id"] != nil, do: Format.to_int(r["thread_id"]), else: nil),
        "title" => r["title"]
      }
    end)
  end

  def leaderboard(period \\ "week", limit \\ 25) do
    list =
      if period == "all" do
        Db.rows("SELECT *, reputation AS gained FROM users ORDER BY reputation DESC, id LIMIT ?", [limit])
      else
        since = Db.now() - if(period == "month", do: 30, else: 7) * 86_400

        Db.rows(
          """
          SELECT u.*, SUM(e.delta) AS gained FROM reputation_events e JOIN users u ON u.id = e.user_id
          WHERE e.created_at >= ? GROUP BY u.id HAVING gained > 0 ORDER BY gained DESC, u.id LIMIT ?
          """,
          [since, limit]
        )
      end

    Enum.map(list, fn u -> Map.put(public_user(u), "gained", Format.to_int(u["gained"])) end)
  end

  def online_users do
    Db.rows("SELECT * FROM users WHERE last_seen_at >= ? ORDER BY last_seen_at DESC LIMIT 30", [Db.now() - 900])
    |> Enum.map(&public_user/1)
  end

  def suggest_users(prefix, limit \\ 6) do
    clean = Regex.replace(~r/[^A-Za-z0-9_]/, to_string(prefix), "")

    Db.rows(
      "SELECT * FROM users WHERE username LIKE ? ESCAPE '\\' OR display_name LIKE ? ORDER BY post_count DESC LIMIT ?",
      [clean <> "%", clean <> "%", limit]
    )
    |> Enum.map(fn u ->
      %{
        "username" => to_string(u["username"]),
        "name" => to_string(u["display_name"]),
        "hue" => Format.to_int(u["hue"])
      }
    end)
  end

  def update_profile(user_id, display_name, bio, location, hue, notify_mentions, notify_reactions) do
    uid = Format.to_int(user_id)
    dn = String.trim(to_string(display_name))
    bio_s = String.trim(to_string(bio))
    loc_s = location |> to_string() |> String.trim() |> String.slice(0, 60)

    if dn == "" or String.length(dn) > 40 do
      fail("Display names are 1 to 40 characters.")
    end

    if String.length(bio_s) > 600 do
      fail("Bios are at most 600 characters.")
    end

    h = rem(rem(Format.to_int(hue), 360) + 360, 360)

    Db.run(
      "UPDATE users SET display_name = ?, bio = ?, location = ?, hue = ?, notify_mentions = ?, notify_reactions = ? WHERE id = ?",
      [dn, bio_s, loc_s, h, if(notify_mentions, do: 1, else: 0), if(notify_reactions, do: 1, else: 0), uid]
    )

    public_user(user_by_id(uid))
  end

  def change_password(user_id, current, new_pw) do
    uid = Format.to_int(user_id)
    u = user_by_id(uid)
    new_s = to_string(new_pw)

    if is_nil(u) or not Auth.verify(to_string(current), to_string(u["password_hash"] || "")) do
      fail("Your current password is not right.")
    end

    if String.length(new_s) < 8 do
      fail("Passwords need at least 8 characters.")
    end

    Db.run("UPDATE users SET password_hash = ? WHERE id = ?", [Auth.hash(new_s, iterations: @hash_iterations), uid])
    :ok
  end
end
