defmodule Lyn.ClearTest do
  @moduledoc ~s(`lynx clear` never deletes the app or somebody else's files, whatever folder lyn.json's "cache" names.)
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lyn.Cli.Application, as: Cli
  alias Lyn.{Project, State}
  alias Lyn.Dev.Activity
  alias Lyn.Project.RealPath
  alias Lyn.Test.DevApp

  @key String.duplicate("0123456789", 4)
  @hash String.duplicate("a", 64)
  @files %{
    "ui/pages/index.lynx" => "def Index(), do: <p>home</p>\n",
    "ui/components/b.lynx" => "def B(), do: <b>b</b>\n",
    "public/style.css" => "p {}",
    "data/app.sqlite" => "",
    "database/migrations/.gitkeep" => "",
    "app/rules.txt" => "",
    "storage/up.txt" => "an upload",
    ".git/HEAD" => "ref",
    ".env" => "",
    "studio/mail/welcome.json" => "{}",
    "compiled/mine.ex" => "mine",
    "../../outside/precious.txt" => "precious"
  }

  # A throwaway app in <a new temporary folder>/outer/app, with a folder `outside` beside it
  setup do
    DevApp.reset()
    box = DevApp.folder(%{}, "lyn clear ü")
    true = String.starts_with?(box, RealPath.of(System.tmp_dir!()) <> "/")
    app = Path.join(box, "outer/app")
    File.mkdir_p!(app)
    DevApp.write(app, @files)
    cache(app, nil)
    {:ok, app: app, box: box}
  end

  defp cache(app, folder, database \\ "data/app.sqlite") do
    json = %{"sources" => ["ui"], "database" => database}
    File.write!(Path.join(app, "lyn.json"), JSON.encode!(if(folder, do: Map.put(json, "cache", folder), else: json)))
  end

  # Everything in the box, with what is in the files
  defp all(folder, names \\ "") do
    for name <- File.ls!(folder), path = Path.join(folder, name), at = Path.join(names, name), into: %{} do
      case File.lstat!(path).type do
        :symlink -> {at, {:link, File.read_link!(path)}}
        :directory -> {at, all(path, at)}
        _ -> {at, File.read!(path)}
      end
    end
  end

  defp lynx(command, app) do
    me = self()
    err = capture_io(:stderr, fn -> send(me, {:out, capture_io(fn -> send(me, {:code, Cli.run([command, app])}) end)}) end)
    code = receive(do: ({:code, code} -> code))
    out = receive(do: ({:out, out} -> out))
    assert {out != "", err != ""} == {code == 0, code != 0}
    {code, String.trim(out <> err)}
  end

  # Lyn's files, as `lynx cache`, the app, Studio and the store of online components leave them
  defp fill(app) do
    assert {0, _} = lynx("cache", app)
    folder = Project.from_dir(app).cache_dir
    studio = Path.join(folder, "studio")

    DevApp.write(folder, %{
      "studio/on.json" => "{}",
      "studio/schedule.json" => "{}",
      "studio/schedule.lock" => "",
      "studio/0123456789ab.tmp" => "{",
      "studio/mail/1700000000000000-0a1b2c3d.json" => "{}",
      "studio/runs/1700000000000000-0a1b2c3d-#{@key}.run" => "1",
      "studio/runs/#{@key}.lock" => "",
      "ratelimit/rl_#{@hash}.json" => "{}",
      "ratelimit/rl_#{@hash}.json.0a1b2c3d.tmp" => "{}",
      "remote-ui-#{@hash}.json" => "{}",
      "studio-profiler.json" => "[]",
      "studio-compile.json" => "[]"
    })

    assert File.exists?(Path.join(folder, "compiled"))
    studio
  end

  defp refused(app, box, folder, holds) do
    cache(app, folder)
    before = all(box)
    assert lynx("clear", app) == {1, ~s(lyn.json's "cache" is #{folder}, which holds #{holds}: nothing was deleted)}
    assert all(box) == before
    assert_raise RuntimeError, ~r/nothing was deleted/, fn -> Project.clear(Project.from_dir(app)) end
    assert all(box) == before
  end

  test "a folder with something of the app is refused", %{app: app, box: box} do
    for folder <- [".", "./", "..", "../..", "ui/..", app], do: refused(app, box, folder, "the app itself")

    for {folder, held} <- [
          {"ui", "ui"},
          {"ui/pages/..", "ui"},
          {"public", "public"},
          {"data", "data/app.sqlite"},
          {"data/app.sqlite", "data/app.sqlite"},
          {"database", "database/migrations"},
          {"database/migrations", "database/migrations"},
          {"app", "app"},
          {"storage", "storage"},
          {".git", ".git"},
          {"lyn.json", "lyn.json"}
        ],
        do: refused(app, box, folder, "the app's #{held}")

    # (where upper and lower case are the same)
    if File.exists?(Path.join(app, "UI")), do: refused(app, box, "UI", "the app's ui")

    File.ln_s!(app, Path.join(box, "outer/link"))
    refused(app, box, "../link", "the app itself")
    File.ln_s!("ui", Path.join(app, "sources"))
    refused(app, box, "sources", "the app's ui")
  end

  test "a database in .lyn-cache is the app's, also before it exists", %{app: app, box: box} do
    DevApp.write(app, %{".lyn-cache/other.txt" => "x"})
    cache(app, nil, ".lyn-cache/app.sqlite")
    before = all(box)
    assert lynx("clear", app) == {1, ~s(lyn.json's "cache" is .lyn-cache, which holds the app's .lyn-cache/app.sqlite: nothing was deleted)}
    assert all(box) == before
  end

  test "of another folder only Lyn's files go", %{app: app, box: box} do
    for folder <- ["../shared", "storage/cache", "ui/cache"] do
      cache(app, folder)
      before = all(box)
      path = Path.expand(folder, app)
      fill(app)
      assert lynx("clear", app) == {0, "Cleared cache at #{path}"}
      assert all(box) == before

      theirs = ["README.txt", "Budget/2026.txt", "studio/plan.json", "studio/mail/letter.json", "compiled/a.ex", "ratelimit/a.json"]
      DevApp.write(path, Map.new(theirs, &{&1, "theirs"}))
      before = all(box)
      fill(app)
      assert lynx("clear", app) == {0, "Cleared cache at #{path} (files that aren't Lyn's stay)"}
      assert all(box) == before
      File.write!(Path.join(path, "frozen"), "peas")
      assert {0, _} = lynx("clear", app)
      assert File.read!(Path.join(path, "frozen")) == "peas"
    end
  end

  test ".lyn-cache goes whole, and the app still runs", %{app: app, box: box} do
    before = all(box)
    assert lynx("clear", app) == {0, "Cleared cache at #{app}/.lyn-cache"}
    assert all(box) == before
    fill(app)
    DevApp.write(app, %{".lyn-cache/store/x.json" => "{}"})
    assert lynx("clear", app) == {0, "Cleared cache at #{app}/.lyn-cache"}
    assert all(box) == before
    State.clear_global(:project)
    assert Lyn.Http.App.handle(DevApp.hot(app), %Lyn.Http.Request{method: "GET", path: "/"}).body =~ "home"
  end

  test "links inside are not followed", %{app: app, box: box} do
    DevApp.write(box, %{"outside/mail/1700000000000000-0a1b2c3d.json" => "theirs"})
    outside = all(Path.join(box, "outside"))

    for folder <- [".lyn-cache", "tmp/lyn"] do
      cache(app, folder)
      dir = Path.join(app, folder)
      File.mkdir_p!(Path.join(dir, "sub"))
      for {name, to} <- [{"sub/link", "outside"}, {"studio", "outside"}, {"nowhere", "nothing"}], do: File.ln_s!(Path.join(box, to), Path.join(dir, name))
      assert {0, _} = lynx("clear", app)
      assert all(Path.join(box, "outside")) == outside
    end

    refute File.exists?(Path.join(app, ".lyn-cache"))
  end

  test "a cache folder that is a link stays, without Lyn's files", %{app: app, box: box} do
    cache(app, "tmp")

    for real <- ["outside", "outside/.lyn-cache"] do
      File.mkdir_p!(Path.join(box, real))
      File.ln_s!(Path.join(box, real), Path.join(app, "tmp"))
      before = all(box)
      fill(app)
      assert {0, _} = lynx("clear", app)
      assert all(box) == before
      File.rm!(Path.join(app, "tmp"))
    end
  end

  test "what can't be deleted is named", %{app: app} do
    DevApp.write(app, %{"notes.txt" => "mine"})
    cache(app, "notes.txt")
    assert lynx("clear", app) == {1, ~s(lyn.json's "cache" is notes.txt, which isn't a folder: nothing was deleted)}
    cache(app, "notes.txt/deeper")
    assert {1, ~s(lyn.json's "cache" is notes.txt/deeper, which can't be read) <> _} = lynx("clear", app)
    assert File.read!(Path.join(app, "notes.txt")) == "mine"

    cache(app, nil)
    locked = Path.join(app, ".lyn-cache/locked")
    DevApp.write(app, %{".lyn-cache/locked/a.txt" => "a", ".lyn-cache/free.txt" => "b"})
    File.chmod!(locked, 0o500)

    # (root writes anywhere)
    if File.write(Path.join(locked, "b.txt"), "") != :ok do
      assert lynx("clear", app) == {1, "Couldn't delete #{locked}/a.txt"}
      refute File.exists?(Path.join(app, ".lyn-cache/free.txt"))
    end

    File.chmod!(locked, 0o700)
  end

  test ~s(with "cache": ".", Studio's list of mails deletes none of the app's files), %{app: app} do
    cache(app, ".")
    before = all(app)
    studio = fill(app)
    _ = Activity.mails(studio)
    Activity.clear_mails(studio)
    now = all(app)
    for {name, there} <- Map.drop(before, ["studio", "compiled"]), do: assert(now[name] == there)
    assert File.ls!(Path.join(studio, "mail")) == ["welcome.json"]
    assert File.exists?(Path.join(app, "compiled/mine.ex"))
  end

  test "a link's `..` is meant from where the link is", %{box: box} do
    for dir <- ["a", "b/c", "b/d"], do: File.mkdir_p!(Path.join(box, dir))
    File.ln_s!(Path.join(box, "b/c"), Path.join(box, "a/to-c"))
    File.ln_s!("../d", Path.join(box, "b/c/to-d"))
    assert RealPath.of(Path.join(box, "a/to-c/to-d/x")) == Path.join(box, "b/d/x")
    File.ln_s!("round", Path.join(box, "round"))
    assert RealPath.of(Path.join(box, "round/x")) == nil
  end
end
