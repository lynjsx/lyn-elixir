defmodule Lyn.Compiler.Bdd do
  @moduledoc """
  Formulas over yes/no questions, as reduced ordered decision diagrams: two that mean the same are the same integer.
  `0` is false, `1` is true, any other id is a node `{var, high, low}`. The nodes live in the process dictionary for
  the time of one component's compilation (`reset/0`).
  """

  alias Lyn.Compiler.CompileError

  @max_nodes 100_000

  def reset do
    Process.put(:lyn_bdd, %{nodes: %{}, unique: %{}, memo: %{}, next: 2})
    :ok
  end

  def var(v) when is_integer(v), do: node(v, 1, 0)

  def f_not(f), do: ite(f, 0, 1)
  def f_and(a, b), do: ite(a, b, 0)
  def f_or(a, b), do: ite(a, 1, b)

  @doc "if f then g else h"
  def ite(1, g, _h), do: g
  def ite(0, _g, h), do: h
  def ite(_f, g, g), do: g
  def ite(f, 1, 0), do: f

  def ite(f, g, h) do
    st = Process.get(:lyn_bdd)

    case Map.fetch(st.memo, {f, g, h}) do
      {:ok, r} ->
        r

      :error ->
        v = [f, g, h] |> Enum.filter(&(&1 > 1)) |> Enum.map(&elem(Map.fetch!(st.nodes, &1), 0)) |> Enum.min()
        hi = ite(side(f, v, 1), side(g, v, 1), side(h, v, 1))
        lo = ite(side(f, v, 2), side(g, v, 2), side(h, v, 2))
        r = node(v, hi, lo)
        st = Process.get(:lyn_bdd)
        Process.put(:lyn_bdd, %{st | memo: Map.put(st.memo, {f, g, h}, r)})
        r
    end
  end

  @doc "Whether f can be true for some answer to each of the questions `pred` picks."
  def exists(f, _pred) when f < 2, do: f

  def exists(f, pred) do
    {r, _} = exists(f, pred, %{})
    r
  end

  defp exists(f, _pred, memo) when f < 2, do: {f, memo}

  defp exists(f, pred, memo) do
    case memo do
      %{^f => r} ->
        {r, memo}

      _ ->
        {v, hi, lo} = fetch(f)
        {h, memo} = exists(hi, pred, memo)
        {l, memo} = exists(lo, pred, memo)
        r = if pred.(v), do: f_or(h, l), else: ite(var(v), h, l)
        {r, Map.put(memo, f, r)}
    end
  end

  @doc "The questions f asks."
  def support(f), do: f |> reachable() |> Enum.map(fn {_, {v, _, _}} -> v end) |> Enum.uniq()

  @doc "The nodes of f: `[{id, {var, high, low}}]`."
  def reachable(f), do: f |> reach(%{}) |> Map.to_list() |> Enum.sort()

  defp reach(f, seen) when f < 2, do: seen

  defp reach(f, seen) do
    if Map.has_key?(seen, f) do
      seen
    else
      {_, hi, lo} = n = fetch(f)
      reach(lo, reach(hi, Map.put(seen, f, n)))
    end
  end

  defp side(f, _v, _i) when f < 2, do: f

  defp side(f, v, i) do
    n = fetch(f)
    if elem(n, 0) == v, do: elem(n, i), else: f
  end

  defp fetch(f), do: Map.fetch!(Process.get(:lyn_bdd).nodes, f)

  defp node(_v, same, same), do: same

  defp node(v, hi, lo) do
    st = Process.get(:lyn_bdd)
    key = {v, hi, lo}

    case Map.fetch(st.unique, key) do
      {:ok, id} ->
        id

      :error ->
        # Never forget part of a formula: that could send what a visitor may not see
        if st.next > @max_nodes do
          raise CompileError, message: "This component's conditions are too many to follow together; split it into smaller components"
        end

        id = st.next
        Process.put(:lyn_bdd, %{st | nodes: Map.put(st.nodes, id, key), unique: Map.put(st.unique, key, id), next: id + 1})
        id
    end
  end
end
