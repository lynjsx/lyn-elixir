defmodule Lyn.DevServerTest do
  @moduledoc "What only happens under `lynx serve`: recording requests, and files that come and go."
  use ExUnit.Case, async: false

  alias Lyn.{Db, Project, State}
  alias Lyn.Dev.Profiler
  alias Lyn.Http.{App, UploadedFile}
  alias Lyn.Testing.{AppTester, TestResponse}

  @png <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, 0, 255, 254>>

  setup do
    State.reset_all()
    dir = Path.join(System.tmp_dir!(), "lyn_dev_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "DevTest.Ui"}}))

    on_exit(fn ->
      Db.reset()
      State.reset_all()
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  defp write(dir, path, code) do
    File.mkdir_p!(Path.dirname(Path.join(dir, path)))
    File.write!(Path.join(dir, path), code)
  end

  defp hot(dir), do: dir |> Project.from_dir() |> App.new() |> App.hot()

  describe "the profiler" do
    test "records an image that is uploaded, downloaded and stored", %{dir: dir} do
      Db.connect("sqlite::memory:")
      Db.statement("CREATE TABLE files (bytes BLOB)")

      write(dir, "ui/files.lynx", """
      @route "/api/files", method: :post
      def save_file(file :: UploadedFile, title :: string) do
        Db.statement("INSERT INTO files VALUES (?)", [{:blob, UploadedFile.contents(file)}])
        Response.make(UploadedFile.contents(file), "image/png", 200, %{"X-Title" => title})
      end
      """)

      app = hot(dir)
      file = UploadedFile.fake("cat.png", @png, "image/png")

      response = app |> AppTester.new() |> AppTester.post_multipart("/api/files", %{"title" => "Cat", "password" => "hunter2"}, %{"file" => file})
      assert TestResponse.status(response) == 200
      assert TestResponse.body(response) == @png

      # A file and nothing else
      assert app |> AppTester.new() |> AppTester.post_multipart("/api/files", %{}, %{"file" => file}) |> TestResponse.status() == 400

      [second, first] = Profiler.entries(app.profiler)
      # (the page of the Studio shows what is in "body")
      assert first["params"]["body"]["file"] == ["cat.png (image/png, #{byte_size(@png)} bytes)"]
      assert second["params"]["body"] == %{"file" => first["params"]["body"]["file"]}
      assert first["params"]["body"]["title"] == "Cat"
      refute inspect(first) =~ "hunter2"
      assert Enum.any?(first["queries"], &(&1["bindings"] == ["(#{byte_size(@png)} bytes)"]))
    end

    test "records bodies, queries and headers that aren't text", %{dir: dir} do
      write(dir, "ui/raw.lynx", """
      @route "/api/raw", method: :post
      def raw(request :: Request) do
        Response.make(request.body, "application/octet-stream")
      end
      """)

      app = hot(dir)
      client = AppTester.new(app) |> AppTester.with_header("x-odd", <<"a", 255>>)
      response = AppTester.post(client, "/api/raw?q=%FF", @png, %{"content-type" => "application/octet-stream"})
      assert TestResponse.body(response) == @png
      assert [%{"params" => %{"body" => "(11 bytes)"}}] = Profiler.entries(app.profiler)
    end
  end

  describe "files that are moved, renamed and deleted while the server runs" do
    defp see(app, path), do: AppTester.get(AppTester.new(app), path) |> TestResponse.body()

    test "a component that moved to another folder is found there, and only there", %{dir: dir} do
      write(dir, "ui/pages/index.lynx", "def Index() do\n  <main><Card /></main>\nend\n")
      write(dir, "ui/parts/card.lynx", "def Card() do\n  <b>first</b>\nend\n\ndef card_data() do\n  1\nend\n\ndef CardButton() do\n  <i onClick={fn -> card_data() end}>x</i>\nend\n")
      app = hot(dir)
      assert see(app, "/") =~ "<b>first</b>"

      File.mkdir_p!(Path.join(dir, "ui/shop"))
      File.rename!(Path.join(dir, "ui/parts/card.lynx"), Path.join(dir, "ui/shop/card.lynx"))
      assert see(app, "/") =~ "<b>first</b>"
      client = AppTester.new(app)
      assert client |> AppTester.rpc("DevTest.Ui.Shop.card_data") |> TestResponse.status() == 200
      assert client |> AppTester.rpc("DevTest.Ui.Parts.card_data") |> TestResponse.status() == 404
      assert client |> AppTester.rpc("DevTest.Ui.Parts.CardLynx.card_data") |> TestResponse.status() == 404
    end

    test "a function taken out of a file can't be called any more", %{dir: dir} do
      write(dir, "ui/pages/index.lynx", "def Index() do\n  <p onClick={fn -> open_door() end}>x</p>\nend\n\ndef open_door() do\n  1\nend\n")
      app = hot(dir)
      assert app |> AppTester.new() |> AppTester.rpc("DevTest.Ui.Pages.open_door") |> TestResponse.status() == 200
      write(dir, "ui/pages/index.lynx", "def Index() do\n  <p>y</p>\nend\n")
      assert see(app, "/") =~ "<p>y</p>"
      assert app |> AppTester.new() |> AppTester.rpc("DevTest.Ui.Pages.open_door") |> TestResponse.status() == 404
    end

    test "a file that lacks something of another one is tried again when that comes", %{dir: dir} do
      write(dir, "ui/pages/index.lynx", "import DevTest.Ui.Lib.ToolsLynx\n\ndef Index() do\n  <p>{shout(\"hi\")}</p>\nend\n")
      app = hot(dir)
      ExUnit.CaptureIO.capture_io(:stderr, fn -> assert see(app, "/") =~ "Lyn Dev Error" end)
      write(dir, "ui/lib/tools.lynx", "def shout(text) do\n  String.upcase(text)\nend\n")
      assert see(app, "/") =~ "<p>HI</p>"
    end

    test "a file with a mistake in it keeps what it had until it is right again", %{dir: dir} do
      write(dir, "ui/pages/index.lynx", "def Index() do\n  <main><Card /></main>\nend\n")
      write(dir, "ui/parts/card.lynx", "def Card() do\n  <b>first</b>\nend\n")
      app = hot(dir)
      see(app, "/")
      write(dir, "ui/parts/card.lynx", "def Card() do\n  <b>{missing}</b>\nend\n")

      log =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          assert see(app, "/") =~ "undefined variable &quot;missing&quot;"
          assert see(app, "/") =~ "undefined variable"
        end)

      # Compiled once, not at every request: the compiler says it once, and each request says why it has no page
      assert length(String.split(log, "error: undefined variable \"missing\"")) == 2
      assert length(String.split(log, "[lyn] GET /: ")) == 3
      # Without the development tools, visitors get the last version that worked
      ExUnit.CaptureIO.capture_io(:stderr, fn -> assert see(%{app | hmr: nil}, "/") =~ "<b>first</b>" end)
      write(dir, "ui/parts/card.lynx", "def Card() do\n  <b>second one</b>\nend\n")
      assert see(app, "/") =~ "second one"
    end
  end
end
