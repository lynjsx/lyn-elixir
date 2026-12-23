defmodule Lyn.Compiler.SourceFile do
  @moduledoc """
  The names of Lyn's source files. They end in `.lynx` or in `.lex`: the two are the same kind of file, and a project may have
  both side by side. `"extension"` in lyn.json says which one the generators write.
  """

  @extensions ["lynx", "lex"]

  @doc "The extensions, without their dot. The first one is the default."
  def extensions, do: @extensions

  @doc "Whether `path` is named like a source file."
  def source?(path), do: is_binary(path) and extension(path) != nil and name(path) != ""

  @doc "The extension of a source file, or nil."
  def extension(path), do: Enum.find(@extensions, &String.ends_with?(path, "." <> &1))

  @doc "The file's name without its folder and extension."
  def name(path), do: path |> Path.basename() |> without_extension()

  @doc "The path without the extension."
  def without_extension(path) do
    case extension(path) do
      nil -> path
      extension -> binary_part(path, 0, byte_size(path) - byte_size(extension) - 1)
    end
  end

  @doc "The pattern of the source files in `folder`, for `Path.wildcard/2`. `deep: true` has its subfolders too."
  def pattern(folder, opts \\ []) do
    Path.join([folder] ++ if(opts[:deep], do: ["**"], else: []) ++ ["*.{#{Enum.join(@extensions, ",")}}"])
  end

  @doc """
  Where a generator writes `name`: the file of that name that is there, whichever extension it has (also when it is a link),
  or a new one with `extension`. So nothing is ever in two files.
  """
  def target(folder, name, extension \\ hd(@extensions)) do
    [extension | @extensions -- [extension]]
    |> Enum.map(&Path.join(folder, "#{name}.#{&1}"))
    |> then(fn [new | _] = paths -> Enum.find(paths, new, &match?({:ok, _}, File.lstat(&1))) end)
  end
end
