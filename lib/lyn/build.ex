defmodule Lyn.Build do
  @moduledoc """
  What `lynx build` makes of a project: one folder that runs without Elixir on the server.

      dist/
        start           starts the server in production: `lynx start`
        bin/lynx        the other commands, for `migrate` or `queue:work` on the server
        app/            the project, without secrets, databases and uploads
        compiled.etf    its `.lynx` files, compiled
        erts-*, lib/, releases/   Erlang, Elixir and Lyn (a Mix release)
        priv/, runtime/           the SQLite program and the browser scripts

  The folder runs on the system and processor it was made on.
  """

  alias Lyn.Compiler.{CompileError, FileCompiler}
  alias Lyn.{Project, State}

  @manifest "lynx-build.json"
  @left_out_dirs ~w(node_modules _build deps)
  @left_out_at_top ~w(storage test tests tmp)
  @left_out_files ~r/(\.(pem|key|p12|pfx|db|log)|\.db-\w+|\.sqlite3?(-\w+)?|\Aerl_crash\.dump)\z/i

  @doc "Makes the folder. Returns `%{files: n, left_out: [paths]}`, or raises a RuntimeError that says what is wrong."
  def make(%Project{} = proj, out, opts \\ []) do
    out = Path.expand(out)
    package = package_root()
    refuse_place!(proj, out)

    if Keyword.get(opts, :boot, false), do: Project.run_bootstrap(proj)

    with %{problems: [_ | _] = problems} <- Project.check(proj, names: true) do
      raise RuntimeError, nothing_built(Enum.map(problems, &"#{Path.relative_to(&1.file, proj.root)}:#{&1.line}: #{&1.message}"))
    end

    compiled = compile(proj)
    release_with = System.find_executable("mix") || raise(RuntimeError, "`mix` isn't in the PATH. `lynx build` needs it")

    remove_last_build(out)
    File.mkdir_p!(out)
    kept = files_in(out)

    {output, status} =
      System.cmd(release_with, ["release", "--overwrite", "--path", out],
        cd: package,
        env: [{"MIX_ENV", "prod"}],
        stderr_to_stdout: true
      )

    if status != 0, do: raise(RuntimeError, "mix release failed:\n#{output}")

    # Its own start script would open Erlang's network port, guarded by this cookie
    File.rm!(Path.join(out, "bin/lyn"))
    File.rm(Path.join(out, "bin/lyn.bat"))
    File.rm!(Path.join(out, "releases/COOKIE"))

    File.mkdir_p!(Path.join(out, "runtime"))
    File.cp_r!(Path.join(package, "runtime/dist"), Path.join(out, "runtime/dist"))
    File.mkdir_p!(Path.join(out, "priv"))
    File.cp!(Path.join(package, "priv/lyn_sqlite_port"), Path.join(out, "priv/lyn_sqlite_port"))

    left_out = copy_app(proj, out)
    File.write!(Path.join(out, "compiled.etf"), :erlang.term_to_binary(compiled, [:compressed]))
    script(out, "bin/lynx", lynx_script())
    script(out, "start", start_script())

    files = files_in(out) -- kept
    File.write!(Path.join(out, @manifest), JSON.encode!(%{"lyn" => Lyn.version(), "files" => [@manifest | files]}))
    %{files: length(compiled.files), left_out: left_out}
  end

  # --- The compiled files ----------------------------------------------------------------------------------------------

  @doc "What `lynx build` compiled, for a project that runs from such a folder: `%{path => entry}`, or `%{}`."
  def compiled(%Project{root: root}) do
    with path when is_binary(path) and path != "" <- System.get_env("LYN_COMPILED"),
         # (next to the app's folder: where the app writes nothing)
         true <- Path.dirname(Path.expand(path)) == Path.dirname(root),
         {:ok, data} <- File.read(path),
         %{made_with: made_with, root: from, files: files} <- :erlang.binary_to_term(data),
         true <- made_with == made_with() do
      Map.new(files, fn entry -> {Path.join(root, entry.path), %{entry | unit: moved(entry.unit, from, root)}} end)
    else
      _ -> %{}
    end
  end

  def digest(source), do: :crypto.hash(:sha256, source)

  defp made_with, do: {Lyn.version(), System.version(), System.otp_release()}

  defp compile(proj) do
    State.put_global(:project, :root, proj.root)

    {entries, problems} =
      Enum.reduce(Project.source_files(proj), {[], []}, fn file, {entries, problems} ->
        try do
          {[compile_file(proj, file) | entries], problems}
        rescue
          e in CompileError -> {entries, ["#{Path.relative_to(file, proj.root)}:#{e.line}: #{e.message}" | problems]}
          e -> {entries, ["#{Path.relative_to(file, proj.root)}: #{Exception.message(e)}" | problems]}
        end
      end)

    if problems != [], do: raise(RuntimeError, nothing_built(Enum.reverse(problems)))

    %{made_with: made_with(), root: proj.root, files: Enum.reverse(entries)}
  end

  defp nothing_built(problems) do
    "Nothing was built, because of:\n  #{Enum.join(problems, "\n  ")}\n" <>
      "(A module of the app that a file needs while it is compiled, for a struct or a macro, is there with --boot: that runs the bootstrap file first)"
  end

  defp compile_file(proj, file) do
    source = File.read!(file)
    path = Path.relative_to(file, proj.root)
    unit = FileCompiler.compile_source(source, file: file, namespace: Project.namespace_for_file(proj, file))
    # The folder has another name on the server
    here = "Lyn.Project.expand_path(#{inspect(path)})"

    code =
      unit.elixir_code
      |> String.replace("file: #{inspect(file)}", "file: #{here}")
      |> String.replace("(__MODULE__, #{inspect(file)},", "(__MODULE__, #{here},")

    modules = FileCompiler.load_compiled!(%{unit | elixir_code: code, file: path}, &Project.loaded_later?(proj, &1))
    %{path: path, digest: digest(source), unit: %{unit | elixir_code: ""}, modules: modules}
  end

  defp moved(text, from, to) when is_binary(text), do: if(String.starts_with?(text, from <> "/"), do: to <> String.replace_prefix(text, from, ""), else: text)
  defp moved(list, from, to) when is_list(list), do: Enum.map(list, &moved(&1, from, to))
  defp moved(%module{} = struct, from, to), do: struct(module, struct |> Map.from_struct() |> moved(from, to))
  defp moved(map, from, to) when is_map(map), do: Map.new(map, fn {k, v} -> {k, moved(v, from, to)} end)
  defp moved(other, _from, _to), do: other

  # --- The app's folder ------------------------------------------------------------------------------------------------

  defp copy_app(proj, out) do
    skip = [out, proj.cache_dir]
    copy(proj.root, Path.join(out, "app"), proj.root, skip, true) |> Enum.map(&Path.relative_to(&1, proj.root)) |> Enum.sort()
  end

  defp copy(from, to, root, skip, top?) do
    File.mkdir_p!(to)

    Enum.flat_map(File.ls!(from), fn name ->
      path = Path.join(from, name)

      cond do
        path in skip or (String.starts_with?(name, ".") and name != ".well-known") or name in @left_out_dirs -> secret(name, path)
        top? and name in @left_out_at_top -> []
        name =~ @left_out_files -> [path]
        true -> copy_one(File.lstat!(path).type, path, Path.join(to, name), root, skip)
      end
    end)
  end

  # Named in the output, as the app may count on it
  defp secret(".env" <> _ = name, path) when name != ".env.example", do: [path]
  defp secret(_name, _path), do: []

  defp copy_one(:directory, path, to, root, skip), do: copy(path, to, root, skip, false)

  defp copy_one(:regular, path, to, _root, _skip) do
    File.cp!(path, to)
    []
  end

  # A link may lead to anything on this computer
  defp copy_one(_link, path, _to, _root, _skip), do: [path]

  # --- The folder it goes to -------------------------------------------------------------------------------------------

  defp refuse_place!(proj, out) do
    if out == proj.root or String.starts_with?(proj.root <> "/", out <> "/") do
      raise RuntimeError, "#{out} holds the project itself. Choose another folder with --out"
    end

    if File.dir?(out) and File.ls!(out) != [] and not File.regular?(Path.join(out, @manifest)) do
      raise RuntimeError, "#{out} isn't empty, and `lynx build` didn't make it. Choose another folder with --out"
    end
  end

  # Only what the last build put there: a database that came since stays
  defp remove_last_build(out) do
    with {:ok, text} <- File.read(Path.join(out, @manifest)),
         {:ok, %{"files" => files}} when is_list(files) <- JSON.decode(text) do
      paths = for file <- files, is_binary(file), {:ok, safe} <- [Path.safe_relative(file, out)], do: safe
      for path <- paths, do: File.rm(Path.join(out, path))

      paths
      |> Enum.flat_map(&parents/1)
      |> Enum.uniq()
      |> Enum.sort_by(&byte_size/1, :desc)
      # (refuses when something is left in it)
      |> Enum.each(&File.rmdir(Path.join(out, &1)))
    end

    :ok
  end

  defp parents(path) do
    case Path.dirname(path) do
      "." -> []
      dir -> [dir | parents(dir)]
    end
  end

  defp files_in(dir, below \\ "") do
    Enum.flat_map(File.ls!(Path.join(dir, below)), fn name ->
      path = Path.join(below, name)
      if File.lstat!(Path.join(dir, path)).type == :directory, do: files_in(dir, path), else: [path]
    end)
  end

  defp package_root do
    root = System.get_env("LYN_PACKAGE_ROOT") || Path.expand("../..", __DIR__)

    if not File.regular?(Path.join(root, "mix.exs")) do
      raise RuntimeError, "`lynx build` needs Lyn's own folder, with its sources. Run it where you develop"
    end

    root
  end

  defp script(out, name, text) do
    path = Path.join(out, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    File.chmod!(path, 0o755)
  end

  defp find_self do
    """
    #!/bin/sh
    # Made by `lynx build`
    set -e
    self="$0"
    while [ -h "$self" ]; do
      link="$(readlink "$self")"
      case "$link" in /*) self="$link" ;; *) self="$(dirname "$self")/$link" ;; esac
    done
    """
  end

  defp start_script do
    find_self() <> ~S"""
    exec "$(dirname "$self")/bin/lynx" start "$@"
    """
  end

  defp lynx_script do
    find_self() <> ~S"""
    root="$(CDPATH='' cd "$(dirname "$self")/.." && pwd -P)"
    version="$(cut -d' ' -f2 "$root/releases/start_erl.data")"
    export LYN_ENV="${LYN_ENV:-production}"
    # Erlang wants one, and a service often has none
    export HOME="${HOME:-$root}"
    export LYN_PACKAGE_ROOT="$root" LYN_COMPILED="$root/compiled.etf" LYN_CALLER_CWD="$root/app" LYN_LAUNCHER="$root/bin/lynx"
    # File names are UTF-8, also where no language is set, and Ctrl-C stops
    export ELIXIR_ERL_OPTIONS="+fnu +Bd ${ELIXIR_ERL_OPTIONS:-}"
    exec "$root/releases/$version/elixir" \
      --erl-config "$root/releases/$version/sys" \
      --boot "$root/releases/$version/start_clean" \
      --boot-var RELEASE_LIB "$root/lib" \
      --eval 'Application.ensure_all_started(:lyn); Lyn.Cli.Application.main(System.argv())' -- "$@"
    """
  end
end
