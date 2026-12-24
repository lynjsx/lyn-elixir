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
    parent = Path.dirname(path)

    # (first the folder it is in: a link's `..` is meant from where the link really is)
    with true <- parent != path, real when real != nil <- follow(parent, depth) do
      here = Path.join(real, Path.basename(path))

      case File.read_link(here) do
        {:ok, target} -> follow(Path.expand(target, real), depth - 1)
        {:error, _} -> here
      end
    else
      false -> path
      nil -> nil
    end
  end
end
