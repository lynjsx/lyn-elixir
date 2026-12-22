defmodule Lyn.Test.Contract do
  @moduledoc """
  The answers that Studio and the Admin Console have to give, as test/fixtures/studio-api.shapes writes them down (they
  are those of lyn-php): `check/3` compares an answer with them, names and types, nothing missing and nothing more.
  """

  @file_ Path.expand("../fixtures/studio-api.shapes", __DIR__)
  @external_resource @file_

  # What the contract says of the console in its text
  @in_words """
  login = {ok: true, user: {id: number|string|null, name: string|null, email: string|null, role: string|null}}
  dev-login = {ok: true, user: {id: number|string|null, name: string|null, email: string|null, role: string|null}}
  logout = {ok: true}
  invoke = {ok: true, status: number, result: any, durationMs: number}
  docs = {ok: true, sections: [{id: string, label: string, icon: string, keywords: string, html: string}]}
  """

  @doc "What is wrong with an answer: `[]` when it is as it should be. `seen` is a process's memory of what was there."
  def check(area, action, json) do
    shape = Map.fetch!(shapes(), {area, action})
    found = compare(shape, json, "#{area} #{action}")
    for {:seen, path} <- found, do: Process.put({__MODULE__, path}, true)
    found |> List.flatten() |> Enum.filter(&is_binary/1)
  end

  @doc "The actions of an area."
  def actions(area), do: for({{^area, action}, _} <- shapes(), do: action) |> Enum.sort()

  @doc "The names in the shapes that no answer so far had with something in it."
  def unseen do
    seen = for {{__MODULE__, path}, true} <- Process.get(), into: MapSet.new(), do: path
    for({{area, action}, shape} <- shapes(), path <- paths(shape, "#{area} #{action}"), path not in seen, do: path) |> Enum.uniq() |> Enum.sort()
  end

  # --- Comparing -------------------------------------------------------------------------------------------------------

  defp compare({:any_of, shapes}, value, path) do
    tried = Enum.map(shapes, &compare(&1, value, path))
    Enum.find(tried, fn found -> not Enum.any?(found, &is_binary/1) end) || Enum.min_by(tried, fn found -> Enum.count(found, &is_binary/1) end)
  end

  defp compare({:object, fields}, %{} = value, path) do
    named = for {{:name, name}, optional, shape} <- fields, do: {name, optional, shape}
    any = for {:any, _, shape} <- fields, do: shape

    wrong = for {name, false, _} <- named, not is_map_key(value, name), do: "#{path}: lacks #{name}"

    inside =
      Enum.flat_map(value, fn {name, item} ->
        case List.keyfind(named, name, 0) do
          {_, _, shape} -> [{:seen, "#{path}.#{name}"} | compare(shape, item, "#{path}.#{name}")]
          nil -> if any == [], do: ["#{path}: has #{name}, which isn't in the contract"], else: [{:seen, "#{path}.*"} | compare(hd(any), item, "#{path}.*")]
        end
      end)

    wrong ++ inside
  end

  defp compare({:list, shape}, value, path) when is_list(value), do: Enum.flat_map(value, &[{:seen, "#{path}[]"} | compare(shape, &1, "#{path}[]")])
  defp compare({:text, text}, text, _path), do: []
  defp compare(:any, _value, _path), do: []
  defp compare(:string, value, _path) when is_binary(value), do: []
  defp compare(:number, value, _path) when is_number(value), do: []
  defp compare(:bool, value, _path) when is_boolean(value), do: []
  defp compare(true, true, _path), do: []
  defp compare(nil, nil, _path), do: []
  defp compare(shape, value, path), do: ["#{path}: #{value |> inspect() |> String.slice(0, 80)} isn't #{inspect(shape) |> String.slice(0, 80)}"]

  # (what may be missing doesn't have to be seen)
  defp paths({:any_of, shapes}, path), do: Enum.flat_map(shapes, &paths(&1, path))
  defp paths({:list, shape}, path), do: ["#{path}[]" | paths(shape, "#{path}[]")]

  defp paths({:object, fields}, path) do
    Enum.flat_map(fields, fn
      {{:name, name}, false, shape} -> ["#{path}.#{name}" | paths(shape, "#{path}.#{name}")]
      {{:name, _}, true, _} -> []
      {:any, _, shape} -> ["#{path}.*" | paths(shape, "#{path}.*")]
    end)
  end

  defp paths(_, _path), do: []

  # --- Reading ---------------------------------------------------------------------------------------------------------

  defp shapes do
    case Process.get({__MODULE__, :shapes}) do
      nil ->
        [_, studio, admin] = @file_ |> File.read!() |> String.split(~r/^## \w+\n/m)
        shapes = Map.merge(read("studio", studio), read("admin", admin <> @in_words))
        Process.put({__MODULE__, :shapes}, shapes)
        shapes

      shapes ->
        shapes
    end
  end

  defp read(area, text) do
    ~r/"[^"]*"|<\w+>|[\w\/-]+|[{}\[\]:,|?=]/ |> Regex.scan(text) |> List.flatten() |> definitions(area, %{})
  end

  defp definitions([], _area, done), do: done

  defp definitions([name, "=" | rest], area, done) do
    {shape, rest} = shape(rest)
    definitions(rest, area, Map.put(done, {area, name}, shape))
  end

  defp shape(tokens) do
    {first, rest} = single(tokens)
    more(rest, [first])
  end

  defp more(["|" | rest], found) do
    {next, rest} = single(rest)
    more(rest, [next | found])
  end

  defp more(rest, [one]), do: {one, rest}
  defp more(rest, found), do: {{:any_of, Enum.reverse(found)}, rest}

  defp single(["{" | rest]), do: fields(rest, [])

  defp single(["[" | rest]) do
    {shape, ["]" | rest]} = shape(rest)
    {{:list, shape}, rest}
  end

  defp single(["\"" <> text | rest]), do: {{:text, String.trim_trailing(text, "\"")}, rest}
  defp single(["string" | rest]), do: {:string, rest}
  defp single(["number" | rest]), do: {:number, rest}
  defp single(["bool" | rest]), do: {:bool, rest}
  defp single(["null" | rest]), do: {nil, rest}
  defp single(["any" | rest]), do: {:any, rest}
  defp single(["true" | rest]), do: {true, rest}

  defp fields(["}" | rest], done), do: {{:object, Enum.reverse(done)}, rest}
  defp fields(["," | rest], done), do: fields(rest, done)

  defp fields([name | rest], done) do
    {optional, [":" | rest]} = if hd(rest) == "?", do: {true, tl(rest)}, else: {false, rest}
    {shape, rest} = shape(rest)
    key = if String.starts_with?(name, "<"), do: :any, else: {:name, name}
    fields(rest, [{key, optional, shape} | done])
  end
end
