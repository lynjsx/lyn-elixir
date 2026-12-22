defmodule Lyn.Lsp.Analyzer do
  @moduledoc "Static analysis engine powering `lynx lsp` (diagnostics, completions, hover, definition, documentSymbol)."

  alias Lyn.Compiler.{CompileError, FileCompiler}

  @lyn_completions [
    %{"label" => "state", "kind" => 3, "detail" => "Reactive component state", "insertText" => "state($1)"},
    %{"label" => "context", "kind" => 3, "detail" => "Shared page-wide context", "insertText" => "context(\"$1\", $2)"},
    %{"label" => "live", "kind" => 3, "detail" => "Realtime live() subscription", "insertText" => "live($1)"},
    %{"label" => "call", "kind" => 3, "detail" => "Reactive HTTP / upload / async wrapper", "insertText" => "call($1)"},
    %{"label" => "navigate", "kind" => 3, "detail" => "SPA navigation from event handler", "insertText" => "navigate(\"$1\")"},
    %{"label" => "is_allowed", "kind" => 3, "detail" => "Check RBAC Permission Object", "insertText" => "is_allowed(\"$1\")"},
    %{"label" => "z_index", "kind" => 3, "detail" => "Semantic Z-Index layer value", "insertText" => "z_index(:modal)"},
    %{"label" => "z_index_next", "kind" => 3, "detail" => "Allocate next Z-Index on layer", "insertText" => "z_index_next(:modal)"},
    %{"label" => "z_index_release", "kind" => 3, "detail" => "Release Z-Index value", "insertText" => "z_index_release(:modal, $1)"},
    %{"label" => "Page.title", "kind" => 2, "detail" => "Set document <title>", "insertText" => "Page.title(\"$1\")"},
    %{"label" => "Page.meta", "kind" => 2, "detail" => "Add escaped <meta> tag", "insertText" => "Page.meta(\"$1\", \"$2\")"},
    %{"label" => "Page.redirect", "kind" => 2, "detail" => "Same-origin redirect", "insertText" => "Page.redirect(\"$1\")"},
    %{"label" => "Page.path", "kind" => 2, "detail" => "Current request pathname", "insertText" => "Page.path()"},
    %{"label" => "@route", "kind" => 14, "detail" => "Declare page or JSON endpoint route", "insertText" => "@route \"/$1\""},
    %{"label" => "@auth", "kind" => 14, "detail" => "Require authentication or ability", "insertText" => "@auth"},
    %{"label" => "@rate_limit", "kind" => 14, "detail" => "Apply fixed-window rate limit", "insertText" => "@rate_limit max: 60, decay: 60"},
    %{"label" => "@permission", "kind" => 14, "detail" => "Enforce RBAC Permission Object", "insertText" => "@permission \"$1\""},
    %{"label" => "@admin", "kind" => 14, "detail" => "Expose in /_lyn/admin Console", "insertText" => "@admin group: \"$1\", type: :table"},
    %{"label" => "@service", "kind" => 14, "detail" => "Assign function to microservice", "insertText" => "@service \"$1\""}
  ]

  def diagnostics(uri, text) do
    path = uri_to_path(uri)

    try do
      _ = FileCompiler.compile_source(text, file: path)
      []
    rescue
      e in CompileError ->
        line = max(0, (e.line || 1) - 1)
        col = text |> String.split("\n") |> Enum.at(line, "") |> utf16_column((e.column || 1) - 1)

        [
          %{
            "range" => %{
              "start" => %{"line" => line, "character" => col},
              "end" => %{"line" => line, "character" => col + 10}
            },
            "severity" => 1,
            "source" => "lyn-elixir",
            "message" => e.message
          }
        ]

      e ->
        [
          %{
            "range" => %{"start" => %{"line" => 0, "character" => 0}, "end" => %{"line" => 0, "character" => 1}},
            "severity" => 1,
            "source" => "lyn-elixir",
            "message" => Exception.message(e)
          }
        ]
    end
  end

  def completions(_uri, text, _pos) do
    local_comps =
      Regex.scan(~r/\b(?:def|defcomponent)\s+([A-Z][A-Za-z0-9_]*)/, text)
      |> Enum.map(fn [_, name] -> %{"label" => name, "kind" => 7, "detail" => ".lynx Component"} end)

    local_fns =
      Regex.scan(~r/\bdef\s+([a-z_][A-Za-z0-9_]*)/, text)
      |> Enum.map(fn [_, name] -> %{"label" => name, "kind" => 3, "detail" => "Server function"} end)

    @lyn_completions ++ local_comps ++ local_fns
  end

  def hover(_uri, text, %{"line" => line, "character" => ch}) do
    word = word_at(text, line, ch)

    case Enum.find(@lyn_completions, &(&1["label"] == word or String.ends_with?(&1["label"], "." <> word))) do
      nil -> nil
      item -> %{"contents" => %{"kind" => "markdown", "value" => "**`#{item["label"]}`** — #{item["detail"]}"}}
    end
  end

  def hover(_, _, _), do: nil

  def definition(uri, text, %{"line" => line, "character" => ch}) do
    word = word_at(text, line, ch)

    if word == "" do
      nil
    else
      lines = String.split(text, "\n")

      Enum.with_index(lines)
      |> Enum.find_value(fn {l, idx} ->
        if Regex.match?(~r/\b(?:def|defp|defcomponent)\s+#{Regex.escape(word)}\b/, l) do
          %{
            "uri" => uri,
            "range" => %{
              "start" => %{"line" => idx, "character" => 0},
              "end" => %{"line" => idx, "character" => String.length(l)}
            }
          }
        end
      end)
    end
  end

  def document_symbols(text) do
    text
    |> String.split("\n")
    |> Enum.with_index()
    |> Enum.flat_map(fn {line, idx} ->
      cond do
        m = Regex.run(~r/^\s*(?:def|defcomponent)\s+([A-Z][A-Za-z0-9_]*)/, line) ->
          [_, name] = m
          [symbol_item(name, 5, idx, line)]

        m = Regex.run(~r/^\s*defp?\s+([a-z_][A-Za-z0-9_]*)/, line) ->
          [_, name] = m
          [symbol_item(name, 12, idx, line)]

        true ->
          []
      end
    end)
  end

  defp symbol_item(name, kind, idx, line) do
    range = %{"start" => %{"line" => idx, "character" => 0}, "end" => %{"line" => idx, "character" => String.length(line)}}
    %{"name" => name, "kind" => kind, "range" => range, "selectionRange" => range}
  end

  defp word_at(text, line, ch) do
    l = text |> String.split("\n") |> Enum.at(line, "")
    {before, after_s} = split_utf16(l, ch)
    left = case Regex.run(~r/([@A-Za-z0-9_.]*)\z/, before) do [_, w] -> w; _ -> "" end
    right = case Regex.run(~r/^([A-Za-z0-9_?!]*)/, after_s) do [_, w] -> w; _ -> "" end
    left <> right
  end

  # Editors count UTF-16 units, the compiler bytes
  defp utf16_column(line, bytes) do
    line |> binary_part(0, min(max(0, bytes), byte_size(line))) |> utf16_length()
  end

  defp utf16_length(text) do
    for <<byte <- text>>, reduce: 0 do
      n when byte >= 0xF0 -> n + 2
      n when byte < 0x80 or byte >= 0xC0 -> n + 1
      n -> n
    end
  end

  defp split_utf16(line, units) do
    before =
      line
      |> String.codepoints()
      |> Enum.reduce_while({"", max(0, units)}, fn c, {taken, left} ->
        if left > 0, do: {:cont, {taken <> c, left - utf16_length(c)}}, else: {:halt, {taken, 0}}
      end)
      |> elem(0)

    {before, binary_part(line, byte_size(before), byte_size(line) - byte_size(before))}
  end

  def uri_to_path("file://" <> rest), do: URI.decode(rest)
  def uri_to_path(other), do: other
end

defmodule Lyn.Lsp.Server do
  @moduledoc "LSP 3.17 JSON-RPC 2.0 server over stdio (`lynx lsp`)."

  alias Lyn.Lsp.{Analyzer, HostCheck}

  @version "0.4.1"

  def handle_message(msg, state) when is_map(msg) do
    method = msg["method"]
    id = msg["id"]
    params = msg["params"] || %{}

    case method do
      "initialize" ->
        res = %{
          "capabilities" => %{
            "textDocumentSync" => %{"openClose" => true, "change" => 1, "save" => %{"includeText" => true}},
            "completionProvider" => %{"triggerCharacters" => ["<", ":", "@", ".", " "]},
            "hoverProvider" => true,
            "definitionProvider" => true,
            "documentSymbolProvider" => true
          },
          "serverInfo" => %{"name" => "lyn-elixir-lsp", "version" => @version}
        }

        {[rpc_result(id, res)], state}

      "initialized" ->
        {[], state}

      "shutdown" ->
        {[rpc_result(id, nil)], Map.put(state, :shutdown, true)}

      "exit" ->
        {[], Map.put(state, :exit, true)}

      "textDocument/didOpen" ->
        td = params["textDocument"] || %{}
        text_changed(td["uri"] || "", td["text"] || "", 0, state)

      "textDocument/didChange" ->
        uri = get_in(params, ["textDocument", "uri"]) || ""
        text = case params["contentChanges"] do [%{"text" => t} | _] -> t; _ -> Map.get(state.docs, uri, "") end
        text_changed(uri, text, nil, state)

      "textDocument/didSave" ->
        uri = get_in(params, ["textDocument", "uri"]) || ""
        text_changed(uri, params["text"] || Map.get(state.docs, uri, ""), 0, state)

      "textDocument/didClose" ->
        uri = get_in(params, ["textDocument", "uri"]) || ""
        docs = Map.delete(state.docs, uri)

        case state do
          %{checker: pid} when is_pid(pid) ->
            HostCheck.closed(pid, uri)
            {[], %{state | docs: docs}}

          _ ->
            {[notify("textDocument/publishDiagnostics", %{"uri" => uri, "diagnostics" => []})], %{state | docs: docs}}
        end

      "textDocument/completion" ->
        uri = get_in(params, ["textDocument", "uri"]) || ""
        text = Map.get(state.docs, uri, "")
        items = Analyzer.completions(uri, text, params["position"] || %{})
        {[rpc_result(id, %{"isIncomplete" => false, "items" => items})], state}

      "textDocument/hover" ->
        uri = get_in(params, ["textDocument", "uri"]) || ""
        text = Map.get(state.docs, uri, "")
        {[rpc_result(id, Analyzer.hover(uri, text, params["position"] || %{}))], state}

      "textDocument/definition" ->
        uri = get_in(params, ["textDocument", "uri"]) || ""
        text = Map.get(state.docs, uri, "")
        {[rpc_result(id, Analyzer.definition(uri, text, params["position"] || %{}))], state}

      "textDocument/documentSymbol" ->
        uri = get_in(params, ["textDocument", "uri"]) || ""
        text = Map.get(state.docs, uri, "")
        {[rpc_result(id, Analyzer.document_symbols(text))], state}

      _ ->
        if id != nil do
          {[rpc_error(id, -32601, "Method not found: #{method}")], state}
        else
          {[], state}
        end
    end
  end

  # Lyn's diagnostics at once. With a checker (the server over stdio), it publishes them, and then the Elixir compiler's
  # (`delay` ms after the change; nil: its usual delay after typing).
  defp text_changed(uri, text, delay, state) do
    docs = Map.put(state.docs, uri, text)
    diag = Analyzer.diagnostics(uri, text)

    case state do
      %{checker: pid} when is_pid(pid) ->
        HostCheck.changed(pid, uri, text, diag, delay)
        {[], %{state | docs: docs}}

      _ ->
        {[notify("textDocument/publishDiagnostics", %{"uri" => uri, "diagnostics" => diag})], %{state | docs: docs}}
    end
  end

  def frame(map) when is_map(map) do
    json = JSON.encode!(map)
    "Content-Length: #{byte_size(json)}\r\n\r\n#{json}"
  end

  def run_stdio do
    # Messages are bytes with their number in front. With any other encoding, Erlang converts them on the way.
    :ok = :io.setopts(:standard_io, encoding: :latin1)
    # (it writes every message, so that the compiler's diagnostics never overtake newer ones)
    {:ok, checker} = HostCheck.start_link(fn message -> IO.binwrite(:stdio, frame(message)) end)
    loop(%{docs: %{}, shutdown: false, exit: false, checker: checker})
  end

  defp loop(%{exit: true, shutdown: shutdown?, checker: checker}) do
    GenServer.call(checker, :busy?)
    if(shutdown?, do: 0, else: 1)
  end

  defp loop(state) do
    case read_frame() do
      :eof ->
        GenServer.call(state.checker, :busy?)
        0

      {:ok, raw} ->
        {replies, next_state} =
          case JSON.decode(raw) do
            {:ok, msg} when is_map(msg) -> handle_message(msg, state)
            _ -> {[rpc_error(nil, -32700, "Parse error")], state}
          end

        Enum.each(replies, &HostCheck.write(state.checker, &1))
        loop(next_state)
    end
  end

  defp read_frame do
    case read_headers(nil) do
      :eof -> :eof
      {:ok, len} when is_integer(len) and len > 0 ->
        case IO.binread(:stdio, len) do
          data when is_binary(data) and byte_size(data) == len -> {:ok, data}
          _ -> :eof
        end
      _ -> :eof
    end
  end

  defp read_headers(len) do
    case IO.binread(:stdio, :line) do
      end_or_error when not is_binary(end_or_error) ->
        :eof

      line ->
        trimmed = String.trim(line)

        cond do
          trimmed == "" ->
            {:ok, len}

          String.starts_with?(String.downcase(trimmed), "content-length:") ->
            val = trimmed |> String.split(":", parts: 2) |> List.last() |> String.trim() |> String.to_integer()
            read_headers(val)

          true ->
            read_headers(len)
        end
    end
  end

  defp rpc_result(id, result), do: %{"jsonrpc" => "2.0", "id" => id, "result" => result}
  defp rpc_error(id, code, msg), do: %{"jsonrpc" => "2.0", "id" => id, "error" => %{"code" => code, "message" => msg}}
  defp notify(method, params), do: %{"jsonrpc" => "2.0", "method" => method, "params" => params}
end
