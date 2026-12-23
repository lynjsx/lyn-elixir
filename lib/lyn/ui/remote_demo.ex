defmodule Lyn.Ui.RemoteDemo do
  @moduledoc """
  Compiles and renders a component from a GitHub repository together with its demo, for Studio's Online Explorer.

  That is somebody else's code, so it never runs in the dev server, which holds the app's secrets, its database and its
  code. It runs in an Erlang of its own (`Lyn.Dev.Child`, started for this one page) that gets:

    * no code that runs while it is compiled (macros, `unquote`, `use`, computed attributes; `check_source/3` looks at the
      source before anything is expanded), and no functions but those that compute and those that build a page
      (`check_calls/1`, on the compiled code). What may be called is a list; the rest is refused before any of it runs: files,
      programs, connections, Erlang's distribution, native code, processes, messages, and every call whose module or function
      is a name that the code makes up while it runs. This holds on every system;
    * the system's sandbox on top of it: macOS's (`profile/3`), or on Linux Landlock and a filter of system calls
      (`c_src/lyn_sqlite_port.c`). No network, no program but Erlang itself, no file but Erlang's, Elixir's, Lyn's, the
      system's libraries and the demo's own source, and nothing written. On a system without one no demo runs;
    * a folder of its own, removed afterwards, as its home, its temporary and its current folder. It can only read there, and
      a file it wrote anywhere would have no room for a byte (`ulimit -f 0`): no library to load, nothing left behind. The page
      comes back through a pipe, after a mark that only this Erlang and the other one's own code know, never from a file;
    * only the environment variables in `@environment`: nothing from .env, no keys, no tokens;
    * a limit on its time, output and memory; the whole process group is killed when it goes over one;
    * one run at a time per demo.

  This isn't a container: the program runs as the same user, on the same system. So Studio asks before it runs code from a
  repository other than the default one, and the browser gets the page in a sandboxed frame (`headers/0`, and
  `<iframe sandbox="allow-scripts">`) with no access to Studio or the app.
  """

  alias Lyn.Compiler.{CompileError, FileCompiler}
  alias Lyn.Compiler.JsxAst.{Attribute, Element, Expr}
  alias Lyn.Db.SqlitePort
  alias Lyn.Dev.Child
  alias Lyn.Project.RealPath
  alias Lyn.Runtime.{BrowserFunctions, PageRenderer}

  # Milliseconds, and bytes of output
  @limits %{time: 10_000, output: 5_000_000}
  @environment ~w(LANG LC_ALL LC_CTYPE TZ LD_LIBRARY_PATH SYSTEMROOT)
  @mark "LYN_DEMO_MARK"
  @mac_sandbox "/usr/bin/sandbox-exec"
  # What Erlang's own programs read on Linux: libraries (also those of Nix and Guix), the time zone, the processors
  @linux_files ~w(/lib /lib64 /usr/lib /usr/lib64 /usr/local/lib /nix/store /gnu/store /etc/ld.so.cache /etc/ssl/openssl.cnf /etc/localtime
                  /usr/share/zoneinfo /dev/urandom /dev/random /proc/cpuinfo /sys/devices/system/cpu)
  # The exit code of `lyn_sqlite_port --confined` when the system has no sandbox
  @cant_confine 77

  @doc "For whatever a demo answers: an origin of its own, also when the address is opened by itself."
  def headers do
    %{
      "Cache-Control" => "no-store",
      "Content-Security-Policy" => "sandbox allow-scripts; frame-ancestors 'self'; form-action 'none'; base-uri 'none'",
      "Referrer-Policy" => "no-referrer",
      "X-Content-Type-Options" => "nosniff",
      "X-Frame-Options" => "SAMEORIGIN"
    }
  end

  @doc """
  The HTML page of a demo. Raises a `RuntimeError` with what is wrong, for Studio to show, when it can't be compiled or
  rendered, or goes over a limit.
  """
  def render(component, demo, title, limits \\ %{}) when is_binary(component) and is_binary(demo) do
    limits = Map.merge(@limits, Map.new(limits))
    lock = {{__MODULE__, :crypto.hash(:sha256, [component, 0, demo])}, self()}

    # (tries again after a random time, at most 8 seconds later than the one before)
    if not :global.set_lock(lock, [node()], 5), do: raise("This demo is still running. Try again in a moment.")

    try do
      dir = own_folder()

      try do
        File.write!(Path.join(dir, "component.lynx"), component)
        File.write!(Path.join(dir, "demo.lynx"), demo)
        File.write!(Path.join(dir, "title.txt"), String.replace_invalid(title))
        File.chmod!(dir, 0o500)
        run(dir, limits)
      after
        _ = File.chmod(dir, 0o700)
        File.rm_rf(dir)
      end
    after
      :global.del_lock(lock, [node()])
    end
  end

  # A new folder that only this user can read
  defp own_folder do
    dir = Path.join(System.tmp_dir!(), "lyn-demo-#{Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)}")
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    dir
  end

  defp run(dir, limits) do
    mark = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)
    {program, arguments} = command(:os.type(), dir, limits.time)
    options = [:binary, :exit_status, :stderr_to_stdout, :in, :use_stdio, :hide, args: arguments, cd: dir, env: Child.for_port(environment(dir, mark))]
    port = Port.open({:spawn_executable, program}, options)
    pid = with {:os_pid, pid} <- Port.info(port, :os_pid), do: pid

    try do
      case wait(port, System.monotonic_time(:millisecond) + limits.time, limits, []) do
        {:over, what} -> raise "The demo was stopped: it #{what}"
        {status, said} -> page(answer(said, mark, limits.output), status, said, dir, limits)
      end
    after
      # The program leads a process group of its own (Erlang starts it that way). What it left running goes too
      if is_integer(pid), do: :os.cmd(~c"kill -9 -#{pid} 2>/dev/null")
      if Port.info(port), do: Port.close(port)
      drop(port)
    end
  end

  defp page({:page, html}, _, _, _, _), do: html
  defp page({:error, why}, _, _, dir, _), do: raise("The demo doesn't work: #{tidy(why, dir)}")
  defp page(:too_long, _, _, _, limits), do: raise("The demo was stopped: it #{printed(limits)}")
  defp page(nil, @cant_confine, said, dir, _), do: raise(tidy(said, dir))

  # (Erlang itself ended: out of memory, killed by a limit)
  defp page(nil, status, said, dir, _) do
    why = with "" <- said |> binary_part(0, min(4000, byte_size(said))) |> tidy(dir), do: "its program ended with code #{status}"
    raise "The demo doesn't work: #{why}"
  end

  # (a message that names the temporary folder says nothing to who reads it)
  defp tidy(text, dir), do: text |> String.replace_invalid() |> String.replace([dir <> "/", "/private" <> dir <> "/"], "") |> String.trim()

  # What came out of the pipe, after the mark: is it a page or a message, how long, and the text. What was printed before it is
  # left out
  defp answer(said, mark, most) do
    case :binary.split(said, mark) do
      [_, <<kind, size::64, _::binary>>] when size > most and kind in [?p, ?e] -> :too_long
      [_, <<?p, size::64, html::binary-size(size)>>] -> {:page, html}
      [_, <<?e, size::64, why::binary-size(size)>>] -> {:error, why}
      _ -> nil
    end
  end

  defp wait(port, until, limits, said) do
    receive do
      {^port, {:data, data}} ->
        said = [said | data]
        # (the mark and what is after it aren't the demo's)
        if IO.iodata_length(said) > limits.output + 1000, do: {:over, printed(limits)}, else: wait(port, until, limits, said)

      {^port, {:exit_status, status}} ->
        {status, IO.iodata_to_binary(said)}
    after
      max(0, until - System.monotonic_time(:millisecond)) -> {:over, "took longer than #{Float.round(limits.time / 1000, 1)} seconds"}
    end
  end

  defp printed(limits), do: "made more than #{limits.output} bytes"

  defp drop(port) do
    receive do
      {^port, _} -> drop(port)
    after
      0 -> :ok
    end
  end

  # No .erlang file, no distribution, one scheduler; at most 512 MB for all its memory and 128 MB for one process.
  # (+JMsingle: on Linux, Erlang's compiler to machine code keeps its code in a file in memory, larger than `ulimit -f`
  # allows; not with this)
  defp arguments do
    if(:erlang.system_info(:emu_flavor) == :jit, do: ["+JMsingle", "true"], else: []) ++
      ~w(+S 1:1 +SDio 1 +hmax 16777216 +MMscs 512 -boot no_dot_erlang -noshell -noinput) ++
      Enum.flat_map(code_folders(), &["-pa", &1]) ++ ["-s", Atom.to_string(__MODULE__), "child"]
  end

  defp code_folders, do: for(app <- [:elixir, :logger, :lyn], do: app |> :code.lib_dir() |> to_string() |> Path.join("ebin") |> Path.expand())

  # The browser's scripts, which are put into the page
  defp runtime, do: "elixir.json" |> BrowserFunctions.file!() |> Path.dirname() |> Path.expand()

  @doc false
  # The program to start and its arguments. (The shell sets what Erlang can't: processor time, no file that has anything in
  # it, no core dump.) Always in a sandbox: there is no way around it for a system without one
  def command(system, dir, time, confined \\ SqlitePort.program())
  def command({:win32, _}, _, _, _), do: raise("Demos run on macOS and Linux only: this system has no sandbox for them")

  def command(system, dir, time, confined) do
    script = "ulimit -t #{div(time, 1000) + 5}; ulimit -f 0; ulimit -c 0; exec \"$0\" \"$@\""
    erlang = [Child.program() | arguments()]
    folders = [dir, runtime(), :lyn |> :code.priv_dir() |> to_string() |> Path.expand() | code_folders()]

    start =
      case system do
        # (always there on macOS: without it, no demo runs)
        {:unix, :darwin} ->
          [@mac_sandbox, "-p", profile(Child.programs(), folders, Child.root())]

        _ ->
          confined || raise("No demo runs here: its sandbox is part of priv/lyn_sqlite_port, which isn't built (it needs a C compiler and SQLite's headers, then `mix compile`)")
          libraries = "LD_LIBRARY_PATH" |> System.get_env("") |> String.split(":", trim: true)
          [Path.expand(confined), "--confined", Child.root() | folders] ++ @linux_files ++ libraries ++ ["-x" | Child.programs()] ++ ["--"]
      end

    {"/bin/sh", ["-c", script | start ++ erlang]}
  end

  @doc false
  # What macOS lets the other Erlang do: a list, everything else is refused. No network at all, so neither Studio's own API nor
  # another Erlang node; no Mach services; nothing is written
  def profile(programs, folders, root) do
    # (Homebrew's, MacPorts' and the system's libraries: the crypto module needs OpenSSL)
    libraries = ~w(/opt/homebrew/opt /opt/homebrew/lib /opt/homebrew/Cellar /usr/local/opt /usr/local/lib /usr/local/Cellar /opt/local/lib
                   /usr/lib /System /private/var/db/dyld /usr/share/zoneinfo /private/var/db/timezone)
    # (the sandbox goes by the paths behind links: /var is /private/var)
    real = fn paths -> paths |> Enum.flat_map(&[&1, RealPath.of(&1) || &1]) |> Enum.uniq() end
    folders = real.([root | folders])
    above = (folders ++ libraries ++ programs) |> Enum.flat_map(&above/1) |> Enum.concat(~w(/etc /tmp /var)) |> Enum.uniq() |> Enum.sort()
    list = fn kind, paths -> Enum.map_join(paths, "", &" (#{kind} #{quoted(&1)})") end

    """
    (version 1)
    (deny default)
    (allow process-exec*#{list.("literal", real.(programs))})
    (allow process-fork)
    (allow signal (target same-sandbox))
    (allow sysctl-read)
    (allow file-read-metadata#{list.("literal", above)})
    (allow file-read*#{list.("literal", ~w(/ /dev/null /dev/urandom /dev/random /private/etc/localtime))}#{list.("subpath", folders ++ libraries)})
    (allow file-write-data (literal "/dev/null"))
    """
  end

  defp quoted(path), do: "\"" <> String.replace(path, ~r/["\\]/, "\\\\\\0") <> "\""

  defp above(path) do
    case Path.dirname(path) do
      ^path -> []
      up -> [up | above(up)]
    end
  end

  @doc false
  def environment(dir, mark) do
    own =
      Child.environment()
      |> Map.new()
      |> Map.merge(%{"HOME" => dir, "TMPDIR" => dir, "PATH" => "/usr/bin:/bin", "ERL_CRASH_DUMP_BYTES" => "0"})
      |> Map.merge(%{"LYN_PACKAGE_ROOT" => runtime() |> Path.dirname() |> Path.dirname(), @mark => mark})

    # (Erlang gives a program all its own variables, except those that are said to be unset)
    unset = for {name, _} <- System.get_env(), String.upcase(name) not in @environment, not is_map_key(own, name), do: {name, false}
    unset ++ Map.to_list(own)
  end

  # --- In the other Erlang ----------------------------------------------------------------------------------------------

  @doc false
  def child do
    mark = System.get_env(@mark)
    System.delete_env(@mark)
    # What the compiler and the demo print goes nowhere: only what is after the mark is read
    if Process.whereis(:standard_error), do: Process.unregister(:standard_error)
    Process.register(Child.printer(nil), :standard_error)
    {:ok, _} = Application.ensure_all_started(:elixir)
    [component, demo, title] = Enum.map(["component.lynx", "demo.lynx", "title.txt"], &File.read!/1)
    {kind, text} = made(component, demo, title)
    port = Port.open({:fd, 1, 1}, [:out, :binary])
    Port.command(port, [mark, kind, <<byte_size(text)::64>>, text])
    # (waits until all of it is out)
    :erlang.halt(0, flush: true)
  end

  @doc false
  # The page (`?p`) or why there is none (`?e`)
  def made(component, demo, title) do
    nowhere = Child.printer(nil)

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.group_leader(self(), nowhere)

        exit(
          {:made,
           try do
             {?p, document(component, demo, title)}
           rescue
             e in CompileError -> {?e, "#{e.file}:#{e.line}: #{e.message}"}
             e -> {?e, Exception.message(e)}
           catch
             kind, reason -> {?e, "** (#{kind}) #{inspect(reason, limit: 30, printable_limit: 1000)}"}
           end}
        )
      end)

    receive do
      {:DOWN, ^monitor, :process, ^pid, {:made, made}} -> made
      {:DOWN, ^monitor, :process, ^pid, :killed} -> {?e, "it needs too much memory"}
      {:DOWN, ^monitor, :process, ^pid, why} -> {?e, inspect(why, limit: 30, printable_limit: 1000)}
    end
  end

  @doc false
  # Compiles both files, checks what they would call, and renders the demo's component `Demo` (or its last one)
  def document(component, demo, title) do
    Code.compiler_options(debug_info: true)
    units = for {file, source} <- [{"component.lynx", component}, {"demo.lynx", demo}], do: {file, compile(source, file)}
    check_calls(Map.new(Enum.flat_map(units, fn {_, {_, modules}} -> modules end)))

    for {_, {_, modules}} <- units, {module, _} <- modules, function_exported?(module, :__lyn_register__, 0), do: module.__lyn_register__()

    names = for c <- elem(elem(List.last(units), 1), 0).components, do: {c.name, c.fqn}
    if names == [], do: raise(ArgumentError, "The demo has no component")
    {_, fqn} = List.keyfind(names, "Demo", 0) || List.last(names)

    fqn
    |> PageRenderer.render_document(%{}, title: title, inline_runtime: true)
    # (no padding of the browser's in Studio's frame)
    |> String.replace("<body>", ~s|<body style="margin:0;padding:16px;background:#f8fafc;font-family:ui-sans-serif,system-ui,sans-serif">|, global: false)
  end

  defp compile(source, file) do
    if not String.valid?(source), do: raise(ArgumentError, "#{file} isn't UTF-8 text")
    unit = FileCompiler.compile_source(source, file: file, namespace: "Lyn.Studio.Demo", inspect: &check_source(&1, &2, file))

    # (the compiler writes what is wrong to standard error, and raises only that something was)
    {made, said} =
      Code.with_diagnostics(fn ->
        try do
          {:ok, Code.compile_string(unit.elixir_code, file)}
        rescue
          e -> {:error, e}
        end
      end)

    case {made, Enum.find(said, &(&1.severity == :error))} do
      {{:ok, modules}, _} -> {unit, modules}
      {{:error, _}, %{message: message, position: at}} -> raise CompileError, message: message, file: file, line: line(at), column: 1
      {{:error, e}, _} -> raise e
    end
  end

  defp line({line, _}), do: line
  defp line(line), do: line

  # --- What a demo may do while it is compiled: nothing -----------------------------------------------------------------

  # Compiling Elixir runs macros, `unquote`, and what an attribute is set to
  @attributes ~w(route auth rate_limit middleware permission admin service component doc moduledoc)a
  @at_compile_time ~w(unquote unquote_splicing quote use import require defmacro defmacrop defmodule defprotocol defimpl defstruct
                      defexception defdelegate defguard defguardp defoverridable defcallback)a

  @doc false
  def check_source(ast, jsx_nodes, file) do
    refuse = fn meta, message -> raise CompileError, message: message, file: file, line: meta[:line] || 1, column: 1 end

    for statement <- statements(ast) do
      case statement do
        {def_, _, [_ | _]} when def_ in [:def, :defp] ->
          :ok

        {:@, meta, [{name, _, args}]} ->
          if not (name in @attributes and Enum.all?(List.wrap(args), &literal?/1)), do: refuse.(meta, "A demo can't have the attribute @#{name}, or compute one")

        {:alias, _, [{:__aliases__, _, _} | _]} ->
          :ok

        {:alias, _, [{{:., _, [{:__aliases__, _, _}, :{}]}, _, _} | _]} ->
          :ok

        {what, meta, _} when is_atom(what) ->
          refuse.(meta, "A demo has only functions and components: #{what} runs code while it is compiled")

        _ ->
          refuse.([], "A demo has only functions and components")
      end
    end

    for code <- [ast | code_in(Map.values(jsx_nodes))] do
      Macro.prewalk(code, fn
        {name, meta, args} when name in @at_compile_time and is_list(args) ->
          refuse.(meta, "A demo can't use #{name}: it runs code while it is compiled")

        # (Kernel.use(...); not the field of `item.use`)
        {{:., _, [_, name]}, meta, args} = node when name in @at_compile_time ->
          if args == [] and meta[:no_parens], do: node, else: refuse.(meta, "A demo can't use #{name}: it runs code while it is compiled")

        # Exception.normalize/3 calls what the stack it is given names. (`rescue` uses it too, with the real one)
        {{:., _, [_, :normalize]}, meta, args} = node ->
          if List.last(args) in [:nfc, :nfd, :nfkc, :nfkd], do: node, else: refuse.(meta, "A demo can't call normalize, except String.normalize(text, :nfc)")

        node ->
          node
      end)
    end

    :ok
  end

  defp statements({:__block__, _, list}), do: list
  defp statements(nil), do: []
  defp statements(one), do: [one]

  defp code_in(nodes) do
    Enum.flat_map(nodes, fn
      %Element{attributes: attributes, children: children} -> code_in(for(%Attribute{value: value} <- attributes, do: value) ++ children)
      %Expr{ast: ast} -> [ast]
      _ -> []
    end)
  end

  defp literal?({:__aliases__, _, parts}), do: Enum.all?(parts, &is_atom/1)
  defp literal?({:%{}, _, pairs}), do: literal?(pairs)
  defp literal?({a, b}), do: literal?(a) and literal?(b)
  defp literal?(list) when is_list(list), do: Enum.all?(list, &literal?/1)
  defp literal?(value), do: is_binary(value) or is_number(value) or is_atom(value)

  # --- What it may call while it is rendered ----------------------------------------------------------------------------

  # Modules that only compute, or build the page
  @modules [Access, Atom, Base, Bitwise, Calendar, Calendar.ISO, Date, Date.Range, DateTime, Enum, Enumerable, Float, Inspect, Integer] ++
             [JSON, Keyword, List, List.Chars, Map, MapSet, NaiveDateTime, Range, Regex, Stream, String, String.Chars, Time, Tuple, URI, Version] ++
             [Lyn.Context, Lyn.Runtime.ComponentContext, Lyn.Runtime.Html, Lyn.Runtime.RawHtml, Lyn.Runtime.RpcError, Lyn.Ui.ZIndex] ++
             [:base64, :binary, :calendar, :lists, :maps, :math, :ordsets, :queue, :rand, :re, :sets, :string, :unicode]

  # The functions of other modules
  @functions %{
    Kernel => ~w(inspect get_in put_in update_in pop_in get_and_update_in struct struct! to_timeout)a,
    Kernel.Utils => ~w(raise destructure)a,
    Exception => ~w(message normalize)a,
    System => ~w(unique_integer monotonic_time system_time os_time)a,
    Lyn.Runtime.Helpers =>
      ~w(escape_html humanize is_allowed isAllowed json_decode json_encode number_format raw_html slugify sprintf validate validate!
         z_index z_index_current z_index_next z_index_release)a,
    Lyn.Runtime.ComponentRegistry => ~w(render remember)a,
    Lyn.Page => ~w(current_title head meta path status title)a,
    Lyn.Auth => ~w(can? check? guest? id user)a,
    Lyn.Permissions => ~w(allowed? allowed_all?)a,
    # `x.name` when x isn't a map: a function without arguments
    :elixir_erl_pass => ~w(no_parens_remote parens_map_field)a,
    :crypto => ~w(hash strong_rand_bytes)a,
    :io_lib => ~w(format fwrite print write)a,
    :timer => ~w(hms hours minutes seconds sleep)a
  }

  # Erlang's own functions (and all that ask or convert: is_..., ..._to_...)
  @bifs ~w[abs adler32 append binary_part bit_size byte_size ceil convert_time_unit crc32 date delete_element element error exit float
           floor get hd insert_element iolist_size length localtime make_ref make_tuple map_get map_size max md5 min monotonic_time now
           phash2 put raise round self setelement size split_binary system_time throw time time_offset tl trunc tuple_size unique_integer
           universaltime + - * / ++ -- == /= < > =< >= =:= =/= and or xor not div rem band bor bxor bnot bsl bsr]a

  # What makes an atom of a text. With the name of any module, a map can pass for a struct of it, and then what is allowed
  # calls that module: `Enum.to_list(%File.Stream{})` reads a file
  @atoms ~w(to_atom to_existing_atom binary_to_atom binary_to_existing_atom list_to_atom list_to_existing_atom)a

  @doc false
  # Fails when a module would call something else while the page is made. Server functions that no component calls are
  # never run here, so they may be anything
  def check_calls(modules) do
    functions =
      for {module, beam} <- modules, {:function, _, name, arity, clauses} <- forms(module, beam), into: %{}, do: {{module, name, arity}, clauses}

    roots = for {_, name, _} = key <- Map.keys(functions), String.starts_with?(to_string(name), "__lyn_comp_"), do: key
    reach(roots, MapSet.new(), functions)
  end

  # The module as the Erlang compiler got it: no macros are left, and every call says what it calls
  defp forms(module, beam) do
    {:ok, {_, [debug_info: {:debug_info_v1, backend, data}]}} = :beam_lib.chunks(beam, [:debug_info])
    {:ok, forms} = backend.debug_info(:erlang_v1, module, data, [])

    for {:attribute, _, name, _} when name in [:on_load, :nifs] <- forms, do: raise(ArgumentError, "A demo can't have @#{name}")
    forms
  end

  defp reach([], _, _), do: :ok

  defp reach([{module, _, _} = key | rest], seen, functions) do
    if key in seen, do: reach(rest, seen, functions), else: reach(calls(functions[key], module, functions, []) ++ rest, MapSet.put(seen, key), functions)
  end

  # The demo's own functions that a piece of code calls or makes a fun of
  defp calls({:call, _, {:remote, _, m, f}, args}, own, functions, acc), do: outside(m, f, length(args), functions, calls(args, own, functions, acc))
  defp calls({:call, _, {:atom, _, f}, args}, own, functions, acc), do: inside(own, f, length(args), functions, calls(args, own, functions, acc))
  defp calls({:fun, _, {:function, m, f, a}}, _, functions, acc), do: outside(m, f, a, functions, acc)
  defp calls({:fun, _, {:function, f, a}}, own, functions, acc), do: inside(own, f, a, functions, acc)
  # (a message to one of Erlang's own processes can have it start a program)
  defp calls({:op, _, :!, _, _}, _, functions, acc), do: outside({:atom, 0, :erlang}, {:atom, 0, :!}, 2, functions, acc)
  defp calls({:remote, _, m, f}, _, functions, acc), do: outside(m, f, 0, functions, acc)
  defp calls({:atom, _, name}, _, functions, acc), do: named(name, functions, acc)
  defp calls(code, own, functions, acc) when is_tuple(code), do: calls(Tuple.to_list(code), own, functions, acc)
  defp calls([code | rest], own, functions, acc), do: calls(rest, own, functions, calls(code, own, functions, acc))
  defp calls(_, _, _, acc), do: acc

  # A module's name as a value, or in a struct
  defp named(name, functions, acc) do
    text = Atom.to_string(name)

    if String.starts_with?(text, "Elixir.") and name not in @modules and not is_map_key(@functions, name) and not String.ends_with?(text, "Error") and
         not Enum.any?(functions, fn {{module, _, _}, _} -> module == name end) do
      raise ArgumentError, "The demo uses #{inspect(name)}. Studio runs only demos that build a page: no files, programs, connections, processes or database"
    end

    acc
  end

  defp inside(module, f, a, functions, acc) do
    if is_map_key(functions, {module, f, a}), do: [{module, f, a} | acc], else: outside({:atom, 0, :erlang}, {:atom, 0, f}, a, functions, acc)
  end

  defp outside({:atom, _, m}, {:atom, _, f}, a, functions, acc) do
    a = with {:integer, _, n} <- a, do: n
    if f in @atoms, do: raise(ArgumentError, "The demo calls #{Exception.format_mfa(m, f, a)}, which makes a name out of a text. Studio runs only demos whose calls it can check first")

    cond do
      is_map_key(functions, {m, f, a}) -> [{m, f, a} | acc]
      m in @modules or f in Map.get(@functions, m, []) or (m == :erlang and harmless?(f)) or error?(m, f) -> acc
      true -> raise ArgumentError, "The demo calls #{Exception.format_mfa(m, f, a)}. Studio runs only demos that build a page: no files, programs, connections, processes or database"
    end
  end

  defp outside(_, _, _, _, _) do
    raise ArgumentError, "The demo calls a function by a name that it makes up while it runs. Studio runs only demos whose calls it can check first"
  end

  # `raise ArgumentError, ...`
  defp error?(module, f), do: f in [:exception, :message] and String.starts_with?(to_string(module), "Elixir.") and String.ends_with?(to_string(module), "Error")

  @refused_conversions ~w(binary_to_term list_to_pid list_to_port list_to_ref list_to_fun binary_to_fun fun_to_list)a
  defp harmless?(f) do
    name = to_string(f)
    f in @bifs or String.starts_with?(name, "is_") or (String.contains?(name, "_to_") and f not in @refused_conversions)
  end
end
