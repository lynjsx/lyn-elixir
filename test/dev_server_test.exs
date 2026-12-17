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
      assert first["params"]["files"] == [%{"field" => "file", "name" => "cat.png", "size" => byte_size(@png), "type" => "image/png"}]
      assert second["params"]["files"] == first["params"]["files"]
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
end
