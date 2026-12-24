defmodule Lyn.CliFoldersTest do
  @moduledoc "Commands that are started from another folder than the app's."
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lyn.{Db, State, Storage}
  alias Lyn.Cli.Application, as: Cli

  setup do
    State.reset_all()
    base = Path.join(System.tmp_dir!(), "lyn_cli_#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    caller = System.get_env("LYN_CALLER_CWD")
    System.put_env("LYN_CALLER_CWD", base)

    on_exit(fn ->
      if caller, do: System.put_env("LYN_CALLER_CWD", caller), else: System.delete_env("LYN_CALLER_CWD")
      Db.reset()
      State.reset_all()
      File.rm_rf!(base)
    end)

    {:ok, base: base}
  end

  defp run(argv) do
    me = self()
    errors = capture_io(:stderr, fn -> send(me, {:out, capture_io(fn -> send(me, {:code, Cli.run(argv)}) end)}) end)
    assert_received {:code, code}
    assert_received {:out, out}
    {code, out, errors}
  end

  test "a new app keeps its database in its own folder", %{base: base} do
    for preset <- ["default", "api", "saas"] do
      Db.reset()
      State.reset_all()
      assert {0, _, _} = run(["new", preset, "--#{preset}"] |> Enum.reject(&(&1 == "--default")))
      assert {0, out, _} = File.cd!(base, fn -> run(["migrate:status", preset]) end)
      assert out =~ "pending"
      assert Path.wildcard(Path.join(base, "#{preset}/database/*.sqlite")) != []
      refute File.exists?(Path.join(base, "database"))
    end
  end

  test "so does storage without any settings", %{base: base} do
    run(["new", "shop", "--minimal"])
    run(["list", "shop"])
    Storage.put("a.txt", "x")
    assert File.read!(Path.join(base, "shop/storage/a.txt")) == "x"
  end

  test "absolute paths and databases in memory stay what they are", %{base: base} do
    run(["new", "shop"])
    run(["list", "shop"])
    Db.connect("sqlite:" <> Path.join(base, "own.sqlite"), name: "own")
    Db.statement("CREATE TABLE a (b)", [], "own")
    assert File.exists?(Path.join(base, "own.sqlite"))
    Db.connect("sqlite::memory:", name: "mem")
    assert Db.select_one("SELECT 1 AS n", [], "mem") == %{"n" => 1}
  end

  test "a folder or file that isn't there is said to be missing" do
    for command <- ["serve", "check", "list", "cache", "migrate", "queue:work"] do
      assert {1, _, errors} = run([command, "nowhere"])
      assert errors =~ ~r/There is no .*\/nowhere/
    end

    assert {1, _, errors} = run(["serve", "app.lynx"])
    assert errors =~ "There is no "
  end

  test "a port that is taken is said to be taken" do
    {:ok, server} = Lyn.Http.Server.start(fn _ -> Lyn.Http.Response.text("x") end, port: 0)
    on_exit(fn -> Lyn.Http.Server.stop(server) end)
    assert {:error, :eaddrinuse} = Lyn.Http.Server.start(fn _ -> Lyn.Http.Response.text("x") end, port: server.port)
    run(["new", "shop", "--minimal"])
    assert {1, _, errors} = run(["serve", "shop", "--port=#{server.port}"])
    assert errors =~ "Port #{server.port} is in use"
  end
end
