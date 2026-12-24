defmodule Lyn.Runtime.Failure do
  @moduledoc """
  What went wrong, as one exception: for code of the app that didn't raise but ended another way, with `exit/1` (a
  `GenServer.call/2` that waits too long does that), with `throw/1`, or because a process linked to it crashed.
  """
  defexception [:message]

  @doc "The exception for what a `catch kind, reason` or a monitor saw. The message holds no arguments of the call that failed."
  def of(:error, reason, stack), do: Exception.normalize(:error, reason, stack)
  def of(:exit, {e, [_ | _]}, _stack) when is_exception(e), do: e
  # (Task.await/2 of a task that raised)
  def of(:exit, {{e, [_ | _]}, {_, _, _}}, _stack) when is_exception(e), do: e
  def of(kind, reason, _stack), do: %__MODULE__{message: "#{kind}: " <> (reason |> Lyn.Dev.Mask.without_arguments() |> inspect(limit: 50, printable_limit: 1000))}
end
