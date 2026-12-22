defmodule Lyn.Project.RealPath do
  @moduledoc "Where a path leads when its symbolic links are followed: whether a file is inside a folder can't be told from its name."

  @doc "The path without links, or nil when they lead in circles. What doesn't exist stays as it is written."
  def of(path), do: follow(Path.expand(path), 16)

  @doc "Whether `path`, or what it links to, is inside `folder`."
  def inside?(path, folder) do
    real = of(path)
    root = of(folder)
    is_binary(real) and is_binary(root) and String.starts_with?(real, String.trim_trailing(root, "/") <> "/")
  end

  defp follow(_, 0), do: nil

  defp follow(path, depth) do
    case File.read_link(path) do
      {:ok, target} ->
        follow(Path.expand(target, Path.dirname(path)), depth - 1)

      {:error, _} ->
        parent = Path.dirname(path)

        if parent == path do
          path
        else
          case follow(parent, depth) do
            nil -> nil
            real -> Path.join(real, Path.basename(path))
          end
        end
    end
  end
end
