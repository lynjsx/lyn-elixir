defmodule Lyn.SqlColumnsTest do
  @moduledoc """
  Which columns the placeholders of a statement belong to: by the columns of an INSERT, by what a value is compared with,
  inside brackets, and never slowly. So the profiler masks the values that go to a column with a secret's name.
  """
  use ExUnit.Case, async: true

  alias Lyn.Dev.{Redact, SqlColumns}

  # The columns of each placeholder, in order
  defp columns(sql) do
    with %{} = found <- SqlColumns.of_placeholders(sql), do: for({_, columns} <- Enum.sort(found), do: Enum.sort_by(columns, &to_string/1))
  end

  defp same(cases), do: for({sql, columns} <- cases, do: assert({sql, Enum.map(columns, fn c -> Enum.sort_by(c, &to_string/1) end)} == {sql, columns(sql)}))

  defp soon(sql) do
    {micro, found} = :timer.tc(fn -> SqlColumns.of_placeholders(sql) end)
    assert micro < 5_000_000
    found
  end

  test "the values of an INSERT go to its columns" do
    same([
        {"INSERT INTO t (a, secret, b) VALUES (1, ?, ?)", [["secret"], ["b"]]},
        {"insert\n into\tt(a,secret)values(1,?)", [["secret"]]},
        {"INSERT INTO t (a, secret, b) VALUES ('x, (?', ?, NULL), (?, 'it''s', ?)", [["secret"], ["a"], ["b"]]},
        {"INSERT INTO t (a, b, secret) VALUES (?, -1.5e3, ?),(?,?,?)", [["a"], ["secret"], ["a"], ["b"], ["secret"]]},
        {"INSERT INTO t (a, secret, b) VALUES (COALESCE(?, 1, 2), LOWER(?), ?)", [["a"], ["secret"], ["b"]]},
        {"INSERT INTO t (a, secret) VALUES (/* , ? */ 1, -- , ?\n ?)", [["secret"]]},
        {"INSERT INTO t (a, secret) VALUES (CASE WHEN ? THEN 1 ELSE 2 END, ?)", [["a"], ["secret"]]},
        {"INSERT INTO \"my db\".\"my (t)\" (\"a, b\", \"secret\"\" (x)\") VALUES (1, ?)", [["secret\" (x)"]]},
        {"INSERT INTO `s`.`t` (`a`, `VALUES`, `secret`) VALUES (1, 2, ?)", [["secret"]]},
        {"INSERT INTO [my t] ([a], [secret (x)]) VALUES (1, ?)", [["secret (x)"]]},
        {"INSERT INTO t (\"ключ\", пароль) VALUES (1, ?)", [["пароль"]]},
        {"INSERT OR REPLACE INTO t AS x (a, secret) VALUES (1, ?)", [["secret"]]},
        {"REPLACE INTO t (a, secret) VALUES (1, ?)", [["secret"]]},
        {"INSERT INTO t (a, secret) VALUES (1, ?) ON CONFLICT (a) DO UPDATE SET b = ?, secret = excluded.secret, c = ? RETURNING id",
         [["secret"], ["b"], ["c"]]},
        {"INSERT INTO a (x, y) VALUES (?, ?); UPDATE b SET z = ?", [["x"], ["y"], ["z"]]},
        # What it selects goes into the same columns, and what it is chosen by doesn't
        {"INSERT INTO t (a, secret, b) SELECT 1, ?, ? FROM u WHERE id = ? UNION ALL SELECT ?, ?, 3",
         [["secret"], ["b"], ["id"], ["a"], ["secret"]]},
        {"INSERT INTO t (a, secret) (SELECT 1, ? FROM u WHERE id = ?)", [["secret"], ["id"]]},
        {"INSERT INTO t (a, secret) WITH u AS (SELECT 1 WHERE n = ?) SELECT 1, ? FROM u", [["n"], ["secret"]]},
        {"WITH u AS (SELECT id FROM v WHERE n = ?) INSERT INTO t (a, secret) SELECT id, ? FROM u", [["n"], ["secret"]]},
        # Without the names of its columns, or with more values than names
        {"INSERT INTO t VALUES (1, ?, ?)", [[:unknown], [:unknown]]},
        {"INSERT INTO t (SELECT ?)", [[:unknown]]},
        {"INSERT INTO t SELECT ?, ? FROM u WHERE id = ?", [[:unknown], [:unknown], ["id"]]},
        {"INSERT INTO t (a) VALUES (?, ?)", [["a"], [:unknown]]},
        {"SELECT * FROM (VALUES (?, ?)) v", [[:unknown], [:unknown]]},
        {"INSERT INTO t DEFAULT VALUES", []}, {"INSERT INTO t", []}, {"INSERT", []}, {"INSERT INTO t (a", []}, {<<>>, []},
        # MySQL's VALUE, names with $, brackets where a name should be, and a CASE without its END
        {"INSERT INTO t (a, secret) VALUE (1, ?)", [["secret"]]}, {"INSERT INTO t (a, my$secret) VALUES (1, ?)", [["my$secret"]]},
        {"INSERT INTO t (a, = secret) VALUES (1, ?)", [["secret"]]},
        {"INSERT INTO t (a, secret) VALUES (CASE WHEN a THEN 1, ?)", [["a"]]}
    ])

    # A query inside a value belongs to both
    assert [["a"], ["owner", "token"]] == columns("INSERT INTO t (a, owner) VALUES (?, (SELECT id FROM u WHERE token = ?))")
  end

  test "other values belong to what they are compared with" do
    same([
        {"SELECT * FROM t WHERE \"t\".\"secret\" = ? OR b <> ?", [["secret", "t"], ["b"]]},
        {"SELECT * FROM t WHERE ? = secret AND ? <> b", [["secret"], ["b"]]},
        {"SELECT * FROM t WHERE LOWER(?) = secret", [["secret"]]},
        {"SELECT * FROM t WHERE secret IN (?, ?) AND b NOT IN (?) AND c NOT LIKE ? AND ? < d", [["secret"], ["secret"], ["b"], ["c"], ["d"]]},
        {"SELECT * FROM t WHERE secret BETWEEN ? AND ? AND ? = b", [["secret"], ["secret"], ["b"]]},
        {"SELECT * FROM t WHERE (a, secret) = (?, ?)", [["a"], ["secret"]]},
        {"SELECT * FROM t WHERE (a, secret) IN ((?, ?), (?, ?)) AND b = ?", [["a"], ["secret"], ["a"], ["secret"], ["b"]]},
        {"SELECT * FROM t WHERE (a, secret) IN (VALUES (?, ?))", [[:unknown], [:unknown]]},
        {"SELECT * FROM t WHERE data->>'token' = ?", [["data", "token"]]},
        {"SELECT * FROM t WHERE data->'token' = ?", [["data", "token"]]},
        {"UPDATE t SET a = a + ?, secret = COALESCE(?, secret) WHERE LOWER(d) = ?", [["a"], ["secret"], ["d"]]},
        {"UPDATE t SET a = REPLACE(a, ?, ?), secret = ?", [["a"], ["a"], ["secret"]]},
        {"SELECT * FROM t LIMIT ? OFFSET ?", [[], []]},
        {"SELECT '?', \"a?\" FROM t WHERE c = ? /* ? */ -- ?", [["c"]]},
        {"SELECT ? /* never ends", [[]]},
        # Numbers and names: the same placeholder in two places belongs to both columns
        {"SELECT * FROM t WHERE token = ?2 AND name = ?1", [["name"], ["token"]]},
        {"SELECT * FROM t WHERE name = :v OR token = :v OR a = @other OR b = $third", [["name", "token"], ["a"], ["b"]]}
    ])

    # A query in brackets gives its columns; a * is any column. What is after CASE is compared with each WHEN
    same([
        {"SELECT * FROM t WHERE (SELECT * FROM u WHERE a = 1) = ? AND b = ?", [[:unknown], ["b"]]},
        {"SELECT * FROM t WHERE ? = (SELECT u.* FROM u)", [["u", :unknown]]},
        {"SELECT * FROM t WHERE ? = LOWER(token)", [["token"]]},
        {"INSERT INTO t (a, secret) SELECT u.*, ? FROM u", [[:unknown]]},
        {"SELECT a * ? FROM t WHERE COUNT(*) = ?", [[], []]},
        {"SELECT *, ? FROM t LIMIT ?", [[], []]},
        {"SELECT CASE secret WHEN 1 THEN ? WHEN ? THEN 1 ELSE ? END, ? FROM t", [[], ["secret"], [], []]},
        {"SELECT CASE ? WHEN a THEN 1 WHEN secret THEN 2 END", [["a", "secret"]]},
        {"SELECT * FROM t WHERE secret || a = ?", [["a", "secret"]]}
    ])

    for sql <- ["(SELECT secret FROM u WHERE a = 1) = ?", "? = (SELECT secret FROM u)", "? = (SELECT a, secret FROM u)"], do: assert("secret" in hd(columns("SELECT * FROM t WHERE " <> sql)), sql)

    # The column of a cast is among them
    for cast <- ["CAST(? AS TEXT)", "?::text"], do: assert("secret" in hd(columns("SELECT * FROM t WHERE #{cast} = secret")))
    # Both in a CASE: what it compares, and where its value goes
    assert [which, ["secret"]] = columns("UPDATE t SET secret = CASE WHEN c = ? THEN ? ELSE b END")
    assert "c" in which
  end

  test "brackets and quotes that don't fit, and long statements: an answer soon, or none" do
    same([{") ] END , ? (", [[]]}, {"? = [a, ?] CASE ? (", [["a"], [], []]}, {"SELECT :: @ $ ?", [[]]}, {"SELECT a[?], [ ? ]", [[], []]}])
    for sql <- ["SELECT 'open ?", "SELECT \"open ?", "SELECT `open ?", "SELECT 'a''"], do: assert({sql, columns(sql)} == {sql, :unknown})
    assert columns(String.duplicate("(", 5000)) == :unknown
    assert columns("INSERT INTO t (secret) VALUES ('" <> String.duplicate("x", 5_000_000) <> "', ?)") == :unknown
    many = soon("INSERT INTO t (a, secret) VALUES (?, ?)" <> String.duplicate(",(?,?)", 20_000))
    assert {map_size(many), many[40_002]} == {40_002, ["secret"]}
    for part <- ["a ", "a.", "[", "(?),", "''", "/*", "CASE ", "? = a OR ", "INSERT (", "a,", "? ", "? a ", "*, ", "(SELECT * FROM a) = ? OR ", "(SELECT ", "CASE a WHEN ? END ", "? (a) ", "(a, b) "], do: soon(String.duplicate(part, div(190_000, byte_size(part))))
  end

  test "a statement that can't be read hides every text, and a long one is kept in part" do
    hidden = Redact.mask()
    long = "INSERT INTO t (note, token) VALUES (?, ?) /* " <> String.duplicate("x", 5_000_000) <> " */"
    assert [hidden, hidden, 5, nil, "(3 bytes)", "(9 bytes)"] == Redact.bindings(long, ["n", "t", 5, nil, {:blob, <<0, 1, 2>>}, {:blob_size, 9}], [])
    assert ["n", hidden] == Redact.bindings("INSERT INTO t (note, token) VALUES (?, ?)", ["n", "t"], [])
    assert [hidden, 5] == Redact.bindings("INSERT INTO t VALUES (?, ?)", ["n", 5], [])
    # One more value than the statement has places for
    assert ["n", hidden] == Redact.bindings("SELECT * FROM t WHERE note = ?", ["n", "more"], [])
    kept = Redact.statement(long, [])
    assert "INSERT INTO t (note, token)" <> _ = kept
    assert String.length(kept) == 100_000 + String.length("… (cut at 100,000 characters)")
    assert "SELECT '#{hidden}', 'redis://#{hidden}@h'" == Redact.statement("SELECT 'S3cr/et@1', 'redis://a:b/c@1@h'", ["S3cr/et@1"])
    # A secret that the end of what is kept would cut in two
    edge = "SELECT '" <> String.duplicate("é", 99_990) <> "S3cr/et@1'"
    refute Redact.statement(edge, ["S3cr/et@1"]) =~ "S3"
  end
end
