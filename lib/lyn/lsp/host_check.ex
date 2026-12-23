defmodule Lyn.Lsp.HostCheck do
  @moduledoc """
  What the Elixir compiler says about the code a `.lynx` file compiles to, at the lines of the file: variables and
  functions that don't exist, calls of modules that don't exist, and the compiler's other errors and warnings.
  `lynx lsp` runs it after Lyn's own compiler (which parses the file with `Code.string_to_quoted`) found nothing.

  The file is compiled with the text the editor has. The other files of its app are compiled and loaded first (again when
  they change on disk), so that what the file uses of them is there. As in `lynx check`, modules of the app's own `.ex`
  files aren't loaded (their bootstrap file does that), so what the compiler says about them is left out.

  As a process (`start_link/2`) it is the language server's only writer: it publishes Lyn's diagnostics at once and the
  compiler's when a check is done, in the background, one check at a time and `:delay` after the last change.
  """
  use GenServer

  alias Lyn.Compiler.FileCompiler
  alias Lyn.Project

  @timeout 30_000

  # --- the check ------------------------------------------------------------------------------------------------------

  @doc """
  The compiler's findings for the `.lynx` file at `path` with the text `text`, as LSP diagnostics, and the new `loaded`
  (what was loaded of the other files of its app, to pass to the next call). Empty when Lyn's compiler rejects the file.
  """
  def diagnostics(path, text, loaded \\ %{}) do
    Code.compiler_options(ignore_module_conflict: true)
    path = Path.expand(path)
    root = app_root(path)
    proj = if root, do: Project.from_dir(root)
    loaded = if proj, do: load_others(proj, path, loaded), else: loaded
    namespace = if proj, do: Project.namespace_for_file(proj, path), else: "App.Ui"

    case compile(text, path, namespace) do
      nil -> {[], loaded}
      unit -> {findings(unit, text, if(proj, do: Project.modules_elsewhere(proj), else: :any)), loaded}
    end
  end

  defp compile(text, path, namespace) do
    FileCompiler.compile_source(text, file: path, namespace: namespace)
  rescue
    _ -> nil
  end

  @doc "The folder with the `lyn.json` of the app that `path` is in, if it is in one."
  def app_root(path) do
    path
    |> Path.expand()
    |> Path.dirname()
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.take(12)
    |> Enum.uniq()
    |> Enum.find(&File.regular?(Path.join(&1, "lyn.json")))
  end

  # Compiles and loads the app's other files that are new or changed since, and forgets those that are gone
  defp load_others(proj, path, loaded) do
    files = Project.source_files(proj) |> Enum.map(&Path.expand/1) |> Enum.reject(&(&1 == path))

    Map.new(files, fn file ->
      sig = case File.stat(file) do {:ok, st} -> {st.mtime, st.size}; _ -> nil end

      if sig != nil and loaded[file] != sig do
        with {:ok, source} <- File.read(file),
             %{} = unit <- compile(source, file, Project.namespace_for_file(proj, file)) do
          quietly(fn -> Code.compile_string(unit.elixir_code, file) end)
        end
      end

      {file, sig}
    end)
  end

  defp quietly(fun) do
    Code.with_diagnostics(fn ->
      try do
        fun.()
      rescue
        _ -> :error
      end
    end)
  end

  defp findings(unit, text, elsewhere) do
    {result, diagnostics} = quietly(fn -> Code.compile_string(unit.elixir_code, unit.file) && :ok end)
    lines = String.split(text, "\n")

    found =
      for %{severity: severity, message: message, position: position} = d <- diagnostics,
          severity in [:error, :warning],
          Map.get(d, :file) in [nil, unit.file],
          not Project.about_module_elsewhere?(message, elsewhere),
          line = if(is_tuple(position), do: elem(position, 0), else: position),
          is_integer(line) and line >= 1 and line <= length(lines),
          do: diagnostic(Enum.at(lines, line - 1), line, severity, message)

    # (an error raised without a diagnostic doesn't say where it is: Lyn's compiler reports what it can)
    _ = result
    Enum.uniq(found)
  end

  defp diagnostic(source_line, line, severity, message) do
    # (the first paragraph, unless it says that what follows is the point; hints are left out)
    [first | _] = paragraphs = message |> String.trim() |> String.split("\n\n")
    message = if String.ends_with?(first, ":"), do: paragraphs |> Enum.reject(&String.starts_with?(&1, "hint:")) |> Enum.join("\n\n"), else: first
    {start, finish} = columns(source_line, message)

    %{
      "range" => %{
        "start" => %{"line" => line - 1, "character" => start},
        "end" => %{"line" => line - 1, "character" => finish}
      },
      "severity" => if(severity == :error, do: 1, else: 2),
      "source" => "elixir",
      "message" => message
    }
  end

  # The compiler says only the line (it reads the code Lyn made of the file): the name the message is about, if it is on
  # the line, else the line without its indentation. In UTF-16 units, as editors count.
  defp columns(line, message) do
    name =
      Enum.find_value(
        [~r/variable "([^"]+)"/, ~r/function ([^\s\/]+)\/\d/, ~r/([\w.]+\.[\w?!]+)\/\d+ is undefined/, ~r/module ([\w.]+)/],
        &match(&1, message)
      )

    at =
      if name do
        case Regex.run(~r/(?<![\w.])#{Regex.escape(name)}(?![\w?!])/, line, return: :index) do
          [{start, length}] -> {start, start + length}
          _ -> nil
        end
      end

    {start, finish} =
      at ||
        (
          indent = byte_size(line) - byte_size(String.trim_leading(line))
          {indent, max(byte_size(String.trim_trailing(line)), indent + 1)}
        )

    {utf16(line, start), utf16(line, finish)}
  end

  defp match(regex, message) do
    case Regex.run(regex, message) do
      [_, name] -> name
      _ -> nil
    end
  end

  defp utf16(line, bytes) do
    line
    |> binary_part(0, min(bytes, byte_size(line)))
    |> String.to_charlist()
    |> Enum.reduce(0, fn c, n -> if c > 0xFFFF, do: n + 2, else: n + 1 end)
  rescue
    _ -> bytes
  end

  # --- the process ----------------------------------------------------------------------------------------------------

  @doc """
  Starts the process that writes the server's messages with `write` (a function of a message map) and checks open files.
  Options: `:delay` after a change, in milliseconds (600), and `:timeout` of a check (30 s).
  """
  def start_link(write, opts \\ []), do: GenServer.start_link(__MODULE__, {write, opts})

  @doc "Writes a message (in order with the diagnostics)."
  def write(pid, message), do: GenServer.cast(pid, {:write, message})

  @doc "A new text of `uri`, with Lyn's diagnostics for it: published now, and checked `delay` later when there are none."
  def changed(pid, uri, text, lyn_diagnostics, delay \\ nil), do: GenServer.cast(pid, {:doc, uri, text, lyn_diagnostics, delay})

  @doc "The file was closed."
  def closed(pid, uri), do: GenServer.cast(pid, {:close, uri})

  @doc "Waits until everything sent before is written, and no check is waiting or running (for tests and `exit`)."
  def flush(pid, timeout \\ 60_000), do: wait(pid, System.monotonic_time(:millisecond) + timeout)

  defp wait(pid, deadline) do
    if GenServer.call(pid, :busy?, 60_000) and System.monotonic_time(:millisecond) < deadline do
      Process.sleep(20)
      wait(pid, deadline)
    else
      :ok
    end
  end

  @impl true
  def init({write, opts}) do
    {:ok,
     %{
       write: write,
       delay: Keyword.get(opts, :delay, 600),
       timeout: Keyword.get(opts, :timeout, @timeout),
       docs: %{},
       queue: [],
       running: nil,
       loaded: %{}
     }}
  end

  @impl true
  def handle_cast({:write, message}, st) do
    st.write.(message)
    {:noreply, st}
  end

  def handle_cast({:doc, uri, text, lyn, delay}, st) do
    old = Map.get(st.docs, uri, %{gen: 0, host: [], timer: nil})
    if old.timer, do: Process.cancel_timer(old.timer)
    gen = old.gen + 1
    checked? = lyn == [] and String.starts_with?(uri, "file:")
    host = if checked?, do: old.host, else: []
    # (what the compiler said last, until it has looked at the new text)
    publish(st, uri, lyn ++ host)
    timer = if checked?, do: Process.send_after(self(), {:due, uri, gen}, delay || st.delay)
    {:noreply, put_in(st.docs[uri], %{gen: gen, text: text, host: host, timer: timer})}
  end

  def handle_cast({:close, uri}, st) do
    case st.docs[uri] do
      %{timer: t} when t != nil -> Process.cancel_timer(t)
      _ -> :ok
    end

    publish(st, uri, [])
    {:noreply, %{st | docs: Map.delete(st.docs, uri), queue: List.delete(st.queue, uri)}}
  end

  @impl true
  def handle_call(:busy?, _from, st) do
    {:reply, st.running != nil or st.queue != [] or Enum.any?(st.docs, fn {_, d} -> d.timer != nil end), st}
  end

  @impl true
  def handle_info({:due, uri, gen}, st) do
    case st.docs[uri] do
      %{gen: ^gen} -> {:noreply, start_next(%{st | docs: put_in(st.docs, [uri, :timer], nil), queue: Enum.uniq(st.queue ++ [uri])})}
      _ -> {:noreply, st}
    end
  end

  def handle_info({ref, {found, loaded}}, %{running: {ref, uri, gen, _task, killer}} = st) do
    Process.demonitor(ref, [:flush])
    Process.cancel_timer(killer)
    st = %{st | running: nil, loaded: loaded}

    st =
      case st.docs[uri] do
        # (a newer text waits for its own check)
        %{gen: ^gen, host: host} when host != found ->
          publish(st, uri, found)
          put_in(st.docs[uri].host, found)

        _ ->
          st
      end

    {:noreply, start_next(st)}
  end

  def handle_info({:kill, ref}, %{running: {ref, uri, _gen, task, _}} = st) do
    stop(task)
    IO.puts(:stderr, "lynx lsp: the Elixir compiler took longer than #{div(st.timeout, 1000)}s for #{uri}")
    {:noreply, st}
  end

  def handle_info({:DOWN, ref, :process, _, reason}, %{running: {ref, uri, _, _, killer}} = st) do
    Process.cancel_timer(killer)
    if reason != :killed, do: IO.puts(:stderr, "lynx lsp: checking #{uri} with the Elixir compiler failed: #{inspect(reason)}")
    # What was loaded is not known now: load the other files again
    {:noreply, start_next(%{st | running: nil, loaded: %{}})}
  end

  def handle_info(_, st), do: {:noreply, st}

  # Elixir compiles a module in a process of its own, which goes on when only the one that waits for it ends: with gigabytes,
  # and every module that is loaded meanwhile waits for it
  defp stop(pid) do
    Process.exit(pid, :kill)
    for child <- Process.list(), Process.info(child, :parent) == {:parent, pid}, do: stop(child)
  end

  defp start_next(%{running: nil, queue: [uri | rest]} = st) do
    case st.docs[uri] do
      %{gen: gen, text: text} ->
        loaded = st.loaded
        path = Lyn.Lsp.Analyzer.uri_to_path(uri)

        # In a process of its own, whose output (of macros, at compile time) doesn't go to the editor
        %Task{ref: ref, pid: pid} =
          Task.Supervisor.async_nolink(task_supervisor(), fn ->
            {:ok, sink} = StringIO.open("")
            Process.group_leader(self(), sink)
            diagnostics(path, text, loaded)
          end)

        killer = Process.send_after(self(), {:kill, ref}, st.timeout)
        %{st | running: {ref, uri, gen, pid, killer}, queue: rest}

      nil ->
        start_next(%{st | queue: rest})
    end
  end

  defp start_next(st), do: st

  defp task_supervisor do
    case Process.whereis(Lyn.Lsp.HostCheck.Tasks) do
      nil ->
        {:ok, pid} = Task.Supervisor.start_link(name: Lyn.Lsp.HostCheck.Tasks)
        Process.unlink(pid)
        pid

      pid ->
        pid
    end
  end

  defp publish(st, uri, diagnostics) do
    st.write.(%{"jsonrpc" => "2.0", "method" => "textDocument/publishDiagnostics", "params" => %{"uri" => uri, "diagnostics" => diagnostics}})
  end
end
