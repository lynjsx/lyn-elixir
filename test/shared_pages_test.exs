defmodule Lyn.SharedPagesTest do
  @moduledoc """
  The pages of Studio and the Admin Console are lyn-php's files, byte for byte, with only their placeholders filled in;
  and they work with this port: test/js/pages.mjs opens every view and uses it.
  """
  use ExUnit.Case, async: false

  import Lyn.Test.FullApp

  alias Lyn.{Cache, Queue}
  alias Lyn.Dev.SharedPages
  alias Lyn.Test.DevApp
  alias Lyn.Testing.{AppTester, TestResponse}

  # lyn-php's src/Dev/ui at the commit in test/fixtures/studio-api.shapes: the one place with their hashes
  @files %{
    "studio.html" => "04cc6107cf1c3238d978b1d9bfcdb471a52253e23639d1922503d72c4b33a1e2",
    "studio-graph.js" => "69291bbca5b3c031b65b1c10d7aaad0e07db6b8586d3515fb286b7e72dd87d3c",
    "admin.html" => "9db13d259400e20d6bf354fabc84efa76c0f2383d833af903db3b1ad12124925",
    "admin-login.html" => "6bf88d207a20a44813e0b7640e2326c5bbe7a8d5819b4a17a820387a6501e530",
    "admin-forbidden.html" => "c0b658c5f8856905640bf945a088e5dd4a6d3075995d7f436e794ab0940e8bcc"
  }

  setup do
    {_dir, app, client} = make()
    {:ok, app: app, client: client}
  end

  defp html(client, path, headers \\ %{}), do: client |> call(path, headers, nil) |> TestResponse.body()

  test "the files are lyn-php's" do
    for {name, hash} <- @files do
      assert {name, hash} == {name, :crypto.hash(:sha256, SharedPages.file(name)) |> Base.encode16(case: :lower)}
    end

    folder = "studio.html" |> then(&Path.join("ui", &1)) |> SharedPages.priv!() |> Path.dirname()
    assert folder |> File.ls!() |> Enum.sort() == @files |> Map.keys() |> Enum.sort()
  end

  test "what is served is the file, apart from its placeholders", %{app: app, client: client} do
    parts = fn name -> String.split(SharedPages.file(name), ["__STUDIO_GRAPH_JS__", "__BASE_JSON__", "__ADMIN_TITLE__", "__ADMIN_PREFIX__", "__LOGIN_JSON__", "__REASON__"]) end

    # The text between the placeholders is there, in its order and with nothing else in between than what fills them
    filled = fn served, name ->
      {rest, values} =
        Enum.reduce(parts.(name), {served, []}, fn part, {rest, values} ->
          assert [value, rest] = String.split(rest, part, parts: 2)
          {rest, [value | values]}
        end)

      assert rest == "" or List.last(parts.(name)) == ""
      values |> Enum.reverse() |> tl() |> Kernel.++([rest]) |> Enum.reject(&(&1 == "")) |> Enum.uniq()
    end

    assert filled.(html(client, "/_lyn/studio"), "studio.html") == [SharedPages.file("studio-graph.js")]
    assert Enum.sort(filled.(html(client, "/_lyn/admin"), "admin.html")) == Enum.sort(["\"/_lyn/admin\"", "Contract Shop Admin", "/_lyn/admin"] -- (["\"/_lyn/admin\"", "Contract Shop Admin", "/_lyn/admin"] -- filled.(html(client, "/_lyn/admin"), "admin.html")))
    assert ~s({"devAccounts":[],"studioUrl":"/_lyn/studio"}) in filled.(html(client, "/_lyn/admin/login"), "admin-login.html")

    refused = AppTester.new(Lyn.Http.App.admin(app, guard: fn _ -> false end, title: "A & </title><script>", prefix: "/back office"))
    page = AppTester.get(refused, "/back office", %{"accept" => "text/html"})
    assert TestResponse.status(page) == 403
    assert "A &amp; &lt;/title&gt;&lt;script&gt;" in filled.(TestResponse.body(page), "admin-forbidden.html")
    for path <- ["/_lyn/studio", "/_lyn/admin", "/_lyn/admin/login"], do: refute(html(client, path) =~ ~r/__(STUDIO_GRAPH_JS|BASE_JSON|ADMIN_TITLE|ADMIN_PREFIX|LOGIN_JSON|REASON)__/)
  end

  test "a value that holds a placeholder's name, or the end of a script, is only text", %{app: app} do
    title = ~s(__LOGIN_JSON__ __BASE_JSON__ </script><script>alert\(1\)</script> $& \\1)
    client = AppTester.new(Lyn.Http.App.admin(app, title: title))
    page = html(client, "/_lyn/admin/login")
    assert page =~ "<title>Sign In — __LOGIN_JSON__ __BASE_JSON__ &lt;/script&gt;&lt;script&gt;alert(1)&lt;/script&gt; $&amp; \\1</title>"
    assert SharedPages.script_json(%{"a" => "</script><!--"}) == ~S({"a":"\u003C/script\u003E\u003C!--"})
  end

  describe "with node" do
    @describetag :tmp_dir

    test "the scripts are ones, as they are served", %{client: client, tmp_dir: tmp} do
      studio(client, "migrations/run", %{})
      fill()

      for {name, path} <- [{"studio", "/_lyn/studio"}, {"login", "/_lyn/admin"}] do
        for {[_, code], n} <- ~r/<script>(.*?)<\/script>/s |> Regex.scan(html(client, path)) |> Enum.with_index() do
          file = Path.join(tmp, "#{name}#{n}.js")
          File.write!(file, code)
          assert {"", 0} = System.cmd("node", ["--check", file], stderr_to_stdout: true)
        end
      end

      assert Path.wildcard(Path.join(tmp, "*.js")) |> length() >= 2
    end

    test "every view opens, and what is clicked is done", %{app: app, client: client} do
      studio(client, "migrations/run", %{})
      fill()
      Queue.dispatch("broken", %{}, max_attempts: 1)
      studio(client, "queue/work", %{})
      Cache.put("cards.kept", %{"a" => 1}, 600)
      Cache.put("forever", "x")
      for path <- ["/api/boom", "/api/notes/1?token=abc"], do: AppTester.get(client, path)

      assert {output, 0} = System.cmd("node", [Path.expand("js/pages.mjs", __DIR__), DevApp.serve(app)], stderr_to_stdout: true)
      assert output =~ ~r/\d\d views opened, no errors/
    end
  end
end
