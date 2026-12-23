defmodule Lyn.MixProject do
  use Mix.Project

  @version "0.4.2"

  def project do
    [
      app: :lyn,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      test_ignore_filters: [~r"^test/fixtures/"],
      # `mix test --cover` (CI) fails when the line coverage of lib/ is under this
      test_coverage: [summary: [threshold: 72]],
      compilers: [:lyn_sqlite] ++ Mix.compilers(),
      deps: deps(),
      aliases: aliases(),
      description:
        "Zero-dependency full-stack Elixir web framework with JSX-in-Elixir (.lynx) components, reactive islands, direct server RPC, realtime live(), durable queues, cron scheduler, storage, mailer, OAuth 2.0 PKCE, ORM, Granular RBAC, Admin Console, LSP 3.17, and Lyn Studio.",
      package: [
        licenses: ["MIT"],
        links: %{
          "Website" => "https://lynjsx.com/elixir",
          "GitHub" => "https://github.com/lynjsx/lyn-elixir"
        }
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto, :ssl, :public_key, :inets, :eex],
      mod: {Lyn.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    []
  end

  defp aliases do
    [
      lyn: ["run -e 'Lyn.Cli.Application.main(System.argv())' --"]
    ]
  end
end

defmodule Mix.Tasks.Compile.LynSqlite do
  @moduledoc false
  use Mix.Task.Compiler

  @impl true
  def run(_args) do
    root = File.cwd!()
    c_src = Path.join(root, "c_src/lyn_sqlite_port.c")
    priv_dir = Path.join(root, "priv")
    out = Path.join(priv_dir, "lyn_sqlite_port")

    if File.exists?(c_src) do
      File.mkdir_p!(priv_dir)

      needs_build =
        not File.exists?(out) or
          File.stat!(c_src).mtime > File.stat!(out).mtime

      if needs_build do
        cc = System.find_executable("cc") || System.find_executable("clang") || System.find_executable("gcc")

        if cc do
          {output, status} =
            System.cmd(cc, ["-O2", "-Wall", "-Wextra", "-o", out, c_src, "-lsqlite3"],
              stderr_to_stdout: true
            )

          if status != 0 do
            Mix.shell().error("Failed to compile lyn_sqlite_port:\n#{output}")
            {:error, []}
          else
            {:ok, []}
          end
        else
          Mix.shell().info("No C compiler found; skipping priv/lyn_sqlite_port build")
          {:noop, []}
        end
      else
        {:noop, []}
      end
    else
      {:noop, []}
    end
  end
end
