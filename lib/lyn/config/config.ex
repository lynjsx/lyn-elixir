defmodule Lyn.Config.Config do
  @moduledoc """
  Static dot-notation configuration store supporting `.exs` files/directories and nested merging.
  """

  alias Lyn.State

  @ns :config
  @root_key :items

  def load(path, prefix \\ nil) when is_binary(path) do
    cond do
      File.dir?(path) ->
        path
        |> Path.join("*.exs")
        |> Path.wildcard()
        |> Enum.sort()
        |> Enum.each(fn file ->
          name = Path.basename(file, ".exs")
          {data, _} = Code.eval_file(file)

          if is_map(data) do
            key = if prefix, do: "#{prefix}.#{name}", else: name
            set(key, stringify_keys(data))
          end
        end)

      File.regular?(path) ->
        {data, _} = Code.eval_file(path)

        if is_map(data) do
          normalized = stringify_keys(data)
          if prefix, do: set(prefix, normalized), else: merge(normalized)
        end

      true ->
        :ok
    end

    :ok
  end

  def merge(values) when is_map(values) do
    current = all()
    merged = deep_merge(current, stringify_keys(values))
    State.put_global(@ns, @root_key, merged)
  end

  def set(key, value) when is_binary(key) do
    segments = String.split(key, ".")
    updated = put_nested(all(), segments, value)
    State.put_global(@ns, @root_key, updated)
  end

  def get(key, default \\ nil) when is_binary(key) do
    segments = String.split(key, ".")
    fetch_nested(all(), segments, default)
  end

  def has?(key) when is_binary(key) do
    segments = String.split(key, ".")
    fetch_nested(all(), segments, :__lyn_missing__) != :__lyn_missing__
  end

  def all do
    State.get_global(@ns, @root_key, %{})
  end

  def reset do
    State.put_global(@ns, @root_key, %{})
  end

  defp put_nested(map, [last], value) do
    base = if is_map(map), do: map, else: %{}
    Map.put(base, last, value)
  end

  defp put_nested(map, [head | rest], value) do
    base = if is_map(map), do: map, else: %{}
    child = Map.get(base, head)
    Map.put(base, head, put_nested(child, rest, value))
  end

  defp fetch_nested(map, [last], default) when is_map(map) do
    if Map.has_key?(map, last), do: Map.get(map, last), else: default
  end

  defp fetch_nested(map, [head | rest], default) when is_map(map) do
    if Map.has_key?(map, head), do: fetch_nested(Map.get(map, head), rest, default), else: default
  end

  defp fetch_nested(_, _, default), do: default

  defp deep_merge(a, b) when is_map(a) and is_map(b) do
    Map.merge(a, b, fn _k, v1, v2 ->
      if is_map(v1) and is_map(v2), do: deep_merge(v1, v2), else: v2
    end)
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn {k, v} ->
      {to_string(k), if(is_map(v), do: stringify_keys(v), else: v)}
    end)
  end
end
