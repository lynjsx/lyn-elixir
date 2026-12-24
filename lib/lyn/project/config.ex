defmodule Lyn.Project.Config do
  @moduledoc """
  Reads `lyn.json`, the standard project format of every Lyn port (docs/project-structure.md).

  A key with a wrong value is named once, and its default used: the other keys still count, and `lynx check` and
  `lynx cache` fail until it is right. Only a wrong `sources` or `bootstrap` stops the app: without its bootstrap it
  would run without its sign-in and access rules. Unknown keys are ignored; one that looks like a misspelled one is named.
  """

  alias Lyn.Compiler.SourceFile
  alias Lyn.State

  defstruct name: nil,
            sources: %{},
            first_source: nil,
            pages: nil,
            components: nil,
            extension: "lynx",
            public: nil,
            cache: nil,
            cache_as_written: ".lyn-cache",
            navigation: "spa",
            bootstrap: nil,
            database: nil,
            migrations: nil,
            port: nil,
            server: %{},
            middleware: [],
            admin: nil,
            problems: [],
            notices: []

  @namespace ~r/\A[A-Z]\w*(\.[A-Z]\w*)*\z/

  @doc "What the file says, with absolute paths. Raises a RuntimeError when the app can't start by it."
  def read!(path) do
    root = Path.dirname(path)
    given = path |> parse!() |> renamed()
    {sources, first} = sources!(path, root, given.keys["sources"])
    keys = given.keys

    {values, problems} =
      Enum.map_reduce(rules(), [], fn {key, what, valid}, problems ->
        value = keys[key]

        if value == nil or valid.(value),
          do: {{key, value}, problems},
          else: {{key, nil}, problems ++ [%{key: key, message: "\"#{key}\" is #{what}"}]}
      end)

    values = Map.new(values)

    %__MODULE__{
      name: values["name"] && String.trim(values["name"]),
      sources: sources,
      first_source: first,
      pages: if(values["pages"] == false, do: nil, else: folder(root, values["pages"]) || inside(root, first, "pages")),
      components: folder(root, values["components"]) || inside(root, first, "components"),
      extension: values["extension"] || hd(SourceFile.extensions()),
      public: folder(root, values["public"]) || existing(Path.join(root, "public")),
      cache: Path.expand(values["cache"] || ".lyn-cache", root),
      cache_as_written: values["cache"] || ".lyn-cache",
      navigation: if(values["navigation"] in ["mpa", "ssr"], do: "mpa", else: "spa"),
      bootstrap: bootstrap!(path, root, keys["bootstrap"]),
      database: values["database"] && Path.expand(values["database"], root),
      migrations: folder(root, values["migrations"]) || Path.join(root, "database/migrations"),
      port: whole_port(values["port"]),
      server: values["server"] || %{},
      middleware: List.wrap(keys["middleware"]),
      admin: keys["admin"],
      problems: Enum.map(problems, &Map.put(&1, :line, line_of(given.text, &1.key))),
      notices: given.notices ++ misspelled(keys)
    }
  end

  @doc "Says once, on the error output, what is wrong in the file and which keys have a new name."
  def tell(path, %__MODULE__{} = config) do
    wrong = Enum.map(config.problems, &"#{path}: #{&1.message} (the default is used)")

    for line <- wrong ++ Enum.map(config.notices, &"#{path}: #{&1}"), not State.get_global(:project, {:told, line}, false) do
      State.put_global(:project, {:told, line}, true)
      IO.puts(:stderr, line)
    end

    :ok
  end

  @doc "Whether `value` can be the path of a file or a folder."
  def path?(value), do: is_binary(value) and value != "" and String.valid?(value) and not String.contains?(value, <<0>>)

  @doc """
  The folder `path` as its parent lists it: on a disk that takes `ui/pages` for `ui/Pages`, the names of the files in it
  start with the name it was made with.
  """
  def folder(_root, nil), do: nil

  def folder(root, path) do
    path = Path.expand(path, root)
    listed(Path.dirname(path), Path.basename(path)) || path
  end

  # --- The file --------------------------------------------------------------------------------------------------------

  defp parse!(path) do
    # (some Windows editors start a file with a byte order mark)
    text = path |> File.read!() |> String.replace_prefix("\uFEFF", "")

    # An object is a list of its keys and values here, in their order: the first source folder is where generators write
    decoders = [object_start: fn _ -> [] end, object_push: fn k, v, acc -> [{k, v} | acc] end, object_finish: fn acc, old -> {{:object, Enum.reverse(acc)}, old} end]

    case decode(text, decoders) do
      {:ok, {:object, pairs}} -> %{keys: Map.new(pairs, fn {k, v} -> {k, if(k == "sources", do: v, else: plain(v))} end), text: text}
      {:ok, _} -> raise RuntimeError, "#{path} must hold a JSON object"
      {:error, why} -> raise RuntimeError, "#{path} is not valid JSON: #{why}"
    end
  end

  defp decode(text, decoders) do
    case JSON.decode(text, nil, decoders) do
      {value, _, rest} -> if String.trim(rest) == "", do: {:ok, value}, else: {:error, "there is something after it"}
      {:error, {:unexpected_end, _}} -> {:error, "it ends too early"}
      {:error, {_, at}} when is_integer(at) -> {:error, "line #{text |> binary_part(0, min(at, byte_size(text))) |> String.split("\n") |> length()}"}
      {:error, {_, at, _}} when is_integer(at) -> {:error, "line #{text |> binary_part(0, min(at, byte_size(text))) |> String.split("\n") |> length()}"}
    end
  rescue
    _ -> {:error, "it can't be read"}
  end

  defp plain({:object, pairs}), do: Map.new(pairs, fn {k, v} -> {k, plain(v)} end)
  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(value), do: value

  # Keys that had another name before lyn.json was the same in every port
  defp renamed(%{keys: %{"server" => %{"port" => port}} = keys} = given) when port != nil do
    notice = "\"server.port\" is now \"port\""

    if keys["port"] == nil,
      do: Map.merge(given, %{keys: Map.put(keys, "port", port), notices: [notice]}),
      else: Map.put(given, :notices, [notice <> ", which is used"])
  end

  defp renamed(given), do: Map.put(given, :notices, [])

  # "migration": it does nothing, and nobody would know why
  defp misspelled(keys) do
    known = ["sources", "bootstrap", "middleware", "admin" | Enum.map(rules(), &elem(&1, 0))]

    for key <- keys |> Map.keys() |> Enum.sort(), key not in known, String.length(key) < 40 do
      {near, name} = known |> Enum.map(&{String.jaro_distance(String.downcase(key), &1), &1}) |> Enum.max()
      if near > 0.85 and not is_map_key(keys, name), do: "\"#{key}\" does nothing: did you mean \"#{name}\"?"
    end
    |> Enum.reject(&is_nil/1)
  end

  # --- What each key may be --------------------------------------------------------------------------------------------

  defp rules do
    [
      {"name", "the app's name, a text", &(is_binary(&1) and String.valid?(&1) and String.trim(&1) != "")},
      {"pages", "the path of a folder, or false for none", &(&1 == false or path?(&1))},
      {"components", "the path of a folder", &path?/1},
      {"extension", "\"lynx\" or \"lex\"", &(&1 in SourceFile.extensions())},
      {"public", "the path of a folder", &path?/1},
      {"cache", "the path of a folder", &path?/1},
      {"navigation", "\"spa\" or \"mpa\"", &(&1 in ["spa", "mpa", "ssr"])},
      {"database", "the path of a SQLite file", &path?/1},
      {"migrations", "the path of a folder", &path?/1},
      {"port", "a port number (1-65535)", &(whole_port(&1) != nil)},
      {"server", "an object, such as {\"host\": \"127.0.0.1\"}", &(is_map(&1) and (&1["host"] == nil or path?(&1["host"])))}
    ]
  end

  defp whole_port(port) when is_integer(port) and port in 1..65_535, do: port
  defp whole_port(port) when is_binary(port), do: if(port =~ ~r/\A[1-9]\d{0,4}\z/, do: port |> String.to_integer() |> whole_port())
  defp whole_port(_), do: nil

  defp sources!(_path, root, nil) do
    if File.dir?(Path.join(root, "ui")), do: {%{"ui" => "App.Ui"}, "ui"}, else: {%{}, "ui"}
  end

  defp sources!(path, root, {:object, pairs}) when pairs != [] do
    for {folder, namespace} <- pairs do
      if not path?(folder) or not is_binary(namespace) or not (namespace =~ @namespace), do: wrong_sources!(path)
      folder!(path, root, folder)
    end

    {Map.new(pairs), pairs |> hd() |> elem(0)}
  end

  # Folders without a namespace of their own get one by their name: src is App.Src
  defp sources!(path, root, [_ | _] = folders) do
    for folder <- folders, do: if(path?(folder), do: folder!(path, root, folder), else: wrong_sources!(path))
    {Map.new(folders, &{&1, namespace_of(&1)}), hd(folders)}
  end

  defp sources!(path, _root, _), do: wrong_sources!(path)

  defp namespace_of(folder) do
    name = folder |> Path.basename() |> String.replace(~r/[^A-Za-z0-9]+/, "_") |> Macro.camelize()
    if name =~ @namespace, do: "App.#{name}", else: "App.Ui"
  end

  defp folder!(path, root, folder) do
    if not File.dir?(Path.expand(folder, root)), do: raise(RuntimeError, "#{path}: there is no folder #{folder}, which \"sources\" names")
  end

  defp wrong_sources!(path) do
    raise RuntimeError, "#{path}: \"sources\" maps folders to namespaces, such as {\"ui\": \"App.Ui\"}, or is a list of folders"
  end

  defp bootstrap!(_path, _root, nil), do: nil

  defp bootstrap!(path, root, file) do
    cond do
      not path?(file) -> raise RuntimeError, "#{path}: \"bootstrap\" is the path of an Elixir file"
      not File.regular?(Path.expand(file, root)) -> raise RuntimeError, "#{path}: there is no file #{file}, which \"bootstrap\" names"
      true -> Path.expand(file, root)
    end
  end

  # pages (or Pages, as in some older projects) in the first source folder
  defp inside(root, source, name) do
    dir = Path.expand(source, root)
    listed(dir, name) || Path.join(dir, name)
  end

  defp listed(dir, name) do
    case File.ls(dir) do
      {:ok, names} ->
        found = if name in names, do: name, else: Enum.find(names, &(String.downcase(&1) == String.downcase(name) and File.dir?(Path.join(dir, name))))
        found = found || if(name in ["pages", "components"], do: Enum.find(names, &(&1 == String.capitalize(name))))
        found && Path.join(dir, found)

      _ ->
        nil
    end
  end

  defp existing(dir), do: if(File.dir?(dir), do: dir)

  defp line_of(text, key) do
    case Regex.run(~r/"#{Regex.escape(key)}"\s*:/, text, return: :index) do
      [{at, _}] -> text |> binary_part(0, at) |> String.split("\n") |> length()
      nil -> 1
    end
  end
end
