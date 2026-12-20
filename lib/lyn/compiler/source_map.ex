defmodule Lyn.Compiler.SourceMap do
  @moduledoc """
  Where compiled browser code came from, so that DevTools and VS Code show the `.lynx` file and stop on its lines.

  The browser compiler marks each statement of an event handler with its place in the file (`mark/2`), and where the
  handler ends (`end_mark/0`). `strip/1` takes the marks out: that is what production gets. `debug_code/4` starts a line
  at each mark, so that no line holds a handler's statement and code that runs while the page loads, and adds a source map.

  A mark is `"\\x01" line ":" column "\\x02"`. Strings in generated code are JSON, which escapes control characters.
  """

  @b64 "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

  @doc "The mark of a statement at `line` and `column` (both from 1) of the source."
  def mark(line, column), do: "\x01#{line}:#{column}\x02"

  @doc "The mark of code that belongs to no line of the source."
  def end_mark, do: "\x01\x02"

  @doc "The code without its marks."
  def strip(js) when is_binary(js), do: String.replace(js, ~r/\x01[^\x02]*\x02/, "")

  @doc """
  The code to run while debugging: named `url`, with a map to the source at `file`.

  The map has the text of the handlers, at their lines, and nothing of the lines between them: what only the server does
  stays off the page, also where a development server is exposed by mistake.
  """
  def debug_code(js, url, source, file) do
    [first | parts] = Regex.split(~r/\x01[^\x02]*\x02/, js, include_captures: true) |> join_marks()

    {lines, {_, _, runs}} =
      Enum.map_reduce(parts, {0, 0, [[]]}, fn {mark, code}, {line, col, [run | runs]} ->
        case Regex.run(~r/\A\x01(\d+):(\d+)\x02\z/, mark, capture: :all_but_first) do
          nil ->
            {{code, ""}, {line, col, [[], run | runs]}}

          at ->
            [l, c] = Enum.map(at, &(String.to_integer(&1) - 1))
            {{code, vlq(0) <> vlq(0) <> vlq(l - line) <> vlq(c - col)}, {l, c, [[l + 1 | run] | runs]}}
        end
      end)

    # (code over several lines, which only the runtime's own pieces are, has the map of its first)
    mappings = Enum.map_join([{first, ""} | lines], ";", fn {code, segment} -> segment <> String.duplicate(";", lines_in(code) - 1) end)

    map = %{
      "version" => 3,
      "file" => url,
      "sources" => [file_url(file)],
      "sourcesContent" => [only_handlers(source, runs)],
      "names" => [],
      "mappings" => mappings
    }

    code = Enum.map_join([{first, ""} | lines], "\n", &elem(&1, 0))
    "#{code}\n//# sourceURL=#{url}\n//# sourceMappingURL=data:application/json;charset=utf-8;base64,#{Base.encode64(JSON.encode!(map))}\n"
  end

  # [code, mark, code, mark, code] as [code, {mark, code}, {mark, code}]
  defp join_marks([first | rest]), do: [first | rest |> Enum.chunk_every(2) |> Enum.map(&List.to_tuple/1)]

  defp lines_in(code), do: length(String.split(code, "\n"))

  # `runs`: the lines of the statements that stand together. Each run is kept from its first to its last line.
  defp only_handlers(source, runs) do
    keep = for [_ | _] = run <- runs, do: Enum.min(run)..Enum.max(run)

    source
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.map_join("\n", fn {text, n} -> if Enum.any?(keep, &(n in &1)), do: text, else: "" end)
  end

  @doc "The file:// URL of an absolute path, by which debuggers find the file; another path stays as it is."
  def file_url(path) do
    if Path.type(path) == :absolute do
      parts = path |> String.replace("\\", "/") |> String.trim_leading("/") |> String.split("/")
      "file:///" <> Enum.map_join(parts, "/", fn part -> if part =~ ~r/\A[A-Za-z]:\z/, do: part, else: URI.encode(part, &URI.char_unreserved?/1) end)
    else
      path
    end
  end

  def vlq(value) when is_integer(value) do
    v = if value < 0, do: Bitwise.bor(Bitwise.bsl(-value, 1), 1), else: Bitwise.bsl(value, 1)
    encode_vlq(v, [])
  end

  defp encode_vlq(v, acc) do
    digit = Bitwise.band(v, 31)
    rest = Bitwise.bsr(v, 5)
    digit = if rest > 0, do: Bitwise.bor(digit, 32), else: digit
    ch = :binary.at(@b64, digit)

    if rest > 0 do
      encode_vlq(rest, [ch | acc])
    else
      acc |> then(&[ch | &1]) |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end
end
