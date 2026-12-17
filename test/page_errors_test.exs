defmodule Lyn.PageErrorsTest do
  @moduledoc "An RpcError raised while a page renders answers with its status, as it does in an endpoint."
  use ExUnit.Case, async: false

  alias Lyn.{Auth, Project, State}
  alias Lyn.Http.App
  alias Lyn.Testing.{AppTester, TestResponse}

  setup do
    State.reset_all()
    dir = Path.join(System.tmp_dir!(), "lyn_page_errors_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui/pages"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "PageErr.Ui"}}))

    for {name, code} <- [
          {"missing", ~s|  raise RpcError.new("Note not found", 404)|},
          {"member", ~s|  Auth.authorize!("members")\n  <p>in</p>|},
          {"login", ~s|  if Auth.guest?(), do: raise(RpcError.new("Who are you?", 401))\n  <p>login</p>|},
          {"taken", ~s|  raise RpcError.new("Already <taken>", 409)|},
          {"check", ~s|  validate!(%{"a" => ""}, %{"a" => "required"})\n  <p>ok</p>|},
          {"broken", ~s|  raise "the secret of the house"|}
        ] do
      File.write!(Path.join(dir, "ui/pages/#{name}.lynx"), "def #{Macro.camelize(name)}() do\n#{code}\nend\n")
    end

    File.write!(Path.join(dir, "ui/pages/not_found.lynx"), "def NotFound() do\n  <h1>Nothing here</h1>\nend\n")

    on_exit(fn ->
      State.reset_all()
      File.rm_rf!(dir)
    end)

    {:ok, app: dir |> Project.from_dir() |> App.new()}
  end

  for mode <- [:plain, :hot] do
    test "status and text of the answer (#{mode})", %{app: app} do
      app = if unquote(mode) == :hot, do: App.hot(app), else: app
      client = AppTester.new(app)

      missing = AppTester.get(client, "/missing")
      assert TestResponse.status(missing) == 404
      assert TestResponse.body(missing) =~ "<h1>Nothing here</h1>"

      TestResponse.assert_redirect!(AppTester.get(client, "/member"), "/login")
      member = AppTester.acting_as(client, %{"id" => 1})
      assert TestResponse.status(AppTester.get(member, "/member")) == 403
      # The login page itself can't send visitors to the login page
      assert TestResponse.status(AppTester.get(client, "/login")) == 401

      taken = AppTester.get(client, "/taken")
      assert TestResponse.status(taken) == 409
      assert TestResponse.body(taken) == "Already <taken>"
      assert TestResponse.header(taken, "content-type") =~ "text/plain"
      assert TestResponse.json(AppTester.get(client, "/taken", %{"accept" => "application/json"})) == %{"error" => "Already <taken>"}

      assert TestResponse.status(AppTester.get(client, "/check")) == 422
      assert TestResponse.status(AppTester.get(client, "/broken")) == 500
    end
  end

  test "any other exception still says nothing", %{app: app} do
    refute TestResponse.body(AppTester.get(AppTester.new(app), "/broken")) =~ "secret"
    assert Auth.login_redirect() == "/login"
  end
end
