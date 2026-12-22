defmodule Lyn.Ui.RemoteDemo do
  @moduledoc """
  Compiles and renders a component from a GitHub repository together with its demo, for Studio's Online Explorer.

  That is somebody else's code, so it never runs in the dev server, which holds the app's secrets, its database and its
  code. It runs in an Erlang of its own (`erl`, started for this one page) that gets:

    * a folder of its own, removed afterwards, as its home, its temporary and its current folder;
    * only the environment variables in `@environment`: nothing from .env, no keys, no tokens;
    * no code that runs while it is compiled (macros, `unquote`, `use`, computed attributes), and no functions but those
      that compute and those that build a page: a demo that would call `System.cmd/2`, read a file, open a connection,
      start a process, call a module by a name it made up, or make a struct of another module is refused before it runs;
    * on macOS, the system's sandbox as well: no network, no programs, nothing written outside its folder, and nothing
      read but that folder, Erlang, Elixir and the system's own files;
    * a limit on its time, output and memory; the whole process group is killed when it goes over one;
    * one run at a time per demo.

  This isn't a container: the program runs as the same user, and the list of functions is one layer, not a wall. So
  Studio asks before it runs code from a repository other than the default one, and the browser gets the page in a
  sandboxed frame (`headers/0`, and `<iframe sandbox="allow-scripts">`) with no access to Studio or the app.
  """

  alias Lyn.Compiler.{CompileError, FileCompiler}
  alias Lyn.Compiler.JsxAst.{Attribute, Element, Expr}
  alias Lyn.Project.RealPath
  alias Lyn.Runtime.{BrowserFunctions, PageRenderer}

  # Milliseconds, and bytes of output
  @limits %{time: 10_000, output: 5_000_000}
  @environment ~w(LANG LC_ALL LC_CTYPE TZ LD_LIBRARY_PATH SYSTEMROOT)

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
        run(dir, limits)
      after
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
    # (the shell sets what Erlang can't: processor time, the size of a file it writes, no core dump)
    script = "ulimit -t #{div(limits.time, 1000) + 5}; ulimit -f 40000; ulimit -c 0; exec \"$0\" \"$@\""

    port =
      Port.open({:spawn_executable, ~c"/bin/sh"}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :in,
        :use_stdio,
        :hide,
        args: ["-c", script | sandbox(dir) ++ [erl() | arguments()]],
        cd: dir,
        env: environment(dir)
      ])

    pid = with {:os_pid, pid} <- Port.info(port, :os_pid), do: pid

    try do
      case wait(port, System.monotonic_time(:millisecond) + limits.time, limits, "") do
        0 -> page(dir, limits)
        {:over, what} -> raise "The demo was stopped: it #{what}"
        {status, said} -> raise "The demo doesn't work: #{why(dir, status, said)}"
      end
    after
      # The program leads a process group of its own (Erlang starts it that way). What it left running goes too
      if is_integer(pid), do: :os.cmd(~c"kill -9 -#{pid} 2>/dev/null")
      if Port.info(port), do: Port.close(port)
      drop(port)
    end
  end

  defp why(dir, status, said) do
    text =
      case File.read(Path.join(dir, "error.txt")) do
        {:ok, text} when text != "" -> text
        _ -> if String.trim(said) == "", do: "its program ended with code #{status}", else: said
      end

    # (a message that names the temporary folder says nothing to who reads it)
    text |> String.replace_invalid() |> String.replace([dir <> "/", "/private" <> dir <> "/"], "") |> String.trim()
  end

  defp page(dir, limits) do
    file = Path.join(dir, "page.html")

    case File.lstat(file) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= limits.output -> File.read!(file)
      {:ok, %File.Stat{type: :regular}} -> raise "The demo was stopped: it #{printed(limits)}"
      _ -> raise "The demo doesn't work: its program ended without a page"
    end
  end

  defp wait(port, until, limits, said) do
    receive do
      {^port, {:data, data}} when byte_size(said) + byte_size(data) > limits.output -> {:over, printed(limits)}
      {^port, {:data, data}} -> wait(port, until, limits, said <> data)
      {^port, {:exit_status, 0}} -> 0
      {^port, {:exit_status, status}} -> {status, binary_part(said, 0, min(4000, byte_size(said)))}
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

  defp erl do
    root = to_string(:code.root_dir())

    [Path.join([root, "bin", "erl"]), Path.join([root, "erts-#{:erlang.system_info(:version)}", "bin", "erl"]), System.find_executable("erl")]
    |> Enum.find(&(is_binary(&1) and File.regular?(&1))) || raise("The demo needs the erl program, and this Erlang has none")
  end

  # No .erlang file, no distribution, one scheduler; at most 512 MB for all its memory and 128 MB for one process.
  # (+JMsingle: on Linux, Erlang's compiler to machine code keeps its code in a file in memory, larger than `ulimit -f`
  # allows; not with this)
  defp arguments do
    if(:erlang.system_info(:emu_flavor) == :jit, do: ["+JMsingle", "true"], else: []) ++
      ~w(+S 1:1 +SDio 1 +hmax 16777216 +MMscs 512 -boot no_dot_erlang -noshell -noinput) ++
      Enum.flat_map([:elixir, :logger, :lyn], &["-pa", &1 |> :code.lib_dir() |> to_string() |> Path.join("ebin")]) ++
      ["-run", inspect(__MODULE__) |> then(&"Elixir.#{&1}"), "child"]
  end

  @mac_sandbox "/usr/bin/sandbox-exec"

  @doc false
  # The start of the command that puts it in macOS's sandbox; elsewhere nothing
  def sandbox(dir, program \\ @mac_sandbox) do
    if :os.type() == {:unix, :darwin} and File.exists?(program) do
      # (the paths behind links: /var is /private/var, and Homebrew's folders are links)
      own = RealPath.of(dir)
      erlang = to_string(:code.root_dir())
      code = for app <- [:elixir, :logger, :lyn], do: app |> :code.lib_dir() |> to_string() |> Path.join("ebin")
      runtime = "elixir.json" |> BrowserFunctions.file!() |> Path.dirname()
      read = Enum.uniq(for path <- [erlang, Path.dirname(erl()), runtime | code], folder <- [path, RealPath.of(path)], do: folder)
      # `erl` is a script of the shell; it starts these programs, and they no others
      run = for folder <- [erlang, RealPath.of(erlang)], do: "(subpath #{quoted(folder)})"

      rules = """
      (version 1)
      (allow default)
      (deny network*)
      (deny process-exec*)
      (allow process-exec* (literal "/bin/sh") (literal "/bin/bash") (literal "/usr/bin/dirname") #{Enum.join(run, " ")})
      (deny file-write*)
      (allow file-write* (literal "/dev/null") (literal "/dev/tty") (subpath #{quoted(own)}))
      (deny file-read-data)
      (allow file-read-data (literal "/") (subpath "/System") (subpath "/usr") (subpath "/bin") (subpath "/dev") (subpath "/Library/Apple")
        (subpath "/opt/homebrew/opt") (subpath "/opt/homebrew/Cellar") (subpath "/private/var/db/timezone") (literal "/private/etc/localtime") (literal "/private/var/select/sh")
        #{Enum.map_join(read, " ", &"(subpath #{quoted(&1)})")} (subpath #{quoted(own)}))
      (deny file-map-executable (subpath #{quoted(own)}))
      """

      [program, "-p", rules]
    else
      []
    end
  end

  defp quoted(path), do: "\"" <> String.replace(path, ~r/["\\]/, "\\\\\\0") <> "\""

  defp package_root, do: [System.get_env("LYN_PACKAGE_ROOT"), Path.dirname(to_string(:code.priv_dir(:lyn)))] |> Enum.find(&(is_binary(&1) and &1 != ""))

  @doc false
  def environment(dir) do
    own = %{"HOME" => dir, "TMPDIR" => dir, "PATH" => "/usr/bin:/bin", "ERL_CRASH_DUMP_BYTES" => "0", "LYN_PACKAGE_ROOT" => package_root()}
    # (Erlang gives a program all its own variables, except those that are said to be unset)
    unset = for {name, _} <- System.get_env(), String.upcase(name) not in @environment, not is_map_key(own, name), do: {to_charlist(name), false}
    unset ++ for({name, value} <- own, do: {to_charlist(name), to_charlist(value)})
  end

  # --- In the other Erlang ----------------------------------------------------------------------------------------------

  @doc false
  def child do
    {:ok, _} = Application.ensure_all_started(:elixir)

    {status, file, text} =
      try do
        [component, demo, title] = Enum.map(["component.lynx", "demo.lynx", "title.txt"], &File.read!/1)
        {0, "page.html", document(component, demo, title)}
      rescue
        e in CompileError -> {1, "error.txt", "#{e.file}:#{e.line}: #{e.message}"}
        e -> {1, "error.txt", Exception.message(e)}
      catch
        kind, reason -> {1, "error.txt", Exception.format_banner(kind, reason)}
      end

    File.write!(file, text)
    :erlang.halt(status, flush: false)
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
    {unit, Code.compile_string(unit.elixir_code, file)}
  end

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
        {name, meta, args} when name in @at_compile_time and is_list(args) -> refuse.(meta, "A demo can't use #{name}: it runs code while it is compiled")
        node -> node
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
