defmodule Lyn.DocsTest do
  @moduledoc """
  Keeps the code in docs/*.md and README.md working: every `elixir` block must parse, every `Lyn` function it calls
  must exist with that arity, blocks that are a whole `.lynx` file must compile (Elixir and JavaScript), and links
  between the guides must lead somewhere.
  """
  use ExUnit.Case, async: false

  alias Lyn.Test.LynxCode

  @root Path.expand("..", __DIR__)
  @guides Path.wildcard(Path.join(@root, "docs/*.md")) ++ [Path.join(@root, "README.md")]

  for path <- @guides do
    @path path
    test "the Elixir code in #{Path.relative_to(path, @root)} works" do
      for {code, line} <- blocks(@path, "elixir") do
        where = "#{Path.relative_to(@path, @root)}:#{line}"
        LynxCode.check!(code, where)
      end
    end
  end

  test "the examples on the Admin Console's Docs tab and in the Studio's texts work" do
    sections = Lyn.Dev.PortInfo.admin_docs()["sections"]
    examples = for %{"id" => id, "html" => html} <- sections, [code] <- Regex.scan(~r/<pre>(.*?)<\/pre>/s, html, capture: :all_but_first), do: {"admin docs, #{id}", LynxCode.unescape(code)}
    assert length(examples) > 12
    for {{where, code}, i} <- Enum.with_index(examples, 1), do: LynxCode.check!(code, "#{where}, example #{i}")

    for section <- sections, word <- ["Admin::", "Auth::", "$app", "#[", "PHP ", "@admin(", "-&gt; {"] do
      refute section["html"] =~ word, "PHP in the admin docs, #{section["id"]}: #{word}"
    end

    text = Lyn.Dev.PortInfo.admin_text()
    LynxCode.check!(text["emptyCode"], "the empty console's example")
    tab = %{"{nameJson}" => ~s("My \\"Tab\\""), "{name}" => "My Tab", "{iconJson}" => ~s("users"), "{descriptionJson}" => ~s(""), "{order}" => "1", "{nextOrder}" => "2", "{slug}" => "my-tab", "{slugIdent}" => "my_tab"}
    [boot, lynx] = String.split(Enum.reduce(tab, text["groupSnippet"], fn {name, value}, code -> String.replace(code, name, value) end), "\n\n", parts: 2)
    LynxCode.check!(boot, "a tab's example for the boot file")
    LynxCode.check!(lynx, "a tab's example for a .lynx file")

    # The code in the texts: a call, or the beginning of a declaration
    for {key, html} <- Map.merge(Lyn.Dev.PortInfo.studio_text(), text), key not in ["emptyCode", "groupSnippet", "bundlePlaceholder"],
        [code] <- Regex.scan(~r/<code>([^<]+)<\/code>/, html, capture: :all_but_first),
        code = LynxCode.unescape(code),
        String.contains?(code, "(") do
      LynxCode.check!(String.replace(code, "...", "[]"), "text #{key}")
    end
  end

  test "the middlewares that the Studio offers can be added as it shows them" do
    for %{"name" => name, "usage" => code} <- Lyn.Dev.Studio.middleware_samples(), do: LynxCode.check!(code, "middleware #{name}")
  end

  test "the JSON in the guides parses" do
    for path <- @guides, {code, line} <- blocks(path, "json") do
      assert match?({:ok, _}, JSON.decode(code)), "#{path}:#{line} isn't valid JSON"
    end
  end

  test "links between the guides lead somewhere" do
    for path <- @guides ++ [Path.join(@root, "llms.txt")],
        [_, target] <- Regex.scan(~r/\]\(([^)\s]+)\)/, File.read!(path)),
        not String.starts_with?(target, ["http://", "https://"]) do
      [file | anchor] = String.split(target, "#", parts: 2)
      full = if file == "", do: path, else: Path.expand(file, Path.dirname(path))
      assert File.exists?(full), "#{path} links to #{target}, which doesn't exist"

      case anchor do
        [id] -> assert id in anchors(full), "#{path} links to #{target}, but there is no such heading"
        [] -> :ok
      end
    end
  end

  defp blocks(path, lang) do
    path
    |> File.read!()
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.reduce({nil, []}, fn
      {"```" <> rest, n}, {nil, done} -> {{String.trim(rest), n + 1, []}, done}
      {"```", _}, {{l, n, lines}, done} -> {nil, [{l, Enum.join(Enum.reverse(lines), "\n"), n} | done]}
      {line, _}, {{l, n, lines}, done} -> {{l, n, [line | lines]}, done}
      _, acc -> acc
    end)
    |> elem(1)
    |> Enum.reverse()
    |> Enum.flat_map(fn {l, code, n} -> if l == lang, do: [{code, n}], else: [] end)
  end

  # As GitHub makes them: lowercase, without punctuation, spaces to dashes
  defp anchors(path) do
    for [_, title] <- Regex.scan(~r/^#+ (.+)$/m, File.read!(path)) do
      title |> String.downcase() |> String.replace(~r/[^\p{L}\p{N}\s_-]/u, "") |> String.trim() |> String.replace(" ", "-")
    end
  end
end
