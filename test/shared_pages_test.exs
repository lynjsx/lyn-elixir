defmodule Lyn.SharedPagesTest do
  @moduledoc """
  The pages of Studio and the Admin Console are lyn-php's files, byte for byte, with only their placeholders filled in;
  and they work with this port: test/js/pages.mjs opens every view and uses it.
  """
  use ExUnit.Case, async: false

  import Lyn.Test.FullApp

  alias Lyn.{Cache, Queue}
  alias Lyn.Dev.{Activity, SharedPages}
  alias Lyn.Mail.{Mailer, Message}
  alias Lyn.Test.DevApp
  alias Lyn.Testing.{AppTester, TestResponse}

  # lyn-php's src/Dev/ui at the commit in test/fixtures/studio-api.shapes: the one place with their hashes
  @files %{
    "studio.html" => "1af507295f019ce5d2013dccbcea52c4df0565350ab44c1b7bfd67b395355c7c",
    "studio-graph.js" => "7fa92d536a4584e9d39c6a51505d993c2cf44e47338fc7f1133c532c4e035125",
    "admin.html" => "f9b534977f4673dbffa9e72bfd425f4fba7b3fb0e84acf7d586c30bf368269ec",
    "admin-login.html" => "5220f7b6c6574481085bf999c6433bf12d7172de22af5c00d9eecd8f4c4ddc14",
    "admin-forbidden.html" => "0bed1b8ecdfe8ff33415ce8d042afc007ca486075eadeed1a5bd02b8ab32e16a"
  }

  # Cases of test/js/pages.js that look for the tables, mails, tasks and roles of the app Lyn for PHP tests them with
  @of_another_app ~w(
    everyStudioView sectionsAPortDoesNotHave adminSaysWhatWentWrong roleAndGroupIdsComeBackAsTheyWere bigNumbersKeepTheirDigits pagesOfATable
    aDatabaseThatFailsIsNotNoDatabase linksAreOnlyWebLinks namesOfAnObject aDemoRunsSomeonesCode activityWithData liveHub runNow runsOfATask aMail
    aMailThatNeverSettles oneConnectionIsNotNamed checkedFiles portsWithOtherFeatures
  )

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
      Activity.for_test(true)
      # (`lynx serve` does this when it starts)
      Activity.keep_in(app.project)
      Activity.renew(app.project)
      Mailer.use_log(Path.join(app.project.root, "mail.log"))
      Message.make() |> Message.from("shop@example.com") |> Message.to("ada@example.com") |> Message.subject("Hi </script>") |> Message.text("Paid") |> Mailer.send()

      assert {output, 0} = System.cmd("node", [Path.expand("js/pages.mjs", __DIR__), DevApp.serve(app)], stderr_to_stdout: true)
      assert output =~ ~r/\d\d views opened, no errors/
    end

    test "lyn-php's own checks find nothing: what each view shows, and the pages with the keyboard and a screen reader", %{tmp_dir: tmp} do
      {dir, app, client} = make(files_with_cards())
      Activity.for_test(true)
      Activity.keep_in(app.project)
      studio(client, "migrations/run", %{})
      fill()

      # Studio, with something in each view
      Queue.register("fails", fn _payload, _job -> raise "No paper" end)
      Queue.dispatch("fails", %{}, max_attempts: 1)
      studio(client, "queue/work", %{})
      Queue.dispatch("mail", %{"to" => "Ada"}, queue: "letters")
      Cache.put("cards.kept", 1, 600)
      Cache.put("forever", "x")
      for path <- ["/", "/api/boom", "/api/notes/1?token=abc"], do: AppTester.get(client, path, %{"accept" => "text/html"})
      studio(client, "live/send", %{"channel" => "orders:7", "payload" => ~s({"id":7})})
      studio(client, "schedules/run", %{"id" => "1:print"})
      Mailer.use_log(Path.join(dir, "mail.log"))
      message = Message.make() |> Message.from("shop@example.com") |> Message.to("ada@example.com") |> Message.subject("Hello <b>")
      message |> Message.text("Hi") |> Message.html("<p>Hi</p>") |> Mailer.send()
      message |> Message.text("Only words") |> Mailer.send()

      for action <- ~w(overview routes graph services middlewares impersonation db/connections db/tables db/rows?table=notes db/rows?table=users
             migrations queue live schedules mail cache profiler ui/catalog diagnostics ui/remote?repo=lynjsx/php-components&branch=main) do
        studio(client, action)
      end

      for mail <- studio(client, "mail")["messages"], do: studio(client, "mail/message?id=" <> mail["id"])
      %{"commit" => commit, "items" => [item | _]} = studio(client, "ui/remote?repo=lynjsx/php-components&branch=main")

      for part <- ~w(file demo docs faq) do
        studio(client, "ui/remote/preview?file=#{item[part]}&repo=lynjsx/php-components&branch=#{commit}")
      end

      # The Admin Console
      admin(client, "dev-login", %{"id" => 1})
      %{"role" => role} = admin(client, "rbac/roles", %{"name" => "Desk", "permissions" => ["cards.view"], "description" => "The front"})
      admin(client, "rbac/groups", %{"name" => "Mornings", "roleIds" => [role["id"]], "memberIds" => [2]})
      for action <- ["schema", "docs", "rbac", "rbac/inspect?userId=2&check=cards.view", "rbac/inspect?userId=1&check=cards.view"], do: admin(client, action)

      answers = answers()
      file = fn name, json -> tmp |> Path.join(name) |> tap(&File.write!(&1, JSON.encode!(json))) end
      ui = Path.dirname(SharedPages.priv!("ui/studio.html"))
      node = fn args -> System.cmd("node", args, stderr_to_stdout: true) end
      assert {smoke, 0} = node.([Path.expand("js/smoke.js", __DIR__), file.("smoke.json", answers), ui])
      assert smoke =~ ~r/^\d\d+ views, nothing wrong/

      pages = Map.new(answers, fn {area, answers} -> {area, %{"html" => html(client, "/_lyn/" <> area), "answers" => answers}} end)
      assert {access, 0} = node.([Path.expand("js/access.mjs", __DIR__), file.("access.json", pages), ui])
      assert access =~ ~r/^\d\d cases/

      # The checks every port shares, clicked through with this app's answers. (They ask for a mail kept in memory.)
      answers = put_in(answers, ["studio", "mail", "messages", Access.at(0), "transport"], "memory")
      {cases, _} = node.([Path.expand("js/pages.js", __DIR__), ui, file.("answers.json", answers)])
      cases = cases |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      assert length(cases) > 70
      assert for(%{"ok" => false, "name" => name, "message" => why} <- cases, name not in @of_another_app, do: {name, why}) == []

      # An app with nothing in it
      {_, _, client} = make(%{"lyn.json" => "{}"})

      for action <- ~w(overview routes graph services middlewares impersonation db/connections db/tables migrations queue live schedules mail cache profiler
             ui/catalog diagnostics ui/remote ui/remote/preview?file=components/Feedback/StatusBadge/component/StatusBadge.lynx),
          do: studio(client, action)

      for action <- ~w(schema docs rbac), do: admin(client, action)
      assert {smoke, 0} = node.([Path.expand("js/smoke.js", __DIR__), file.("empty.json", answers()), ui])
      assert smoke =~ "nothing wrong"
    end
  end
end
