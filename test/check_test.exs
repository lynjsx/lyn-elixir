defmodule Lyn.CheckTest do
  @moduledoc "`lynx check`: names that don't exist, with the line they are on."
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lyn.Cli.Application, as: Cli
  alias Lyn.{Project, State}

  setup do
    State.reset_all()
    base = Path.join(System.tmp_dir!(), "lyn_check_#{System.unique_integer([:positive])}") |> Path.expand()
    capture_io(fn -> Cli.run(["new", base, "--minimal"]) end)

    on_exit(fn ->
      State.reset_all()
      File.rm_rf!(base)
    end)

    {:ok, base: base}
  end

  defp problems(base, files) do
    for {name, text} <- files do
      path = Path.join(base, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end

    for p <- Project.check(Project.from_dir(base), names: true).problems, do: {Path.relative_to(p.file, base), p.line, p.message}
  end

  test "a misspelled variable, function and module", %{base: base} do
    assert [{"ui/pages/a.lynx", 3, message}] = problems(base, %{"ui/pages/a.lynx" => "def A() do\n  total = 1\n  <p>{totl}</p>\nend\n"})
    assert message =~ ~s(undefined variable "totl")

    assert [{"ui/pages/a.lynx", 3, message}] =
             problems(base, %{"ui/pages/a.lynx" => "def A() do\n  <div>\n    <p>{Db.scalr(\"SELECT 1\")}</p>\n  </div>\nend\n"})

    assert message =~ "Lyn.Db.scalr/1 is undefined"

    assert [{"ui/pages/a.lynx", 2, message}] = problems(base, %{"ui/pages/a.lynx" => "def A() do\n  x = helpr(1)\n  <p>{x}</p>\nend\n"})
    assert message =~ "undefined function helpr/1"

    assert [{"ui/pages/a.lynx", 2, message}] = problems(base, %{"ui/pages/a.lynx" => "def A() do\n  <p>{App.Nowhere.total()}</p>\nend\n"})
    assert message =~ "App.Nowhere.total/0 is undefined"
  end

  test "an attribute that nothing reads: a misspelled @auth would leave the function open", %{base: base} do
    lines = ["@atuh true\ndef a(), do: 1\n", "@get \"/api/x\"\ndef b(), do: 1\n", "@limit 5\n@auth true\ndef c(), do: @limit\n", "def d(), do: @nothing\n"]
    files = for {text, n} <- Enum.with_index(lines), into: %{}, do: {"ui/api#{n}.lynx", text}
    assert [{"ui/api0.lynx", 1, first}, {"ui/api1.lynx", 1, second}, {"ui/api3.lynx", 1, third}] = base |> problems(files) |> Enum.sort()
    assert first =~ "@atuh does nothing here" and first =~ "@auth" and second =~ "@get does nothing here" and third =~ "@nothing does nothing here"
    capture_io(:stderr, fn -> capture_io(fn -> assert Cli.run(["check", base]) == 1 end) end)
  end

  test "the app's own modules, and files that use each other, are no mistakes", %{base: base} do
    assert problems(base, %{
             "app/cart.ex" => "defmodule App.Cart do\n  defstruct total: 0\n  def total, do: 1\nend\n",
             "ui/pages/a.lynx" => "alias App.Ui.Pages.ZLynx, as: Z\n\ndef A() do\n  <p>{App.Cart.total()} {Z.later()}</p>\nend\n",
             "ui/pages/b.lynx" => "def B() do\n  cart = %App.Cart{total: 2}\n  <p>{cart.total}</p>\nend\n",
             "ui/pages/z.lynx" => "def later(), do: 5\n"
           }) == []
  end

  test "in a Mix project, modules of its packages aren't known here", %{base: base} do
    assert problems(base, %{"mix.exs" => "", "ui/pages/a.lynx" => "def A() do\n  <p>{Some.Package.name()} {Db.scalr(1)}</p>\nend\n"})
           |> Enum.map(&elem(&1, 2))
           |> Enum.map(&(&1 =~ "Lyn.Db.scalr/1")) == [true]
  end

  test "the command says so, at the line, and nothing of the app runs", %{base: base} do
    File.write!(Path.join(base, "ui/pages/a.lynx"), "def A() do\n  <p>{totl}</p>\nend\n")
    File.write!(Path.join(base, "boot.exs"), "File.write!(#{inspect(Path.join(base, "ran"))}, \"x\")")
    File.write!(Path.join(base, "lyn.json"), ~s({"sources": {"ui": "App.Ui"}, "bootstrap": "boot.exs"}))
    out = capture_io(fn -> capture_io(:stderr, fn -> assert Cli.run(["check", base, "--format=github"]) == 1 end) end)
    assert out =~ "::error file=#{base}/ui/pages/a.lynx,line=2,col=1,title=Lyn::undefined variable"
    refute File.exists?(Path.join(base, "ran"))
  end
end
