defmodule Lyn.Cli.Commands do
  @moduledoc """
  The commands of `lynx`, with the words and options each takes. Anything else is refused before a command does something.
  Also how a command is written so that it can be copied into a shell.
  """

  alias Lyn.Project.RealPath

  # name => {what is written behind it, the most words, options ("port=" takes a value)}. In the order of the help
  @commands [
    {"new", "<folder> [--minimal|--api|--saas] [--ext=lynx|lex]", 1, ~w(minimal api saas preset= ext=)},
    {"serve", "[folder|file.lynx] [--host=127.0.0.1] [--port=8080] [--no-hot] [--root=Name] [--split] [--replicas=N] [--service=name]", 1,
     ~w(host= port= no-hot root= split replicas= service=)},
    {"check", "[folder|file.lynx] [--format=text|github|json]", 1, ~w(format=)},
    {"build", "[folder] [--out=dist] [--boot]   |   <file.lynx> [--out=dist] [--root=App] [--title=\"Hello\"]", 1, ~w(out= boot root= title=)},
    {"start", "[folder] [--host=127.0.0.1] [--port=8080]", 1, ~w(host= port=)},
    {"clear", "[folder]", 1, []},
    {"migrate", "[folder] [--dir=database/migrations]", 1, ~w(dir=)},
    {"migrate:rollback", "[folder] [--steps=1]", 1, ~w(steps= dir=)},
    {"migrate:status", "[folder]", 1, ~w(dir=)},
    {"make:page", "<path> [folder]   (about, blog/index, users/[id])", 2, []},
    {"make:component", "<Folder/Component> [folder] [--island]", 2, ~w(island)},
    {"make:model", "<Name> [folder] [--migration] [--dir=app/models]", 2, ~w(migration m dir=)},
    {"make:migration", "<name> [folder]", 2, ~w(dir=)},
    {"make:crud", "<Model> [folder] [--fields=title:string,price:float,note:text:nullable] [--virtual] [--auth | --public] [--force]", 2, ~w(fields= virtual auth public force)},
    {"ui:list", "", 0, []},
    {"ui:add", "<Component>|--all [folder] [--force]", 2, ~w(all force)},
    {"ui:export", "<file.lynx> [--out=...] [--name=...] [--version=...] [--author=...] [--description=...] [--tags=a,b]", 1, ~w(out= name= version= author= description= tags=)},
    {"ui:install", "<bundle.lyn-ui.json> [folder] [--force]", 2, ~w(force)},
    {"schedule:list", "[folder]", 1, []},
    {"schedule:run", "[folder]", 1, []},
    {"schedule:work", "[folder] [--once]", 1, ~w(once)},
    {"queue:work", "[folder] [--queue=default] [--once] [--stop-when-empty] [--max-jobs=N] [--sleep=250] [--lease=60]", 1, ~w(queue= once stop-when-empty max-jobs= sleep= lease=)},
    {"queue:status", "[folder]", 1, []},
    {"queue:failed", "[folder]", 1, []},
    {"queue:retry", "<id|all> [folder]", 2, []},
    {"list", "[folder] [--json]", 1, ~w(json)},
    {"compile", "<file.lynx> [--out-ex=...] [--out-js=...]", 1, ~w(out-ex= out-js=)},
    {"cache", "[folder]", 1, []},
    {"split:plan", "[folder] [--host=127.0.0.1] [--port=8080] [--replicas=1]", 1, ~w(host= port= replicas=)},
    {"service:keygen", "[name]", 1, []},
    {"lsp", "", 0, ~w(stdio)},
    {"hmr", "", 0, []},
    {"version", "", 0, []},
    {"help", "", 1, []}
  ]

  @also %{"make" => "make:component", "-h" => "help", "--help" => "help", "-v" => "version", "--version" => "version"}

  def names, do: Enum.map(@commands, &elem(&1, 0))

  @doc "The command's name, for one of its other names too, or nil."
  def find(word) do
    name = Map.get(@also, word, word)
    if name in names(), do: name
  end

  def unknown(word), do: "Unknown command: #{shown(word)}. There are #{Enum.join(names(), ", ")} (see `lynx help`)"

  def usage(name), do: String.trim("Usage: lynx #{name} #{elem(command(name), 1)}")

  @doc """
  Splits what follows a command: `{words, %{option => text}}`. Raises an ArgumentError, in one line, for a word or an option it
  doesn't take, and for a value that is missing. `--port 4000` is `--port=4000`.
  """
  def parse!(name, args) do
    {_, _, most, options} = command(name)
    {words, flags} = parse(args, {name, options}, [], %{})
    extra = Enum.at(words, most)
    if extra, do: raise(ArgumentError, "#{name} doesn't take #{shown(inspect(extra))}. #{usage(name)}")
    {words, flags}
  end

  defp parse([], _, words, flags), do: {Enum.reverse(words), flags}
  defp parse([help | rest], command, words, flags) when help in ["-h", "--help"], do: parse(rest, command, words, Map.put(flags, "help", "1"))

  defp parse(["-" <> _ = given | rest], {name, options} = command, words, flags) do
    {option, value} =
      case given |> String.replace_prefix("--", "") |> String.split("=", parts: 2) do
        [option, value] -> {option, value}
        [option] -> {option, nil}
      end

    cond do
      String.starts_with?(given, "--") and (option <> "=") in options ->
        case {value, rest} do
          {nil, [next | rest]} when binary_part(next, 0, min(2, byte_size(next))) != "--" -> parse(rest, command, words, Map.put(flags, option, next))
          {nil, _} -> raise ArgumentError, "--#{option} needs a value, as in --#{option}=... #{usage(name)}"
          _ -> parse(rest, command, words, Map.put(flags, option, value))
        end

      String.starts_with?(given, "--") and option in options and value == nil ->
        parse(rest, command, words, Map.put(flags, option, "1"))

      true ->
        there = Enum.map_join(options, ", ", &("--" <> String.trim_trailing(&1, "=")))
        raise ArgumentError, "Unknown option #{shown(given)} for lynx #{name}: #{if there == "", do: "it takes none", else: "there are #{there}"} (see `lynx help`)"
    end
  end

  defp parse([word | rest], command, words, flags), do: parse(rest, command, [word | words], flags)

  defp command(name), do: List.keyfind(@commands, name, 0)

  # One line, whatever was typed
  defp shown(text), do: text |> String.replace_invalid() |> String.replace(~r/[\x00-\x1f\x7f]+/, " ") |> String.slice(0, 60)

  # --- Commands to copy --------------------------------------------------------------------------------------------------

  @doc "This program for a line to copy: `lynx` when that is what the shell finds by this name, else its whole path."
  def program(launcher \\ nil, path \\ nil) do
    launcher = Path.expand(launcher || System.get_env("LYN_LAUNCHER") || Path.join(System.get_env("LYN_PACKAGE_ROOT") || File.cwd!(), "bin/lynx"))
    first = (path || System.get_env("PATH") || "") |> String.split(":", trim: true) |> Enum.map(&Path.join(&1, "lynx")) |> Enum.find(&File.regular?/1)
    # (there is a text browser of this name)
    if first != nil and RealPath.of(first) == RealPath.of(launcher), do: "lynx", else: quoted(launcher)
  end

  @doc "A word as a shell takes it whole."
  def quoted(word), do: if(word =~ ~r/\A[\w@%+=:,.\/][\w@%+=:,.\/-]*\z/, do: word, else: "'" <> String.replace(word, "'", "'\\''") <> "'")
end
