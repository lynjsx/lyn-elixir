defmodule Lyn.StudioPartsTest do
  @moduledoc """
  The rules behind Studio's answers: which SQL only reads, what the profiler hides, what a body may hold, what JSON says of
  any term; and the answers that need an odd table, request or component.
  """
  use ExUnit.Case, async: false

  import Lyn.Test.FullApp

  alias Lyn.Db
  alias Lyn.Dev.{PortInfo, Redact, SharedPages, SqlGuard}
  alias Lyn.Http.{JsonBody, Request, SafeJson}
  alias Lyn.Testing.{AppTester, TestResponse}

  @mask Redact.mask()

  describe "the SQL Runner's rules" do
    test "let a single read through" do
      for sql <- [
            "SELECT 1",
            "select * from users;",
            "SELECT 1; ; ",
            "WITH a AS (SELECT 1) SELECT * FROM a",
            "VALUES (1), (2)",
            "EXPLAIN QUERY PLAN SELECT 1",
            "SHOW CREATE TABLE users",
            "SELECT 'DELETE; it''s' AS \"update\", `drop`, [insert into] FROM t",
            "SELECT \"a\"\"b\" -- DROP TABLE x",
            "SELECT 1 -- a comment\r\n, 2",
            "-- first\nSELECT 1",
            "/* DELETE */ SELECT 1 /* ; */",
            "SELECT größe FROM tée",
            "PRAGMA user_version",
            "PRAGMA table_info(users)",
            "PRAGMA main.table_info(\"order-items\")",
            "PRAGMA foreign_key_check"
          ],
          do: assert({sql, nil} == {sql, SqlGuard.problem(sql)})
    end

    test "say why another isn't one" do
      for {sql, why} <- [
            {"UPDATE users SET a = 1", "a read starts with SELECT"},
            {"SELECT 1; SELECT 2", "only one statement at a time"},
            {"WITH a AS (SELECT 1) DELETE FROM users", "DELETE is not for reading"},
            {"SELECT * INTO copy FROM users", "INTO is not for reading"},
            {"SELECT 1.0INTO OUTFILE 'x'", "INTO is not for reading"},
            {"SHOW TABLES INTO x", "INTO is not for reading"},
            {"EXPLAIN ANALYZE SELECT 1", "ANALYZE is not for reading"},
            {"SELECT load_extension('x')", "LOAD_EXTENSION() does more than read"},
            {"SELECT \"pg_sleep\" (1)", "PG_SLEEP() does more than read"},
            {"SELECT nextval('ids')", "NEXTVAL() does more than read"},
            {"PRAGMA user_version = 5", "PRAGMA user_version would set a value"},
            {"PRAGMA user_version(5)", "PRAGMA user_version would set a value"},
            {"PRAGMA table_info(users), x", "PRAGMA table_info would set a value"},
            {"PRAGMA writable_schema", "PRAGMA writable_schema is not one"},
            {"PRAGMA", "PRAGMA needs the name"},
            {"PRAGMA 'x'", "PRAGMA needs the name"},
            {"", "a read starts with"},
            {";", "a read starts with"},
            {"SELECT 'open", "a quote is not closed"},
            {"SELECT [open", "a quote is not closed"},
            {"SELECT 1 /* open", "a comment is nested, not closed"},
            {"SELECT 1 /* /* */ DROP TABLE x */", "a comment is nested"},
            {"SELECT /*! 1; DROP TABLE x */ 1", "a comment is nested, not closed, or one that the server runs"},
            {"SELECT 1 -- a\rDROP TABLE x", "a comment contains a carriage return"},
            {"SELECT\u00A01", "a space outside quotes that is not an ordinary one"},
            {"SELECT 1" <> <<0>>, "a NUL byte"},
            {<<"SELECT '", 255, "'">>, "not UTF-8 text"}
          ] do
        problem = SqlGuard.problem(sql)
        assert {sql, true} == {sql, is_binary(problem) and problem =~ why}, "#{sql}: #{inspect(problem)}"
      end
    end
  end

  describe "secrets in what the profiler keeps" do
    test "are found by their names, whatever the spelling" do
      for name <- ["password", "newPassword", "API_KEY", "x-api-key", "resetToken", "creditCard", "ssn", "user_ssn", :secret, "Authorization"], do: assert(Redact.sensitive?(name), inspect(name))
      for name <- ["name", "className", "pass_count", "lessons", :id, 7, {:a}], do: refute(Redact.sensitive?(name), inspect(name))
    end

    test "are masked in values of any kind, and the rest is made small enough to keep" do
      deep = Enum.reduce(1..10, "end", fn _, inner -> %{"in" => inner} end)
      assert Redact.value(%{"tokens" => ["a", "b"], "user" => %{password: "x", name: :Ada}}) == %{"tokens" => @mask, "user" => %{"password" => @mask, "name" => "Ada"}}
      assert deep |> Redact.value() |> inspect() =~ "…"
      assert Redact.value([nil, true, 1.5, {1, 2}, [1 | 2], {:blob, "abc"}, <<255, 1>>]) == [nil, true, 1.5, "{1, 2}", "[1 | 2]", "(3 bytes)", "(2 bytes)"]
      assert "x" |> String.duplicate(5000) |> Redact.value() |> byte_size() < 1100
      # (not half a character at the end)
      assert ("x" <> String.duplicate("é", 3000)) |> Redact.value() |> String.valid?()
      many = Redact.value(Enum.to_list(1..150))
      assert length(many) == 101 and List.last(many) == "(50 more)"
      assert %{"…" => "(50 more)"} = Redact.value(Map.new(1..150, &{&1, &1}))
    end

    test "are taken out wherever they come again, in every way of writing them" do
      secrets = Redact.secrets(%{"password" => "p&s w/ü<", "pin" => 1, "token" => 987_654, "list" => [%{"apiKey" => "k-1234"}], "short" => %{"secret" => "ab"}, "odd" => [1 | 2]})
      assert Enum.sort(secrets) == Enum.sort(["p&s w/ü<", "987654", "k-1234", "ab"])

      for text <- ["p&s w/ü<", "p%26s%20w%2F%C3%BC%3C", "p%26s+w%2F%C3%BC%3C", "p&amp;s w/ü&lt;", "k-1234", "id 987654"] do
        assert Redact.forget("a " <> text <> " b", secrets) =~ @mask, text
      end

      # A text of two letters is in any other: it is masked only where it stands
      assert Redact.forget("about", secrets) == "about"
      assert Redact.value([987_654, 5], secrets) == [@mask, 5]
      assert deep_secret() |> Redact.secrets() == []
    end

    defp deep_secret, do: Enum.reduce(1..10, %{"password" => "too deep"}, fn _, inner -> %{"in" => inner} end)

    test "are masked in text that isn't parsed" do
      for {text, left} <- [
            {~s({"password": "abc", "name": "Ada"), ~s({"password": #{@mask}, "name": "Ada")},
            {~s({"name": "Ada", "password": "cut o), ~s({"name": "Ada", "password": #{@mask})},
            {~s({"tokens": ["a", "b), ~s({"tokens": [#{@mask})},
            {~s({"fn": "x", "args": ["a", "b"), ~s({"fn": "x", "args": [#{@mask})},
            {~s({"rows": [1, 2), ~s({"rows": [1, 2)},
            {"a=1&api_key=xyz&b=2", "a=1&api_key=#{@mask}&b=2"},
            {"/x?reset%5Ftoken=xyz#a", "/x?reset%5Ftoken=#{@mask}"},
            {"100%=1&b=%zz", "100%=1&b=%zz"},
            {~s(<input name="password" value="abc">), ~s(<input name="password" value="#{@mask}">)},
            {"Content-Disposition: form-data; name=\"password\"\r\n\r\nabc\r\n--b", "Content-Disposition: form-data; name=\"password\"\r\n\r\n#{@mask}\r\n--b"},
            {"hash $2y$10$abcdefgh.ijk end", "hash #{@mask} end"},
            {"Bearer eyJhbGciOi.eyJzdWIi.sig-1", "Bearer #{@mask}"}
          ],
          do: assert(Redact.text(text, []) == left, text)
    end

    test "are masked in headers, by their names and as text" do
      headers = Redact.headers([{"Cookie", "a=b"}, {"X-Api-Key", "k"}, {"X-Reset-Token", "t"}, {"Referer", "http://x/?token=abc&p=1"}, {"Location", "/reset?token=zzz"}, {:accept, "text/html"}], [])
      assert headers == %{"Cookie" => @mask, "X-Api-Key" => @mask, "X-Reset-Token" => @mask, "Referer" => "http://x/?token=#{@mask}&p=1", "Location" => "/reset?token=#{@mask}", "accept" => "text/html"}
    end

    test "are masked in the values of a statement, by the column each goes to" do
      for {sql, values, shown} <- [
            # The first value of the row isn't a placeholder: the second goes to the second column
            {"INSERT INTO users (id, password, name) VALUES (1, ?, ?)", ["pw", "Ada"], [@mask, "Ada"]},
            {"INSERT INTO users (id, name, password) VALUES (1, ?, ?)", ["Ada", "pw"], ["Ada", @mask]},
            {"INSERT INTO users (name, password) VALUES (lower(?), ?), ('a,b (', ?)", ["Ada", "pw", "pw2"], ["Ada", @mask, @mask]},
            {"INSERT INTO users (name, password, n) VALUES (coalesce(?, (1), 2), ?, ?)", ["Ada", "pw", 3], ["Ada", @mask, 3]},
            {"INSERT OR IGNORE INTO \"users\" (\"password\", `name`) VALUES (?, ?) ON CONFLICT (id) DO UPDATE SET name = ?, password = ?", ["pw", "Ada", "Bo", "pw2"], [@mask, "Ada", "Bo", @mask]},
            {"REPLACE INTO users (password) VALUES (?) RETURNING id", ["pw"], [@mask]},
            {"UPDATE users SET password = ?, name = ? WHERE id = ?", ["pw", "Ada", 1], [@mask, "Ada", 1]},
            {"UPDATE users SET name = ?2, password = ?1", ["pw", "Ada"], [@mask, "Ada"]},
            {"SELECT * FROM users WHERE token IN (?, ?) AND name LIKE ?", ["a", "b", "c"], [@mask, @mask, "c"]},
            {"SELECT * FROM users WHERE note = 'password = ?' AND name = ?", ["Ada"], ["Ada"]},
            {"SELECT * FROM users WHERE name = ? -- password = ?\n AND id = ?", ["Ada", 2], ["Ada", 2]},
            {"SELECT ?", ["$2y$10$abcdefgh"], [@mask]},
            {"SELECT ?, ?, ?", ["known-secret", 123_456, nil], [@mask, @mask, nil]}
          ],
          do: assert({sql, shown} == {sql, Redact.bindings(sql, values, ["known-secret", "123456"])})
    end

    test "don't get into the profiler by a body it can't read, a batch, or a list", %{} do
      {_dir, _app, client} = make()
      json = %{"content-type" => "application/json", "sec-fetch-site" => "same-origin"}
      rpc = Map.put(json, "x-lyn-rpc", "1")
      request = fn path, body, headers -> AppTester.request(client, "POST", path, body, headers) end
      last = fn -> hd(studio(client, "profiler")["entries"]) end
      hidden = fn -> refute(inspect(last.(), limit: :infinity, printable_limit: :infinity) =~ "hunter") end

      request.("/nope?token=hunter1", ~s({"password": "hunter2), json)
      hidden.()
      assert last.()["params"]["body"] =~ "password"

      request.("/nope", ~s([{"password": "hunter3"}, "ok"]), json)
      hidden.()
      assert [%{"password" => @mask}, "ok"] = last.()["params"]["body"]

      request.("/nope", ~s({"password": "hunter4", "pad": ") <> String.duplicate("x", 70_000) <> "\"", json)
      hidden.()
      assert last.()["params"]["body"] =~ "(truncated)"

      request.("/nope", <<255, 254, "hunter">>, %{"content-type" => "application/octet-stream", "sec-fetch-site" => "same-origin"})
      hidden.()
      assert last.()["params"]["body"] == "(8 bytes)"

      batch = JSON.encode!(%{"batch" => [%{"fn" => "Contract.Ui.Api.greet", "args" => ["Ada", "hunter5"]}, %{"fn" => "No.such", "args" => ["hunter6", 7]}]})
      request.("/_lyn/rpc", batch, rpc)
      hidden.()
      assert %{"batch" => [%{"args" => ["Ada", @mask]}, %{"args" => [@mask, 7]}]} = last.()["params"]["rpc"]

      # (more brackets than anything reads)
      request.("/nope", String.duplicate("[", 200) <> "\"hunter\"", json)
      assert last.()["params"]["body"] =~ "[[["
    end
  end

  describe "a body's fields" do
    defp body(json), do: JsonBody.of(Request.new(method: "POST", body: json))
    defp wrong(fun), do: assert_raise(JsonBody.Error, fun).message

    test "are what they were sent as, or named as wrong" do
      body = body(~s({"n": 7, "f": 1.5, "t": " x ", "e": "", "l": ["a", 1, 2.5], "ids": [1, "2"], "zero": 0, "big": 9007199254740993, "no": null, "o": {}}))
      assert {JsonBody.text(body, "n"), JsonBody.text(body, "f"), JsonBody.text(body, "t"), JsonBody.text(body, "none")} == {"7", "1.5", " x ", ""}
      assert {JsonBody.id(body, "n"), JsonBody.id(body, "t"), JsonBody.id(body, "e"), JsonBody.id(body, "big")} == {7, " x ", nil, 9_007_199_254_740_993}
      assert {JsonBody.row_id(body, "n"), JsonBody.row_id(body, "zero"), JsonBody.row_id(body, "no")} == {7, nil, nil}
      assert {JsonBody.texts(body, "l"), JsonBody.row_ids(body, "ids"), JsonBody.texts(body, "no")} == {["a", "1", "2.5"], [1, 2], []}
      assert {JsonBody.number(body, "n", 1, 1, 5), JsonBody.number(body, "no", 3, 1, 5), JsonBody.has?(body, "no"), JsonBody.has?(body, "zero")} == {5, 3, false, true}

      assert wrong(fn -> JsonBody.id(body, "f") end) == "\"f\" must be an id: a whole number or text"
      assert wrong(fn -> JsonBody.row_id(body, "t") end) == "\"t\" must be a whole number, 1 or more"
      assert wrong(fn -> JsonBody.number(body, "f", 1, 1, 5) end) == "\"f\" must be a whole number"
      assert wrong(fn -> JsonBody.row_ids(body, "l") end) == "\"l\" must be a list of whole numbers, 1 or more"
      assert wrong(fn -> JsonBody.texts(body, "o") end) == "\"o\" must be a list of texts"
    end

    test "are none in an empty body, and there is no body that ends the app" do
      assert body(" ").fields == %{}
      assert wrong(fn -> JsonBody.of(Request.new(body: ""), required: true) end) == "Send a JSON object"
      # (a number no float can hold)
      for json <- ["{\"n\": 1e999}", "[]", "{} {}", "{\"a\": 1"], do: assert(wrong(fn -> body(json) end) == "Send a JSON object", json)
    end
  end

  test "JSON is valid whatever the term is" do
    for {term, json} <- [
          {%{:a => 1, 2 => :b, {1} => nil}, nil},
          {~D[2026-01-02], ~s("2026-01-02")},
          {URI.parse("http://x/"), ~s("http://x/")},
          {%RuntimeError{message: "no"}, ~s("no")},
          {1..3, nil},
          {{:object, [{"b", 1}, {"a", 1.5}]}, ~s({"b":1,"a":1.5})},
          {[9_007_199_254_740_991, 9_007_199_254_740_992, -9_007_199_254_740_992], ~s([9007199254740991,"9007199254740992","-9007199254740992"])},
          {<<"a", 255>>, ~s("a\uFFFD")},
          {[1 | 2], ~s("[1 | 2]")},
          {{:ok, 1}, ~s("{:ok, 1}")},
          {self(), nil},
          {[true, false, nil], "[true,false,null]"}
        ] do
      text = SafeJson.encode(term)
      assert {:ok, _} = JSON.decode(text)
      if json, do: assert(text == json)
    end

    assert SafeJson.encode_for_script(["</script>&'\u2028\""]) == ~S(["\u003C/script\u003E\u0026\u0027\u2028\u0022"])
  end

  test "a file of Lyn's own that is missing is named" do
    assert_raise RuntimeError, ~r/priv\/ui\/nope.html is missing/, fn -> SharedPages.file("nope.html") end
    assert SharedPages.fill("__A__ __B__", %{"__A__" => "__B__", "__B__" => "b"}) == "__B__ b"
    assert SharedPages.fill("as it is", %{}) == "as it is"
    assert PortInfo.framework()["lang"] == "elixir"
  end

  describe "Studio" do
    setup do
      {dir, _app, client} = make()
      studio(client, "migrations/run", %{})
      {:ok, dir: dir, client: client}
    end

    test "shows tables whatever their names are, and one that can't be read beside the others", %{client: client} do
      names = ["order-items", "select", "with space", "日本 🍵", "it's \"quoted\"", "a;b--c", "x</script>"]
      for name <- names, do: Db.statement("CREATE TABLE \"#{String.replace(name, "\"", "\"\"")}\" (\"the-id\" INTEGER, \"größe 📏\" TEXT, blob BLOB)")
      for name <- names, do: Db.statement("INSERT INTO \"#{String.replace(name, "\"", "\"\"")}\" VALUES (NULL, 'é', ?)", [{:blob, <<0, 1, 255>>}])
      Db.statement("CREATE VIEW broken AS SELECT * FROM gone")
      Db.statement("CREATE TABLE empty (a)")

      tables = studio(client, "db/tables")["tables"]
      for name <- names, do: assert(%{"rows" => 1, "columns" => [%{"name" => "the-id"}, %{"name" => "größe 📏"}, _]} = Enum.find(tables, &(&1["name"] == name)), name)
      assert %{"rows" => 0, "columns" => [%{"name" => "a", "type" => "", "pk" => false}]} = Enum.find(tables, &(&1["name"] == "empty"))

      for name <- names do
        answer = studio(client, "db/rows?" <> URI.encode_query(%{"table" => name}))
        assert [%{"the-id" => nil, "größe 📏" => "é", "blob" => "binary, 3 bytes: 0x0001ff"}] = answer["items"]
      end

      assert %{"items" => [], "total" => 0, "lastPage" => 1} = studio(client, "db/rows?table=empty")
    end

    test "shows 200 rows of a query, says how many there are, and keeps two columns of one name", %{client: client} do
      answer = studio(client, "db/query", %{"sql" => "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 250) SELECT i, i AS i FROM n"})
      assert length(answer["rows"]) == 200 and answer["count"] == 250
      assert hd(answer["rows"]) == %{"i" => 1, "i (2)" => 1}
      # What failed leaves nothing behind: writing works again
      assert {500, _} = refused(client, :studio, "db/query", %{"sql" => "SELECT nope"})
      assert %{"affected" => _} = studio(client, "db/query", %{"sql" => "CREATE TABLE after_it (a)", "allowWrite" => true})
    end

    test "says why a database that isn't one can't be shown", %{dir: dir} do
      bad = Path.join(dir, "bad.sqlite")
      File.write!(bad, String.duplicate("not a database ", 100))
      {_dir, _app, client} = make(%{"lyn.json" => ~s({"sources": {"ui": "Empty.Ui"}, "database": #{JSON.encode!(bad)}}), "ui/.gitkeep" => ""})
      assert %{"tablesCount" => 0} = studio(client, "overview")
      assert {500, "" <> _} = refused(client, :studio, "db/tables")
      assert %{"tables" => []} = studio(client, "ui/catalog")
    end

    @frame %{"sec-fetch-site" => "same-origin"}
    test "runs a component's demo in a frame of its own", %{client: client} do
      demo = fn query -> AppTester.get(client, "/_lyn/studio/api/ui/remote/demo?" <> URI.encode_query(query), @frame) end
      folder = "components/Feedback/StatusBadge"
      page = demo.(%{"file" => folder <> "/component/StatusBadge.lynx", "demo" => folder <> "/demo/Demo.lynx"})
      assert TestResponse.status(page) == 200
      assert TestResponse.body(page) =~ ~s(<span class="badge gray">Works</span>)
      assert TestResponse.body(page) =~ "<title>StatusBadge Demo</title>"

      missing = demo.(%{"file" => folder <> "/component/StatusBadge.lynx"})
      assert {TestResponse.status(missing), TestResponse.body(missing)} == {400, "Both file and demo parameters are required"}
      broken = demo.(%{"file" => folder <> "/component/StatusBadge.lynx", "demo" => folder <> "/demo/Nope.lynx"})
      assert TestResponse.status(broken) == 500 and TestResponse.body(broken) =~ "HTTP 404"

      for response <- [page, missing, broken] do
        assert TestResponse.header(response, "content-security-policy") =~ "sandbox allow-scripts;"
        assert TestResponse.header(response, "cache-control") == "no-store"
      end

      other = AppTester.get(client, "/_lyn/studio/api/ui/remote/demo", Map.put(@frame, "origin", "http://evil.example"))
      assert TestResponse.status(other) == 403
    end
  end
end
