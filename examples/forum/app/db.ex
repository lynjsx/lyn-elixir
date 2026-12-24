defmodule Forum.App.Db do
  @moduledoc """
  Agora SQLite database wrapper: WAL mode, FTS5 search_index, schema migration,
  transactions, and query helpers matching phpeir/examples/forum/ui/Data/db.lyn.
  """

  alias Lyn.Db
  alias Forum.App.Format

  @schema_version 3

  def schema_version, do: @schema_version

  def data_dir(base_dir \\ nil) do
    dir =
      case System.get_env("FORUM_DATA_DIR") do
        d when is_binary(d) and d != "" -> d
        _ -> Path.join(base_dir || Path.expand("..", __DIR__), "database")
      end

    File.mkdir_p!(dir)
    dir
  end

  def ensure_ready(base_dir \\ nil) do
    file = Path.join(data_dir(base_dir), "forum.sqlite")
    expected_dsn = "sqlite:" <> file

    if not Db.has_connection?() or Db.dsn() != expected_dsn do
      Db.connect(expected_dsn, wal: true)
      Db.exec_raw("PRAGMA journal_mode = WAL;")
      Db.exec_raw("PRAGMA foreign_keys = ON;")
      Db.exec_raw("PRAGMA busy_timeout = 5000;")
      Db.exec_raw("PRAGMA synchronous = NORMAL;")
      migrate(file)
    end

    :ok
  end

  defp migrate(file) do
    version = val("PRAGMA user_version") |> Format.to_int()

    cond do
      version == @schema_version ->
        :ok

      version != 0 ->
        Db.disconnect()

        for f <- [file, file <> "-wal", file <> "-shm"] do
          File.rm(f)
        end

        Db.connect("sqlite:" <> file, wal: true)
        Db.exec_raw("PRAGMA journal_mode = WAL;")
        Db.exec_raw("PRAGMA foreign_keys = ON;")
        Db.exec_raw("PRAGMA busy_timeout = 5000;")
        Db.exec_raw("PRAGMA synchronous = NORMAL;")
        migrate(file)

      true ->
        Db.transaction(fn ->
          if (val("PRAGMA user_version") |> Format.to_int()) != @schema_version do
            Db.exec_raw(schema_sql())
            Db.exec_raw("PRAGMA user_version = #{@schema_version};")
          end
        end)

        if (val("SELECT COUNT(*) FROM users") |> Format.to_int()) == 0 do
          Forum.App.Seed.seed_forum()
        end

        :ok
    end
  end

  def rows(sql, params \\ []) do
    Db.select(sql, params)
  end

  def row(sql, params \\ []) do
    Db.select_one(sql, params)
  end

  def val(sql, params \\ []) do
    case Db.select_one(sql, params) do
      nil -> nil
      map -> map |> Map.values() |> List.first()
    end
  end

  def run(sql, params \\ []) do
    if sql |> String.trim_leading() |> String.upcase() |> String.starts_with?("INSERT") do
      Db.insert(sql, params) |> String.to_integer()
    else
      Db.statement(sql, params)
    end
  end

  def changes(sql, params \\ []) do
    Db.statement(sql, params)
  end

  def tx(fun) when is_function(fun, 0) do
    Db.transaction(fun)
  end

  def marks(values) when is_list(values) do
    List.duplicate("?", max(1, length(values))) |> Enum.join(", ")
  end

  def now, do: System.system_time(:second)

  def schema_sql do
    """
    CREATE TABLE users (
        id INTEGER PRIMARY KEY,
        username TEXT NOT NULL UNIQUE COLLATE NOCASE,
        display_name TEXT NOT NULL,
        email TEXT NOT NULL UNIQUE COLLATE NOCASE,
        password_hash TEXT NOT NULL,
        role TEXT NOT NULL DEFAULT 'member' CHECK (role IN ('admin', 'moderator', 'member')),
        reputation INTEGER NOT NULL DEFAULT 1,
        trust_level INTEGER NOT NULL DEFAULT 0,
        bio TEXT NOT NULL DEFAULT '',
        location TEXT NOT NULL DEFAULT '',
        hue INTEGER NOT NULL DEFAULT 200,
        post_count INTEGER NOT NULL DEFAULT 0,
        thread_count INTEGER NOT NULL DEFAULT 0,
        solution_count INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL,
        last_seen_at INTEGER NOT NULL,
        suspended_until INTEGER NOT NULL DEFAULT 0,
        suspend_reason TEXT NOT NULL DEFAULT '',
        email_digest INTEGER NOT NULL DEFAULT 1,
        notify_mentions INTEGER NOT NULL DEFAULT 1,
        notify_reactions INTEGER NOT NULL DEFAULT 1
    );

    CREATE TABLE categories (
        id INTEGER PRIMARY KEY,
        parent_id INTEGER REFERENCES categories(id),
        slug TEXT NOT NULL UNIQUE,
        name TEXT NOT NULL,
        description TEXT NOT NULL DEFAULT '',
        color TEXT NOT NULL DEFAULT '#4f46e5',
        position INTEGER NOT NULL DEFAULT 0,
        min_trust_to_post INTEGER NOT NULL DEFAULT 0,
        staff_only INTEGER NOT NULL DEFAULT 0,
        qa INTEGER NOT NULL DEFAULT 0,
        thread_count INTEGER NOT NULL DEFAULT 0,
        post_count INTEGER NOT NULL DEFAULT 0
    );

    CREATE TABLE threads (
        id INTEGER PRIMARY KEY,
        category_id INTEGER NOT NULL REFERENCES categories(id),
        user_id INTEGER NOT NULL REFERENCES users(id),
        title TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        last_post_at INTEGER NOT NULL,
        last_post_user_id INTEGER NOT NULL REFERENCES users(id),
        last_post_id INTEGER NOT NULL DEFAULT 0,
        first_post_id INTEGER NOT NULL DEFAULT 0,
        reply_count INTEGER NOT NULL DEFAULT 0,
        view_count INTEGER NOT NULL DEFAULT 0,
        score INTEGER NOT NULL DEFAULT 0,
        hot REAL NOT NULL DEFAULT 0,
        pinned INTEGER NOT NULL DEFAULT 0,
        locked INTEGER NOT NULL DEFAULT 0,
        solved_post_id INTEGER,
        deleted_at INTEGER
    );
    CREATE INDEX threads_category ON threads (category_id, deleted_at, last_post_at);
    CREATE INDEX threads_hot ON threads (deleted_at, hot);
    CREATE INDEX threads_user ON threads (user_id);

    CREATE TABLE posts (
        id INTEGER PRIMARY KEY,
        thread_id INTEGER NOT NULL REFERENCES threads(id),
        user_id INTEGER NOT NULL REFERENCES users(id),
        reply_to_id INTEGER REFERENCES posts(id),
        number INTEGER NOT NULL,
        body TEXT NOT NULL,
        html TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        edited_at INTEGER,
        edit_count INTEGER NOT NULL DEFAULT 0,
        score INTEGER NOT NULL DEFAULT 0,
        hidden_reason TEXT,
        deleted_at INTEGER,
        deleted_by INTEGER REFERENCES users(id)
    );
    CREATE INDEX posts_thread ON posts (thread_id, number);
    CREATE INDEX posts_user ON posts (user_id, created_at);

    CREATE TABLE post_revisions (
        id INTEGER PRIMARY KEY,
        post_id INTEGER NOT NULL REFERENCES posts(id),
        editor_id INTEGER NOT NULL REFERENCES users(id),
        body TEXT NOT NULL,
        reason TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL
    );
    CREATE INDEX revisions_post ON post_revisions (post_id, id);

    CREATE TABLE votes (
        post_id INTEGER NOT NULL REFERENCES posts(id),
        user_id INTEGER NOT NULL REFERENCES users(id),
        value INTEGER NOT NULL CHECK (value IN (-1, 1)),
        created_at INTEGER NOT NULL,
        PRIMARY KEY (post_id, user_id)
    );

    CREATE TABLE reactions (
        post_id INTEGER NOT NULL REFERENCES posts(id),
        user_id INTEGER NOT NULL REFERENCES users(id),
        emoji TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        PRIMARY KEY (post_id, user_id, emoji)
    );

    CREATE TABLE tags (
        id INTEGER PRIMARY KEY,
        name TEXT NOT NULL UNIQUE,
        description TEXT NOT NULL DEFAULT ''
    );
    CREATE TABLE thread_tags (
        thread_id INTEGER NOT NULL REFERENCES threads(id),
        tag_id INTEGER NOT NULL REFERENCES tags(id),
        PRIMARY KEY (thread_id, tag_id)
    );
    CREATE INDEX thread_tags_tag ON thread_tags (tag_id);

    CREATE TABLE polls (
        id INTEGER PRIMARY KEY,
        thread_id INTEGER NOT NULL UNIQUE REFERENCES threads(id),
        question TEXT NOT NULL,
        multiple INTEGER NOT NULL DEFAULT 0,
        closes_at INTEGER,
        closed INTEGER NOT NULL DEFAULT 0
    );
    CREATE TABLE poll_options (
        id INTEGER PRIMARY KEY,
        poll_id INTEGER NOT NULL REFERENCES polls(id),
        label TEXT NOT NULL,
        position INTEGER NOT NULL
    );
    CREATE TABLE poll_votes (
        poll_id INTEGER NOT NULL REFERENCES polls(id),
        option_id INTEGER NOT NULL REFERENCES poll_options(id),
        user_id INTEGER NOT NULL REFERENCES users(id),
        PRIMARY KEY (option_id, user_id)
    );

    CREATE TABLE bookmarks (
        user_id INTEGER NOT NULL REFERENCES users(id),
        post_id INTEGER NOT NULL REFERENCES posts(id),
        note TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        PRIMARY KEY (user_id, post_id)
    );

    CREATE TABLE subscriptions (
        user_id INTEGER NOT NULL REFERENCES users(id),
        thread_id INTEGER NOT NULL REFERENCES threads(id),
        level TEXT NOT NULL CHECK (level IN ('watching', 'tracking', 'muted')),
        PRIMARY KEY (user_id, thread_id)
    );

    CREATE TABLE thread_reads (
        user_id INTEGER NOT NULL REFERENCES users(id),
        thread_id INTEGER NOT NULL REFERENCES threads(id),
        last_number INTEGER NOT NULL,
        PRIMARY KEY (user_id, thread_id)
    );

    CREATE TABLE thread_views (
        thread_id INTEGER NOT NULL REFERENCES threads(id),
        viewer TEXT NOT NULL,
        PRIMARY KEY (thread_id, viewer)
    );

    CREATE TABLE notifications (
        id INTEGER PRIMARY KEY,
        user_id INTEGER NOT NULL REFERENCES users(id),
        type TEXT NOT NULL,
        actor_id INTEGER REFERENCES users(id),
        thread_id INTEGER REFERENCES threads(id),
        post_id INTEGER REFERENCES posts(id),
        detail TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        read_at INTEGER
    );
    CREATE INDEX notifications_user ON notifications (user_id, read_at, id);

    CREATE TABLE reputation_events (
        id INTEGER PRIMARY KEY,
        user_id INTEGER NOT NULL REFERENCES users(id),
        delta INTEGER NOT NULL,
        reason TEXT NOT NULL,
        post_id INTEGER REFERENCES posts(id),
        actor_id INTEGER REFERENCES users(id),
        created_at INTEGER NOT NULL
    );
    CREATE INDEX rep_user ON reputation_events (user_id, created_at);

    CREATE TABLE user_badges (
        user_id INTEGER NOT NULL REFERENCES users(id),
        badge TEXT NOT NULL,
        awarded_at INTEGER NOT NULL,
        PRIMARY KEY (user_id, badge)
    );

    CREATE TABLE reports (
        id INTEGER PRIMARY KEY,
        post_id INTEGER NOT NULL REFERENCES posts(id),
        reporter_id INTEGER REFERENCES users(id),
        reason TEXT NOT NULL,
        detail TEXT NOT NULL DEFAULT '',
        status TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'actioned', 'dismissed')),
        resolved_by INTEGER REFERENCES users(id),
        resolved_at INTEGER,
        resolution TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL
    );
    CREATE INDEX reports_status ON reports (status, created_at);

    CREATE TABLE mod_log (
        id INTEGER PRIMARY KEY,
        actor_id INTEGER REFERENCES users(id),
        action TEXT NOT NULL,
        target_type TEXT NOT NULL,
        target_id INTEGER NOT NULL,
        detail TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL
    );

    CREATE TABLE conversations (
        id INTEGER PRIMARY KEY,
        subject TEXT NOT NULL,
        created_by INTEGER NOT NULL REFERENCES users(id),
        created_at INTEGER NOT NULL,
        last_message_at INTEGER NOT NULL
    );
    CREATE TABLE conversation_members (
        conversation_id INTEGER NOT NULL REFERENCES conversations(id),
        user_id INTEGER NOT NULL REFERENCES users(id),
        last_read_id INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (conversation_id, user_id)
    );
    CREATE TABLE messages (
        id INTEGER PRIMARY KEY,
        conversation_id INTEGER NOT NULL REFERENCES conversations(id),
        user_id INTEGER NOT NULL REFERENCES users(id),
        body TEXT NOT NULL,
        html TEXT NOT NULL,
        created_at INTEGER NOT NULL
    );
    CREATE INDEX messages_conversation ON messages (conversation_id, id);

    CREATE VIRTUAL TABLE search_index USING fts5(
        title, body, author UNINDEXED, kind UNINDEXED, post_id UNINDEXED, thread_id UNINDEXED,
        tokenize = 'porter unicode61 remove_diacritics 2'
    );
    """
  end
end
