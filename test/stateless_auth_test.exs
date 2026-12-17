defmodule Lyn.StatelessAuthTest do
  @moduledoc "Signing in with a token: at every way in, and until logout."
  use ExUnit.Case, async: false

  alias Lyn.{Auth, Live, Project, State}
  alias Lyn.Config.Env
  alias Lyn.Http.App
  alias Lyn.Testing.{AppTester, TestResponse}

  setup do
    State.reset_all()
    # Revocations are files in a folder named after the secret: a new secret starts without any
    secret = Base.encode16(:crypto.strong_rand_bytes(24))
    Env.set("APP_KEY", secret)
    dir = Path.join(System.tmp_dir!(), "lyn_token_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui/pages"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "TokTest.Ui"}}))

    File.write!(Path.join(dir, "ui/pages/account.lynx"), """
    def sign_out() do
      Auth.logout()
      Auth.user()
    end

    def whoami() do
      (Auth.user() || %{})["name"]
    end

    def Buttons() do
      name = state("")
      <p onMount={fn -> name = whoami() end} onClick={fn -> sign_out() end}>{name}</p>
    end

    @auth
    def Account() do
      <h1>Hello {Auth.user()["name"]}</h1>
    end
    """)

    on_exit(fn ->
      Env.reset()
      State.reset_all()
      File.rm_rf!(dir)
    end)

    {:ok, client: dir |> Project.from_dir() |> App.new() |> AppTester.new()}
  end

  defp token(opts \\ []), do: Auth.issue_token(%{"id" => 1, "name" => "Ada"}, [type: "access"] ++ opts)
  defp name(client), do: client |> AppTester.rpc("TokTest.Ui.Pages.whoami") |> TestResponse.json() |> Map.get("result")

  test "logout ends the token, also when nothing asked for the user before", %{client: client} do
    Auth.use_stateless_token()

    for client <- [AppTester.with_header(client, "authorization", "Bearer " <> token()), AppTester.with_cookie(client, "lyn_token", token())] do
      assert name(client) == "Ada"
      response = AppTester.rpc(client, "TokTest.Ui.Pages.sign_out")
      assert TestResponse.json(response)["result"] == nil
      assert name(client) == nil
    end
  end

  test "logout ends a token that was signed with a secret of its own", %{client: client} do
    secret = Base.encode16(:crypto.strong_rand_bytes(24))
    Auth.use_stateless_token(secret: secret)
    client = AppTester.with_header(client, "authorization", "Bearer " <> token(secret: secret))
    assert name(client) == "Ada"
    AppTester.rpc(client, "TokTest.Ui.Pages.sign_out")
    assert name(client) == nil
  end

  test "pages, middleware and live channels know who has a token", %{client: client} do
    Auth.use_stateless_token()
    Lyn.Db.connect("sqlite::memory:")
    Live.channel("private", fn user -> user["name"] == "Ada" end)
    ada = AppTester.with_cookie(client, "lyn_token", token())

    assert client |> AppTester.get("/account") |> TestResponse.status() == 302
    assert TestResponse.body(AppTester.get(ada, "/account")) =~ "Hello Ada"
    assert client |> AppTester.get("/_lyn/live?channels=private") |> TestResponse.status() == 403
    assert ada |> AppTester.get("/_lyn/live?channels=private") |> TestResponse.status() == 200

    me = self()
    app = App.use_middleware(ada.app, fn req, next -> send(me, {:seen, Auth.user()["name"]}); next.(req) end)
    AppTester.get(%{ada | app: app}, "/account")
    assert_received {:seen, "Ada"}
  end
end
