defmodule Lyn.Compiler.SourceMap do
  @moduledoc """
  Source Map v3 (VLQ) generator for `.lynx` -> browser JS compilation.
  Supports stripping inline source markers for production and emitting inline base64
  source maps (`//# sourceURL=` + `//# sourceMappingURL=`) for dev mode.
  """

  @b64 "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

  def mark(offset, path), do: "\x01#{offset}@#{path}\x02"

  def strip(js) when is_binary(js) do
    js
    |> String.replace(~r/\x01[^\x02]*\x02/, "")
    |> String.replace(~r/\bdebugger;/, "")
  end

  def debug_code(js, source_url, source_content, source_file \\ nil) do
    clean_js = strip(js)
    file_name = source_file || source_url
    mappings = build_mappings(js, source_content)

    map_json =
      JSON.encode!(%{
        "version" => 3,
        "file" => Path.basename(source_url),
        "sources" => [file_name],
        "sourcesContent" => [source_content || ""],
        "names" => [],
        "mappings" => mappings
      })

    b64 = Base.encode64(map_json)
    "#{clean_js}\n//# sourceURL=lyn:///#{source_url}\n//# sourceMappingURL=data:application/json;charset=utf-8;base64,#{b64}\n"
  end

  defp build_mappings(js, source_content) do
    lines = String.split(js, "\n")
    src = source_content || ""

    {encoded_lines, _state} =
      Enum.map_reduce(lines, {0, 0, 0}, fn line, {prev_src_line, prev_src_col, _} ->
        {segments, new_sl, new_sc} = encode_line_marks(line, src, prev_src_line, prev_src_col)
        {Enum.join(segments, ","), {new_sl, new_sc, 0}}
      end)

    Enum.join(encoded_lines, ";")
  end

  defp encode_line_marks(line, src, prev_sl, prev_sc) do
    Regex.scan(~r/\x01(\d+)@[^\x02]*\x02/, line, return: :index)
    |> Enum.reduce({[], 0, prev_sl, prev_sc, 0}, fn [{m_start, m_len}, {o_start, o_len}], {segs, prev_gc, psl, psc, stripped_so_far} ->
      gen_col = m_start - stripped_so_far
      offset = binary_part(line, o_start, o_len) |> String.to_integer()
      {sl1, sc1} = Lyn.Compiler.CompileError.line_col(src, offset)
      sl = max(0, sl1 - 1)
      sc = max(0, sc1 - 1)

      seg =
        vlq(gen_col - prev_gc) <>
          vlq(0) <>
          vlq(sl - psl) <>
          vlq(sc - psc)

      {segs ++ [seg], gen_col, sl, sc, stripped_so_far + m_len}
    end)
    |> then(fn {segs, _pgc, sl, sc, _} -> {segs, sl, sc} end)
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
