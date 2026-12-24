defmodule Lyn.Cli.AppScaffold do
  @moduledoc """
  What `lynx new`, `lynx make:model` and `lynx make:migration` write. Every preset has the standard layout of
  docs/project-structure.md: `default` (sign-in and a dashboard), `minimal` (no database code), `api` (JSON endpoints)
  and `saas` (the default with projects and settings).
  """

  alias Lyn.Compiler.SourceFile
  alias Lyn.Ui.UiKit

  @presets ~w(default minimal api saas)
  @folders ~w(app ui/pages ui/components public database database/migrations)
  # What may be in the folder of a new app already
  @kept ~w(.git .gitignore README.md LICENSE mix.exs mix.lock deps _build .formatter.exs)

  def presets, do: @presets

  @doc "Writes a new app into a new or empty folder, with source files that end in `extension`. Returns the paths of its files."
  def create_app(target_dir, preset \\ "default", extension \\ "lynx") do
    preset = preset |> to_string() |> String.trim() |> String.downcase()
    if preset not in @presets, do: raise(ArgumentError, "Unknown preset '#{preset}'. Valid presets: #{Enum.join(@presets, ", ")}")

    if extension not in SourceFile.extensions(), do: raise(ArgumentError, "Unknown extension '#{extension}': Lyn's source files end in .lynx or .lex")

    dir = Path.expand(target_dir)
    if File.exists?(dir) and not File.dir?(dir), do: raise(RuntimeError, "'#{dir}' is a file, not a folder")
    # (where `git init` or `mix new` ran first: their files stay as they are)
    if File.dir?(dir) and File.ls!(dir) -- @kept != [], do: raise(RuntimeError, "Target directory '#{dir}' is not empty")

    files =
      for {path, content} <- dir |> app_name(preset) |> base_files(extension) |> Map.merge(preset_files(preset)), into: %{} do
        {if(SourceFile.source?(path), do: SourceFile.without_extension(path) <> "." <> extension, else: path), content}
      end

    files = for folder <- @folders, not Enum.any?(files, fn {path, _} -> String.starts_with?(path, folder <> "/") end), into: files, do: {folder <> "/.gitkeep", ""}

    for {path, content} <- Enum.sort(files), write_file(Path.join(dir, path), path, content) == :written, do: path
  end

  # .env holds the app's key: it has to be ignored in a repository that was there first, too
  defp write_file(full, ".gitignore", content) do
    here = if File.regular?(full), do: File.read!(full), else: ""
    lines = here |> String.split(~r/\R/) |> Enum.map(&String.trim/1)

    case Enum.reject(String.split(content, "\n", trim: true), &(&1 in lines)) do
      [] -> :kept
      missing -> append(full, here, Enum.join(missing, "\n") <> "\n")
    end
  end

  defp write_file(full, _path, content), do: if(File.exists?(full), do: :kept, else: append(full, "", content))

  defp append(full, here, content) do
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, if(here == "", do: content, else: here <> "\n" <> content))
    :written
  end

  # The app's name by its folder: my-shop is My Shop
  defp app_name(dir, preset) do
    words = dir |> Path.basename() |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)

    case Enum.map_join(words, " ", fn word -> String.upcase(String.first(word)) <> String.slice(word, 1..-1//1) end) do
      "" -> if preset == "api", do: "Lyn API", else: "Lyn App"
      name -> name
    end
  end

  @doc "Writes a migration, and returns its path. `fields` are those of `Lyn.Cli.UiScaffold.parse_fields/1`, for its table."
  def create_migration(name, migrations_dir, fields \\ [%{"name" => "name", "type" => "string", "required" => true}], table \\ nil) do
    slug = name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "_") |> String.trim("_")
    if slug == "", do: raise(ArgumentError, "Invalid migration name: #{inspect(name)}")
    table = table || table_of(slug)
    file = Path.join(migrations_dir, "#{Calendar.strftime(DateTime.utc_now(), "%Y_%m_%d_%H%M%S")}_#{slug}.exs")

    UiKit.write_new(
      file,
      """
      alias Lyn.Db.{Schema, Table}

      %{
        up: fn ->
          Schema.create("#{table}", fn t ->
            t
            |> Table.id()
      #{Enum.map_join(fields, "\n", &"      |> #{column(&1)}")}
            |> Table.timestamps()
          end, if_not_exists: true)
        end,
        down: fn ->
          Schema.drop_if_exists("#{table}")
        end
      }
      """,
      false
    )

    file
  end

  defp column(%{"name" => name, "type" => type} = field) do
    kind =
      case type do
        whole when whole in ["int", "integer"] -> "integer"
        number when number in ["float", "number"] -> "float"
        flag when flag in ["bool", "boolean"] -> "boolean"
        "text" -> "text"
        _ -> "string"
      end

    "Table.#{kind}(#{inspect(name)})" <>
      cond do
        # (an empty checkbox is a "no")
        kind == "boolean" -> " |> Table.default(false)"
        field["required"] -> ""
        true -> " |> Table.nullable()"
      end
  end

  defp table_of(slug) do
    case Regex.run(~r/\Acreate_(.+)_table\z/, slug) do
      [_, table] -> table
      _ -> slug
    end
  end

  @doc "Writes a model, and returns its path."
  def create_model(name, models_dir, namespace \\ "App.Models") do
    class = Macro.camelize(name)
    if not (class =~ ~r/\A[A-Z][A-Za-z0-9_]*\z/), do: raise(ArgumentError, "Invalid model name: #{inspect(name)}")
    file = Path.join(models_dir, "#{Macro.underscore(class)}.ex")

    UiKit.write_new(
      file,
      """
      defmodule #{namespace}.#{class} do
        use Lyn.Db.Model,
          # The columns that create and update may set from a form. Until you list them, nothing is
          fillable: [],
          # Left out of JSON, for example ["password"]
          hidden: [],
          casts: %{}
      end
      """,
      false
    )

    file
  end

  # --- What every preset has -------------------------------------------------------------------------------------------

  defp base_files(name, extension) do
    %{
      "lyn.json" => """
      {
          "name": #{JSON.encode!(name)},
          "sources": { "ui": "App.Ui" },
          "pages": "ui/pages",
          "components": "ui/components",
          "extension": "#{extension}",
          "public": "public",
          "cache": ".lyn-cache",
          "navigation": "spa",
          "bootstrap": "app/boot.exs",
          "database": "database/app.sqlite",
          "migrations": "database/migrations",
          "port": 8080
      }
      """,
      ".env" => """
      APP_NAME="#{name}"
      APP_ENV=local
      APP_KEY=#{Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)}
      DB_DSN=sqlite:database/app.sqlite
      """,
      ".gitignore" => """
      .lyn-cache/
      .env
      .env.*
      !.env.example
      database/*.sqlite
      database/*.sqlite-*
      /storage/
      /dist/
      """
    }
  end

  # --- The presets -----------------------------------------------------------------------------------------------------

  defp preset_files("minimal") do
    %{
      # No database code: "database" in lyn.json gives Db a SQLite file the first time a query runs
      "app/boot.exs" => """
      Lyn.Config.Env.load(Path.expand("../.env", __DIR__))
      """,
      "ui/pages/layout.lynx" => """
      def Layout(children) do
        <div style="max-width:720px;margin:48px auto;padding:0 20px;font-family:system-ui,sans-serif">
          <nav style="margin-bottom:24px"><a href="/">{env("APP_NAME", "Lyn App")}</a></nav>
          {children}
        </div>
      end
      """,
      "ui/pages/index.lynx" => """
      def Index() do
        Page.title(env("APP_NAME", "Lyn App"))

        <main>
          <h1>Welcome to {env("APP_NAME", "Lyn App")}</h1>
          <p>The number changes in the browser. Nothing else on this page needs JavaScript.</p>
          <Counter />
        </main>
      end
      """,
      "ui/components/counter.lynx" => counter()
    }
  end

  defp preset_files("api") do
    %{
      "app/boot.exs" => """
      alias Lyn.Config.Env
      alias Lyn.Db

      root = Path.expand("..", __DIR__)
      Env.load(Path.join(root, ".env"))

      #{models()}

      #{database()}
      """,
      "database/migrations/2026_01_01_000001_create_items_table.exs" => """
      alias Lyn.Db.{Schema, Table}

      %{
        up: fn ->
          Schema.create("items", fn t ->
            t
            |> Table.id()
            |> Table.string("title")
            |> Table.string("status")
            |> Table.default("open")
            |> Table.timestamps()
          end, if_not_exists: true)
        end,
        down: fn -> Schema.drop_if_exists("items") end
      }
      """,
      # No version of Elixir or of Lyn: it would tell anyone which published vulnerabilities to try (H-04)
      "ui/api/health.lynx" => """
      @route "/api/health"
      def health() do
        %{"ok" => true, "service" => env("APP_NAME", "Lyn API")}
      end
      """,
      "ui/api/items.lynx" => """
      @route "/api/items"
      def list_items() do
        %{"items" => db("items") |> Query.order_by("id", "DESC") |> Query.get()}
      end

      @route "/api/items", method: :post
      @rate_limit max: 60, decay: 60
      def create_item(title :: string, status :: string \\\\ "open") do
        clean =
          validate!(
            %{"title" => String.trim(title), "status" => status},
            %{"title" => "required|string|min:2|max:120", "status" => "in:open,done"}
          )

        now = DateTime.utc_now() |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
        id = db("items") |> Query.insert_get_id(Map.merge(clean, %{"created_at" => now, "updated_at" => now}))
        %{"ok" => true, "id" => id}
      end

      @route "/api/items/{id}", method: :delete
      def delete_item(id :: integer) do
        deleted = db("items") |> Query.where("id", id) |> Query.delete()
        %{"ok" => deleted > 0, "deleted" => deleted}
      end
      """
    }
  end

  defp preset_files("saas") do
    Map.merge(preset_files("default"), %{
      "ui/pages/layout.lynx" => layout([{"/", "Home"}, {"/projects", "Projects"}, {"/dashboard", "Dashboard"}, {"/settings", "Settings"}]),
      "database/migrations/2026_01_01_000002_create_projects_table.exs" => """
      alias Lyn.Db.{Schema, Table}

      %{
        up: fn ->
          Schema.create("projects", fn t ->
            t
            |> Table.id()
            |> Table.string("name")
            |> Table.string("plan")
            |> Table.default("free")
            |> Table.string("status")
            |> Table.default("active")
            |> Table.timestamps()
          end, if_not_exists: true)
        end,
        down: fn -> Schema.drop_if_exists("projects") end
      }
      """,
      "app/models/project_record.ex" => """
      defmodule App.Models.ProjectRecord do
        use Lyn.Db.Model, table: "projects", fillable: ["name", "plan", "status"]
      end
      """,
      "ui/pages/projects.lynx" => """
      alias App.Models.ProjectRecord

      @auth
      def fetch_projects() do
        db("projects") |> Query.order_by("id", "DESC") |> Query.get()
      end

      @auth
      @rate_limit max: 60, decay: 60
      def add_project(name :: string, plan :: string \\\\ "free") do
        clean =
          validate!(
            %{"name" => String.trim(name), "plan" => plan},
            %{"name" => "required|string|min:2|max:120", "plan" => "in:free,pro,enterprise"}
          )

        ProjectRecord.create!(Map.put(clean, "status", "active"))
        fetch_projects()
      end

      @auth
      def Projects() do
        Page.title("Projects")
        items = state(fetch_projects())
        name = state("")
        plan = state("pro")
        error = state("")

        <main>
          <h1>Projects</h1>
          <div style="display:flex;gap:8px;margin-bottom:16px">
            <input value={name} placeholder="New project name" aria-label="New project name" onInput={fn e -> name = e.target.value end} />
            <select value={plan} aria-label="Plan" onChange={fn e -> plan = e.target.value end}>
              <option value="free">Free</option>
              <option value="pro">Pro</option>
              <option value="enterprise">Enterprise</option>
            </select>
            <button onClick={fn ->
              try do
                items = add_project(name, plan)
                name = ""
                error = ""
              rescue e ->
                error = e.message
              end
            end}>Create</button>
          </div>
          {if error != "", do: <p role="alert" style="color:#b91c1c">{error}</p>, else: nil}
          <ul>
            {Enum.map(items, fn p -> <li key={p["id"]}><b>{p["name"]}</b> {p["plan"]}, {p["status"]}</li> end)}
          </ul>
        </main>
      end
      """,
      "ui/pages/settings.lynx" => """
      @auth
      def Settings() do
        Page.title("Settings")
        user = Auth.user()

        <main>
          <h1>Settings</h1>
          <p>Signed in as <b>{user["email"]}</b>.</p>
          <p><a href="/projects">Manage projects</a></p>
        </main>
      end
      """
    })
  end

  defp preset_files("default") do
    %{
      "app/boot.exs" => """
      alias Lyn.{Auth, Db}
      alias Lyn.Config.Env

      root = Path.expand("..", __DIR__)
      Env.load(Path.join(root, ".env"))

      #{models()}

      #{database()}

      # Sessions in the database: a restart signs nobody out
      Auth.keep_in(:database)
      Auth.configure(table: "users", login_redirect: "/login")
      Auth.define_gate("admin", fn user -> user["role"] == "admin" end)
      """,
      "database/migrations/2026_01_01_000001_create_users_table.exs" => """
      alias Lyn.Db.{Schema, Table}

      %{
        up: fn ->
          Schema.create("users", fn t ->
            t
            |> Table.id()
            |> Table.string("name")
            |> Table.string("email")
            |> Table.unique_col()
            |> Table.string("password")
            |> Table.string("role")
            |> Table.default("member")
            |> Table.timestamps()
          end, if_not_exists: true)
        end,
        down: fn -> Schema.drop_if_exists("users") end
      }
      """,
      "ui/pages/layout.lynx" => layout([{"/", "Home"}, {"/dashboard", "Dashboard"}]),
      "ui/pages/index.lynx" => """
      def Index() do
        Page.title(env("APP_NAME", "Lyn App"))

        <main>
          <h1>Welcome to {env("APP_NAME", "Lyn App")}</h1>
          <p>The number changes in the browser. Nothing else on this page needs JavaScript.</p>
          <Counter />
        </main>
      end
      """,
      "ui/components/counter.lynx" => counter(),
      "ui/pages/login.lynx" => """
      @rate_limit max: 10, decay: 60
      def sign_in(email :: string, password :: string) do
        clean = validate!(%{"email" => email, "password" => password}, %{"email" => "required|email", "password" => "required|string"})
        if not Auth.attempt(clean), do: raise(RpcError.new("Invalid email or password.", 401))
        "/dashboard"
      end

      @rate_limit max: 5, decay: 60
      def register_user(name :: string, email :: string, password :: string) do
        clean =
          validate!(%{"name" => name, "email" => email, "password" => password}, %{
            "name" => "required|string|min:2|max:80",
            "email" => "required|email|unique:users,email",
            "password" => "required|string|min:8"
          })

        user = %{"name" => clean["name"], "email" => clean["email"], "password" => Auth.hash(clean["password"]), "role" => "member"}
        id = db("users") |> Query.insert_get_id(user)
        db("users") |> Query.find(id) |> Auth.login()
        "/dashboard"
      end

      def Login() do
        Page.title("Sign in")
        name = state("")
        email = state("")
        password = state("")
        fresh = state(false)
        error = state("")

        <main style="max-width:360px;margin:0 auto">
          <h1>{if fresh, do: "Create an account", else: "Sign in"}</h1>
          {if error != "", do: <p role="alert" style="color:#b91c1c">{error}</p>, else: nil}
          <div style="display:flex;flex-direction:column;gap:10px">
            {if fresh, do: <input value={name} placeholder="Name" aria-label="Name" onInput={fn e -> name = e.target.value end} />, else: nil}
            <input type="email" value={email} placeholder="Email" aria-label="Email" onInput={fn e -> email = e.target.value end} />
            <input type="password" value={password} placeholder="Password" aria-label="Password" onInput={fn e -> password = e.target.value end} />
            <button onClick={fn ->
              try do
                next = if fresh, do: register_user(name, email, password), else: sign_in(email, password)
                navigate(next, reload: true)
              rescue e ->
                error = e.message
              end
            end}>{if fresh, do: "Create account", else: "Sign in"}</button>
            <button onClick={fn -> fresh = not fresh end}>{if fresh, do: "I have an account", else: "I am new here"}</button>
          </div>
        </main>
      end
      """,
      "ui/pages/dashboard.lynx" => """
      @auth
      def sign_out() do
        Auth.logout()
        "/"
      end

      @auth
      def Dashboard() do
        Page.title("Dashboard")
        user = Auth.user()

        <main>
          <h1>Dashboard</h1>
          <p>Hello, {user["name"]} ({user["email"]})!</p>
          <button onClick={fn ->
            next = sign_out()
            navigate(next, reload: true)
          end}>Sign out</button>
        </main>
      end
      """
    }
  end

  defp models do
    String.trim_trailing("""
    # The app's own modules: `lynx` compiles .lynx files, and these are loaded here
    for file <- Path.wildcard(Path.join(__DIR__, "models/*.ex")), do: Code.require_file(file)
    """)
  end

  defp database do
    String.trim_trailing("""
    # (the path in DB_DSN counts from the app's folder)
    if not Db.has_connection?() do
      Db.connect(Env.get("DB_DSN", "sqlite:database/app.sqlite"), wal: true)
      Path.join(root, "database/migrations") |> Db.Migrator.new() |> Db.Migrator.migrate()
    end
    """)
  end

  defp counter do
    """
    def Counter(start :: integer \\\\ 0) do
      count = state(start)

      <div style="display:flex;gap:12px;align-items:center">
        <button onClick={fn -> count = max(0, count - 1) end} aria-label="One less">-</button>
        <strong>{count}</strong>
        <button onClick={fn -> count = count + 1 end} aria-label="One more">+</button>
      </div>
    end
    """
  end

  defp layout(links) do
    """
    def Layout(children) do
      user = Auth.user()

      <div style="max-width:860px;margin:0 auto;padding:24px;font-family:system-ui,sans-serif">
        <header style="display:flex;justify-content:space-between;margin-bottom:24px;border-bottom:1px solid #e2e8f0;padding-bottom:12px">
          <a href="/"><b>{env("APP_NAME", "Lyn App")}</b></a>
          <nav style="display:flex;gap:14px">
    #{Enum.map_join(links, "\n", fn {path, title} -> ~s(        <a href="#{path}">#{title}</a>) end)}
            {if user, do: <span>{user["name"]}</span>, else: <a href="/login">Sign in</a>}
          </nav>
        </header>
        {children}
      </div>
    end
    """
  end
end

defmodule Lyn.Cli.Scaffold do
  @moduledoc "Component scaffolder (`lynx make Folder/ComponentName [--island]`)."

  def component(name, dir, opts \\ []) do
    interactive = Keyword.get(opts, :island, false)
    parts = String.split(name, "/")
    comp = List.last(parts)

    if not Regex.match?(~r/^[A-Z][A-Za-z0-9_]*\z/, comp) do
      raise ArgumentError, "Component name must be PascalCase: #{inspect(comp)}"
    end

    folders = Enum.drop(parts, -1)
    if not Enum.all?(folders, &(&1 =~ ~r/\A[A-Za-z][A-Za-z0-9_-]*\z/)), do: raise(ArgumentError, "Folder names have letters, digits, - and _: #{inspect(name)}")
    file = [dir | Enum.map(folders, &Macro.underscore/1)] |> Path.join() |> Lyn.Compiler.SourceFile.target(Macro.underscore(comp), Keyword.get(opts, :extension, "lynx"))

    css_class = Macro.underscore(comp) |> String.replace("_", "-")

    code =
      if interactive do
        """
        def #{comp}(initial \\\\ 0) do
          value = state(initial)
          <div class="#{css_class}">
            <span>{value}</span>
            <button onClick={fn -> value = value + 1 end}>+</button>
          </div>
        end
        """
      else
        """
        def #{comp}(children \\\\ nil) do
          <div class="#{css_class}">{children}</div>
        end
        """
      end

    Lyn.Ui.UiKit.write_new(file, code, false)
    file
  end
end

defmodule Lyn.Cli.Reports do
  @moduledoc "Formatters for `lynx check` (text/github/json) and `lynx list` (text/json)."

  alias Lyn.Project
  alias Lyn.Runtime.{ComponentRegistry, ServerRegistry}

  def check(%{files: file_count, problems: problems}, format \\ "text") do
    case format do
      "json" ->
        out =
          Enum.map(problems, fn p ->
            %{"file" => p.file, "line" => p.line, "column" => p.column, "message" => p.message}
          end)
          |> JSON.encode!()

        {out, "", if(problems == [], do: 0, else: 1)}

      "github" ->
        out =
          Enum.map_join(problems, "\n", fn p ->
            msg = p.message |> String.replace("%", "%25") |> String.replace("\r", "%0D") |> String.replace("\n", "%0A")
            "::error file=#{p.file},line=#{p.line},col=#{p.column},title=Lyn::#{msg}"
          end)

        {out, "", if(problems == [], do: 0, else: 1)}

      _ ->
        if problems == [] do
          {"OK: #{file_count} source file(s) checked, 0 problems.", "", 0}
        else
          lines = Enum.map_join(problems, "\n", fn p -> "#{p.file}:#{p.line}:#{p.column}: #{p.message}" end)
          {lines, "#{length(problems)} problem(s) in #{file_count} file(s)", 1}
        end
    end
  end

  def list(%Project{} = proj, json? \\ false) do
    rt = Project.route_table(proj)

    data = %{
      "navigation" => proj.navigation,
      "pages" => Enum.map(rt.pages, &%{"path" => &1.path, "component" => &1.component.fqn, "layouts" => Enum.map(&1.layouts, fn l -> l.fqn end)}),
      "endpoints" => Enum.map(rt.endpoints, &%{"method" => &1.method, "path" => &1.path, "function" => &1.function.fqn}),
      "components" => Enum.map(ComponentRegistry.all(), &%{"fqn" => &1.fqn, "interactive" => &1.interactive, "file" => &1.file}),
      "serverFunctions" => Enum.map(ServerRegistry.all(), &%{"fqn" => &1.fqn, "file" => &1.file, "line" => &1.line})
    }

    if json? do
      JSON.encode!(data)
    else
      p_lines = Enum.map_join(data["pages"], "\n", fn p -> "  GET  #{String.pad_trailing(p["path"], 28)} #{p["component"]}" end)
      e_lines = Enum.map_join(data["endpoints"], "\n", fn e -> "  #{String.pad_trailing(e["method"], 5)} #{String.pad_trailing(e["path"], 28)} #{e["function"]}" end)
      c_lines = Enum.map_join(data["components"], "\n", fn c -> "  #{if c["interactive"], do: "island", else: "static"}  #{c["fqn"]}" end)
      f_lines = Enum.map_join(data["serverFunctions"], "\n", fn f -> "  rpc     #{f["fqn"]}" end)

      """
      Pages (#{length(data["pages"])}, navigation: #{data["navigation"]}):
      #{if p_lines == "", do: "  (none)", else: p_lines}

      Endpoints (#{length(data["endpoints"])}):
      #{if e_lines == "", do: "  (none)", else: e_lines}

      Components (#{length(data["components"])}):
      #{if c_lines == "", do: "  (none)", else: c_lines}

      Server Functions (#{length(data["serverFunctions"])}):
      #{if f_lines == "", do: "  (none)", else: f_lines}
      """
    end
  end
end
