defmodule Lyn.Production do
  @moduledoc """
  The server that `lynx start` runs, put together from `lyn.json`:

      {
        "sources": { "ui": "App.Ui" },
        "bootstrap": "app/boot.exs",
        "server": { "host": "127.0.0.1", "port": 8080 },
        "middleware": [
          { "use": "cors", "allowed_origins": ["https://app.example.com"] },
          "App.RequestId"
        ],
        "admin": { "ability": "admin" }
      }

  `app/1` gives the `Lyn.Http.App` with the middleware and the console, for a script or a supervision tree of your own.
  """

  alias Lyn.Auth
  alias Lyn.Config.Env
  alias Lyn.Http.{App, Cors, SecurityHeaders, Server}
  alias Lyn.Project
  alias Lyn.Runtime.ServerRegistry

  @cors ~w(allowed_origins allowed_methods allowed_headers allow_credentials max_age)a
  @admin ~w(ability title allowed_hosts require_login auto_discover)a
  # Their messages hold the value itself, which may be a user's
  @tells_values [MatchError, CaseClauseError, WithClauseError, TryClauseError, BadMapError, BadBooleanError, BadFunctionError, BadArityError, FunctionClauseError, ArithmeticError, Protocol.UndefinedError, Enum.OutOfBoundsError]

  @doc "Starts the server, always by the rules of production. Raises a RuntimeError when something isn't safe or whole."
  def start(%Project{} = proj, opts \\ []) do
    # Whatever the .env of the folder says, which the bootstrap file may read
    Env.set("LYN_ENV", "production")
    proj = Project.run_bootstrap(proj)
    Env.check_secret!(Env.raw("APP_KEY"), "APP_KEY")
    built = Project.boot(proj)

    if built.errors != [] do
      raise RuntimeError, "Not started, because of:\n" <> Enum.map_join(built.errors, "\n", &"  #{&1.file}:#{&1.line}: #{&1.message}")
    end

    log_errors()
    app = app(proj)
    host = Keyword.get(opts, :host) || setting(proj, "host", "127.0.0.1")
    port = Keyword.get(opts, :port) || port!(Env.raw("PORT") || setting(proj, "port", 8080))

    with {:ok, server} <- Server.start(app, host: host, port: port), do: {:ok, server, notes(proj)}
  end

  @doc "The app of a project, with the middleware and the admin console that its `lyn.json` names."
  def app(%Project{} = proj) do
    App.new(proj) |> middleware() |> admin(proj.admin)
  end

  @doc "Adds the middleware of `lyn.json` to an app, in the order it has there."
  def middleware(%App{} = app) do
    Enum.reduce(app.project.middleware, app, fn entry, app -> App.use_middleware(app, resolve(entry)) end)
  end

  # --- lyn.json --------------------------------------------------------------------------------------------------------

  defp resolve(name) when is_binary(name), do: resolve(%{"use" => name})

  defp resolve(%{"use" => "cors"} = entry) do
    if not is_list(entry["allowed_origins"]), do: raise(RuntimeError, "lyn.json: \"cors\" needs \"allowed_origins\", a list of addresses")
    entry |> options(@cors, "cors") |> Cors.new()
  end

  defp resolve(%{"use" => "security_headers"} = entry), do: entry |> Map.delete("use") |> SecurityHeaders.new()

  defp resolve(%{"use" => name} = entry) when is_binary(name) do
    if not (name =~ ~r/\A[A-Z]\w*(\.[A-Z]\w*)*\z/), do: raise(RuntimeError, "lyn.json: there is no middleware #{inspect(name)}")
    module = Module.concat([name])
    options = Map.delete(entry, "use")
    arity = if options == %{}, do: 2, else: 3

    cond do
      not Code.ensure_loaded?(module) ->
        raise RuntimeError, "lyn.json: there is no middleware #{name}. Does the bootstrap file load its module?"

      not function_exported?(module, :call, arity) ->
        raise RuntimeError, "lyn.json: the middleware #{name} has no call/#{arity}"

      arity == 2 ->
        module

      true ->
        {module, options}
    end
  end

  defp resolve(other), do: raise(RuntimeError, "lyn.json: \"middleware\" holds names, and objects with a \"use\", not #{inspect(other)}")

  defp admin(app, none) when none in [nil, false], do: app
  # (refused by App.admin when there is no LYN_ADMIN_PASSWORD_HASH to sign in with)
  defp admin(app, true), do: App.admin(app)
  defp admin(app, %{} = options), do: App.admin(app, options(options, @admin, "admin"))
  defp admin(_app, other), do: raise(RuntimeError, "lyn.json: \"admin\" is true or an object, not #{inspect(other)}")

  # A misspelled name could leave something open
  defp options(map, known, what) do
    for {name, value} <- map, name != "use" do
      key = Enum.find(known, &(Atom.to_string(&1) == name))
      if is_nil(key), do: raise(RuntimeError, "lyn.json: #{inspect(what)} has no option #{inspect(name)}. It has: #{Enum.join(known, ", ")}")
      {key, value}
    end
  end

  defp setting(proj, name, default), do: Map.get(proj.server, name) || default

  defp port!(port) when port in 0..65_535, do: port

  defp port!(port) do
    case Integer.parse(to_string(port)) do
      {n, ""} when n in 0..65_535 -> n
      _ -> raise RuntimeError, "#{inspect(port)} isn't a port"
    end
  end

  # --- What the operator should know -----------------------------------------------------------------------------------

  defp log_errors do
    if not ServerRegistry.logs?(), do: ServerRegistry.configure(logger: fn e, context -> IO.puts(:stderr, "[lyn] #{context}: #{describe(e)}") end)
  end

  @doc false
  def describe(%KeyError{key: key}), do: "(KeyError) key #{inspect(key)} not found"
  def describe(%module{}) when module in @tells_values, do: "(#{inspect(module)})"
  def describe(e) when is_exception(e), do: "(#{inspect(e.__struct__)}) #{e |> Exception.message() |> String.slice(0, 1000)}"
  def describe(_), do: "(thrown)"

  defp notes(proj) do
    databases = if System.get_env("LYN_COMPILED"), do: Path.wildcard(Path.join(proj.root, "**/*.{sqlite,sqlite3,db}")), else: []

    [
      if(Auth.Store.place() == :memory, do: "Sessions are in memory: a restart signs everyone out. SESSION_STORE=database keeps them"),
      if(databases != [], do: "The database #{hd(databases)} is in the deployed folder, and gone when you replace that. Keep it elsewhere")
    ]
    |> Enum.reject(&is_nil/1)
  end
end
