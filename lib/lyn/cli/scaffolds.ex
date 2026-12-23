defmodule Lyn.Cli.AppScaffold do
  @moduledoc """
  Project scaffolder (`lynx new <dir>`) supporting all 4 presets:
  `default` (full-stack auth + SQLite + migrations), `minimal`, `api` (JSON API, H-04 safe health route), and `saas`.
  Also generates ORM models (`make:model`) and timestamped migrations (`make:migration`).
  """

  @presets ~w(default minimal api saas)

  def presets, do: @presets

  def create_app(target_dir, preset \\ "default") do
    if preset not in @presets do
      raise ArgumentError, "Unknown preset '#{preset}'. Valid presets: #{Enum.join(@presets, ", ")}"
    end

    dir = Path.expand(target_dir)

    if File.dir?(dir) and File.ls!(dir) != [] do
      raise RuntimeError, "Target directory '#{dir}' is not empty"
    end

    files =
      case preset do
        "minimal" -> minimal_files()
        "api" -> api_files()
        "saas" -> Map.merge(default_files(), saas_overlay_files())
        "default" -> default_files()
      end

    Enum.each(files, fn {rel, content} ->
      full = Path.join(dir, rel)
      File.mkdir_p!(Path.dirname(full))
      File.write!(full, content)
    end)

    Map.keys(files) |> Enum.sort()
  end

  def create_migration(name, migrations_dir) do
    slug = name |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "_") |> String.trim("_")
    ts = DateTime.utc_now() |> Calendar.strftime("%Y_%m_%d_%H%M%S")
    file = Path.join(migrations_dir, "#{ts}_#{slug}.exs")
    table = guess_table_name(slug)

    content = """
    alias Lyn.Db.{Schema, Table}

    %{
      up: fn ->
        Schema.create("#{table}", fn t ->
          t
          |> Table.id()
          |> Table.string("name")
          |> Table.timestamps()
        end, if_not_exists: true)
      end,
      down: fn ->
        Schema.drop_if_exists("#{table}")
      end
    }
    """

    File.mkdir_p!(migrations_dir)
    File.write!(file, content)
    file
  end

  def create_model(name, models_dir, namespace \\ "App.Models") do
    clean = Macro.camelize(name)
    file = Path.join(models_dir, "#{Macro.underscore(clean)}.ex")

    content = """
    defmodule #{namespace}.#{clean} do
      use Lyn.Db.Model,
        fillable: [],
        hidden: [],
        casts: %{}
    end
    """

    File.mkdir_p!(models_dir)
    File.write!(file, content)
    file
  end

  defp guess_table_name(slug) do
    case Regex.run(~r/^create_(.+)_table\z/, slug) do
      [_, tbl] -> tbl
      _ -> slug
    end
  end

  defp random_app_key, do: :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)

  defp gitignore_content do
    """
    .lyn-cache/
    .env
    .env.*
    !.env.example
    *.sqlite
    *.sqlite3
    *.db
    /storage/
    """
  end

  defp minimal_files do
    %{
      ".gitignore" => gitignore_content(),
      "lyn.json" => JSON.encode!(%{"sources" => %{"ui" => "App.Ui"}, "cache" => ".lyn-cache", "navigation" => "spa"}),
      "ui/pages/layout.lynx" => """
      def Layout(children) do
        <div style="max-width:760px;margin:40px auto;font-family:system-ui,sans-serif;padding:0 20px">
          <nav style="margin-bottom:24px"><a href="/">Home</a></nav>
          {children}
        </div>
      end
      """,
      "ui/pages/index.lynx" => """
      def Index() do
        Page.title("Lyn Elixir Minimal App")
        count = state(0)

        <main>
          <h1>Hello from Lyn Elixir (.lynx)</h1>
          <p>Count: <b>{count}</b></p>
          <button onClick={fn -> count = count + 1 end}>Increment</button>
        </main>
      end
      """
    }
  end

  defp default_files do
    %{
      ".env" => "APP_ENV=local\nAPP_KEY=#{random_app_key()}\nDB_DSN=sqlite:database/app.sqlite\n",
      ".env.example" => "APP_ENV=local\nAPP_KEY=\nDB_DSN=sqlite:database/app.sqlite\n",
      ".gitignore" => gitignore_content(),
      "lyn.json" =>
        JSON.encode!(%{
          "sources" => %{"ui" => "App.Ui"},
          "cache" => ".lyn-cache",
          "navigation" => "spa",
          "bootstrap" => "app/boot.exs"
        }),
      "app/boot.exs" => """
      root = Path.expand("..", __DIR__)
      Lyn.Config.Env.load(Path.join(root, ".env"))
      dsn = Lyn.Config.Env.get("DB_DSN", "sqlite:" <> Path.join(root, "database/app.sqlite"))
      Lyn.Db.connect(dsn, wal: true)
      Lyn.Db.Migrator.new(Path.join(root, "database/migrations")) |> Lyn.Db.Migrator.migrate()
      Lyn.Auth.keep_in(:database)
      Lyn.Auth.configure(table: "users", login_redirect: "/login")
      Lyn.Auth.define_gate("admin", fn u -> u["role"] == "admin" end)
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
      "ui/pages/layout.lynx" => """
      def Layout(children) do
        user = Auth.user()
        <div style="max-width:860px;margin:0 auto;padding:24px;font-family:system-ui,sans-serif">
          <header style="display:flex;justify-content:space-between;align-items:center;margin-bottom:24px;border-bottom:1px solid #e2e8f0;padding-bottom:12px">
            <a href="/" style="font-weight:700;text-decoration:none;color:#4f5b93">Lyn Elixir App</a>
            <nav style="display:flex;gap:14px">
              <a href="/">Home</a>
              <a href="/dashboard">Dashboard</a>
              {if user, do: <span>{user["name"]}</span>, else: <a href="/login">Login</a>}
            </nav>
          </header>
          {children}
        </div>
      end
      """,
      "ui/pages/index.lynx" => """
      def Index() do
        Page.title("Welcome — Lyn Elixir")
        count = state(0)
        <main>
          <h1>Welcome to Lyn Elixir</h1>
          <p>Zero-dependency full-stack Elixir + JSX (.lynx).</p>
          <button onClick={fn -> count = count + 1 end}>Clicked {count} times</button>
        </main>
      end
      """,
      "ui/pages/login.lynx" => """
      @rate_limit max: 20, decay: 60
      def sign_in(email :: string, password :: string) do
        clean = validate!(%{"email" => email, "password" => password}, %{"email" => "required|email", "password" => "required|string"})
        if Auth.attempt(%{"email" => clean["email"], "password" => clean["password"]}) do
          %{"ok" => true}
        else
          raise RpcError.new("Invalid credentials", 401)
        end
      end

      @rate_limit max: 10, decay: 60
      def register_user(name :: string, email :: string, password :: string) do
        clean = validate!(%{"name" => name, "email" => email, "password" => password}, %{
          "name" => "required|string|min:2",
          "email" => "required|email|unique:users,email",
          "password" => "required|string|min:8"
        })
        id = db("users") |> Query.insert_get_id(%{"name" => clean["name"], "email" => clean["email"], "password" => Auth.hash(clean["password"]), "role" => "member"})
        user = db("users") |> Query.find(id)
        Auth.login(user)
        %{"ok" => true}
      end

      def Login() do
        Page.title("Sign In")
        email = state("")
        password = state("")
        err = state("")

        <main style="max-width:420px;margin:20px auto">
          <h1>Sign In</h1>
          {if err != "", do: <p style="color:#dc2626">{err}</p>, else: nil}
          <input value={email} placeholder="Email" onInput={fn e -> email = e.target.value end} />
          <input type="password" value={password} placeholder="Password" onInput={fn e -> password = e.target.value end} />
          <button onClick={fn ->
            try do
              sign_in(email, password)
              navigate("/dashboard", reload: true)
            rescue e ->
              err = e.message
            end
          end}>Sign In</button>
        </main>
      end
      """,
      "ui/pages/dashboard.lynx" => """
      @auth
      def Dashboard() do
        Page.title("Dashboard")
        user = Auth.user()
        <main>
          <h1>Dashboard</h1>
          <p>Signed in as <b>{user["email"]}</b>.</p>
        </main>
      end
      """
    }
  end

  defp api_files do
    %{
      ".env" => "APP_ENV=local\nAPP_KEY=#{random_app_key()}\nDB_DSN=sqlite:database/api.sqlite\n",
      ".gitignore" => gitignore_content(),
      "lyn.json" =>
        JSON.encode!(%{
          "sources" => %{"ui" => "App.Api"},
          "cache" => ".lyn-cache",
          "pages" => false,
          "bootstrap" => "app/boot.exs"
        }),
      "app/boot.exs" => """
      root = Path.expand("..", __DIR__)
      Lyn.Config.Env.load(Path.join(root, ".env"))
      Lyn.Db.connect(Lyn.Config.Env.get("DB_DSN", "sqlite:" <> Path.join(root, "database/api.sqlite")), wal: true)
      Lyn.Db.Migrator.new(Path.join(root, "database/migrations")) |> Lyn.Db.Migrator.migrate()
      """,
      "database/migrations/2026_01_01_000001_create_items_table.exs" => """
      alias Lyn.Db.{Schema, Table}
      %{
        up: fn ->
          Schema.create("items", fn t ->
            t |> Table.id() |> Table.string("title") |> Table.timestamps()
          end, if_not_exists: true)
        end,
        down: fn -> Schema.drop_if_exists("items") end
      }
      """,
      # H-04: Health endpoint NEVER exposes Elixir/OTP runtime versions!
      "ui/api/health.lynx" => """
      @route "/api/health"
      def health() do
        %{"status" => "ok"}
      end
      """,
      "ui/api/items.lynx" => """
      @route "/api/items"
      def list_items() do
        db("items") |> Query.order_by("id", "DESC") |> Query.get()
      end

      @route "/api/items", method: :post
      @rate_limit max: 60, decay: 60
      def create_item(title :: string) do
        clean = validate!(%{"title" => title}, %{"title" => "required|string|min:1|max:120"})
        id = db("items") |> Query.insert_get_id(%{"title" => clean["title"]})
        db("items") |> Query.find(id)
      end

      @route "/api/items/{id}", method: :delete
      def delete_item(id :: integer) do
        deleted = db("items") |> Query.where("id", id) |> Query.delete()
        %{"deleted" => deleted > 0}
      end
      """
    }
  end

  defp saas_overlay_files do
    %{
      "database/migrations/2026_01_01_000002_create_projects_table.exs" => """
      alias Lyn.Db.{Schema, Table}
      %{
        up: fn ->
          Schema.create("projects", fn t ->
            t |> Table.id() |> Table.string("name") |> Table.string("status") |> Table.default("active") |> Table.timestamps()
          end, if_not_exists: true)
        end,
        down: fn -> Schema.drop_if_exists("projects") end
      }
      """,
      "ui/pages/projects.lynx" => """
      def list_projects() do
        db("projects") |> Query.order_by("id", "DESC") |> Query.get()
      end

      @rate_limit max: 60, decay: 60
      def add_project(name :: string) do
        clean = validate!(%{"name" => name}, %{"name" => "required|string|min:2"})
        db("projects") |> Query.insert(%{"name" => clean["name"], "status" => "active"})
        list_projects()
      end

      def Projects() do
        Page.title("Projects")
        items = state(list_projects())
        draft = state("")
        <main>
          <h1>Projects</h1>
          <input value={draft} placeholder="Project name" onInput={fn e -> draft = e.target.value end} />
          <button onClick={fn -> items = add_project(draft); draft = "" end}>Create</button>
          <ul>
            {Enum.map(items, fn p -> <li key={p["id"]}>{p["name"]} ({p["status"]})</li> end)}
          </ul>
        </main>
      end
      """,
      "ui/pages/settings.lynx" => """
      @auth
      def Settings() do
        Page.title("Settings")
        <main><h1>Account Settings</h1></main>
      end
      """
    }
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

    sub = Enum.drop(parts, -1) |> Enum.map(&Macro.underscore/1)
    file = Path.join([dir | sub] ++ ["#{Macro.underscore(comp)}.lynx"])
    if File.exists?(file), do: raise(RuntimeError, "File already exists: #{file}")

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

    File.mkdir_p!(Path.dirname(file))
    File.write!(file, code)
    file
  end
end

defmodule Lyn.Cli.UiScaffold do
  @moduledoc "Full-stack DB CRUD `.lynx` page generator (`lynx make:crud` & Studio CRUD Generator)."

  alias Lyn.Db
  alias Lyn.Db.Schema

  def parse_fields(nil), do: []
  def parse_fields(""), do: []

  def parse_fields(spec) when is_binary(spec) do
    spec
    |> String.split(",", trim: true)
    |> Enum.map(fn raw ->
      parts = String.split(String.trim(raw), ":")
      name = Enum.at(parts, 0) |> String.trim()
      type = Enum.at(parts, 1, "string") |> String.trim() |> String.downcase()
      req = Enum.at(parts, 2, "required") != "nullable"
      %{"name" => name, "type" => type, "required" => req}
    end)
    |> Enum.reject(&(&1["name"] in ["", "id"]))
  end

  def generate_crud(model_name, project, opts \\ []) do
    singular = Macro.underscore(model_name)
    plural = Lyn.Db.Model.pluralize_snake(model_name)
    comp_name = Macro.camelize(plural)
    table = plural
    _ = Db.quote_identifier!(table)

    {fields, kept} =
      case parse_fields(Keyword.get(opts, :fields)) do
        [] ->
          if Db.has_connection?() and Schema.has_table?(table) do
            {kept, shown} =
              Schema.columns(table)
              |> Enum.reject(&(&1["pk"] or &1["name"] in ["id", "created_at", "updated_at", "deleted_at"]))
              |> Enum.split_with(&kept_off?(&1["name"]))

            {Enum.map(shown, &%{"name" => &1["name"], "type" => "string", "required" => not &1["nullable"]}), kept}
          else
            {[%{"name" => "name", "type" => "string", "required" => true}, %{"name" => "status", "type" => "string", "required" => false}], []}
          end

        parsed ->
          {parsed, []}
      end

    if fields == [] and kept != [] do
      raise ArgumentError, "The columns of '#{table}' hold secrets or rights by their names (#{Enum.map_join(kept, ", ", & &1["name"])}): name the one the page shows with --fields"
    end

    auth_attr = if Keyword.get(opts, :auth, false), do: "@auth\n", else: ""
    virtual? = Keyword.get(opts, :virtual, false)
    force? = Keyword.get(opts, :force, false)
    first_col = (List.first(fields) || %{"name" => "name"})["name"]

    pages_dir = project.pages_dir || Path.join(project.root, "ui/pages")
    File.mkdir_p!(pages_dir)
    out_file = Path.join(pages_dir, "#{plural}.lynx")
    if File.exists?(out_file) and not force?, do: raise(RuntimeError, "CRUD page already exists: #{out_file}")

    code = """
    #{auth_attr}def list_#{plural}(search \\\\ "", page \\\\ 1) do
      q = db("#{table}")
      q = if search != "", do: Query.where(q, "#{first_col}", "LIKE", "%\#{search}%"), else: q
      # The browser gets every column that is selected here
      found = q |> Query.select(["id", "#{first_col}"]) |> Query.order_by("id", "DESC") |> Query.paginate(#{if virtual?, do: 500, else: 15}, page)

      # (a browser rounds whole numbers beyond 9007199254740991: they go as text, and an id comes back as that)
      exact = fn value -> if is_integer(value) and abs(value) > 9_007_199_254_740_991, do: Integer.to_string(value), else: value end
      %{found | "items" => Enum.map(found["items"], fn row -> Map.new(row, fn {name, value} -> {name, exact.(value)} end) end)}
    end

    #{auth_attr}@rate_limit max: 60, decay: 60
    def save_#{singular}(payload) do
      clean = validate!(payload, %{"#{first_col}" => "required|string"})
    #{left_out(kept, singular)}  if payload["id"] do
        changed = db("#{table}") |> Query.where("id", payload["id"]) |> Query.update(clean)
        if changed == 0, do: raise(RpcError.new("This row is gone, or the database keeps it", 404))
      else
        added = db("#{table}") |> Query.insert(clean)
        if added == 0, do: raise(RpcError.new("The database didn't take this row", 422))
      end
      list_#{plural}()
    end

    #{auth_attr}@rate_limit max: 30, decay: 60
    def delete_#{singular}(id :: any) do
      deleted = db("#{table}") |> Query.where("id", id) |> Query.delete()
      if deleted == 0, do: raise(RpcError.new("This row is gone, or the database keeps it", 404))
      list_#{plural}()
    end

    #{auth_attr}def #{comp_name}() do
      Page.title("#{comp_name}")
      data = state(list_#{plural}())
      search = state("")
      draft = state("")
      error = state("")

      <main style="max-width:900px;margin:24px auto;font-family:system-ui,sans-serif">
        <h1>#{comp_name}</h1>
        <div style="display:flex;gap:8px;margin-bottom:16px">
          <input value={search} placeholder="Search..." onInput={fn e -> search = e.target.value; data = list_#{plural}(search, 1) end} />
          <input value={draft} placeholder="New #{singular}..." onInput={fn e -> draft = e.target.value end} />
          <button onClick={fn ->
            try do
              data = save_#{singular}(%{"#{first_col}" => draft})
              draft = ""
              error = ""
            rescue e ->
              error = e.message
            end
          end}>Add</button>
        </div>
        {if error != "", do: <p role="alert" style="color:#dc2626">{error}</p>, else: nil}
        <table style="width:100%;border-collapse:collapse">
          <thead><tr><th>ID</th><th>#{Lyn.Runtime.Helpers.humanize(first_col)}</th><th>Actions</th></tr></thead>
          <tbody>
            {Enum.map(data["items"] || [], fn row ->
              <tr key={row["id"]}>
                <td>{row["id"]}</td>
                <td>{row["#{first_col}"]}</td>
                <td><button onClick={fn ->
                  try do
                    data = delete_#{singular}(row["id"])
                    error = ""
                  rescue e ->
                    error = e.message
                    data = list_#{plural}(search, 1)
                  end
                end}>Delete</button></td>
              </tr>
            end)}
          </tbody>
        </table>
      </main>
    end
    """

    File.write!(out_file, code)
    %{"path" => out_file, "component" => comp_name, "table" => table, "route" => "/#{plural}", "mode" => if(virtual?, do: "virtual", else: "paginated")}
  end

  # Whether a page made from a table leaves this column out: it holds a secret by its name (a password's hash, a token), or
  # decides who may do what, which a form mustn't change. --fields can name it.
  defp kept_off?(name) do
    Lyn.Config.Env.is_secret_key?(name) or
      name =~ ~r/(?:\A|_)(?:salt|otp|pwd|pin|ssn|cvv|session_?id|credit_?card|card_?number)(?:_|\z)|\Aroles?\z|\Ais_(?:admin|staff|superuser)\z|\Aadmin\z|permissions?\z/i
  end

  # A comment in the page that names them. (A name can hold anything, so only what is safe in a comment is written)
  defp left_out([], _singular), do: ""

  defp left_out(kept, singular) do
    needed? = fn column -> not column["nullable"] and column["default"] == nil end
    names = Enum.map_join(kept, ", ", fn c -> String.replace(c["name"], ~r/[^A-Za-z0-9_ ]+/, "_") <> if(needed?.(c), do: " (can't be empty)", else: "") end)

    "  # Left out, as they hold secrets or rights: #{names}.\n" <>
      if(Enum.any?(kept, needed?), do: "  # A new row needs a value for what can't be empty: set it in save_#{singular}.\n", else: "")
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
          {"OK: #{file_count} .lynx file(s) checked, 0 problems.", "", 0}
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
