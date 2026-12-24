defmodule Lyn.Http.SafeJson do
  @moduledoc """
  JSON for Studio, the Admin Console and data inside pages, which is always valid and never raises: bytes that aren't
  UTF-8 are replaced, a whole number past 2^53 is text (JavaScript would round it), and a term that JSON has no word for
  (a tuple, a pid, a struct) is shown as text.

  `{:object, [{name, value}]}` is an object that keeps its order.
  """

  @largest 9_007_199_254_740_991

  @doc "The JSON text of any term."
  def encode(term), do: term |> value() |> IO.iodata_to_binary()

  @doc "JSON for a <script> in a page: nothing in it ends the script or an attribute."
  def encode_for_script(term), do: term |> encode() |> script_safe()

  @doc "JSON text, safe in a <script>: `<`, `>`, `&` and `'` can only be inside its strings, so they can be escaped there."
  def script_safe(json) do
    json
    |> String.replace("<", "\\u003C")
    |> String.replace(">", "\\u003E")
    |> String.replace("&", "\\u0026")
    |> String.replace("'", "\\u0027")
    |> String.replace("\\\"", "\\u0022")
    |> String.replace("\u2028", "\\u2028")
    |> String.replace("\u2029", "\\u2029")
  end

  defp value(nil), do: "null"
  defp value(true), do: "true"
  defp value(false), do: "false"
  defp value(text) when is_binary(text), do: string(text)
  defp value(number) when is_integer(number) and number in -@largest..@largest, do: Integer.to_string(number)
  defp value(number) when is_integer(number), do: string(Integer.to_string(number))
  defp value(number) when is_float(number), do: Float.to_string(number)
  defp value(atom) when is_atom(atom), do: string(Atom.to_string(atom))
  defp value({:object, pairs}) when is_list(pairs), do: object(pairs)
  defp value(%Lyn.Db.Model{} = record), do: value(Lyn.Db.Model.to_map(record))

  defp value(%module{} = struct) do
    cond do
      module in [Date, Time, DateTime, NaiveDateTime, URI, Decimal] -> string(to_string(struct))
      is_exception(struct) -> string(Exception.message(struct))
      true -> struct |> Map.from_struct() |> value()
    end
  end

  defp value(map) when is_map(map), do: map |> Enum.map(fn {k, v} -> {k, v} end) |> object()

  defp value(list) when is_list(list) do
    if List.improper?(list), do: string(inspect(list)), else: [?[, list |> Enum.map(&value/1) |> Enum.intersperse(?,), ?]]
  end

  defp value(other), do: string(inspect(other))

  defp object(pairs) do
    [?{, pairs |> Enum.map(fn {k, v} -> [string(key(k)), ?:, value(v)] end) |> Enum.intersperse(?,), ?}]
  end

  defp key(name) when is_binary(name), do: name
  defp key(name) when is_atom(name) or is_number(name), do: to_string(name)
  defp key(name), do: inspect(name)

  defp string(text), do: text |> String.replace_invalid() |> JSON.encode_to_iodata!()
end
