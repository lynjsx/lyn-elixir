defmodule Lyn.Project.CacheFolder do
  @moduledoc """
  What `lynx clear` deletes. lyn.json's "cache" can name any folder, also one with the app or with somebody else's files in
  it: a folder that holds something of the app is refused, one named `.lyn-cache` goes whole, and of any other only the files
  that Lyn makes there. Links are removed, never followed.
  """

  alias Lyn.Project
  alias Lyn.Project.RealPath

  @name ".lyn-cache"
  @tmp "(\\.[0-9a-f]{8,12}\\.tmp)?"
  # The names Lyn gives files, by folder, the innermost first. An app can have a compiled/ or studio/ too: what has another
  # name stays.
  @ours [
    {"compiled", "\\w+\\.[0-9a-f]{10}\\.ex"},
    {"studio/mail", "\\d{16}-[0-9a-f]{8}\\.json|[0-9a-f]{12}\\.tmp"},
    {"studio/runs", "\\d{16}-[0-9a-f]{8}-[0-9a-f]{40}\\.run|[0-9a-f]{40}\\.lock"},
    {"studio", "on\\.json|schedule\\.json|schedule\\.lock|[0-9a-f]{12}\\.tmp"},
    {"ratelimit", "rl_[0-9a-f]{64}\\.json#{@tmp}"},
    {"", "frozen|studio-(profiler|compile)\\.json#{@tmp}|remote-ui-[0-9a-f]{64}\\.json#{@tmp}"}
  ]

  @doc "Raises a RuntimeError when nothing was deleted, or not everything; its message says why."
  def clear(%Project{cache_dir: path} = project) do
    case File.stat(path) do
      {:ok, stat} -> clear(project, stat)
      {:error, :enoent} -> :ok
      {:error, why} -> refuse!(project, "can't be read (#{:file.format_error(why)})")
    end
  end

  defp clear(%{cache_dir: path} = project, stat) do
    real = RealPath.of(path)
    if real == nil or id(real) != id(path), do: refuse!(project, "can't be read")
    held = held_by(id(path), project)
    if held, do: refuse!(project, "holds #{held}")
    if stat.type != :directory, do: refuse!(project, "isn't a folder")

    stuck =
      if Path.basename(real) == @name,
        do: Enum.flat_map(children(real), &delete_tree/1),
        else: Enum.flat_map(@ours, fn {folder, names} -> delete_ours(real, folder, Regex.compile!("\\A(?:#{names})\\z")) end)

    # A link stays, and so does the folder it leads to
    stuck = if stuck == [] and not link?(path) and children(real) == [], do: delete(real), else: stuck
    if stuck != [], do: raise(RuntimeError, "Couldn't delete #{shown(Enum.join(stuck, ", "))}")
    :ok
  end

  defp refuse!(project, why), do: raise(RuntimeError, "lyn.json's \"cache\" is #{shown(project.cache_as_written || project.cache_dir)}, which #{why}: nothing was deleted")

  defp shown(text), do: String.replace(text, ~r/[\x00-\x1f\x7f]/, &("\\x" <> Base.encode16(&1)))

  # What of the app is in this folder, or is this folder; nil when nothing is
  defp held_by(folder, project) do
    sources = for {source, _} <- project.sources, source != ".", do: Path.expand(source, project.root)
    named = [project.pages_dir, project.components_dir, project.public_dir, project.migrations_dir, project.database, project.single_file]
    own = Enum.reject(sources ++ named, &is_nil/1) ++ Enum.map(~w(app storage lyn.json .git), &Path.join(project.root, &1))

    cond do
      holds?(folder, project.root) -> "the app itself"
      thing = Enum.find(own, &holds?(folder, &1)) -> "the app's #{shown(Path.relative_to(thing, project.root))}"
      true -> nil
    end
  end

  # Whether `thing` is this folder or lies in it, as written or with links resolved. The file system compares, so upper and
  # lower case count where they do there. A thing that doesn't exist yet counts by the folders above it that do.
  defp holds?(folder, thing) do
    Enum.any?(above(thing), fn path -> id(path) != nil and Enum.any?(above(RealPath.of(path) || path), &(id(&1) == folder)) end)
  end

  defp above(path), do: if(Path.dirname(path) == path, do: [path], else: [path | above(Path.dirname(path))])

  # What says that two paths are the same file; nil when there is none
  defp id(path) do
    case File.stat(path) do
      {:ok, %{inode: inode, major_device: device}} when inode != 0 -> {device, inode}
      {:ok, _} -> String.downcase(path)
      _ -> nil
    end
  end

  defp link?(path), do: match?({:ok, _}, File.read_link(path))
  defp folder?(path), do: match?({:ok, %{type: :directory}}, File.lstat(path))

  defp children(folder) do
    case File.ls(folder) do
      {:ok, names} -> Enum.map(names, &Path.join(folder, &1))
      # (then it can't be deleted either, and that is said)
      _ -> [folder <> "/"]
    end
  end

  defp delete_ours(top, folder, names) do
    dirs = folder |> Path.split() |> Enum.scan(top, &Path.join(&2, &1))

    # (Lyn makes no links)
    if Enum.all?(dirs, &folder?/1) do
      dir = List.last([top | dirs])
      stuck = for path <- children(dir), Path.basename(path) =~ names, not folder?(path), not theirs?(path), left <- delete(path), do: left
      if stuck == [] and dir != top and children(dir) == [], do: delete(dir), else: stuck
    else
      []
    end
  end

  # ("frozen" is a name that others give files as well)
  defp theirs?(path), do: Path.basename(path) == "frozen" and File.read(path) != {:ok, "1"}

  # A file, a link, or a folder with all that is in it. Gives what couldn't be deleted
  defp delete_tree(path) do
    stuck =
      if folder?(path) do
        case File.ls(path) do
          {:ok, names} -> Enum.flat_map(names, &delete_tree(Path.join(path, &1)))
          _ -> []
        end
      else
        []
      end

    if stuck == [], do: delete(path), else: stuck
  end

  defp delete(path) do
    case if(folder?(path), do: File.rmdir(path), else: File.rm(path)) do
      :ok -> []
      {:error, :enoent} -> []
      _ -> [path]
    end
  end
end
