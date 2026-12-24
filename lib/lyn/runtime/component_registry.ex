defmodule Lyn.Runtime.ComponentRegistry do
  @moduledoc """
  Global registry of compiled `.lynx` components, render stack coordinator,
  `@permission` attribute enforcement, server-call remembrance, and per-page script collector.
  """

  alias Lyn.Config.Env
  alias Lyn.Permissions
  alias Lyn.Runtime.{BrowserRuntime, ComponentContext, RawHtml}
  alias Lyn.State

  @ns :components

  def register(fqn, entry) when is_binary(fqn) and is_map(entry) do
    key = String.downcase(fqn)
    State.put_global(@ns, {:comp, key}, Map.put(entry, :fqn, fqn))

    short = fqn |> String.split(".") |> List.last()

    if short do
      shorts = State.get_global(@ns, :shorts, %{})
      list = Map.get(shorts, String.downcase(short), [])
      updated = if key in list, do: list, else: list ++ [key]
      State.put_global(@ns, :shorts, Map.put(shorts, String.downcase(short), updated))
    end

    :ok
  end

  @doc "Forgets a component that `file` no longer has. One with the same name from another file stays."
  def unregister(fqn, file) when is_binary(fqn) do
    key = String.downcase(fqn)

    case State.get_global(@ns, {:comp, key}) do
      %{file: ^file} ->
        State.delete_global(@ns, {:comp, key})
        short = fqn |> String.split(".") |> List.last() |> String.downcase()
        shorts = State.get_global(@ns, :shorts, %{})
        State.put_global(@ns, :shorts, Map.update(shorts, short, [], &List.delete(&1, key)))

      _ ->
        :ok
    end
  end

  def get(name) when is_binary(name) do
    key = String.downcase(name)

    case State.get_global(@ns, {:comp, key}) do
      nil ->
        case State.get_global(@ns, :shorts, %{}) |> Map.get(key) do
          [only] -> State.get_global(@ns, {:comp, only})
          _ -> nil
        end

      entry ->
        entry
    end
  end

  def all do
    State.list_global(@ns)
    |> Enum.filter(fn {k, _} -> match?({:comp, _}, k) end)
    |> Enum.map(fn {_, v} -> v end)
  end

  def set_debug(flag), do: State.put_global(@ns, :debug, !!flag)

  # H-02: Debug source maps are always false in production
  def debug? do
    not Env.is_production?() and State.get_global(@ns, :debug, false)
  end

  def set_id_prefix(prefix), do: State.pput(:lyn_comp_prefix, prefix)
  def id_prefix, do: State.pget(:lyn_comp_prefix, "pe-")

  def reset_used do
    State.pput(:lyn_comp_used, [])
    State.pput(:lyn_comp_counter, 0)
    State.pput(:lyn_comp_stack, [])
    State.pput(:lyn_comp_plain_depth, 0)
    :ok
  end

  def current_context do
    case State.pget(:lyn_comp_stack, []) do
      [top | _] -> top
      [] -> nil
    end
  end

  def remember(fqn, fun, args \\ []) when is_function(fun, 0) do
    res = fun.()

    if ctx_ref = current_context() do
      ComponentContext.record_call(ctx_ref, fqn, args, res)
    end

    res
  end

  def render(name, props \\ %{}, children \\ nil, opts \\ []) when is_binary(name) do
    entry =
      get(name) ||
        raise RuntimeError, "Unknown Lyn component <#{name}>"

    in_block = Keyword.get(opts, :in_block, false)

    # Enforce @permission attributes on component (H-13)
    perms = Map.get(entry, :permissions, [])

    denied =
      Enum.find(perms, fn p ->
        Map.get(p, :enforce, true) and not Permissions.allowed?(p.key)
      end)

    if denied do
      RawHtml.new(Map.get(denied, :fallback, ""))
    else
      plain_depth = State.pget(:lyn_comp_plain_depth, 0)
      plain = in_block or plain_depth > 0

      counter = State.pget(:lyn_comp_counter, 0)
      State.pput(:lyn_comp_counter, counter + 1)
      inst_id = "#{id_prefix()}#{counter}"

      ctx_ref = ComponentContext.new(inst_id, entry.fqn, plain: plain)
      stack = State.pget(:lyn_comp_stack, [])
      State.pput(:lyn_comp_stack, [ctx_ref | stack])
      if in_block, do: State.pput(:lyn_comp_plain_depth, plain_depth + 1)

      try do
        props_map = normalize_props(props, children)
        rendered = entry.render_fn.(props_map, children, ctx_ref)
        ctx = ComponentContext.get(ctx_ref)

        if ctx.interactive do
          if Keyword.get(opts, :live_children, false), do: refuse_live_children(entry)
          mark_used(entry.fqn)
        end

        # Merge remembered calls from taken-over plain child up to parent island
        if plain and stack != [] and map_size(ctx.calls) > 0 do
          parent_ref = hd(stack)

          ComponentContext.update(parent_ref, fn p ->
            %{p | calls: Map.merge(p.calls, ctx.calls)}
          end)
        end

        ComponentContext.wrap_output(ctx_ref, rendered)
      after
        State.pput(:lyn_comp_stack, stack)
        # (the number that its live values begin at is for this page alone)
        if stack == [], do: State.pdelete(:lyn_live_cursor)
        if in_block, do: State.pput(:lyn_comp_plain_depth, plain_depth)
        ComponentContext.cleanup(ctx_ref)
      end
    end
  end

  # An island owns the markup inside it, so its parent's bindings and handlers there would never run
  defp refuse_live_children(entry) do
    raise RuntimeError,
          "<#{entry.name}> has state or handlers of its own, so the markup given to it as children can't follow the state of " <>
            "the component around it. Put that markup next to <#{entry.name}>, or give the state to a component inside it"
  end

  def used_components do
    State.pget(:lyn_comp_used, [])
  end

  def collect_scripts(opts \\ []) do
    used = used_components()

    if used == [] do
      ""
    else
      # A source map holds the whole file, server functions included: only for the developer (see Studio.shows_source?/2)
      maps? = State.pget(:lyn_source_maps, false)

      js_parts =
        used
        |> Enum.uniq()
        |> Enum.map(fn fqn ->
          entry = get(fqn) || %{}

          if debug?() and entry[:debug_js] not in [nil, ""] do
            State.pput(:lyn_two_versions, true)
            if maps?, do: entry[:debug_js], else: entry[:js]
          else
            entry[:js] || ""
          end
        end)
        |> Enum.reject(&(&1 == ""))

      combined = Enum.join(js_parts, "\n")

      if combined == "" do
        ""
      else
        BrowserRuntime.with_components(combined, opts)
      end
    end
  end

  @doc "Whether the browser code of the page's components asks what the visitor may do. Only such a page needs the list, which is in the database."
  def asks_for_permissions?, do: Enum.any?(used_components(), &String.contains?((get(&1) || %{})[:js] || "", ["is_allowed", "isAllowed"]))

  def reset do
    State.clear_global(@ns)
    reset_used()
    :ok
  end

  defp mark_used(fqn) do
    used = State.pget(:lyn_comp_used, [])
    unless fqn in used, do: State.pput(:lyn_comp_used, used ++ [fqn])
  end

  defp normalize_props(props, children) when is_map(props) do
    base = Map.new(props, fn {k, v} -> {to_string(k), v} end)
    if children != nil and not Map.has_key?(base, "children"), do: Map.put(base, "children", children), else: base
  end

  defp normalize_props(props, children) when is_list(props) do
    props |> Map.new() |> normalize_props(children)
  end
end
