defmodule Lyn.StudioContractTest do
  @moduledoc """
  Every action of Studio's API as lyn-php's docs/studio-api.md describes it: what it asks of a call, what it refuses, and
  that its answers have the names and types of the contract, with nothing missing and nothing more.
  """
  use ExUnit.Case, async: false

  import Lyn.Test.FullApp

  alias Lyn.{Cache, Db, Queue}
  alias Lyn.Dev.{Activity, PortInfo, Profiler, Studio}
  alias Lyn.Http.App
  alias Lyn.Mail.{Mailer, Message}
  alias Lyn.Test.{Contract, DevApp}
  alias Lyn.Testing.{AppTester, TestResponse}

  setup do
    {dir, app, client} = make()
    {:ok, dir: dir, app: app, client: client}
  end

  describe "an app with something in every tab" do
    test "answers every action in the shape of the contract", %{client: client, dir: dir, app: app} do
      # Before anything is there: no table, job or cached value
      assert %{"connected" => true, "initialized" => false, "jobs" => []} = studio(client, "queue")
      assert %{"entries" => [], "listed" => true} = studio(client, "cache")
      assert %{"migrations" => [%{"status" => "pending", "batch" => nil}, _]} = studio(client, "migrations")
      assert %{"applied" => [_, _]} = studio(client, "migrations/run", %{})
      assert %{"migrations" => [%{"status" => "ran", "batch" => 1, "ran_at" => "" <> _}, _]} = studio(client, "migrations")
      assert %{"rolledBack" => [_, _]} = studio(client, "migrations/rollback", %{})
      assert %{"applied" => [_, _]} = studio(client, "migrations/run", %{})
      fill()

      tables = studio(client, "db/tables")
      assert %{"driver" => "sqlite", "connected" => true} = tables
      notes = Enum.find(tables["tables"], &(&1["name"] == "notes"))
      assert notes["rows"] == 2
      assert %{"name" => "title", "type" => "TEXT", "nullable" => false, "default" => "'x'", "pk" => false} in notes["columns"]
      rows = studio(client, "db/rows?table=notes&perPage=1")
      assert %{"total" => 2, "lastPage" => 2, "hasMore" => true, "perPage" => 1, "page" => 1, "items" => [%{"title" => "First", "big" => "9007199254740993", "data" => data}]} = rows
      assert data =~ "3 bytes"
      assert %{"type" => "select", "count" => 1, "rows" => [%{"n" => 2}]} = studio(client, "db/query", %{"sql" => "SELECT COUNT(*) AS n FROM notes"})
      assert %{"type" => "statement", "affected" => 2} = studio(client, "db/query", %{"sql" => "UPDATE notes SET big = NULL", "allowWrite" => true})

      # The queue, with a job of each kind
      Queue.dispatch("mail", %{"to" => "Ada"}, queue: "letters", unique_key: "ada", priority: 3)
      Queue.dispatch("broken", %{}, max_attempts: 1)
      assert %{"jobs" => [_, _], "stats" => %{"pending" => 2, "queues" => %{"letters" => 1}}} = studio(client, "queue")
      assert %{"processed" => 2, "stats" => %{"failed" => 1}} = studio(client, "queue/work", %{})
      queue = studio(client, "queue")
      assert [%{"name" => "broken", "payload" => "{}", "error_message" => "No paper", "id" => id}] = queue["failed"]
      assert Enum.any?(queue["progress"], &match?(%{"status" => "completed", "result" => %{"to" => "Ada"}, "progress" => 100}, &1))
      assert %{"retried" => 1, "jobId" => _} = studio(client, "queue/retry", %{"id" => id})
      Queue.dispatch("broken", %{"n" => 2}, max_attempts: 1, queue: "last")
      assert %{"processed" => 1} = studio(client, "queue/work", %{"queue" => "last", "maxJobs" => 1})
      assert %{"failed" => [%{"id" => again, "payload" => ~s({"n":2})}]} = studio(client, "queue")
      assert %{"removed" => 1} = studio(client, "queue/forget", %{"id" => to_string(again)})
      assert %{"retried" => 0} = studio(client, "queue/retry", %{"all" => true})
      assert %{"removed" => 0} = studio(client, "queue/forget", %{"all" => true})

      Cache.put("cards.kept", %{"a" => 1}, 60)
      Cache.put("forever", "x")
      assert %{"entries" => [%{"key" => "cards.kept", "expiresAt" => at, "bytes" => bytes}, %{"key" => "forever", "expiresAt" => nil}]} = studio(client, "cache")
      assert is_integer(at) and bytes > 0
      assert %{"ok" => true} = studio(client, "cache/forget", %{"key" => "cards.kept"})
      # (twice is no mistake)
      studio(client, "cache/forget", %{"key" => "cards.kept"})
      assert [%{"key" => "forever"}] = studio(client, "cache")["entries"]
      assert %{"ok" => true} = studio(client, "cache/flush", %{})
      assert Cache.get("forever") == nil

      # Code
      routes = studio(client, "routes")
      assert %{"component" => "Contract.Ui.Pages.Staff", "attributes" => ["@auth \"staff\"", _], "layouts" => ["Contract.Ui.Pages.Layout"]} = Enum.find(routes["pages"], &(&1["path"] == "/staff/{id}"))
      note = Enum.find(routes["endpoints"], &(&1["path"] == "/api/notes/{id}"))
      assert [%{"name" => "id", "type" => "integer", "optional" => false}, %{"name" => "lang", "optional" => true, "nullable" => true}] = note["params"]
      add = Enum.find(routes["serverFunctions"], &(&1["function"] =~ "add_note"))
      assert %{"path" => "ui/api/notes.lynx", "signature" => "Contract.Ui.Api.add_note(title :: string)", "callers" => ["ui/pages/index.lynx:10"]} = add
      # (what no page calls isn't open to the browser, so it isn't in the list)
      refute Enum.any?(routes["serverFunctions"], &(&1["function"] =~ "counts"))

      graph = studio(client, "graph")
      assert %{"kind" => "page", "route" => "/"} = Enum.find(graph["components"], &(&1["id"] == "Contract.Ui.Pages.Index"))
      assert Enum.map(graph["contexts"], & &1["id"]) |> Enum.sort() == ["client:cart", "server:viewer"]
      assert [%{"file" => "ui/lib/broken.lynx"}] = graph["problems"]
      assert %{"files" => 6, "checked" => checked, "problems" => [%{"file" => "ui/lib/broken.lynx", "line" => line}]} = studio(client, "diagnostics")
      assert [%{"file" => "ui/lib/broken.lynx", "errors" => 1, "warnings" => 0}, %{"file" => "ui/api/notes.lynx", "errors" => 0} | _] = checked
      assert length(checked) == 6
      assert line > 0

      services = studio(client, "services")
      assert %{"self" => "gateway", "services" => [%{"name" => "billing", "replicas" => 2, "retries" => 1, "signed" => false}]} = services
      middlewares = studio(client, "middlewares")
      assert "Contract.Mw" in middlewares["global"]
      assert %{"protected" => true, "middlewares" => ["@auth \"staff\"", "@middleware Contract.Mw"]} = Enum.find(middlewares["routes"], &(&1["target"] == "/staff/{id}"))
      assert %{"protected" => false} = Enum.find(middlewares["routes"], &(&1["target"] == "/api/boom"))

      # Accounts
      seen = studio(client, "impersonation")
      assert %{"currentUser" => nil, "isImpersonating" => false, "impersonatorId" => nil, "accounts" => [%{"id" => 1, "name" => "Ada"} = ada, _, _]} = seen
      refute Map.has_key?(ada, "password")
      assert %{"isImpersonating" => true, "currentUser" => %{"name" => "Bob"}} = studio(client, "impersonation/start", %{"email" => "bob@example.com"})
      assert %{"isImpersonating" => false, "currentUser" => nil} = studio(client, "impersonation/stop", %{})
      # Somebody who is signed in is again who they were
      assert %{"name" => "Ada"} = client |> call("/api/enter/1", %{"content-type" => "application/json", "sec-fetch-site" => "same-origin"}, %{}) |> TestResponse.json()
      assert %{"isImpersonating" => true, "impersonatorId" => 1} = studio(client, "impersonation/start", %{"id" => "3"})
      assert %{"isImpersonating" => true, "currentUser" => %{"name" => "Cy"} = cy} = studio(client, "impersonation")
      refute Map.has_key?(cy, "password")
      assert %{"isImpersonating" => false, "currentUser" => %{"name" => "Ada"}} = studio(client, "impersonation/stop", %{})

      # Requests, and what was in them
      AppTester.get(client, "/?token=t0ken-in-url&page=2", %{"accept" => "text/html", "authorization" => "Bearer abc"})
      AppTester.get(client, "/api/notes/7?lang=de")
      AppTester.get(client, "/api/boom")
      AppTester.rpc(client, "Contract.Ui.Api.greet", ["Ada", "secret words"], %{"sec-fetch-site" => "same-origin"})
      AppTester.rpc(client, "Contract.Ui.Api.add_note", ["Third"], %{"sec-fetch-site" => "same-origin"})
      %{"entries" => [rpc, _greet, boom, api, page | _]} = studio(client, "profiler")
      assert %{"route" => %{"kind" => "rpc", "handler" => "Contract.Ui.Api.add_note"}, "queryCount" => 1, "queries" => [%{"sql" => "INSERT" <> _}]} = rpc
      assert %{"status" => 500, "response" => %{"preview" => %{"error" => "Boom"}}} = boom
      assert %{"route" => %{"kind" => "endpoint", "pattern" => "/api/notes/{id}", "params" => %{"id" => 7}}, "params" => %{"query" => %{"lang" => "de"}}} = api
      # (a file that can't be compiled is on every page until it is put right)
      assert %{"route" => nil, "status" => 500, "error" => "Lyn.Compiler.CompileError: Unclosed" <> _, "uri" => "/?token=••••••••&page=2"} = page
      File.rm!(Path.join(dir, "ui/lib/broken.lynx"))
      AppTester.get(client, "/")
      assert %{"route" => %{"kind" => "page", "pattern" => "/"}, "response" => %{"status" => 200}, "error" => nil} = hd(studio(client, "profiler")["entries"])

      # What the app does by itself: events, tasks and mail
      assert %{"default" => "default", "connections" => [%{"name" => "default", "driver" => "sqlite"}, %{"name" => "reports"}]} = studio(client, "db/connections")
      # (the queue publishes how its jobs get on)
      assert %{"transport" => "database", "scope" => "shared", "events" => [%{"channel" => "job:" <> _, "event" => "progress"} | _]} = studio(client, "live")
      assert %{"registered" => true} = studio(client, "live/send", %{"channel" => "orders:7", "payload" => ~s({"b":1,"a":"é"})})
      assert %{"registered" => false} = studio(client, "live/send", %{"channel" => "elsewhere", "payload" => ""})
      live = studio(client, "live")
      assert [%{"channel" => "elsewhere", "payload" => "null"}, %{"channel" => "orders:7", "event" => "change", "payload" => ~s({"a":"é","b":1})} | _] = live["events"]
      assert [%{"name" => "orders:{id}", "pattern" => true, "subscribers" => 0}, %{"name" => "news", "pattern" => false} | others] = live["channels"]
      assert ["elsewhere", "orders:7", "job:" <> _ | _] = Enum.map(others, & &1["name"])

      Activity.for_test(true)
      Activity.keep_in(app.project)
      Activity.renew(app.project)
      schedules = studio(client, "schedules")
      assert %{"scope" => "shared", "tasks" => [clean, print, never]} = schedules
      assert %{"name" => "clean-up", "expression" => "0 3 * * *", "timezone" => "UTC", "problem" => nil, "running" => false, "lastRun" => nil} = clean
      assert %{"nextRun" => nil, "problem" => "" <> _} = never
      assert %{"ok" => true, "status" => "ran", "durationMs" => ms, "error" => nil} = studio(client, "schedules/run", %{"id" => clean["id"]})
      assert is_number(ms)
      assert %{"ok" => false, "status" => "failed", "error" => "No ink"} = studio(client, "schedules/run", %{"id" => print["id"]})
      assert [%{"status" => "ran", "error" => nil}, %{"status" => "failed", "error" => "No ink", "durationMs" => _}, nil] = Enum.map(studio(client, "schedules")["tasks"], & &1["lastRun"])

      Mailer.use_log(Path.join(dir, "mail.log"))
      message = Message.make() |> Message.from("shop@example.com", "Shop") |> Message.reply_to("help@example.com") |> Message.to("ada@example.com") |> Message.cc("bob@example.com")

      message
      |> Message.bcc("cy@example.com")
      |> Message.subject("Hello")
      |> Message.text("Hi")
      |> Message.html("<p>Hi</p>")
      |> Message.header("X-Shop", "1")
      |> Message.attach_data("a,b", "a.csv", "text/csv")
      |> Mailer.send()

      Mailer.use_smtp(host: "127.0.0.1", port: 1, encryption: :none)
      assert catch_error(message |> Message.subject("Not sent") |> Message.text("x") |> Mailer.send())
      assert %{"scope" => "shared", "messages" => [%{"status" => "failed", "error" => "" <> _}, %{"status" => "logged", "recipients" => 3, "id" => mail}]} = studio(client, "mail")
      assert %{"text" => "Hi", "html" => "<p>Hi</p>", "attachments" => [%{"name" => "a.csv", "type" => "text/csv", "bytes" => 3}]} = studio(client, "mail/message?id=" <> mail)
      assert %{"ok" => true} = studio(client, "mail/clear", %{})
      assert %{"messages" => []} = studio(client, "mail")

      # The kit
      catalog = studio(client, "ui/catalog")
      assert %{"componentsDir" => "ui/components", "componentsNamespace" => "Contract.Ui.Components", "files" => files, "tables" => names} = catalog
      assert "ui/api/notes.lynx" in files and "notes" in names
      refute Enum.any?(names, &String.starts_with?(&1, "_lyn_"))
      assert Enum.map(catalog["catalog"], & &1["installed"]) == [false, false, false, false]
      assert %{"path" => "ui/components/data_table.lynx", "namespace" => "Contract.Ui.Components"} = studio(client, "ui/add", %{"name" => "DataTable"})
      assert %{"catalog" => [%{"name" => "DataTable", "installed" => true} | _]} = studio(client, "ui/catalog")
      exported = studio(client, "ui/export", %{"file" => "ui/components/shop.lynx", "name" => "Shop", "version" => "2.0.0", "author" => "Us", "description" => "All of it"})
      assert %{"bundle" => %{"name" => "Shop", "version" => "2.0.0", "components" => ["BuyButton", "CartBadge", "Card"], "tags" => _}} = exported
      bundle = %{"schema" => "lyn-ui/v1", "name" => "MyCard", "tags" => ["a"], "source" => "def MyCard() do\n  <p>Mine</p>\nend\n"}
      assert %{"path" => "ui/components/my_card.lynx"} = studio(client, "ui/install", %{"bundle" => JSON.encode!(bundle)})

      made = studio(client, "ui/crud", %{"model" => "notes", "auth" => true})
      assert %{"path" => "ui/pages/notes.lynx", "table" => "notes", "route" => "/notes", "mode" => "Paginated DataTable", "component" => "Contract.Ui.Pages.Notes"} = made
      assert %{"mode" => "VirtualList"} = studio(client, "ui/crud", %{"model" => "notes", "virtual" => true, "force" => true})

      remote = studio(client, "ui/remote")
      assert %{"commit" => commit, "cached" => false, "empty" => false, "source" => "registry.json", "repo" => "lynjsx/elixir-components", "branch" => "main"} = remote
      assert commit == sha()
      assert [%{"name" => "StatusBadge", "website" => "https://example.com", "installed" => false}, %{"kind" => "bundle", "website" => nil}] = remote["items"]
      assert %{"cached" => true} = studio(client, "ui/remote")
      assert %{"cached" => false} = studio(client, "ui/remote?refresh=1")
      file = "components/Feedback/StatusBadge/component/StatusBadge.lynx"
      assert %{"kind" => "lyn", "bundle" => nil, "sha256" => _} = studio(client, "ui/remote/preview?" <> URI.encode_query(%{"file" => file, "branch" => commit}))
      assert %{"kind" => "markdown", "source" => "# StatusBadge" <> _} = studio(client, "ui/remote/preview?file=components/Feedback/StatusBadge/docs/README.md")
      assert %{"kind" => "bundle", "bundle" => %{"name" => "Kit"}} = studio(client, "ui/remote/preview?file=kit.lyn-ui.json")
      assert %{"path" => "ui/components/status_badge.lynx", "commit" => ^commit} = studio(client, "ui/remote/install", %{"file" => file, "commit" => commit})
      assert %{"components" => %{"ui/components/status_badge.lynx" => %{"commit" => ^commit}}} = dir |> Path.join("lyn-ui.lock.json") |> File.read!() |> JSON.decode!()

      overview = studio(client, "overview")
      assert %{"dbConnected" => true, "dbDriver" => "sqlite", "navigation" => "spa", "root" => ^dir} = overview
      assert overview["recentErrors"] >= 1 and overview["tablesCount"] > 3
      assert %{"lang" => "elixir", "id" => "lyn-elixir", "fileExt" => ".lynx", "runtime" => "Elixir", "version" => version} = overview["framework"]
      assert version == Lyn.version()
      refute Map.has_key?(overview, "phpVersion")
      token = Enum.find(overview["env"], &(&1["key"] == "CONTRACT_TOKEN"))
      assert %{"masked" => true, "value" => masked} = token
      refute masked =~ "cdef"
      assert %{"key" => "CONTRACT_TOKEN", "value" => "abcdef123456"} = studio(client, "env/reveal", %{"key" => "CONTRACT_TOKEN"})
      assert %{"ok" => true} = studio(client, "profiler/clear", %{})

      # Everything in the contract was in some answer, and there is no action without one
      # (calls between services name the service, not a part of the function's name)
      assert Enum.filter(Contract.unseen(), &String.starts_with?(&1, "studio ")) == ["studio services.services[].prefixes[]"]
      assert Contract.actions("studio") == Enum.sort(Map.keys(Studio.actions()) -- ["ui/remote/demo"])
      assert overview["features"] == PortInfo.studio_features()
    end

    test "is the same whichever way a page is asked for", %{client: client, app: app} do
      for path <- ["/_lyn/studio", "/_lyn/studio/"] do
        page = AppTester.get(client, path)
        assert TestResponse.status(page) == 200
        assert TestResponse.body(page) =~ "<title>Lyn Studio"
      end

      for path <- ["/_lyn/studio/nope", "/_lyn/studio/api"], do: assert(client |> AppTester.get(path) |> TestResponse.status() == 404)
      assert refused(client, :studio, "nope") == {404, "Unknown studio endpoint"}
      assert refused(client, :studio, "overview/x") == {404, "Unknown studio endpoint"}
      assert is_struct(app, App)
    end
  end

  describe "without a database, pages or .env" do
    setup do
      {dir, _app, client} = make(%{"lyn.json" => ~s({"sources": {"ui": "Empty.Ui"}}), "ui/.gitkeep" => ""})
      {:ok, dir: dir, client: client}
    end

    test "every action that reads still answers, and the others say what is missing", %{client: client} do
      assert %{"dbConnected" => false, "dbDriver" => nil, "tablesCount" => 0, "filesCount" => 0, "env" => []} = studio(client, "overview")
      assert %{"pages" => [], "endpoints" => [], "serverFunctions" => []} = studio(client, "routes")
      assert %{"components" => [], "contexts" => [], "problems" => []} = studio(client, "graph")
      assert %{"services" => []} = studio(client, "services")
      assert %{"routes" => []} = studio(client, "middlewares")
      assert %{"accounts" => [], "currentUser" => nil} = studio(client, "impersonation")
      assert %{"connected" => false, "tables" => []} = studio(client, "db/tables")
      assert %{"connected" => false, "migrations" => []} = studio(client, "migrations")
      assert %{"connected" => false, "initialized" => false, "stats" => nil} = studio(client, "queue")
      assert %{"entries" => [], "error" => nil} = studio(client, "cache")
      assert %{"entries" => []} = studio(client, "profiler")
      assert %{"files" => 0, "problems" => []} = studio(client, "diagnostics")
      assert %{"files" => [], "tables" => []} = studio(client, "ui/catalog")
      assert %{"isImpersonating" => false} = studio(client, "impersonation/stop", %{})

      for {action, body} <- [
            {"db/rows?table=x", nil},
            {"db/query", %{"sql" => "SELECT 1"}},
            {"migrations/run", %{}},
            {"migrations/rollback", %{}},
            {"queue/work", %{}},
            {"queue/retry", %{"all" => true}},
            {"queue/forget", %{"id" => 1}}
          ],
          do: assert({action, {400, "Database is not connected"}} == {action, refused(client, :studio, action, body)})

      assert refused(client, :studio, "impersonation/start", %{"id" => 1}) == {404, "No account with the id '1'"}
      assert refused(client, :studio, "env/reveal", %{"key" => "PATH"}) == {404, "Unknown .env variable"}
    end
  end

  describe "what each action asks of a call" do
    test "reading needs nothing more, a call Studio's header, and what changes something also POST", %{client: client} do
      for {action, asks} <- Studio.actions() do
        read = AppTester.get(client, "/_lyn/studio/api/" <> action)
        status = TestResponse.status(read)

        case asks do
          :read ->
            # (without a table to name)
            assert {action, status} == {action, if(action == "db/rows", do: 404, else: 200)}

          :call ->
            assert {action, status, TestResponse.json(read)["error"]} == {action, 403, "Missing X-Lyn-Studio header"}
            assert {403, "Cross-site requests to Lyn Studio are not allowed"} = refused(client, :studio, action, nil, %{"sec-fetch-site" => "same-site"})

          :mutation ->
            assert {action, status} == {action, 405}
            assert TestResponse.header(read, "allow") == "POST"
            for method <- ["PUT", "DELETE", "PATCH"], do: assert({405, _} = refused(client, :studio, action, {method, %{}}))
            bare = AppTester.request(client, "POST", "/_lyn/studio/api/" <> action, "{}", %{"content-type" => "application/json"})
            assert {action, TestResponse.status(bare), TestResponse.json(bare)["error"]} == {action, 403, "Missing X-Lyn-Studio header"}
            assert {403, _} = refused(client, :studio, action, %{}, %{"x-lyn-studio" => "yes"})
            assert {403, "Cross-site requests to Lyn Studio are not allowed"} = refused(client, :studio, action, %{}, %{"sec-fetch-site" => "same-site"})
            assert {403, _} = refused(client, :studio, action, %{}, %{"origin" => "http://127.0.0.1:81"})

          :frame ->
            assert {action, status} == {action, 403}
            for site <- ["none", "same-site", "cross-site", "x"], do: assert(client |> AppTester.get("/_lyn/studio/api/" <> action, %{"sec-fetch-site" => site}) |> TestResponse.status() == 403)
        end
      end
    end

    test "nothing is open to another computer, another site or an odd header", %{client: client, app: app} do
      actions = for {action, _} <- Studio.actions(), do: "/_lyn/studio/api/" <> action

      for path <- ["/_lyn/studio" | actions],
          {tester, headers} <- [
            {AppTester.with_ip(client, "192.168.1.20"), %{}},
            {client, %{"x-forwarded-for" => "203.0.113.9"}},
            {client, %{"host" => "myapp.test"}},
            {client, %{"host" => <<"a", 255>>}},
            {client, %{"host" => <<"local", 0, "host">>}},
            {client, %{"sec-fetch-site" => "cross-site"}},
            {client, %{"sec-fetch-site" => <<255>>}},
            {client, %{"origin" => "http://evil.example"}},
            {client, %{"origin" => <<"http://127.0.0.1", 0>>}}
          ],
          method <- ["GET", "POST"] do
        response = AppTester.request(tester, method, path, "{}", Map.merge(%{"content-type" => "application/json", "x-lyn-studio" => "1"}, headers))
        assert {method, path, headers, 403} == {method, path, headers, TestResponse.status(response)}
        assert is_binary(TestResponse.json(response)["error"])
      end

      assert client |> AppTester.get("/_lyn/studio/api/overview", %{"origin" => "http://127.0.0.1"}) |> TestResponse.status() == 200
      assert client |> AppTester.get("/_lyn/studio/api/overview", %{"origin" => "null"}) |> TestResponse.status() == 200
      Lyn.Config.Env.set("LYN_STUDIO_HOSTS", "myapp.test, other.test")
      assert client |> AppTester.get("/_lyn/studio/api/overview", %{"host" => "myapp.test:8080"}) |> TestResponse.status() == 200
      Lyn.Config.Env.set("LYN_ENV", "production")
      assert {403, "Lyn Studio is disabled in production"} = {client |> AppTester.get("/_lyn/studio") |> TestResponse.status(), TestResponse.json(AppTester.get(client, "/_lyn/studio"))["error"]}
      assert is_struct(app.profiler, Profiler)
    end

    test "a guard decides instead, and only its true lets in", %{dir: dir} do
      build = fn guard, hosts -> dir |> Lyn.Project.from_dir() |> App.new() |> App.studio(guard: guard, allowed_hosts: hosts) |> AppTester.new() end
      far = fn client -> client |> AppTester.with_ip("203.0.113.9") |> AppTester.get("/_lyn/studio/api/overview", %{"host" => "studio.example"}) end
      assert build.(fn _ -> true end, []) |> far.() |> TestResponse.status() == 200
      assert build.(fn _ -> true end, ["studio.example"]) |> far.() |> TestResponse.status() == 200
      assert build.(fn _ -> true end, ["other.example"]) |> far.() |> TestResponse.status() == 403

      for answer <- [nil, false, 1, "yes", %{"id" => 1}, :ok] do
        response = build.(fn _ -> answer end, []) |> far.()
        assert {answer, 403, "Forbidden"} == {answer, TestResponse.status(response), TestResponse.json(response)["error"]}
      end
    end
  end

  describe "bodies" do
    @posts for {action, :mutation} <- Studio.actions(), do: action

    test "that aren't an object are refused by every action, and an empty one is an object", %{client: client} do
      studio(client, "migrations/run", %{})

      for action <- @posts do
        for body <- ["[1]", "\"x\"", "7", "null", "{", "{\"a\":}", <<255, 254>>, "{\"id\": 1} x", "[" <> String.duplicate("[", 5000)] do
          assert {action, body, {400, "Send a JSON object"}} == {action, body, refused(client, :studio, action, body)}
        end

        assert {status, "" <> _} = refused(client, :studio, action, "") |> then(fn {s, e} -> {s, e || "ok"} end)
        assert status in [200, 400, 404, 422]
      end
    end

    test "with a field of the wrong type name it", %{client: client} do
      studio(client, "migrations/run", %{})

      wrong = %{
        "impersonation/start" => ["id", "email"],
        "env/reveal" => ["key"],
        "db/query" => ["sql", "allowWrite"],
        "queue/work" => ["queue", "maxJobs"],
        "queue/retry" => ["id", "all"],
        "queue/forget" => ["id", "all"],
        "cache/forget" => ["key"],
        "ui/remote/install" => ["file", "repo", "branch", "commit", "force"],
        "ui/add" => ["name", "force"],
        "ui/crud" => ["model", "fields", "virtual", "auth", "force"],
        "ui/export" => ["file", "name", "version", "author", "description"],
        "ui/install" => ["bundle", "force"]
      }

      for {action, fields} <- wrong, field <- fields, value <- [[], ["x"], %{}, %{"a" => 1}] do
        assert {422, message} = refused(client, :studio, action, %{field => value})
        assert {action, true} == {action, message =~ "\"#{field}\""}
      end

      # null is as if it weren't there
      for {action, fields} <- wrong, field <- fields do
        assert {status, _} = refused(client, :studio, action, %{field => nil})
        assert {action, field, true} == {action, field, status in [200, 400, 404, 422]}
      end
    end

    test "a flag is on for true and 1 only", %{client: client} do
      studio(client, "migrations/run", %{})

      for value <- [0, false], do: assert({400, "Specify a failed job id or all=true"} = refused(client, :studio, "queue/retry", %{"all" => value}))
      for value <- ["true", "yes", 2, 1.5], do: assert({422, "\"all\" must be true or false"} = refused(client, :studio, "queue/retry", %{"all" => value}))
      for value <- [true, 1], do: assert({200, nil} = refused(client, :studio, "queue/retry", %{"all" => value}))
      # Writing takes exactly true
      assert {403, "Not run, because" <> _} = refused(client, :studio, "db/query", %{"sql" => "DELETE FROM users", "allowWrite" => false})

      for value <- [1, 0, "1", "true", [true]] do
        assert {422, "\"allowWrite\" must be true or false"} = refused(client, :studio, "db/query", %{"sql" => "DELETE FROM users", "allowWrite" => value})
      end

      assert %{"type" => "statement"} = studio(client, "db/query", %{"sql" => "DELETE FROM users", "allowWrite" => true})
    end

    test "that are too large are refused, and don't end the app", %{client: client} do
      big = JSON.encode!(%{"sql" => "SELECT '" <> String.duplicate("x", 3_000_000) <> "'"})
      assert {status, _} = refused(client, :studio, "db/query", big)
      assert status in [200, 413]
      assert %{"dbConnected" => true} = studio(client, "overview")
    end
  end

  describe "the values that are refused" do
    test "say why, and change nothing", %{client: client, dir: dir} do
      studio(client, "migrations/run", %{})
      fill()

      for {action, body, status, why} <- [
            {"impersonation/start", %{}, 400, "Specify an account id or email"},
            {"impersonation/start", %{"id" => 99}, 404, "No account with the id '99'"},
            {"impersonation/start", %{"id" => "1x"}, 404, "'1x'"},
            {"impersonation/start", %{"id" => "abc"}, 404, "'abc'"},
            {"impersonation/start", %{"email" => "nobody@example.com"}, 404, "nobody@example.com"},
            {"env/reveal", %{}, 404, "Unknown"},
            {"env/reveal", %{"key" => "HOME"}, 404, "Unknown"},
            {"db/query", %{"sql" => " "}, 400, "SQL query is required"},
            {"db/query", %{"sql" => "SELECT 1; DELETE FROM users"}, 403, "Not run, because"},
            {"db/query", %{"sql" => "DELETE FROM users"}, 403, "enable \"Allow write queries\""},
            {"db/query", %{"sql" => "SELECT nope FROM users"}, 500, "nope"},
            {"queue/retry", %{}, 400, "Specify a failed job id"},
            {"queue/retry", %{"id" => 7}, 404, "There is no failed job 7"},
            {"queue/forget", %{"id" => "7x"}, 404, "There is no failed job 7x"},
            {"cache/forget", %{}, 422, "Missing key"},
            {"ui/add", %{}, 400, "Component name is required"},
            {"ui/add", %{"name" => "Nope"}, 500, "Nope"},
            {"ui/crud", %{"model" => " "}, 400, "Model or table name is required"},
            {"ui/crud", %{"model" => "../x"}, 500, "name"},
            {"ui/export", %{}, 400, "A .lynx or .lex file of the project"},
            {"ui/export", %{"file" => "../x.lynx"}, 400, "A .lynx or .lex file of the project"},
            {"ui/export", %{"file" => "lyn.json"}, 404, "inside configured project sources"},
            {"ui/export", %{"file" => "app/boot.exs"}, 404, "inside configured project sources"},
            {"ui/install", %{}, 400, "Paste a .lyn-ui.json bundle"},
            {"ui/install", %{"bundle" => "/etc/hosts"}, 400, "isn't a JSON object"},
            {"ui/install", %{"bundle" => "[]"}, 400, "isn't a JSON object"},
            {"ui/remote/install", %{}, 400, "Component file is required"},
            {"ui/remote/install", %{"file" => "a.lynx", "commit" => "main"}, 422, "commit"},
            {"ui/remote/install", %{"file" => "a.lynx", "commit" => String.duplicate("g", 40)}, 422, "commit"},
            {"ui/remote/install", %{"file" => "../../a.lynx"}, 500, "file"},
            {"ui/remote/install", %{"file" => "a.lynx", "repo" => "a"}, 500, "owner/name"}
          ] do
        assert {^status, message} = refused(client, :studio, action, body)
        assert {action, body, message, true} == {action, body, message, message =~ why}
      end

      assert {404, "Unknown table"} = refused(client, :studio, "db/rows")
      assert {404, "Unknown table"} = refused(client, :studio, "db/rows?table=nope")
      assert {404, "Unknown table"} = refused(client, :studio, "db/rows?table[]=users")
      assert {400, "File parameter is required"} = refused(client, :studio, "ui/remote/preview")
      assert Db.select_one("SELECT COUNT(*) AS n FROM users")["n"] == 3
      assert Path.wildcard(Path.join(dir, "ui/components/*.lynx")) |> length() == 1
      assert %{"isImpersonating" => false, "currentUser" => nil} = studio(client, "impersonation")
    end

    test "pages outside of the table are the first and the last one", %{client: client} do
      studio(client, "migrations/run", %{})
      fill()

      for {query, page, per_page} <- [{"page=0", 1, 25}, {"page=-3", 1, 25}, {"page=x", 1, 25}, {"perPage=0", 1, 1}, {"perPage=100000", 1, 100}, {"perPage=2.5", 1, 25}, {"page=99999999999999999999", 1_000_000_000, 25}] do
        answer = studio(client, "db/rows?table=users&" <> query)
        assert {query, answer["perPage"]} == {query, per_page}
        assert {query, true} == {query, answer["page"] in [page, answer["lastPage"]]}
      end
    end
  end

  test "an account the app decides on itself can't be switched, unless the app says how", %{client: client} do
    studio(client, "migrations/run", %{})
    fill()
    Lyn.Auth.configure(current_user_resolver: fn -> %{"id" => 1, "name" => "Ada"} end)
    assert {409, "The app decides itself" <> _} = refused(client, :studio, "impersonation/start", %{"id" => 2})
    assert {404, _} = refused(client, :studio, "impersonation/start", %{"id" => 77})
    DevApp.reset()
  end
end
