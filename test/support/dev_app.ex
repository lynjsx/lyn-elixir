defmodule Lyn.Test.DevApp do
  @moduledoc "A project in a folder of its own, for the tests of Studio, the Admin Console and the project format."

  alias Lyn.{Admin, Auth, Cache, Db, Permissions, Project, Queue, State}
  alias Lyn.Auth.Session
  alias Lyn.Config.Env
  alias Lyn.Http.{App, Server}
  alias Lyn.Runtime.{ComponentRegistry, ServerRegistry}

  @doc "Forgets everything that a test before this one set."
  def reset do
    Db.reset()
    Auth.reset()
    Admin.reset()
    Permissions.reset()
    Session.reset()
    Env.reset()
    Cache.reset()
    Queue.reset()
    ComponentRegistry.reset()
    ServerRegistry.reset()
    State.reset_all()
    :ok
  end

  @doc "Writes the files (`%{\"ui/pages/index.lynx\" => source}`) into a new folder, which goes when the test is over."
  def folder(files \\ %{}, name \\ "lyn dev app") do
    dir = Path.join(System.tmp_dir!(), "#{name} #{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    write(dir, files)

    ExUnit.Callbacks.on_exit(fn ->
      reset()
      File.chmod(dir, 0o755)
      File.rm_rf!(dir)
    end)

    # (/var is a link to /private/var on macOS)
    Lyn.Project.RealPath.of(dir)
  end

  def write(dir, files) do
    for {name, text} <- files do
      path = Path.join(dir, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    dir
  end

  @doc "An app with hot reloading, as `lynx serve` makes it."
  def hot(dir, opts \\ []), do: dir |> Project.from_dir() |> App.new(opts) |> Lyn.Production.middleware() |> App.hot()

  @doc "Serves the app at a free port, and gives its address."
  def serve(app) do
    {:ok, server} = Server.start(app, port: 0)
    ExUnit.Callbacks.on_exit(fn -> Server.stop(server) end)
    "http://127.0.0.1:#{server.port}"
  end
end
