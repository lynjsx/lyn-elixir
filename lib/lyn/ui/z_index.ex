defmodule Lyn.Ui.ZIndex do
  @moduledoc """
  Semantic Z-Index layer manager with exact SSR and browser JS (`runtime/elixir.js`) parity.
  """

  alias Lyn.State

  @ns :z_index
  @default_layers %{
    "base" => 0,
    "sticky" => 100,
    "dropdown" => 200,
    "overlay" => 300,
    "drawer" => 400,
    "modal" => 500,
    "popover" => 600,
    "toast" => 700,
    "tooltip" => 800
  }

  def default_layers, do: @default_layers

  def configure(custom_layers, opts \\ []) when is_map(custom_layers) do
    replace = Keyword.get(opts, :replace, false)
    normalized = Map.new(custom_layers, fn {k, v} -> {to_string(k), trunc(v)} end)
    base = if replace, do: %{}, else: layers()
    State.put_global(@ns, :layers, Map.merge(base, normalized))
  end

  def layers do
    State.get_global(@ns, :layers, @default_layers)
  end

  def layer(name \\ "base", offset \\ 0) do
    key = to_string(name)
    base = Map.get(layers(), key, 0)
    base + trunc(offset)
  end

  def next(layer_name \\ "modal") do
    key = to_string(layer_name)
    base = Map.get(layers(), key, 0)
    stacks = State.pget(:lyn_z_stacks, %{})
    st = Map.get(stacks, key, [])
    top = if st == [], do: base, else: Enum.max(st)
    val = top + 1
    State.pput(:lyn_z_stacks, Map.put(stacks, key, st ++ [val]))
    val
  end

  def current(layer_name \\ "modal") do
    key = to_string(layer_name)
    base = Map.get(layers(), key, 0)
    stacks = State.pget(:lyn_z_stacks, %{})
    st = Map.get(stacks, key, [])
    if st == [], do: base, else: Enum.max(st)
  end

  def release(layer_name, value) do
    key = to_string(layer_name)
    target = trunc(value)
    stacks = State.pget(:lyn_z_stacks, %{})
    st = Map.get(stacks, key, [])

    case Enum.reverse(st) |> Enum.find_index(&(&1 == target)) do
      nil ->
        false

      rev_idx ->
        idx = length(st) - 1 - rev_idx
        updated = List.delete_at(st, idx)
        State.pput(:lyn_z_stacks, Map.put(stacks, key, updated))
        true
    end
  end

  def stack(layer_name) do
    key = to_string(layer_name)
    State.pget(:lyn_z_stacks, %{}) |> Map.get(key, [])
  end

  def css_vars(selector \\ ":root") do
    decls =
      layers()
      |> Enum.sort_by(fn {_, v} -> v end)
      |> Enum.map_join("", fn {k, v} -> "--z-#{k}:#{v};" end)

    "#{selector}{#{decls}}"
  end

  def reset do
    State.clear_global(@ns)
    State.pdelete(:lyn_z_stacks)
  end
end
