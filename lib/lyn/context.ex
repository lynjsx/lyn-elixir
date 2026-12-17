defmodule Lyn.Context do
  @moduledoc """
  Request-scoped shared context with access policies (`guard`, `allow`, `readonly`,
  `server_only`, `strict` mode + Levenshtein typo suggestions).
  Definitions & policies persist in ETS across requests; resolved request values live in
  the Process dictionary for complete concurrency isolation on the BEAM.
  """

  alias Lyn.Runtime.RpcError
  alias Lyn.State

  @ns :context

  def strict(enabled \\ true), do: State.put_global(@ns, :strict, !!enabled)
  def strict?, do: State.get_global(@ns, :strict, false)

  def set(key, value, opts \\ []) do
    k = to_string(key)
    vals = State.pget(:lyn_context_values, %{})
    State.pput(:lyn_context_values, Map.put(vals, k, value))

    if opts != [] or policy(k) != nil do
      existing = policy(k) || %{guard: nil, allow: [], readonly: false, server_only: false}

      updated = %{
        guard: Keyword.get(opts, :guard, existing.guard),
        allow:
          case Keyword.get(opts, :allow) do
            nil -> existing.allow
            [] -> existing.allow
            list -> Enum.map(list, &to_string/1)
          end,
        readonly: Keyword.get(opts, :readonly, false) or existing.readonly,
        server_only: Keyword.get(opts, :server_only, false) or existing.server_only
      }

      policies = State.get_global(@ns, :policies, %{})
      State.put_global(@ns, :policies, Map.put(policies, k, updated))
    end

    :ok
  end

  def define(key, resolver, opts \\ []) when is_function(resolver, 0) do
    k = to_string(key)
    resolvers = State.get_global(@ns, :resolvers, %{})
    State.put_global(@ns, :resolvers, Map.put(resolvers, k, resolver))

    vals = State.pget(:lyn_context_values, %{})
    State.pput(:lyn_context_values, Map.delete(vals, k))

    pol = %{
      guard: Keyword.get(opts, :guard),
      allow: Keyword.get(opts, :allow, []) |> Enum.map(&to_string/1),
      readonly: !!Keyword.get(opts, :readonly, false),
      server_only: !!Keyword.get(opts, :server_only, false)
    }

    policies = State.get_global(@ns, :policies, %{})
    State.put_global(@ns, :policies, Map.put(policies, k, pol))
    :ok
  end

  def get(key, default \\ nil, component \\ nil) do
    k = to_string(key)

    if strict?() and not has?(k) do
      raise RpcError.new("Unknown context key '#{k}'#{suggest(k)}", 400)
    end

    assert_access!(k, component, for_browser: false)
    vals = State.pget(:lyn_context_values, %{})

    cond do
      Map.has_key?(vals, k) ->
        Map.get(vals, k)

      resolver = Map.get(State.get_global(@ns, :resolvers, %{}), k) ->
        v = resolver.()
        State.pput(:lyn_context_values, Map.put(vals, k, v))
        v

      true ->
        default
    end
  end

  def use_context(key, default, component \\ nil) do
    k = to_string(key)

    if strict?() and not has?(k) do
      raise RpcError.new("Unknown context key '#{k}'#{suggest(k)}", 400)
    end

    assert_access!(k, component, for_browser: true)

    if not has?(k) do
      vals = State.pget(:lyn_context_values, %{})
      State.pput(:lyn_context_values, Map.put(vals, k, default))
    end

    get(k, default, component)
  end

  def has?(key) do
    k = to_string(key)
    vals = State.pget(:lyn_context_values, %{})
    resolvers = State.get_global(@ns, :resolvers, %{})
    Map.has_key?(vals, k) or Map.has_key?(resolvers, k)
  end

  def can_access?(key, component \\ nil, opts \\ []) do
    for_browser = Keyword.get(opts, :for_browser, false)

    case policy(to_string(key)) do
      nil ->
        true

      pol ->
        cond do
          for_browser and pol.server_only -> false
          pol.allow != [] and component != nil and not matches_allow?(component, pol.allow) -> false
          pol.guard != nil -> run_guard(pol.guard, component) === true
          true -> true
        end
    end
  end

  def assert_access!(key, component \\ nil, opts \\ []) do
    for_browser = Keyword.get(opts, :for_browser, false)
    k = to_string(key)

    case policy(k) do
      nil ->
        :ok

      pol ->
        if for_browser and pol.server_only do
          who = if component, do: " in <#{component}>", else: ""
          raise RpcError.new("Context '#{k}' is server-only and cannot be bound to the browser#{who}", 403)
        end

        if pol.allow != [] and component != nil and not matches_allow?(component, pol.allow) do
          raise RpcError.new("Component <#{component}> is not allowed to access context '#{k}'", 403)
        end

        if pol.guard != nil do
          res = run_guard(pol.guard, component)

          if res !== true do
            why = if is_boolean(res), do: "", else: " (its guard must return true or false)"
            raise RpcError.new("Access to context '#{k}' is forbidden#{why}", 403)
          end
        end

        :ok
    end
  end

  defp run_guard(guard, component) when is_function(guard, 1), do: guard.(component)
  defp run_guard(guard, _component) when is_function(guard, 0), do: guard.()

  def readonly?(key), do: (policy(to_string(key)) || %{readonly: false}).readonly
  def server_only?(key), do: (policy(to_string(key)) || %{server_only: false}).server_only
  def policy(key), do: Map.get(State.get_global(@ns, :policies, %{}), to_string(key))
  def policies, do: State.get_global(@ns, :policies, %{})

  def keys do
    vals = Map.keys(State.pget(:lyn_context_values, %{}))
    res = Map.keys(State.get_global(@ns, :resolvers, %{}))
    pols = Map.keys(policies())
    (vals ++ res ++ pols) |> Enum.uniq() |> Enum.sort()
  end

  def matches_allow?(component, patterns) when is_list(patterns) do
    norm = component |> to_string() |> String.trim_leading("\\")

    Enum.any?(patterns, fn pat ->
      p = pat |> to_string() |> String.trim_leading("\\")
      escaped = Regex.escape(p) |> String.replace("\\*", ".*")
      Regex.match?(Regex.compile!("^#{escaped}\\z", "i"), norm)
    end)
  end

  def suggest(key) do
    candidates = keys()

    best =
      Enum.reduce(candidates, {nil, 3}, fn cand, {best_k, best_d} ->
        d = levenshtein(key, cand)
        if d < best_d, do: {cand, d}, else: {best_k, best_d}
      end)

    case best do
      {nil, _} -> ""
      {cand, _} -> " (did you mean '#{cand}'?)"
    end
  end

  def forget(key) do
    k = to_string(key)
    State.pput(:lyn_context_values, Map.delete(State.pget(:lyn_context_values, %{}), k))
    State.put_global(@ns, :resolvers, Map.delete(State.get_global(@ns, :resolvers, %{}), k))
    State.put_global(@ns, :policies, Map.delete(State.get_global(@ns, :policies, %{}), k))
    :ok
  end

  def reset do
    State.pput(:lyn_context_values, %{})
    :ok
  end

  def reset_all do
    State.clear_global(@ns)
    State.pdelete(:lyn_context_values)
    :ok
  end

  def snapshot do
    State.pget(:lyn_context_values, %{})
    |> Enum.reject(fn {k, _} -> server_only?(k) end)
    |> Map.new()
  end

  defp levenshtein(a, b) do
    la = String.graphemes(a)
    lb = String.graphemes(b)
    m = length(la)
    n = length(lb)

    cond do
      m == 0 -> n
      n == 0 -> m
      true ->
        row0 = Enum.to_list(0..n)

        la
        |> Enum.with_index(1)
        |> Enum.reduce(row0, fn {ca, i}, prev ->
          lb
          |> Enum.with_index(1)
          |> Enum.reduce([i], fn {cb, j}, cur ->
            cost = if ca == cb, do: 0, else: 1
            del = Enum.at(prev, j) + 1
            ins = hd(cur) + 1
            sub = Enum.at(prev, j - 1) + cost
            [Enum.min([del, ins, sub]) | cur]
          end)
          |> Enum.reverse()
        end)
        |> List.last()
    end
  end
end
