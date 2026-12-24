defmodule Lyn.Test.FullApp do
  @moduledoc "An app that has something for every tab of Studio and of the Admin Console, and calls to their APIs."

  import ExUnit.Assertions

  alias Lyn.Auth
  alias Lyn.Test.{Contract, DevApp}
  alias Lyn.Testing.{AppTester, TestResponse}
  alias Lyn.Ui.RemoteRegistry

  @sha String.duplicate("a", 40)
  def sha, do: @sha

  @doc "What only Studio's page sends."
  def studio_headers, do: %{"x-lyn-studio" => "1", "sec-fetch-site" => "same-origin", "content-type" => "application/json"}
  def admin_headers, do: %{"x-lyn-admin" => "1", "sec-fetch-site" => "same-origin", "content-type" => "application/json"}

  def files do
    %{
      "lyn.json" => """
      {
        "name": "Contract Shop", "sources": {"ui": "Contract.Ui"}, "bootstrap": "app/boot.exs", "database": "database/app.sqlite",
        "middleware": ["Contract.Mw"]
      }
      """,
      ".env" => "APP_NAME=\"Contract Shop\"\nCONTRACT_TOKEN=abcdef123456\nEMPTY=\n",
      "app/boot.exs" => ~S"""
      alias Lyn.{Admin, Auth, Context, Db, Live, Permissions, Queue, Schedule}
      Lyn.Config.Env.load(Path.expand("../.env", __DIR__))
      if not Code.ensure_loaded?(Contract.Mw), do: Code.require_file(Path.join(__DIR__, "mw.ex"))
      Auth.define_gate("staff", fn user -> user["role"] in ["admin", "staff"] end)
      Context.define("viewer", fn -> Auth.user() end)
      Lyn.Service.Mesh.configure("gateway", %{"billing" => ["http://127.0.0.1:9101/_lyn/rpc", "http://127.0.0.1:9102/_lyn/rpc"]})
      Permissions.define("reports.view", label: "See reports", group: "Reports")
      Queue.register("mail", fn payload, job ->
        Queue.Job.progress(job, 50, "Half way")
        %{"to" => payload["to"]}
      end)
      Queue.register("broken", fn _payload, _job -> raise "No paper" end)
      Admin.group("Notes", icon: "table", order: 2, description: "What people wrote")
      Admin.register("sweep", fn args -> %{"days" => args["days"]} end,
        group: "Notes", type: :action, title: "Sweep", confirm: "Sure?", danger: true, ability: nil,
        fields: [{"days", %{"type" => "number", "min" => 1, "max" => 30, "step" => 1, "default" => 7, "help" => "How old", "placeholder" => "7"}}])
      Db.register("sqlite:database/reports.sqlite", name: "reports")
      Live.channel("orders:{id}", fn user, _id -> user != nil end)
      Live.channel("news", fn -> true end)
      Schedule.call(fn -> IO.puts("Nothing to clean") end, "clean-up", &(&1 |> Schedule.Task.daily_at("03:00") |> Schedule.Task.description("Removes old <b>notes</b>")))
      Schedule.call(fn -> raise "No ink" end, "print", &Schedule.Task.hourly/1)
      Schedule.call(fn -> :ok end, "never", &%{&1 | expression: "every night"})
      """,
      "app/mw.ex" => """
      defmodule Contract.Mw do
        def call(request, next), do: next.(request)
      end
      """,
      "database/migrations/2026_01_01_000001_create_users_table.exs" => """
      alias Lyn.Db.{Schema, Table}

      %{
        up: fn ->
          Schema.create("users", fn t ->
            t |> Table.id() |> Table.string("name") |> Table.string("email") |> Table.string("password") |> Table.string("role") |> Table.nullable()
          end)
        end,
        down: fn -> Schema.drop_if_exists("users") end
      }
      """,
      "database/migrations/2026_01_01_000002_create_notes_table.exs" => """
      %{
        up: fn -> Lyn.Db.statement("CREATE TABLE notes (id INTEGER PRIMARY KEY, title TEXT NOT NULL DEFAULT 'x', big INTEGER, data BLOB)") end,
        down: fn -> Lyn.Db.statement("DROP TABLE notes") end
      }
      """,
      "ui/pages/layout.lynx" => """
      def Layout(children) do
        <div class="layout"><CartBadge />{children}</div>
      end
      """,
      "ui/pages/index.lynx" => """
      def Index() do
        Page.title("Shop")
        said = state("")
        viewer = Context.get("viewer")

        <main>
          <BuyButton sku="tea" />
          <Card title="Hi" />
          <p>{if viewer, do: viewer["name"], else: "Guest"}</p>
          <button onClick={fn -> said = Contract.Ui.Api.add_note("New") end}>Add</button>
          <button onClick={fn -> said = Contract.Ui.Api.greet("Ada", "secret words") end}>{said}</button>
        </main>
      end
      """,
      "ui/pages/staff.lynx" => """
      @auth "staff"
      @middleware Contract.Mw
      def Staff(id :: integer) do
        <p permission="staff.edit">{id}</p>
      end
      """,
      "ui/components/shop.lynx" => ~S"""
      def BuyButton(sku :: string) do
        cart = context("cart", %{})
        <button onClick={fn -> cart = Map.put(cart, sku, 1) end}>Buy</button>
      end

      def CartBadge() do
        cart = context("cart", %{})
        <span>{map_size(cart)}</span>
      end

      @permission "cards.see", label: "See cards", group: "Cards", enforce: false
      def Card(title :: string, count :: integer \\ 0) do
        <div>{title} {count} {if is_allowed("cards.count"), do: "n"}</div>
      end
      """,
      "ui/api/notes.lynx" => ~S"""
      @route "/api/notes/{id}"
      def show_note(id :: integer, lang :: string | nil \\ nil) do
        %{"id" => id, "lang" => lang}
      end

      @route "/api/boom"
      def boom(), do: raise("Boom")

      @route "/api/enter/{id}", method: :post
      def enter(id :: integer) do
        user = db("users") |> Query.where("id", id) |> Query.first()
        Auth.login(user)
        %{"name" => user["name"]}
      end

      # Adds one, and says its title
      def add_note(title :: string) do
        db("notes") |> Query.insert(%{"title" => title})
        title
      end

      @rate_limit max: 60, decay: 60
      def greet(name :: string, password :: string), do: "Hello #{name} #{String.length(password)}"

      # How many there are
      @admin group: "Notes", type: :stats, title: "Counts", icon: "stats", order: 5, group_order: 2
      def counts(), do: %{"notes" => db("notes") |> Query.count()}

      # Searches in titles
      @admin group: "Notes", type: :table, title: "Find", columns: ["id"], fields: %{"kind" => %{"options" => [%{"value" => "a", "label" => "A"}]}}
      @route "/api/admin/teams/{team}/notes"
      def find_notes(team :: string, kind :: string \\ "a", q :: string \\ "") do
        %{"items" => db("notes") |> Query.where("title", "LIKE", "%#{q}%") |> Query.get(), "team" => team, "kind" => kind}
      end

      @admin group: "Notes", type: :import, title: "Import", columns: ["title"], ability: "staff"
      @route "/api/admin/notes/import", method: :post
      def import_notes(file :: UploadedFile, dry_run :: boolean \\ false), do: %{"size" => file.size, "dry_run" => dry_run}

      @admin group: "Notes", type: :form, title: "Rename"
      def rename_note(id :: integer, title :: string) do
        clean = validate!(%{"title" => title}, %{"title" => "required|min:3"})
        db("notes") |> Query.where("id", id) |> Query.update(clean)
        %{"id" => id, "title" => clean["title"]}
      end
      """,
      "ui/lib/broken.lynx" => "def Lost() do\n  <p>never closed\nend\n"
    }
  end

  @doc """
  The names that lyn-php's cases of the Admin Console (test/js/access.js) use: a list that loads by itself, an action that
  asks first and a CSV import in "Cards", numbers in "Reports", and an action in "Maintenance".
  """
  def files_with_cards do
    files()
    |> Map.delete("ui/lib/broken.lynx")
    |> Map.put("ui/api/cards.lynx", ~S"""
    @admin group: "Cards", type: :table, title: "All cards", columns: ["id", "title"], order: 1, group_order: 0
    @route "/api/cards"
    def cards(q :: string \\ ""), do: %{"items" => [%{"id" => 1, "title" => "Card #{q}"}]}

    @admin group: "Cards", type: :action, title: "Print", confirm: "Sure?", order: 2
    def print_card(title :: string, copies :: integer \\ 1), do: %{"title" => title, "copies" => copies}

    @admin group: "Cards", type: :import, title: "Import cards", columns: ["title"], order: 3
    @route "/api/cards/import", method: :post
    def import_cards(file :: UploadedFile), do: %{"size" => file.size}

    @admin group: "Reports", type: :stats, title: "Numbers"
    def numbers(), do: %{"cards" => 1}

    @admin group: "Maintenance", type: :action, title: "Tidy up"
    def tidy(), do: %{"done" => 1}

    @permission "cards.view", label: "See cards", group: "Cards"
    @route "/api/cards/one"
    def one_card(), do: %{}
    """)
  end

  @component ~S"""
  def StatusBadge(label :: string, tone \\ "gray") do
    <span class={"badge " <> tone}>{label}</span>
  end
  """

  @doc "A repository of components on GitHub, at one commit."
  def github(url) do
    entry = %{
      "name" => "StatusBadge", "version" => "1.2.0", "description" => "A colored word", "category" => "Feedback", "tags" => ["badge"],
      "file" => "components/Feedback/StatusBadge/component/StatusBadge.lynx", "demo" => "components/Feedback/StatusBadge/demo/Demo.lynx",
      "docs" => "components/Feedback/StatusBadge/docs/README.md", "faq" => "components/Feedback/StatusBadge/faq/FAQ.md",
      "image" => "components/Feedback/StatusBadge/preview/preview.svg",
      "contributor" => %{"name" => "Someone", "website" => "https://example.com", "date" => "2026-01-01"}
    }

    bundle = %{"schema" => "lyn-ui/v1", "name" => "Kit", "source" => "def Kit() do\n  <p>Kit</p>\nend\n"}

    cond do
      url =~ "/commits/" -> {:ok, JSON.encode!(%{"sha" => @sha})}
      url =~ "registry.json" -> {:ok, JSON.encode!(%{"components" => [entry, %{"file" => "kit.lyn-ui.json", "website" => "javascript:alert(1)"}]})}
      url =~ "StatusBadge.lynx" -> {:ok, @component}
      url =~ "Demo.lynx" -> {:ok, "def Demo() do\n  <StatusBadge label=\"Works\" />\nend\n"}
      url =~ ".md" -> {:ok, "# StatusBadge\n\nA **colored** word.\n"}
      url =~ "kit.lyn-ui.json" -> {:ok, JSON.encode!(bundle)}
      true -> {:error, {:http, 404}}
    end
  end

  @doc "The app in a folder of its own, migrated and with accounts, notes, jobs and cached values."
  def make(files \\ files()) do
    DevApp.reset()
    cookies(%{})
    Process.delete({__MODULE__, :said})
    # (fewer rounds than an app has: these tests make many passwords)
    Auth.configure(pbkdf2_iterations: 100_000)
    RemoteRegistry.reset()
    RemoteRegistry.set_fetcher(&github/1)
    dir = DevApp.folder(files)
    app = DevApp.hot(dir)
    ExUnit.Callbacks.on_exit(fn -> RemoteRegistry.reset() end)
    {dir, app, AppTester.new(app)}
  end

  def fill do
    for {name, role} <- [{"Ada", "admin"}, {"Bob", "staff"}, {"Cy", nil}] do
      Lyn.Db.statement("INSERT INTO users (name, email, password, role) VALUES (?, ?, ?, ?)", [name, String.downcase(name) <> "@example.com", Auth.hash("#{name} knows"), role])
    end

    Lyn.Db.statement("INSERT INTO notes (title, big, data) VALUES (?, ?, ?)", ["First", 9_007_199_254_740_993, {:blob, <<0, 255, 254>>}])
    Lyn.Db.statement("INSERT INTO notes (title) VALUES (?)", ["</script>'\"\n🍵"])
  end

  # --- Calls -----------------------------------------------------------------------------------------------------------

  @doc "An answer of Studio's API, compared with the contract."
  def studio(client, action, body \\ nil), do: checked(client, "studio", "/_lyn/studio/api/", studio_headers(), action, body)
  def admin(client, action, body \\ nil), do: checked(client, "admin", "/_lyn/admin/api/", admin_headers(), action, body)

  defp checked(client, area, prefix, headers, action, body) do
    response = call(client, prefix <> action, headers, body)
    json = TestResponse.json(response)
    assert {action, 200} == {action, TestResponse.status(response)}, "#{action}: #{inspect(json)}"
    assert Contract.check(area, action |> String.split("?") |> hd(), json) == []
    # (of the answers to one question the one that says most goes to the pages, see `answers/0`)
    Process.put({__MODULE__, :said}, Map.update(Process.get({__MODULE__, :said}, %{}), {area, action}, json, &Enum.max_by([json, &1], fn answer -> byte_size(JSON.encode!(answer)) end)))
    json
  end

  @doc "What was answered so far, as lyn-php's scripts read it: `%{\"studio\" => %{action => answer}, \"admin\" => ...}`."
  def answers do
    said = Process.get({__MODULE__, :said}, %{})
    Map.new(["studio", "admin"], fn area -> {area, for({{^area, action}, json} <- said, into: %{}, do: {action, json})} end)
  end

  @doc "A refusal: its status and message."
  def refused(client, area, action, body \\ nil, headers \\ %{}) do
    {prefix, own} = if area == :studio, do: {"/_lyn/studio/api/", studio_headers()}, else: {"/_lyn/admin/api/", admin_headers()}
    response = call(client, prefix <> action, Map.merge(own, headers), body)
    {TestResponse.status(response), TestResponse.json(response)["error"]}
  end

  @doc "A request with the cookies of the ones before it, as a browser sends them. `nil` for a GET without a body."
  def call(client, path, headers, body) do
    {method, body} =
      case body do
        nil -> {"GET", ""}
        {:delete, body} -> {"DELETE", encode(body)}
        {method, body} when is_binary(method) -> {method, encode(body)}
        body -> {"POST", encode(body)}
      end

    client = Enum.reduce(cookies(), client, fn {name, value}, client -> AppTester.with_cookie(client, name, value) end)
    response = AppTester.request(client, method, path, body, headers)
    Process.put({__MODULE__, :cookies}, response |> TestResponse.cookies() |> Enum.reduce(cookies(), &keep/2))
    response
  end

  @doc "The cookies so far."
  def cookies, do: Process.get({__MODULE__, :cookies}, %{})
  def cookies(cookies), do: Process.put({__MODULE__, :cookies}, cookies)

  defp keep(line, cookies) do
    [pair | attributes] = String.split(line, "; ")
    [name, value] = String.split(pair, "=", parts: 2)
    if "Max-Age=0" in attributes, do: Map.delete(cookies, name), else: Map.put(cookies, name, value)
  end

  defp encode(body) when is_binary(body), do: body
  defp encode(body), do: JSON.encode!(body)
end
