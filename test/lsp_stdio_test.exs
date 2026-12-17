defmodule Lyn.LspStdioTest do
  @moduledoc "`lynx lsp` as an editor starts it: a program of its own, with the editor's locale, and bytes over a pipe."
  use ExUnit.Case, async: true

  alias Lyn.Lsp.Analyzer

  @uri "file:///x/card.lynx"

  # Sends messages to a fresh server and returns its answers by id, and its notifications under :notes
  defp talk(messages, locale) do
    input = Enum.map_join(messages, fn m -> body = JSON.encode!(m); "Content-Length: #{byte_size(body)}\r\n\r\n#{body}" end)
    ebin = :lyn |> :code.lib_dir() |> to_string() |> Path.join("ebin")
    path = Path.join(System.tmp_dir!(), "lyn_lsp_#{System.unique_integer([:positive])}")
    File.write!(path, input)
    on_exit(fn -> File.rm(path) end)

    {output, status} =
      System.cmd("sh", ["-c", "exec elixir --erl '-kernel standard_io_encoding latin1' -pa \"$1\" -e 'Lyn.Cli.Application.main([\"lsp\"])' < \"$2\"", "sh", ebin, path], env: [{"LC_ALL", locale}, {"LANG", locale}])

    assert status == 0
    frames(output, %{notes: []})
  end

  defp frames("", acc), do: acc

  defp frames("Content-Length: " <> rest, acc) do
    {length, "\r\n\r\n" <> rest} = Integer.parse(rest)
    <<body::binary-size(^length), rest::binary>> = rest
    message = JSON.decode!(body)
    acc = if id = message["id"], do: Map.put(acc, id, message["result"]), else: Map.update!(acc, :notes, &(&1 ++ [message["params"]]))
    frames(rest, acc)
  end

  defp open(text), do: %{"jsonrpc" => "2.0", "method" => "textDocument/didOpen", "params" => %{"textDocument" => %{"uri" => @uri, "text" => text}}}

  defp ask(id, method, line, character) do
    %{"jsonrpc" => "2.0", "id" => id, "method" => "textDocument/#{method}", "params" => %{"textDocument" => %{"uri" => @uri}, "position" => %{"line" => line, "character" => character}}}
  end

  for locale <- ["en_US.UTF-8", "C"] do
    test "text in any script, with #{locale}" do
      text = "def Card(t) do\n  n = state(\"1 € 👍 日本\")\n  <p>{n} {t}</p>\nend\n"

      answers =
        talk(
          [
            %{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => %{}},
            open(text),
            ask(2, "hover", 1, 8),
            ask(3, "completion", 1, 8),
            open("def Card() do\n  <p>€ 👍</b>\nend\n"),
            %{"jsonrpc" => "2.0", "id" => 4, "method" => "shutdown"},
            %{"jsonrpc" => "2.0", "method" => "exit"}
          ],
          unquote(locale)
        )

      assert %{"serverInfo" => _} = answers[1]
      assert answers[2]["contents"]["value"] == "**`state`** — Reactive component state"
      assert Enum.any?(answers[3]["items"], &(&1["label"] == "Card"))
      assert Map.has_key?(answers, 4)
      assert [%{"diagnostics" => []}, %{"diagnostics" => [problem]}] = answers.notes
      assert problem["message"] =~ "Mismatched closing tag"
      # Editors count in UTF-16: the thumb is two
      assert problem["range"]["start"] == %{"line" => 1, "character" => 9}
    end
  end

  test "words are found behind characters that take more than one place" do
    text = "def Card() do\n  x = {\"👍€\", state(1)}\nend\n"
    character = 2 + String.length("x = {\"") + 3 + String.length("\", sta")
    assert %{"contents" => %{"value" => "**`state`**" <> _}} = Analyzer.hover(@uri, text, %{"line" => 1, "character" => character})
  end
end
