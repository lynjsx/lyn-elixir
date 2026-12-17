defmodule Forum.App.Seed do
  @moduledoc """
  Deterministic demo content matching phpeir/examples/forum/ui/Data/seed.lyn:
  10 members, 12 categories (with subcategories & Staff Lounge), 10 tags, 16 rich threads
  (plus 1 spam thread), replies, votes, reactions, a poll, accepted solutions, edit history diff,
  open & resolved flags, mod_log entries, and 2 private message conversations.
  """

  alias Lyn.Auth
  alias Forum.App.{Db, Format, Forum, Messages, Moderation, Search, Users}

  @demo_password "agora-demo"

  def demo_password, do: @demo_password

  def seed_forum do
    :rand.seed(:exsss, {20261204, 20261204, 20261204})
    now = Db.now()
    pw_hash = Auth.hash(@demo_password, iterations: 100_000)

    Db.tx(fn ->
      people = [
        {"ada", "Ada Okafor", "admin", 400, "Runs Agora. Backend engineer, SQLite enthusiast, occasional potter.", "Lagos"},
        {"mira", "Mira Castellanos", "moderator", 380, "Moderator. Frontend and accessibility. Ask me about focus management.", "Valencia"},
        {"tomas", "Tomás Ferreira", "member", 360, "PHP since 5.2. Now mostly queues, caches and the occasional Go service.", "Porto"},
        {"priya", "Priya Raman", "member", 340, "Data engineer. Postgres by day, SQLite by night.", "Bengaluru"},
        {"kenji", "Kenji Watanabe", "member", 300, "Design systems and CSS that behaves.", "Osaka"},
        {"sam", "Sam Delaney", "member", 250, "Bootcamp grad, first dev job. Asking lots of questions.", "Dublin"},
        {"noor", "Noor Haddad", "member", 220, "SRE. I break things on purpose so they don't break by accident.", "Amman"},
        {"zoe", "Zoe Lindqvist", "member", 120, "Indie hacker. Shipping a habit tracker nobody asked for.", "Malmö"},
        {"felix", "Felix Brandt", "member", 12, "", "Hamburg"},
        {"dealsdaily", "Cheap Deals", "member", 10, "", ""}
      ]

      u =
        Enum.reduce(people, %{}, fn {name, display, role, days_ago, bio, loc}, acc ->
          id = Users.create_user(name, display, "#{name}@agora.test", @demo_password, role: role, created_at: now - days_ago * 86_400, hash: pw_hash)
          Db.run("UPDATE users SET bio = ?, location = ? WHERE id = ?", [bio, loc, id])
          Map.put(acc, name, id)
        end)

      cats = [
        {"announcements", nil, "Announcements", "News about Agora itself.", "#dc2626", 0, 4, 0, 0},
        {"help", nil, "Help & Questions", "Stuck? Ask here. Mark the answer that solved it.", "#2563eb", 1, 0, 0, 1},
        {"backend", "help", "Backend & PHP", "Servers, frameworks, queues, APIs.", "#7c3aed", 0, 0, 0, 1},
        {"frontend", "help", "Frontend", "HTML, CSS, JavaScript and accessibility.", "#db2777", 1, 0, 0, 1},
        {"databases", "help", "Databases", "SQL, indexing, migrations, data modelling.", "#0891b2", 2, 0, 0, 1},
        {"devops", "help", "DevOps", "Deploys, containers, monitoring, incidents.", "#ea580c", 3, 0, 0, 1},
        {"show", nil, "Show & Tell", "Share what you built and get feedback.", "#16a34a", 2, 1, 0, 0},
        {"discussion", nil, "Discussion", "Opinions, careers, industry talk.", "#ca8a04", 3, 0, 0, 0},
        {"careers", "discussion", "Careers", "Interviews, salaries, growing as an engineer.", "#9333ea", 0, 0, 0, 0},
        {"off-topic", "discussion", "Off-topic", "Anything else. Be kind.", "#64748b", 1, 0, 0, 0},
        {"meta", nil, "Meta", "Feedback about this forum.", "#475569", 4, 0, 0, 0},
        {"staff", nil, "Staff Lounge", "Private to moderators and admins.", "#111827", 5, 4, 1, 0}
      ]

      c =
        Enum.reduce(cats, %{}, fn {slug, parent, name, desc, color, pos, min_trust, staff_only, qa}, acc ->
          pid = if parent != nil, do: Map.fetch!(acc, parent), else: nil

          cid =
            Db.run(
              "INSERT INTO categories (parent_id, slug, name, description, color, position, min_trust_to_post, staff_only, qa) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
              [pid, slug, name, desc, color, pos, min_trust, staff_only, qa]
            )

          Map.put(acc, slug, cid)
        end)

      for {name, desc} <- [
            {"php", "The language"},
            {"sqlite", "The embedded database"},
            {"postgres", "PostgreSQL"},
            {"css", "Styling the web"},
            {"accessibility", "Making things usable by everyone"},
            {"performance", "Making things fast"},
            {"security", "Keeping things safe"},
            {"career", "Jobs and growth"},
            {"testing", "Automated tests"},
            {"docker", "Containers"}
          ] do
        Db.run("INSERT INTO tags (name, description) VALUES (?, ?)", [name, desc])
      end

      all_ids = Enum.map(people, fn {name, _, _, _, _, _} -> Map.fetch!(u, name) end)
      by_id = fn name -> Users.user_by_id(Map.fetch!(u, name)) end

      post_ids =
        seed_threads()
        |> Enum.with_index()
        |> Enum.reduce(%{}, fn {t, ti}, pids_acc ->
          start = now - trunc(t["days"] * 86_400)

          res =
            Forum.create_thread(
              by_id.(t["by"]),
              Map.fetch!(c, t["cat"]),
              t["title"],
              t["body"],
              Map.get(t, "tags", []),
              Map.get(t, "poll"),
              start
            )

          thread_id = res["threadId"]

          ids =
            Enum.reduce(Map.get(t, "replies", []), [res["postId"]], fn r, id_acc ->
              {who, hrs, rbody, reply_idx} =
                case r do
                  {w, h, b} -> {w, h, b, nil}
                  {w, h, b, idx} -> {w, h, b, idx}
                end

              at = min(now - 60, start + trunc(hrs * 3600))
              reply_to = if reply_idx != nil, do: Enum.at(id_acc, reply_idx), else: nil
              p = Forum.create_post(by_id.(who), thread_id, rbody, reply_to, at)
              id_acc ++ [p["postId"]]
            end)

          quality_list = Map.get(t, "quality", [])

          ids
          |> Enum.with_index()
          |> Enum.each(fn {pid, k} ->
            quality = Enum.at(quality_list, k) || if(k == 0, do: 4, else: 2)
            author_id = Db.val("SELECT user_id FROM posts WHERE id = ?", [pid]) |> Format.to_int()
            posted_at = Db.val("SELECT created_at FROM posts WHERE id = ?", [pid]) |> Format.to_int()

            voters =
              all_ids
              |> Enum.reject(fn id -> id == author_id or id == u["dealsdaily"] end)
              |> Enum.shuffle()

            n = max(0, min(length(voters), abs(quality) + rand_between(-1, 2)))

            voters
            |> Enum.take(n)
            |> Enum.with_index()
            |> Enum.each(fn {voter, vi} ->
              Forum.vote_post(Users.user_by_id(voter), pid, if(quality < 0, do: -1, else: 1), min(now - 30, posted_at + 1800 + vi * 2400))
            end)

            if rand_between(0, 2) == 0 and quality > 0 do
              emojis = Enum.shuffle(Forum.reactions())

              voters
              |> Enum.take(rand_between(1, 4))
              |> Enum.with_index()
              |> Enum.each(fn {voter, vi} ->
                Forum.toggle_reaction(Users.user_by_id(voter), pid, Enum.at(emojis, rem(vi, 2)), min(now - 30, posted_at + 3600))
              end)
            end
          end)

          if Map.has_key?(t, "poll") do
            poll_id = Db.val("SELECT id FROM polls WHERE thread_id = ?", [thread_id]) |> Format.to_int()
            options = Db.rows("SELECT id FROM poll_options WHERE poll_id = ? ORDER BY position", [poll_id]) |> Enum.map(&Format.to_int(&1["id"]))
            picks = {1, 1, 0, 2, 1, 0, 3, 1, 4, 2}

            all_ids
            |> Enum.with_index()
            |> Enum.each(fn {voter, k} ->
              pick = elem(picks, rem(k, 10))
              Db.run("INSERT OR IGNORE INTO poll_votes (poll_id, option_id, user_id) VALUES (?, ?, ?)", [poll_id, Enum.at(options, pick), voter])
            end)
          end

          if Map.has_key?(t, "solved") do
            Forum.toggle_solution(by_id.(t["by"]), Enum.at(ids, t["solved"]), min(now - 30, start + 86_400))
          end

          views =
            case Map.get(t, "views", 0) do
              v when is_integer(v) and v > 0 -> v
              _ -> 12 + length(ids) * rand_between(6, 19)
            end

          Db.run(
            "UPDATE threads SET view_count = ?, pinned = ?, locked = ? WHERE id = ?",
            [views, if(Map.get(t, "pinned"), do: 1, else: 0), if(Map.get(t, "locked"), do: 1, else: 0), thread_id]
          )

          Forum.recompute_hot(thread_id)

          Enum.each(all_ids, fn reader ->
            if rand_between(0, 3) > 0 do
              Db.run("INSERT OR REPLACE INTO thread_reads (user_id, thread_id, last_number) VALUES (?, ?, ?)", [reader, thread_id, max(1, length(ids) - rand_between(0, 2))])
            end
          end)

          Map.put(pids_acc, ti, ids)
        end)

      # One edit with history, to show the revision diff.
      edited = Enum.at(post_ids[2], 1)

      Db.run(
        "INSERT INTO post_revisions (post_id, editor_id, body, reason, created_at) VALUES (?, ?, ?, ?, ?)",
        [
          edited,
          u["tomas"],
          "Use a covering index. Add an index on (user_id, created_at) and SQLite can answer the query without touching the table.",
          "Added EXPLAIN output",
          now - 20 * 86_400
        ]
      )

      Db.run("UPDATE posts SET edited_at = ?, edit_count = 1 WHERE id = ?", [now - 20 * 86_400, edited])

      # Flags waiting for the moderators.
      spam =
        Forum.create_thread(
          Users.user_by_id(u["dealsdaily"]),
          c["off-topic"],
          "Best deals on premium hosting, limited time only!!!",
          "Get **90% off** premium hosting today. Visit our site for the crypto giveaway, free followers and more. Don't miss out, offer ends soon.",
          [],
          nil,
          now - 5 * 3600
        )

      for {who, k} <- [{"priya", 0}, {"kenji", 1}] do
        Db.run(
          "INSERT INTO reports (post_id, reporter_id, reason, detail, created_at) VALUES (?, ?, 'spam', ?, ?)",
          [spam["postId"], u[who], if(k == 0, do: "Account created today, only post is an ad.", else: ""), now - (4 - k) * 3600]
        )
      end

      Db.run(
        "INSERT INTO reports (post_id, reporter_id, reason, detail, created_at) VALUES (?, NULL, 'spam', 'Automatic: contains the watched word \"crypto giveaway\"', ?)",
        [spam["postId"], now - 5 * 3600]
      )

      Db.run("UPDATE posts SET hidden_reason = 'Hidden after community flags (Spam or advertising)' WHERE id = ?", [spam["postId"]])
      Search.index_post(spam["postId"])

      rude = Enum.at(post_ids[5], 4)

      Db.run(
        "INSERT INTO reports (post_id, reporter_id, reason, detail, created_at) VALUES (?, ?, 'rude', 'The last sentence is a bit much, maybe have a look.', ?)",
        [rude, u["zoe"], now - 26 * 3600]
      )

      dismissed_post = Enum.at(post_ids[1], 2)

      Db.run(
        "INSERT INTO reports (post_id, reporter_id, reason, detail, status, resolved_by, resolved_at, resolution, created_at) VALUES (?, ?, 'off-topic', '', 'dismissed', ?, ?, 'Dismissed: post restored — On topic for the thread', ?)",
        [dismissed_post, u["sam"], u["mira"], now - 9 * 86_400, now - 10 * 86_400]
      )

      Moderation.mod_log(u["mira"], "flags_dismiss", "post", dismissed_post, "On topic for the thread")
      Db.run("UPDATE mod_log SET created_at = ? WHERE id = (SELECT MAX(id) FROM mod_log)", [now - 9 * 86_400])

      welcome_thread_id = Db.val("SELECT thread_id FROM posts WHERE id = ?", [Enum.at(post_ids[0], 0)]) |> Format.to_int()
      Moderation.mod_log(u["ada"], "update_thread", "thread", welcome_thread_id, "pinned")
      Db.run("UPDATE mod_log SET created_at = ? WHERE id = (SELECT MAX(id) FROM mod_log)", [now - 30 * 86_400])

      # Private messages.
      cid =
        Messages.start_conversation(
          Users.user_by_id(u["tomas"]),
          ["sam"],
          "Your queue question — want to pair on it?",
          "Hey Sam, saw your thread about the job queue. Happy to do a 30-minute call this week if it helps. I've made every mistake in that area at least twice :sweat_smile:",
          now - 3 * 86_400
        )

      Messages.add_message(Users.user_by_id(u["sam"]), cid, "That would be amazing, thank you! Thursday after 17:00 CET works for me.", now - 3 * 86_400 + 5400)
      Messages.add_message(Users.user_by_id(u["tomas"]), cid, "Thursday 17:30 it is. Bring the `EXPLAIN QUERY PLAN` output for the polling query.", now - 2 * 86_400)

      cid2 =
        Messages.start_conversation(
          Users.user_by_id(u["mira"]),
          ["ada", "noor"],
          "Moderation rota for December",
          "Proposal:\n\n| Week | Primary | Backup |\n| --- | --- | --- |\n| 49 | Mira | Noor |\n| 50 | Ada | Mira |\n| 51 | Noor | Ada |\n\nObjections?",
          now - 4 * 86_400
        )

      Messages.add_message(Users.user_by_id(u["ada"]), cid2, "Works for me. @noor ok with week 51 even though it's the holidays?", now - 4 * 86_400 + 7200)
      Messages.add_message(Users.user_by_id(u["noor"]), cid2, "Yep, I'll be home anyway. :+1:", now - 1 * 86_400)

      Enum.each(all_ids, fn id ->
        Users.settle_user(id)
        Db.run("UPDATE users SET last_seen_at = ? WHERE id = ?", [now - rand_between(0, 3) * rand_between(60, 9000), id])
      end)

      Db.run("UPDATE notifications SET read_at = created_at + 3600 WHERE created_at < ?", [now - 2 * 86_400])
      Db.run("UPDATE users SET last_seen_at = ? WHERE username = ?", [now - 5 * 3600, "dealsdaily"])
    end)

    :ok
  end

  defp rand_between(lo, hi) when lo <= hi do
    lo + :rand.uniform(hi - lo + 1) - 1
  end

  defp seed_threads do
    [
      %{
        "cat" => "announcements",
        "by" => "ada",
        "days" => 42,
        "pinned" => true,
        "tags" => [],
        "views" => 412,
        "title" => "Welcome to Agora: how this forum works",
        "body" => """
        Welcome! Agora is a place to ask questions, share what you build and talk shop. A few things that make it work:

        ### Trust levels
        Everyone starts at **New**. As you post and people find your posts useful you move up, and more features unlock:

        | Level | How | Unlocks |
        | --- | --- | --- |
        | 0 New | Sign up | Posting (slowly), reactions, up-votes |
        | 1 Basic | 3 posts | Flags, private messages, polls |
        | 2 Member | 15 posts, 50 rep | Down-votes, faster posting |
        | 3 Regular | 50 posts, 250 rep | Your flags hide posts at once |

        ### Questions and answers
        In the **Help** categories, the person who asked can mark the reply that solved it. That reply gets pinned under the question and its author gets +15 reputation.

        ### Formatting
        Markdown works: `code`, **bold**, *italic*, > quotes, lists, tables, ```fenced code```, ||spoilers|| and :tada: emoji. Mention someone with @mira and they'll be notified.

        Be kind, be specific, and search before you ask. :wave:
        """,
        "replies" => [
          {"mira", 3, "Thanks Ada! One tip from the moderators: if you see something that breaks the rules, **flag it** rather than replying to it. Flags from Regulars hide a post immediately while we take a look."},
          {"sam", 30, "Just joined. Is there a way to get notified about every reply in one thread but not others?"},
          {"ada", 31, "Yes: use the bell button at the top of the thread. **Watching** notifies you of every post, **Tracking** shows an unread count, **Muted** hides it from your notifications entirely (except direct @mentions).", 2}
        ]
      },
      %{
        "cat" => "backend",
        "by" => "sam",
        "days" => 6,
        "solved" => 4,
        "tags" => ["php", "performance", "sqlite"],
        "quality" => [5, 3, 1, 4, 9, 2],
        "title" => "Job queue table gets slower every week, polling query takes 800 ms",
        "body" => """
        We run a small job queue in SQLite (yes, I know). Workers poll every second with:

        ```sql
        SELECT * FROM jobs
        WHERE status = 'pending' AND run_at <= :now
        ORDER BY priority DESC, run_at
        LIMIT 10;
        ```

        The table has about 2 million rows now, nearly all `done`. The query started at ~5 ms and is now 800 ms. There's an index on `status`. What am I missing?
        """,
        "replies" => [
          {"priya", 2, "An index on `status` alone is almost useless when 99.9% of rows share one value... wait, no, it's the opposite here: `pending` is rare, so it *should* be selective. Can you post `EXPLAIN QUERY PLAN`?"},
          {"sam", 3, "```\nQUERY PLAN\n`--SCAN jobs USING INDEX jobs_status\n   `--USE TEMP B-TREE FOR ORDER BY\n```\n\nSo it's using the index at least?", 1},
          {"noor", 5, "Are you ever deleting `done` jobs? 2M rows of history in the hot table is going to hurt everything, not just this query. Move them to `jobs_archive` nightly."},
          {"tomas", 8, """
          Two things are going on.

          1. **The temp B-tree.** SQLite finds the pending rows via `jobs_status`, then has to sort them. Make the index match the whole query so it can walk it in order and stop after 10:

          ```sql
          CREATE INDEX jobs_ready ON jobs (status, priority DESC, run_at);
          ```

          2. **A partial index is even better** here, because you only ever poll pending jobs:

          ```sql
          CREATE INDEX jobs_pending ON jobs (priority DESC, run_at) WHERE status = 'pending';
          ```

          It stays tiny no matter how much history you keep. With that, the plan becomes `SEARCH jobs USING INDEX jobs_pending` and no temp B-tree. I'd still do what @noor says and archive old rows.

          Also run `ANALYZE` once after creating it so the planner has statistics.
          """, 1},
          {"sam", 26, "The partial index did it: **800 ms → 0.4 ms**. :tada: And we're archiving now. Thank you all, marking Tomás's answer.", 4}
        ]
      },
      %{
        "cat" => "databases",
        "by" => "priya",
        "days" => 21,
        "solved" => 1,
        "tags" => ["sqlite", "performance"],
        "quality" => [6, 8, 3],
        "title" => "Covering indexes in SQLite: when does the planner actually use them?",
        "body" => "I keep reading that SQLite will answer a query from the index alone if the index has every column the query needs. In my tests it sometimes still reads the table. What are the rules?\n\n```sql\nCREATE INDEX posts_user ON posts (user_id, created_at);\nSELECT id, created_at FROM posts WHERE user_id = ? ORDER BY created_at DESC LIMIT 20;\n```",
        "replies" => [
          {"tomas", 5, "Use a covering index. Add an index on `(user_id, created_at)` and SQLite can answer the query without touching the table.\n\nYour query also selects `id`, which is the rowid, and every index entry already stores the rowid, so `posts_user` *does* cover this query. `EXPLAIN QUERY PLAN` should say `USING COVERING INDEX posts_user`. If you add `body` to the select list, it can't cover it any more."},
          {"priya", 9, "You're right, it says `COVERING INDEX` now. My earlier test selected `*` without me noticing. Thanks!", 1}
        ]
      },
      %{
        "cat" => "frontend",
        "by" => "kenji",
        "days" => 15,
        "solved" => 2,
        "tags" => ["css", "accessibility"],
        "quality" => [4, 2, 7, 1],
        "title" => "Focus outline disappears on buttons inside a dialog in Safari",
        "body" => "I have a custom dialog (`<dialog>` element, opened with `showModal()`). Keyboard focus moves into it fine, but the focus ring is invisible on the buttons, only in Safari. Outside the dialog it's fine. I'm using `:focus-visible { outline: 2px solid var(--ring) }`.",
        "replies" => [
          {"zoe", 1, "Is `--ring` defined on `:root`? `<dialog>` in the top layer still inherits custom properties, so that shouldn't be it... :thinking:"},
          {"mira", 2, """
          This is the `::backdrop` + `overflow` combination. Check whether the dialog has `overflow: hidden` and the outline is drawn *outside* the button's box: Safari clips it at the dialog edge when the buttons sit flush with the padding box.

          Two fixes, pick one:

          ```css
          dialog :focus-visible { outline-offset: -2px; }
          /* or */
          dialog { overflow: visible; }
          ```

          And please keep a visible focus style no matter what: it's WCAG 2.4.7.
          """},
          {"kenji", 4, "`outline-offset: -2px` fixed it. I had `overflow: hidden` for the rounded corners. Thanks @mira!", 2}
        ]
      },
      %{
        "cat" => "show",
        "by" => "zoe",
        "days" => 3,
        "tags" => ["php", "sqlite"],
        "quality" => [9, 3, 2, 4, 1],
        "title" => "I shipped a habit tracker with a 9 KB frontend. Here is how",
        "body" => """
        After two rewrites in heavy frameworks I rebuilt **Streaky** with server-rendered pages and tiny islands of interactivity. Numbers:

        - First load: **9 KB** of JavaScript (gzipped), most of it the runtime
        - Time to interactive on a low-end phone: 0.6 s
        - One SQLite file, backed up with `sqlite3 .backup` every hour

        What I'd do differently: start with the database schema, not the UI. Happy to answer questions!
        """,
        "replies" => [
          {"kenji", 2, "Love this. What do you do for the streak calendar? That looks like it'd need a lot of client-side rendering."},
          {"zoe", 3, "It's just server-rendered SVG! 365 `<rect>`s. Only the \"mark today\" button is interactive.", 1},
          {"tomas", 7, "How do you handle the hourly backup while writes are happening? WAL mode?"},
          {"zoe", 8, "Yes, WAL, and `.backup` uses the online backup API so it's consistent. Restore-tested monthly (learned that one the hard way).", 3},
          {"felix", 30, "This is really cool. I'm new here, is the source on GitHub?"}
        ]
      },
      %{
        "cat" => "careers",
        "by" => "noor",
        "days" => 9,
        "tags" => ["career"],
        "quality" => [6, 4, 3, 1, -3, 5, 2],
        "poll" => %{
          "question" => "How did you get your current job?",
          "options" => ["Applied cold", "Referral from someone I know", "Recruiter reached out", "Internal move", "Freelance turned full-time"],
          "multiple" => false,
          "days" => 0
        },
        "title" => "Poll: how did you land your current role?",
        "body" => "Curious how people here actually got hired. In my circles it's almost all referrals, but I suspect that's survivorship bias. Vote in the poll and share stories below if you like.",
        "replies" => [
          {"tomas", 2, "Referral, every time for the last 12 years. Cold applications never got me past the first screen, even with a decent CV."},
          {"sam", 4, "Cold applied! 140 applications, 9 interviews, 1 offer. It works, it's just a numbers game."},
          {"priya", 6, "Recruiter, but only because of a conference talk I gave. Public work is a referral that scales."},
          {"dealsdaily", 9, "Honestly if you're still applying cold in 2026 you're doing it wrong and wasting everyone's time, just stop."},
          {"ada", 11, "@sam 140 applications takes real persistence. Congratulations on the offer, and thanks for sharing the real numbers, it helps people who are in the middle of it.", 2},
          {"kenji", 20, "Internal move from support to frontend. Underrated path!"}
        ]
      },
      %{
        "cat" => "devops",
        "by" => "felix",
        "days" => 1.5,
        "tags" => ["docker"],
        "quality" => [2, 3],
        "title" => "Docker container exits immediately with code 0, no logs",
        "body" => "My image builds fine but `docker run myapp` exits right away with status 0 and `docker logs` is empty. The Dockerfile ends with:\n\n```dockerfile\nCMD [\"php\", \"-S\", \"0.0.0.0:8080\", \"-t\", \"public\"] &\n```\n\nAny idea?",
        "replies" => [
          {"noor", 1, "That trailing `&` is the problem: it's not valid in the exec form, so Docker falls back to... actually it should fail to parse. Can you post `docker inspect --format '{{json .Config.Cmd}}' myapp`?"}
        ]
      },
      %{
        "cat" => "backend",
        "by" => "tomas",
        "days" => 12,
        "tags" => ["php", "security"],
        "quality" => [8, 5, 6, 2],
        "title" => "PSA: password_hash() and long passwords (bcrypt truncates at 72 bytes)",
        "body" => """
        Reminder that `PASSWORD_BCRYPT` only uses the first **72 bytes** of the password. Two passwords that share their first 72 bytes verify against each other's hash.

        Options:

        1. Use `PASSWORD_ARGON2ID` if your PHP has it.
        2. Pre-hash with HMAC: `password_hash(base64_encode(hash_hmac('sha384', $pw, $pepper, true)), PASSWORD_BCRYPT)`. Base64 matters: raw binary can contain NUL bytes, which bcrypt also truncates at.
        3. Limit passwords to 72 bytes and say so.

        Don't pre-hash with plain `sha256()` without base64 for the same NUL-byte reason.
        """,
        "replies" => [
          {"priya", 3, "Good one. Worth adding: `password_needs_rehash()` on every login lets you migrate existing hashes to Argon2id gradually."},
          {"ada", 5, "Agora does exactly that on login, for what it's worth. :sweat_smile:", 1},
          {"noor", 9, "And rate-limit the login endpoint. The best hash doesn't help if someone can try 10k passwords a second against it."}
        ]
      },
      %{
        "cat" => "off-topic",
        "by" => "kenji",
        "days" => 4,
        "tags" => [],
        "quality" => [3, 2, 2, 1, 2],
        "title" => "What is on your desk right now? (setup thread)",
        "body" => "Post your setup! Mine: a 14\" laptop on a cardboard box, a split keyboard I'm still slow on, and a plant that is clearly dying. :coffee:",
        "replies" => [
          {"zoe", 1, "A standing desk I never stand at and three monitors, one of which shows only Slack. ||The plant is plastic.||"},
          {"sam", 2, "Kitchen table. One monitor borrowed from my flatmate."},
          {"noor", 5, "Two laptops (work + personal), a pager-duty phone face down, and a rubber duck named Incident."},
          {"mira", 9, "A screen reader running at 400 words per minute because I test with it daily. Highly recommend everyone tries it for an hour."}
        ]
      },
      %{
        "cat" => "meta",
        "by" => "priya",
        "days" => 7,
        "tags" => [],
        "quality" => [5, 3, 2],
        "title" => "Feature request: search operators like author: and is:solved",
        "body" => "Would love to filter search results by author and by solved state. Something like `author:tomas is:solved sqlite`.",
        "replies" => [
          {"ada", 20, """
          Done! :rocket: Search now understands:

          - `author:name`, `tag:name`, `in:category`
          - `is:solved`, `is:unsolved`, `is:unanswered`, `is:thread`
          - `after:2026-11-01`
          - `"exact phrases"`, `-excluded` words and `prefix*`

          Results are ranked by relevance (titles count six times more than bodies) and the matching words are highlighted.
          """},
          {"priya", 22, "Wow, that was fast. `author:tomas is:solved index` gives exactly what I wanted. Thanks!", 1}
        ]
      },
      %{
        "cat" => "frontend",
        "by" => "sam",
        "days" => 0.6,
        "tags" => ["accessibility"],
        "quality" => [2],
        "title" => "Should icon-only buttons have aria-label or visually hidden text?",
        "body" => "I have a row of icon buttons (edit, delete, share). Is `aria-label` enough, or should I put visually hidden text inside? Is one better for translation?",
        "replies" => []
      },
      %{
        "cat" => "databases",
        "by" => "noor",
        "days" => 2,
        "tags" => ["postgres", "performance"],
        "quality" => [4, 3, 2],
        "title" => "Postgres: VACUUM not reclaiming space after big DELETE",
        "body" => "Deleted 40M rows from an events table, ran `VACUUM`, and the table is the same size on disk. `VACUUM FULL` locks the table for too long in production. What are my options?",
        "replies" => [
          {"priya", 2, "Plain `VACUUM` marks the space reusable but only returns it to the OS when the free pages are at the end of the file. Look at `pg_repack`: it rebuilds the table online with only a brief lock at the end."},
          {"tomas", 6, "And for next time: partition by month and `DROP` old partitions instead of `DELETE`. Instant and no bloat.", 1}
        ]
      },
      %{
        "cat" => "backend",
        "by" => "felix",
        "days" => 0.3,
        "tags" => ["php", "testing"],
        "quality" => [1, 2],
        "title" => "How do you test code that calls time() everywhere?",
        "body" => "Half my functions call `time()` or `new DateTimeImmutable()`. Tests for \"expires after 24 hours\" are flaky. What's the usual approach in PHP?",
        "replies" => [
          {"tomas", 1, "Inject a clock. PSR-20 defines `ClockInterface` with `now(): DateTimeImmutable`. Production gets a system clock, tests get a frozen one you can advance: `$clock->modify('+25 hours')`."}
        ]
      },
      %{
        "cat" => "staff",
        "by" => "mira",
        "days" => 5,
        "tags" => [],
        "title" => "New spam pattern: hosting \"deals\" from fresh accounts",
        "body" => "Seeing a wave of hosting ads from accounts created the same day. The watched-word list catches most of them. Proposal: add \"premium hosting\" to the list too. Thoughts?",
        "replies" => [
          {"ada", 2, "Agreed, and let's keep the 2-link limit for new accounts. It's doing most of the work."}
        ]
      },
      %{
        "cat" => "show",
        "by" => "kenji",
        "days" => 18,
        "tags" => ["css", "accessibility"],
        "quality" => [7, 3, 2],
        "title" => "A color palette generator that checks WCAG contrast as you go",
        "body" => "Built a small tool: pick a base hue, it generates 10 steps in OKLCH and shows the contrast ratio of every text/background pair, with AA/AAA badges. No dependencies, 300 lines.\n\nThe trick was doing the lightness steps in OKLCH instead of HSL: the perceived brightness is far more even.",
        "replies" => [
          {"mira", 3, "Bookmarked. Does it handle the APCA draft as well, or only WCAG 2 ratios?"},
          {"kenji", 5, "Only WCAG 2 for now, APCA is next on the list.", 1}
        ]
      },
      %{
        "cat" => "careers",
        "by" => "sam",
        "days" => 25,
        "solved" => 2,
        "tags" => ["career"],
        "quality" => [5, 4, 8],
        "title" => "First code review at a new job was brutal. Normal?",
        "body" => "My first PR got 47 comments. Most were small (naming, formatting) but a few were \"why would you do it this way?\". I'm feeling pretty discouraged. Is this normal?",
        "replies" => [
          {"zoe", 2, "47 is a lot, but on a first PR it's often the team dumping their unwritten conventions on you all at once. It gets better fast."},
          {"tomas", 4, """
          Some of it is normal, some isn't.

          **Normal:** lots of comments on a first PR, nitpicks about conventions nobody wrote down.

          **Not normal:** "why would you do it this way?" with no suggestion. A good review comment says what to change and why.

          What helped me: ask the reviewer for 20 minutes to walk through it together. You learn the conventions in one go and they see you as a person, not a diff. And suggest the team adopts a formatter, so humans stop commenting on formatting at all.
          """}
        ]
      }
    ]
  end
end
