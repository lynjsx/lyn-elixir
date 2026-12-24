defmodule Lyn.Cli.AppScaffold do
  @moduledoc """
  What `lynx new`, `lynx make:model` and `lynx make:migration` write. Every preset has the standard layout of
  docs/project-structure.md: `default` (accounts and a dashboard), `minimal` (no database code), `api` (JSON endpoints)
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

    name = with "Lyn App" when preset == "api" <- Lyn.Project.title_of(dir), do: "Lyn API"

    files =
      for {path, content} <- name |> base_files(extension) |> Map.merge(preset_files(preset, name)), into: %{} do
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

  # The key is for this user of the computer only, from the start
  defp write_file(full, ".env", content) do
    if File.exists?(full) do
      :kept
    else
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, "", [:exclusive])
      File.chmod!(full, 0o600)
      append(full, "", content)
    end
  end

  defp write_file(full, _path, content), do: if(File.exists?(full), do: :kept, else: append(full, "", content))

  defp append(full, here, content) do
    File.mkdir_p!(Path.dirname(full))
    File.write!(full, if(here == "", do: content, else: here <> "\n" <> content))
    :written
  end

  @doc """
  Writes a migration, and returns its path. `fields` are those of `Lyn.Cli.UiScaffold.parse_fields/1`, for its table. The name
  begins with the time in UTC, or with a second after the newest migration's: migrations run in the order of their names.
  """
  def create_migration(name, migrations_dir, fields \\ [%{"name" => "name", "type" => "string", "required" => true}], table \\ nil) do
    slug = name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "_") |> String.trim("_")
    if slug == "", do: raise(ArgumentError, "Invalid migration name: #{inspect(name)}")
    table = table || table_of(slug)
    file = Path.join(migrations_dir, "#{migration_time(migrations_dir)}_#{slug}.exs")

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

  defp migration_time(dir) do
    now = NaiveDateTime.utc_now(:second)
    names = with {:error, _} <- File.ls(dir), do: {:ok, []}

    times =
      for name <- elem(names, 1),
          [_, y, m, d, h, i, s] <- [Regex.run(~r/\A(\d{4})_(\d\d)_(\d\d)_(\d\d)(\d\d)(\d\d)_.*\.(?:exs|sql)\z/, name)],
          {:ok, time} <- [NaiveDateTime.from_iso8601("#{y}-#{m}-#{d} #{h}:#{i}:#{s}")],
          do: NaiveDateTime.add(time, 1)

    [now | times] |> Enum.max(NaiveDateTime) |> Calendar.strftime("%Y_%m_%d_%H%M%S")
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
      /build/
      """
    }
  end

  # --- The presets -----------------------------------------------------------------------------------------------------

  defp preset_files("minimal", name) do
    %{
      # No database code: "database" in lyn.json gives Db a SQLite file the first time a query runs
      "app/boot.exs" => """
      Lyn.Config.Env.load(Path.expand("../.env", __DIR__))
      """,
      "ui/pages/layout.lynx" => """
      def Layout(children) do
        <div style="max-width:720px;margin:48px auto;padding:0 20px;font-family:system-ui,sans-serif">
          <nav style="margin-bottom:24px"><a href="/">{env("APP_NAME", "#{name}")}</a></nav>
          {children}
        </div>
      end
      """,
      "ui/pages/index.lynx" => """
      def Index() do
        Page.title(env("APP_NAME", "#{name}"))

        <main>
          <h1>Welcome to {env("APP_NAME", "#{name}")}</h1>
          <p>The number changes in the browser. Nothing else on this page needs JavaScript.</p>
          <Counter />
        </main>
      end
      """,
      "ui/components/counter.lynx" => counter()
    }
  end

  defp preset_files("api", name) do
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
        %{"ok" => true, "service" => env("APP_NAME", "#{name}")}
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

  defp preset_files("saas", name) do
    Map.merge(preset_files("default", name), %{
      "ui/pages/layout.lynx" => layout([{"/", "Home"}, {"/projects", "Projects"}, {"/dashboard", "Dashboard"}, {"/settings", "Settings"}], name),
      "database/migrations/2026_01_01_000002_create_projects_table.exs" => """
      alias Lyn.Db.{Schema, Table}

      %{
        up: fn ->
          Schema.create("projects", fn t ->
            t
            |> Table.id()
            # Whose it is
            |> Table.integer("user_id")
            |> Table.string("name")
            |> Table.timestamps()
            |> Table.foreign("user_id", "users")
            |> Table.index("user_id")
          end, if_not_exists: true)
        end,
        down: fn -> Schema.drop_if_exists("projects") end
      }
      """,
      "ui/pages/projects.lynx" => """
      # Only one's own: every query names the owner, who is the one signed in and never a value from the browser
      @auth
      def my_projects() do
        db("projects") |> Query.where("user_id", Auth.id()) |> Query.select(["id", "name"]) |> Query.order_by("id", "DESC") |> Query.get()
      end

      @auth
      @rate_limit max: 60, decay: 60
      def add_project(name :: string) do
        clean = validate!(%{"name" => String.trim(name)}, %{"name" => "required|string|min:2|max:120"})
        now = DateTime.utc_now() |> Calendar.strftime("%Y-%m-%d %H:%M:%S")
        db("projects") |> Query.insert(Map.merge(clean, %{"user_id" => Auth.id(), "created_at" => now, "updated_at" => now}))
        my_projects()
      end

      @auth
      @rate_limit max: 60, decay: 60
      def delete_project(id :: integer) do
        gone = db("projects") |> Query.where("id", id) |> Query.where("user_id", Auth.id()) |> Query.delete()
        if gone == 0, do: raise(RpcError.new("There is no such project.", 404))
        my_projects()
      end

      @auth
      def Projects() do
        Page.title("Projects")
        items = state(my_projects())
        name = state("")
        error = state("")

        <main>
          <h1>Projects</h1>
          <div style="display:flex;gap:8px;margin-bottom:16px">
            <input value={name} placeholder="New project name" aria-label="New project name" onInput={fn e -> name = e.target.value end} />
            <button onClick={fn ->
              try do
                items = add_project(name)
                name = ""
                error = ""
              rescue e ->
                error = e.message
              end
            end}>Create</button>
          </div>
          {if error != "", do: <p role="alert" style="color:#b91c1c">{error}</p>, else: nil}
          {if items == [], do: <p>No projects yet.</p>, else: nil}
          <ul>
            {Enum.map(items, fn p ->
              <li key={p["id"]} style="margin-bottom:6px">
                <b>{p["name"]}</b>
                <button style="margin-left:10px" onClick={fn ->
                  try do
                    items = delete_project(p["id"])
                    error = ""
                  rescue e ->
                    error = e.message
                  end
                end}>Delete</button>
              </li>
            end)}
          </ul>
        </main>
      end
      """,
      "ui/pages/settings.lynx" => """
      @auth
      @rate_limit max: 20, decay: 60
      def save_name(name :: string) do
        clean = validate!(%{"name" => String.trim(name)}, %{"name" => "required|string|min:2|max:80"})
        db("users") |> Query.where("id", Auth.id()) |> Query.update(clean)
        clean["name"]
      end

      @auth
      @rate_limit max: 5, decay: 60
      def change_password(current :: string, password :: string) do
        user = db("users") |> Query.find(Auth.id())
        if not Auth.verify(current, user["password"]), do: raise(RpcError.new("The current password is wrong.", 422))
        validate!(%{"password" => password}, %{"password" => "required|string|min:8|max:1000"})
        db("users") |> Query.where("id", Auth.id()) |> Query.update(%{"password" => Auth.hash(password)})
        true
      end

      @auth
      def Settings() do
        Page.title("Settings")
        name = state(Auth.user()["name"])
        current = state("")
        password = state("")
        error = state("")
        saved = state("")

        <main style="max-width:360px">
          <h1>Settings</h1>
          <p>Signed in as <b>{Auth.user()["email"]}</b>.</p>
          {if error != "", do: <p role="alert" style="color:#b91c1c">{error}</p>, else: nil}
          {if saved != "", do: <p role="status" style="color:#047857">{saved}</p>, else: nil}
          <form style="display:flex;flex-direction:column;gap:10px" onSubmit={fn e ->
            e.preventDefault()
            saved = ""
            error = ""
            try do
              name = save_name(name)
              saved = "Your name is saved."
            rescue problem ->
              error = problem.message
            end
          end}>
            <input value={name} aria-label="Name" autocomplete="name" onInput={fn e -> name = e.target.value end} />
            <button>Save</button>
          </form>
          <h2>Password</h2>
          <form style="display:flex;flex-direction:column;gap:10px" onSubmit={fn e ->
            e.preventDefault()
            saved = ""
            error = ""
            try do
              change_password(current, password)
              current = ""
              password = ""
              saved = "Your password is changed."
            rescue problem ->
              error = problem.message
            end
          end}>
            <input type="password" value={current} placeholder="Current password" aria-label="Current password" autocomplete="current-password" onInput={fn e -> current = e.target.value end} />
            <input type="password" value={password} placeholder="New password, 8 letters or more" aria-label="New password" autocomplete="new-password" onInput={fn e -> password = e.target.value end} />
            <button>Change password</button>
          </form>
        </main>
      end
      """
    })
  end

  defp preset_files("default", name) do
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
      "ui/pages/layout.lynx" => layout([{"/", "Home"}, {"/dashboard", "Dashboard"}], name),
      "ui/pages/index.lynx" => """
      def Index() do
        Page.title(env("APP_NAME", "#{name}"))

        <main>
          <h1>Welcome to {env("APP_NAME", "#{name}")}</h1>
          <p>The number changes in the browser. Nothing else on this page needs JavaScript.</p>
          <Counter />
        </main>
      end
      """,
      "ui/components/counter.lynx" => counter(),
      "ui/pages/login.lynx" => """
      @rate_limit max: 10, decay: 60
      def sign_in(email :: string, password :: string) do
        clean =
          validate!(
            %{"email" => email |> String.trim() |> String.downcase(), "password" => password},
            %{"email" => "required|email", "password" => "required|string|max:1000"}
          )

        if not Auth.attempt(clean), do: raise(RpcError.new("Invalid email or password.", 401))
        "/dashboard"
      end

      def Login() do
        Page.title("Sign in")
        if Auth.check?(), do: Page.redirect("/dashboard")
        email = state("")
        password = state("")
        error = state("")

        <main style="max-width:360px;margin:0 auto">
          <h1>Sign in</h1>
          {if error != "", do: <p role="alert" style="color:#b91c1c">{error}</p>, else: nil}
          <form style="display:flex;flex-direction:column;gap:10px" onSubmit={fn e ->
            e.preventDefault()
            try do
              next = sign_in(email, password)
              navigate(next, reload: true)
            rescue problem ->
              error = problem.message
            end
          end}>
            <input type="email" value={email} placeholder="Email" aria-label="Email" autocomplete="email" onInput={fn e -> email = e.target.value end} />
            <input type="password" value={password} placeholder="Password" aria-label="Password" autocomplete="current-password" onInput={fn e -> password = e.target.value end} />
            <button>Sign in</button>
          </form>
          <p>No account yet? <a href="/register">Create one</a></p>
        </main>
      end
      """,
      "ui/pages/register.lynx" => """
      @rate_limit max: 5, decay: 60
      def register_user(name :: string, email :: string, password :: string) do
        clean =
          validate!(%{"name" => String.trim(name), "email" => email |> String.trim() |> String.downcase(), "password" => password}, %{
            "name" => "required|string|min:2|max:80",
            "email" => "required|email|max:254",
            "password" => "required|string|min:8|max:1000"
          })

        # Before the look for the address: the answer takes as long for one that has an account as for one that has none
        user = %{clean | "password" => Auth.hash(clean["password"])}
        taken = fn -> db("users") |> Query.where("email", user["email"]) |> Query.exists?() end
        refuse = fn -> raise(RpcError.new("This email address can't be used. If it is yours, sign in with it.", 422)) end
        if taken.(), do: refuse.()

        id =
          try do
            db("users") |> Query.insert_get_id(user)
          rescue
            # (two at the same time)
            e -> if taken.(), do: refuse.(), else: reraise(e, __STACKTRACE__)
          end

        db("users") |> Query.find(id) |> Auth.login()
        "/dashboard"
      end

      def Register() do
        Page.title("Create an account")
        if Auth.check?(), do: Page.redirect("/dashboard")
        name = state("")
        email = state("")
        password = state("")
        error = state("")

        <main style="max-width:360px;margin:0 auto">
          <h1>Create an account</h1>
          {if error != "", do: <p role="alert" style="color:#b91c1c">{error}</p>, else: nil}
          <form style="display:flex;flex-direction:column;gap:10px" onSubmit={fn e ->
            e.preventDefault()
            try do
              next = register_user(name, email, password)
              navigate(next, reload: true)
            rescue problem ->
              error = problem.message
            end
          end}>
            <input value={name} placeholder="Name" aria-label="Name" autocomplete="name" onInput={fn e -> name = e.target.value end} />
            <input type="email" value={email} placeholder="Email" aria-label="Email" autocomplete="email" onInput={fn e -> email = e.target.value end} />
            <input type="password" value={password} placeholder="Password, 8 letters or more" aria-label="Password" autocomplete="new-password" onInput={fn e -> password = e.target.value end} />
            <button>Create account</button>
          </form>
          <p>Have an account? <a href="/login">Sign in</a></p>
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
      # A server makes the tables that are missing. The commands leave them alone: `lynx migrate` makes them too
      if Lyn.Project.serving?(), do: Path.join(root, "database/migrations") |> Db.Migrator.new() |> Db.Migrator.migrate()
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

  defp layout(links, name) do
    """
    def Layout(children) do
      user = Auth.user()

      <div style="max-width:860px;margin:0 auto;padding:24px;font-family:system-ui,sans-serif">
        <header style="display:flex;justify-content:space-between;margin-bottom:24px;border-bottom:1px solid #e2e8f0;padding-bottom:12px">
          <a href="/"><b>{env("APP_NAME", "#{name}")}</b></a>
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
  @moduledoc "Writes components (`lynx make:component Folder/ComponentName [--island]`) and pages (`lynx make:page blog/[slug]`)."

  @doc """
  Writes a page and returns its path. `address` is where it will be, as `about`, `blog/index` or `users/[id]`: a page with a
  part in brackets has it as an argument, and that needs the address in the file, as `@route`.
  """
  def page(address, dir, extension \\ "lynx") do
    parts = address |> String.trim() |> String.trim("/") |> String.split("/")
    parts = if parts == [""], do: ["index"], else: parts

    names =
      for part <- parts do
        case Regex.run(~r/\A(?:([A-Za-z][A-Za-z0-9_-]*)|[\[{]([a-z][a-z0-9_]*)[\]}])\z/, part) do
          [_, name] -> {:name, name |> String.replace("-", "_") |> Macro.underscore()}
          [_, "", argument] -> {:argument, argument}
          _ -> raise ArgumentError, "A page's address has names and arguments, as about, blog/index or users/[id]: #{inspect(address)}"
        end
      end

    arguments = for {:argument, name} <- names, do: name
    if Enum.uniq(arguments) != arguments, do: raise(ArgumentError, "Two arguments have the same name: #{inspect(address)}")
    # users/[id] is users/show.lynx, as [id] is no name for a component
    {kind, last} = List.last(names)
    file = if kind == :argument, do: "show", else: last
    folders = for {:name, name} <- Enum.drop(names, -1), do: name
    path = [dir | folders] |> Path.join() |> Lyn.Compiler.SourceFile.target(file, extension)
    words = file |> String.split("_", trim: true) |> Enum.map_join(" ", &String.capitalize/1)

    route =
      if arguments != [],
        do: ~s|@route "/#{Enum.map_join(names, "/", fn {:argument, name} -> "{#{name}}"; {:name, name} -> String.replace(name, "_", "-") end)}"\n|,
        else: ""

    code = """
    #{route}def #{Macro.camelize(file)}(#{Enum.join(arguments, ", ")}) do
      Page.title("#{words}")

      <main>
        <h1>#{words}</h1>
    #{Enum.map_join(arguments, "", &"    <p>#{&1}: {#{&1}}</p>\n")}  </main>
    end
    """

    Lyn.Ui.UiKit.write_new(path, code, false)
    path
  end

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
