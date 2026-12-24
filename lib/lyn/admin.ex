defmodule Lyn.Admin do
  @moduledoc """
  What the Admin Console shows besides the functions marked `@admin`: the tabs' icons and order (`group/2`), and functions
  registered in code (`register/3`), usually in `app/boot.exs`.
  """

  alias Lyn.State

  @ns :admin_registry
  @types ~w(table stats form action log detail chart import custom)

  @doc "The kinds of panels."
  def types, do: @types

  @doc "Whether a panel of this type loads by itself when its form needs nothing filled in."
  def default_auto_load(type), do: to_string(type) in ~w(table stats log detail chart)

  @doc "Sets how the tab `name` looks. Options: `icon:`, `order:` (100), `description:`. Upper and lower case are the same tab."
  def group(name, opts \\ []) when is_binary(name) do
    clean = String.trim(name)
    if clean == "", do: raise(ArgumentError, "Admin group name cannot be empty")
    entry = %{name: clean, icon: to_string(opts[:icon] || ""), order: opts[:order] || 100, description: to_string(opts[:description] || "")}
    State.put_global(@ns, :groups, Map.put(groups(), String.downcase(clean), entry))
    :ok
  end

  @doc """
  Adds a panel that runs `handler`: a function of nothing, of the arguments (a map), or of the arguments and the request.
  It takes the options of `@admin`. The function can't say what its arguments are, so `fields:` names them.
  """
  def register(id, handler, opts \\ []) when is_binary(id) and is_function(handler) do
    clean = String.trim(id)
    if clean == "", do: raise(ArgumentError, "Admin item id cannot be empty")
    {:arity, arity} = Function.info(handler, :arity)
    if arity > 2, do: raise(ArgumentError, "An admin handler takes nothing, the arguments, or the arguments and the request, not #{arity} arguments")

    options = Map.new(opts)
    type!(options[:type])
    State.put_global(@ns, :registered, Map.put(registered(), clean, %{id: clean, handler: handler, options: options}))
    :ok
  end

  @doc "A panel's type as text. nil when there is none; one that doesn't exist is an ArgumentError."
  def type!(nil), do: nil

  def type!(type) do
    name = if is_binary(type) or is_atom(type), do: type |> to_string() |> String.trim() |> String.downcase()
    if name in @types, do: name, else: raise(ArgumentError, "Invalid admin type #{inspect(type)}. It is one of: #{Enum.join(@types, ", ")}")
  end

  @doc "The tabs that `group/2` set, by name in lower case."
  def groups, do: State.get_global(@ns, :groups, %{})

  @doc "What `register/3` added, by id."
  def registered, do: State.get_global(@ns, :registered, %{})

  def reset do
    State.clear_global(@ns)
    :ok
  end
end
