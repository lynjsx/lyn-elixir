defmodule Lyn.RemoteRegistryTest do
  @moduledoc "Components from GitHub: what is taken from an answer, what GitHub not answering looks like, and the lock file."
  use ExUnit.Case, async: false

  alias Lyn.{Project, State}
  alias Lyn.Compiler.CompileError
  alias Lyn.Test.DevApp
  alias Lyn.Ui.{RemoteRegistry, UiKit}

  @sha String.duplicate("a", 40)
  @api "https://api.github.com/repos/lynjsx/elixir-components"
  @raw "https://raw.githubusercontent.com/lynjsx/elixir-components/#{@sha}"
  @badge "def Badge(label) do\n  <b>{label}</b>\nend\n"

  setup do
    DevApp.reset()
    dir = DevApp.folder(%{"lyn.json" => ~s({"sources": {"ui": "Kit.Ui"}}), "ui/components/card.lynx" => "def Card() do\n  <p>c</p>\nend\n"})
    on_exit(fn -> State.reset_all() end)
    {:ok, dir: dir, to: Path.join(dir, "ui/components"), project: Project.from_dir(dir)}
  end

  # What GitHub answers, by the end of the address: text, or a status, or the reason there is no answer. It keeps the calls
  defp github(answers) do
    me = self()
    RemoteRegistry.reset()

    RemoteRegistry.set_fetcher(fn url ->
      send(me, {:fetched, url})

      case Enum.find_value(Map.merge(%{"/commits/main" => %{"sha" => @sha}}, answers), fn {ending, answer} -> String.ends_with?(url, ending) && {:is, answer} end) do
        nil -> {:error, {:http, 404}}
        {:is, status} when is_integer(status) -> {:error, {:http, status}}
        {:is, text} when is_binary(text) -> {:ok, text}
        {:is, {:error, _} = error} -> error
        {:is, json} -> {:ok, JSON.encode!(json)}
      end
    end)
  end

  defp fetched(urls \\ []) do
    receive do
      {:fetched, url} -> fetched(urls ++ [url])
    after
      0 -> urls
    end
  end

  defp message(fun) do
    fun.()
    nil
  rescue
    e -> Exception.message(e)
  end

  defp blobs(paths), do: %{"tree" => Enum.map(paths, &%{"type" => "blob", "path" => &1}) ++ [%{"type" => "tree", "path" => "components"}, %{"type" => "blob"}, "junk"]}

  describe "a listing" do
    test "without a registry.json is what the folders hold" do
      github(%{
        "?recursive=1" =>
          blobs([
            "README.md",
            "components/data-grid/Table/component/Table.lynx",
            "components/data-grid/Table/component/Second.lynx",
            "components/data-grid/Table/demo/Demo.lynx",
            "components/data-grid/Table/docs/README.md",
            "components/data-grid/Table/faq/FAQ.md",
            "components/data-grid/Table/preview/my picture.SVG",
            "components/data-grid/Table/preview/script.js",
            "components/Chip/component/chip_set.lyn-ui.json",
            "OnlyDocs/docs/README.md",
            "badge.lynx",
            "forms/date_field.lynx",
            "forms/../up.lynx",
            "forms/back\\slash.lynx"
          ])
      })

      listing = RemoteRegistry.list()
      assert %{"source" => "github-tree", "commit" => @sha, "empty" => false, "cached" => false, "categories" => ["Components", "Data Grid", "Forms", "General"]} = listing
      assert [table, chip, badge, field] = listing["items"]

      assert table == %{
               "name" => "Table",
               "version" => "1.0.0",
               "description" => "Component package from lynjsx/elixir-components",
               "category" => "Data Grid",
               "author" => "lynjsx",
               "website" => "https://github.com/lynjsx",
               "contributedAt" => "",
               "tags" => ["data grid", "lyn", "demo", "docs", "faq"],
               "file" => "components/data-grid/Table/component/Table.lynx",
               "demo" => "components/data-grid/Table/demo/Demo.lynx",
               "docs" => "components/data-grid/Table/docs/README.md",
               "faq" => "components/data-grid/Table/faq/FAQ.md",
               "image" => "components/data-grid/Table/preview/my picture.SVG",
               "imageUrl" => @raw <> "/components/data-grid/Table/preview/my%20picture.SVG",
               "kind" => "lyn"
             }

      assert %{"name" => "Chip", "category" => "Components", "kind" => "bundle", "demo" => nil, "imageUrl" => nil} = chip
      assert %{"name" => "Badge", "category" => "General", "file" => "badge.lynx", "tags" => ["general", "lyn"]} = badge
      assert %{"name" => "DateField", "category" => "Forms"} = field
    end

    test "is empty for a repository without components, a branch or a commit" do
      for tree <- [404, 409, "not json", %{"tree" => "junk"}, []] do
        github(%{"?recursive=1" => tree})
        assert %{"empty" => true, "items" => [], "commit" => @sha} = RemoteRegistry.list(), inspect(tree)
      end

      for status <- [404, 409, 422] do
        github(%{"/commits/main" => status})
        assert %{"empty" => true, "commit" => nil, "source" => "github"} = RemoteRegistry.list()
      end

      # An empty registry is a registry: the folders aren't looked at
      for json <- [[], %{}, %{"components" => []}] do
        github(%{"/registry.json" => json, "?recursive=1" => blobs(["badge.lynx"])})
        assert %{"source" => "registry.json", "empty" => true} = RemoteRegistry.list()
      end

      for json <- ["{", ~s("text"), %{"components" => "text"}, <<255>>] do
        github(%{"/registry.json" => json, "?recursive=1" => blobs(["badge.lynx"])})
        assert %{"source" => "github-tree", "empty" => false} = RemoteRegistry.list()
      end
    end

    test "takes from a registry only what is what it should be" do
      github(%{
        "/registry.json" => [
          "junk",
          %{"file" => 7},
          %{"file" => "../../.ssh/id.lynx"},
          %{"file" => "run.sh"},
          %{"file" => "a\nb.lynx"},
          %{
            "file" => "/date-field.lynx",
            "name" => %{"x" => 1},
            "version" => 2,
            "description" => ["no"],
            "tags" => [" Form ", 7, nil, ""],
            "demo" => "../x.lynx",
            "docs" => "/docs/a.md",
            "faq" => "faq.html",
            "image" => "x.js",
            "contributor" => "someone",
            "website" => "javascript:alert(1)",
            "author" => "</script>é"
          },
          %{"file" => "b.lynx", "website" => "//x", "contributor" => %{"website" => "HTTPS://ok.example/"}},
          %{"file" => "c.lynx", "website" => "http://a b"}
        ]
      })

      assert [field, b, c] = RemoteRegistry.list()["items"]

      assert %{"name" => "Date-field", "version" => "2", "description" => "", "tags" => ["Form", "7"], "demo" => nil, "docs" => "docs/a.md", "faq" => nil, "image" => nil, "imageUrl" => nil, "website" => nil, "author" => "</script>é"} =
               Map.update!(field, "tags", fn tags -> Enum.map(tags, &String.trim/1) end)

      assert {b["website"], c["website"]} == {"HTTPS://ok.example/", nil}
      assert RemoteRegistry.list()["tags"] == ["7", "form"]
    end

    test "is kept for five minutes, unless it is asked for again or the file is broken", %{dir: dir} do
      github(%{"?recursive=1" => blobs(["badge.lynx"])})
      cache = Path.join(dir, "cache")
      refute RemoteRegistry.list(cache_dir: cache)["cached"]
      assert length(fetched()) == 3
      assert %{"cached" => true, "items" => [%{"name" => "Badge"}]} = RemoteRegistry.list(cache_dir: cache)
      assert fetched() == []
      refute RemoteRegistry.list(cache_dir: cache, refresh: true)["cached"]
      # (which commit a branch points to is known for a minute)
      assert length(fetched()) == 2

      [file] = Path.wildcard(Path.join(cache, "*.json"))
      File.write!(file, ~s({"items": "junk"}))
      refute RemoteRegistry.list(cache_dir: cache)["cached"]
      File.touch!(file, System.system_time(:second) - 301)
      refute RemoteRegistry.list(cache_dir: cache)["cached"]
      # Another branch has another listing
      github(%{"/commits/next/v2" => %{"sha" => String.upcase(@sha)}, "?recursive=1" => blobs([])})
      assert %{"cached" => false, "empty" => true, "commit" => @sha} = RemoteRegistry.list(cache_dir: cache, branch: "next/v2")
    end

    test "says what is wrong when GitHub doesn't answer" do
      for {answer, why} <- [
            {403, "HTTP 403: GitHub answers only so many requests an hour, try again later"},
            {429, "HTTP 429: GitHub answers only so many"},
            {500, "HTTP 500"},
            {{:error, :timeout}, "no answer within 8 seconds"},
            {{:error, {:failed_connect, []}}, "GitHub can't be reached"},
            {{:error, :too_large}, "it is larger than 5242880 bytes"},
            {{:error, :socket_closed_remotely}, "the connection failed"}
          ] do
        github(%{"/commits/main" => answer})
        assert message(fn -> RemoteRegistry.list() end) =~ "Could not resolve lynjsx/elixir-components@main to a commit (" <> why
        github(%{"?recursive=1" => answer})
        assert message(fn -> RemoteRegistry.list() end) =~ "Could not query the GitHub repository lynjsx/elixir-components (" <> why
      end

      github(%{"/commits/main" => 301})
      assert message(fn -> RemoteRegistry.list() end) =~ "has moved on GitHub"

      for junk <- ["", "<html>", "[]", %{"sha" => "main"}, %{"sha" => 7}] do
        github(%{"/commits/main" => junk})
        assert message(fn -> RemoteRegistry.list() end) =~ "GitHub's answer has none", inspect(junk)
      end
    end

    test "is only asked for with the name of a repository and a branch" do
      github(%{})
      for repo <- ["x", "a/b/c", "../b", "a/b?x", "a/b\n", 7], do: assert(message(fn -> RemoteRegistry.list(repo: repo) end) =~ "Invalid GitHub repository", inspect(repo))
      for branch <- ["a..b", "-x", "a b", "main\n", "a?b", 7], do: assert(message(fn -> RemoteRegistry.list(branch: branch) end) =~ "Invalid branch name", inspect(branch))
      assert fetched() == []
      assert RemoteRegistry.default_branch() == "main"
    end
  end

  describe "a file" do
    test "is read again over GitHub's API when its own server fails" do
      github(%{"/a%20b.lynx" => 503, "/contents/dir/a+b.lynx?ref=#{@sha}" => %{"content" => @badge |> Base.encode64() |> String.replace(~r/.{20}/, "\\0\n")}})
      assert %{"source" => @badge, "kind" => "lyn", "commit" => @sha, "url" => @raw <> "/dir/a%20b.lynx"} = RemoteRegistry.preview("/dir/a b.lynx")
      assert Enum.any?(fetched(), &(&1 == @api <> "/contents/dir/a+b.lynx?ref=#{@sha}"))

      for junk <- ["junk", %{"content" => "!!"}, %{"content" => 1}, 404] do
        github(%{"/b.lynx" => 502, "/contents/b.lynx?ref=#{@sha}" => junk})
        assert message(fn -> RemoteRegistry.preview("b.lynx") end) == "Could not fetch b.lynx from lynjsx/elixir-components (HTTP 502)"
      end
    end

    test "has to be one that a component has, of a commit that is there" do
      github(%{"/commits/gone" => 404, "/a.md" => "# é" <> <<255>>, "/k.lyn-ui.json" => "junk"})
      for file <- ["", "x.exs", "../a.lynx", "a/..\\b.lynx", "a\0.md", <<255, ".md">>], do: assert(message(fn -> RemoteRegistry.preview(file) end) =~ "Invalid remote component file path", inspect(file))
      assert message(fn -> RemoteRegistry.preview("a.lynx", branch: "gone") end) == ~s(lynjsx/elixir-components has no branch or commit "gone")
      assert %{"kind" => "markdown", "source" => "# é\uFFFD", "bundle" => nil} = RemoteRegistry.preview("a.md")
      assert %{"kind" => "bundle", "source" => "junk", "bundle" => nil} = RemoteRegistry.preview("k.lyn-ui.json")
      # A commit isn't asked for
      fetched()
      RemoteRegistry.preview("a.md", branch: String.upcase(@sha))
      assert fetched() == [@raw <> "/a.md"]
    end
  end

  describe "installing" do
    test "records what was installed, and what changed since", %{dir: dir, to: to, project: project} do
      bundle = %{"schema" => "lyn-ui/v1", "name" => "Panel", "source" => "def Panel() do\n  <Card />\nend\n", "requires" => ["Kit.Ui.Components.Card"]}
      github(%{"/badge.lynx" => @badge, "/panel.lyn-ui.json" => bundle})
      installed = RemoteRegistry.install_pinned("badge.lynx", to, project: project)
      assert %{"commit" => @sha, "branch" => "main", "path" => path, "sha256" => sha, "sourceSha256" => sha} = installed
      assert path == Path.join(to, "badge.lynx") and File.read!(path) == @badge
      assert %{"path" => panel} = RemoteRegistry.install_pinned("panel.lyn-ui.json", to, project: project, commit: @sha)
      assert File.read!(panel) == bundle["source"]

      lock = RemoteRegistry.lock_path(project)
      assert installed["lockFile"] == lock
      assert %{"lockfileVersion" => 1, "components" => %{"ui/components/badge.lynx" => _, "ui/components/panel.lynx" => _}} = lock |> File.read!() |> JSON.decode!()
      assert RemoteRegistry.verify_lock(lock) == []
      File.write!(path, "changed")
      File.rm!(panel)
      assert RemoteRegistry.verify_lock(lock) == [%{"key" => "ui/components/badge.lynx", "status" => "modified"}, %{"key" => "ui/components/panel.lynx", "status" => "missing"}]
      assert RemoteRegistry.verify_lock(Path.join(dir, "none.json")) == []
    end

    test "twice at once writes the file once, and both of two components are in the lock file", %{to: to, project: project} do
      github(%{"/badge.lynx" => @badge, "/chip.lynx" => String.replace(@badge, "Badge", "Chip")})
      install = fn file -> Task.async(fn -> message(fn -> RemoteRegistry.install_pinned(file, to, project: project) end) end) end
      results = ["badge.lynx", "badge.lynx", "chip.lynx", "chip.lynx"] |> Enum.map(install) |> Task.await_many(30_000)
      assert Enum.count(results, &is_nil/1) == 2
      assert Enum.all?(Enum.reject(results, &is_nil/1), &(&1 =~ "already exists"))
      assert %{"components" => entries} = project |> RemoteRegistry.lock_path() |> File.read!() |> JSON.decode!()
      assert map_size(entries) == 2
    end

    test "refuses a file of the same commit that isn't the same any more", %{to: to, project: project} do
      github(%{"/badge.lynx" => @badge})
      RemoteRegistry.install_pinned("badge.lynx", to, project: project)
      github(%{"/badge.lynx" => String.replace(@badge, "<b>", "<i>") |> String.replace("</b>", "</i>")})
      assert message(fn -> RemoteRegistry.install_pinned("badge.lynx", to, project: project, force: true) end) =~ "was changed on the way, nothing was installed"
      assert File.read!(Path.join(to, "badge.lynx")) == @badge
    end

    test "writes nothing when it can't be recorded or isn't a component", %{dir: dir, to: to, project: project} do
      github(%{"/badge.lynx" => @badge, "/evil.lynx" => "def Evil() do\n  <p>", "/big.lynx" => String.duplicate("x", 200_001), "/none.lynx" => "def helper(), do: 1\n", "/name.lynx" => "def Name() do\n  <p>{nope}</p>\nend\n"})
      install = fn file, opts -> message(fn -> RemoteRegistry.install_pinned(file, to, [project: project] ++ opts) end) end
      lock = RemoteRegistry.lock_path(project)

      for {text, why} <- [{"{", "is not a Lyn UI lock file"}, {"[]", "is not a Lyn UI lock file"}, {~s({"components": []}), "is not a Lyn UI lock file"}] do
        File.write!(lock, text)
        assert install.("badge.lynx", []) =~ why
        assert File.read!(lock) == text
      end

      File.rm!(lock)
      File.mkdir!(lock)
      assert install.("badge.lynx", []) =~ "Cannot read #{lock}"
      File.rmdir!(lock)

      assert install.("a.md", []) =~ "Only .lynx, .lex or .lyn-ui.json"
      assert install.("badge.lynx", commit: "main") =~ "Not a full commit id"
      assert install.("big.lynx", []) =~ "larger than 200000 bytes"
      assert install.("none.lynx", []) =~ "has no component in its source"
      assert_raise CompileError, fn -> RemoteRegistry.install_pinned("evil.lynx", to, project: project) end
      assert_raise CompileError, ~r/nope/, fn -> RemoteRegistry.install_pinned("name.lynx", to, project: project) end
      assert File.ls!(to) == ["card.lynx"]
      refute File.exists?(lock)

      # An empty lock file is a new one; an entry of an older version is replaced
      File.write!(lock, " \n")
      assert install.("badge.lynx", []) == nil
      File.write!(lock, ~s({"components": {"Badge": {"installedPath": "ui/components/badge.lynx"}, "junk": 7}}))
      assert install.("badge.lynx", force: true) == nil
      assert lock |> File.read!() |> JSON.decode!() |> Map.fetch!("components") |> Map.keys() == ["ui/components/badge.lynx"]

      # The project's folder can't be written to: it says that the component is there, and the record isn't
      File.chmod!(dir, 0o555)
      if match?({:error, _}, File.write(Path.join(dir, "try"), "")), do: assert(install.("badge.lynx", force: true) =~ "but could not write #{lock}: permission denied")
      File.chmod!(dir, 0o755)
    end
  end

  describe "a bundle" do
    test "is exported from a file and installed again, by path, text or map", %{dir: dir, to: to, project: project} do
      DevApp.write(dir, %{"ui/components/box.lynx" => "def Box() do\n  <div><Card />é {\"</script>\"}</div>\nend\n\ndef Lid() do\n  <i />\nend\n"})
      Project.boot(project)
      out = Path.join(dir, "out/box.lyn-ui.json")
      bundle = UiKit.export(Path.join(to, "box.lynx"), out, %{version: 2, description: " ", author: "Ada", tags: ["a", 7]}, project: project)
      assert %{"schema" => "lyn-ui/v1", "name" => "Box", "version" => "2", "description" => "Shareable Lyn UI component (Box)", "author" => "Ada", "license" => "MIT", "tags" => ["a"], "components" => ["Box", "Lid"]} = bundle
      assert [card] = bundle["requires"]
      assert card =~ "Card"
      assert out |> File.read!() |> JSON.decode!() == bundle
      assert bundle["schema"] == UiKit.schema()

      other = Path.join(dir, "other")
      assert UiKit.install(out, other) == Path.join(other, "box.lynx")
      assert message(fn -> UiKit.install(File.read!(out), other) end) =~ "already exists"
      assert UiKit.install(bundle, other, overwrite: true) |> File.read!() == bundle["source"]
      assert %{"tags" => ["lyn-ui"], "name" => "Named"} = UiKit.export(Path.join(to, "card.lynx"), nil, %{name: "named"})
    end

    test "that isn't one is refused, and says why", %{dir: dir, to: to, project: project} do
      good = %{"schema" => "lyn-ui/v1", "name" => "Fine", "source" => "def Fine() do\n  <p />\nend\n"}

      for {bundle, why} <- [
            {"{", "it isn't JSON"},
            {"a\0b", "it isn't JSON"},
            {"[]", "Unsupported UI bundle schema"},
            {%{good | "schema" => "v9"}, "Unsupported UI bundle schema"},
            {%{good | "name" => 7}, "\"name\" must be text"},
            {%{good | "source" => ["x"]}, "\"source\" must be text"},
            {Map.delete(good, "source"), "missing component source"},
            {Map.delete(good, "name"), "Invalid component name"},
            {%{good | "name" => "../up"}, "Invalid component name"},
            {%{good | "name" => "日本"}, "Invalid component name"},
            {%{good | "source" => <<"def Fine() do ", 255>>}, "isn't UTF-8 text"},
            {Map.put(good, "requires", ["App.Ui.Lost", 7]), "needs App.Ui.Lost, which this project doesn't have"}
          ],
          do: assert(message(fn -> UiKit.install(bundle, to, project: project) end) =~ why, inspect(bundle))

      assert File.ls!(to) == ["card.lynx"]
      assert message(fn -> UiKit.export(Path.join(dir, "none.lynx")) end) =~ "not found"
      DevApp.write(dir, %{"helper.lynx" => "def helper(), do: 1\n"})
      assert message(fn -> UiKit.export(Path.join(dir, "helper.lynx")) end) =~ "No Lyn components found"
      # The folder is a file
      assert message(fn -> UiKit.install(good, Path.join(dir, "lyn.json")) end) =~ "Cannot write"
    end

    test "isn't written through a link", %{dir: dir, to: to} do
      File.ln_s!(Path.join(dir, "elsewhere"), Path.join(to, "data_table.lynx"))
      assert message(fn -> UiKit.add("datatable", to, overwrite: true) end) =~ "is a symbolic link"
      refute File.exists?(Path.join(dir, "elsewhere"))
    end
  end
end
