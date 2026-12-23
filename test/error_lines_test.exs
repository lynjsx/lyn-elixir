defmodule Lyn.ErrorLinesTest do
  @moduledoc "An error names the source file and the line of the statement in it, wherever in the file that is and however the project's folder is reached."
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lyn.Http.{App, Request}
  alias Lyn.Project
  alias Lyn.Test.DevApp

  # The markup and the component before the statement that fails: they must not move its line
  @before """
  # A comment
  alias String, as: S

  def Row(title) do
    n = state(0)

    <li
      class="row"
      onClick={fn ->
        n = n + 1
      end}
    >
      {S.upcase(title)}

      <b>{n}</b>
    </li>
  end

  def total(list) do
    list
    |> Enum.map(fn x ->
      x * 2
    end)
    |> Enum.sum()
  end

  """

  # {name, page}: the line with # HERE fails. (With values that aren't known when it is compiled: Erlang's compiler works out
  # `hd([])` by itself, and gives it another line)
  @pages [
    first: "def First() do\n  raise \"no\" # HERE\n  <p>x</p>\nend\n",
    after_statements: "def AfterStatements() do\n  a = [\n    1,\n    2\n  ]\n  b = total(a)\n\n  _ = b\n  raise \"no\" # HERE\n  <p>x</p>\nend\n",
    after_markup: "def AfterMarkup() do\n  row = <ul>\n    <Row title=\"a\" />\n    <li>\n      b\n    </li>\n  </ul>\n  raise \"no\" # HERE\n  <p>{row}</p>\nend\n",
    in_markup: "def InMarkup() do\n  a = Enum.take([1], 0)\n  <main\n    class=\"x\"\n  >\n    <Row title=\"a\" />\n    <p>\n      {hd(a)} # HERE\n    </p>\n  </main>\nend\n",
    in_attribute: "def InAttribute() do\n  a = Map.new([])\n  <main>\n    <a\n      class=\"x\"\n      href={Map.fetch!(a, :b)} title=\"# HERE\"\n    >\n      x\n    </a>\n  </main>\nend\n",
    in_interactive: "def InInteractive() do\n  n = state(0)\n  a = Enum.take([1], 0)\n  <main>\n    <button\n      onClick={fn ->\n        n = n + 1\n      end}\n    >{n}</button>\n    <p>\n      {hd(a)} # HERE\n    </p>\n  </main>\nend\n",
    after_state: "def AfterState() do\n  n = state(0)\n\n  a = Enum.take([1], 0)\n  first = hd(a) # HERE\n  <button onClick={fn -> n = n + 1 end}>{first}{n}</button>\nend\n",
    in_branch: "def InBranch(kind \\\\ \"b\") do\n  text =\n    case kind do\n      \"a\" ->\n        \"fine\"\n\n      _ ->\n        x = String.length(kind)\n        raise \"no \#{x}\" # HERE\n    end\n\n  <p>{text}</p>\nend\n",
    in_loop: "def InLoop() do\n  <ul>\n    {for x <- [1, 0] do\n      y = div(1, x) # HERE\n      <li>{y}</li>\n    end}\n  </ul>\nend\n",
    in_function: "def fails(n) do\n  m = n + 1\n\n  raise \"no \#{m}\" # HERE\nend\n\ndef InFunction() do\n  <p>\n    {fails(1)}\n  </p>\nend\n",
    in_child: "def Child(a) do\n  <i>\n    x\n  </i>\n\n  first = hd(a) # HERE\n  <b>{first}</b>\nend\n\ndef InChild() do\n  <main>\n    <Child a={[]} />\n  </main>\nend\n",
    in_pipe: "def InPipe() do\n  a = Map.new([])\n\n  b =\n    a\n    |> Map.put(:c, 1)\n    |> Map.fetch!(:d) # HERE\n\n  <p>{b}</p>\nend\n"
  ]

  setup do
    DevApp.reset()
    on_exit(&DevApp.reset/0)
    pages = Map.new(@pages, fn {name, page} -> {"ui/pages/#{name}.lynx", @before |> String.replace("Row", "Row#{Macro.camelize("#{name}")}") |> Kernel.<>(String.replace(page, "<Row ", "<Row#{Macro.camelize("#{name}")} ")) |> String.replace("total(", "total_#{name}(")} end)
    {:ok, dir: DevApp.folder(Map.put(pages, "lyn.json", ~s({"sources": {"ui": "Lines.Ui"}})))}
  end

  defp here(dir, name) do
    dir |> Path.join("ui/pages/#{name}.lynx") |> File.read!() |> String.split("\n") |> Enum.find_index(&(&1 =~ "# HERE")) |> Kernel.+(1)
  end

  # What the JSON, the page and the terminal say: file and line
  defp told(app, name) do
    path = "/" <> String.replace("#{name}", "_", "-")
    me = self()

    terminal =
      capture_io(:stderr, fn ->
        ask = fn accept -> App.handle(app, Request.new(uri: path, raw_peer: "127.0.0.1", headers: %{"host" => "localhost", "accept" => accept})) end
        send(me, {:told, ask.("application/json"), ask.("text/html")})
      end)

    receive do: ({:told, json, page} -> {json, page, terminal})
  end

  defp check(dir) do
    app = DevApp.hot(dir)

    for {name, _} <- @pages do
      {json, page, terminal} = told(app, name)
      assert json.status == 500, "#{name}: #{json.status} #{json.body}"
      json = JSON.decode!(json.body)
      line = here(dir, name)
      assert {name, "#{name}.lynx", line} == {name, Path.basename(json["file"]), json["line"]}
      assert page.body =~ ~r/#{name}\.lynx:#{line}\b/, "#{name}: the page"
      assert page.body =~ ~r/class="hl">.*# HERE/, "#{name}: the marked line"
      assert terminal =~ ~r/#{name}\.lynx:#{line}\b/, "#{name}: #{terminal}"
    end
  end

  test "in a component, after components, and after markup of several lines", %{dir: dir} do
    check(dir)
  end

  test "in a project that is reached through a link, with a cache that is one too", %{dir: dir} do
    links = DevApp.folder()
    cache = Path.join(links, "real cache")
    File.mkdir_p!(cache)
    File.ln_s!(cache, Path.join(dir, ".lyn-cache"))
    File.ln_s!(dir, Path.join(links, "app"))
    check(Path.join(links, "app"))
    File.cd!(dir, fn -> DevApp.reset(); check(Path.join(links, "app")) end)
    # From what is compiled already
    Project.freeze(Project.from_dir(Path.join(links, "app")))
    check(Path.join(links, "app"))
  end
end
