defmodule Lyn.Dev.SharedPages do
  @moduledoc """
  The pages of Studio and the Admin Console: the files in `priv/ui`, which every Lyn port serves as they are. They are
  lyn-php's (`src/Dev/ui`), byte for byte, and never edited here; `test/shared_pages_test.exs` has their hashes. Only the
  placeholders that each file documents are filled in.
  """

  alias Lyn.Http.SafeJson

  @doc "One of the files with its placeholders (`%{\"__BASE_JSON__\" => text}`) filled in."
  def page(name, values \\ %{}), do: name |> file() |> fill(values)

  def file(name), do: "ui" |> Path.join(name) |> priv!() |> File.read!()

  @doc "Fills in placeholders in one pass: a value that holds another placeholder's name is left alone."
  def fill(text, values) when map_size(values) == 0, do: text
  def fill(text, values), do: String.replace(text, Map.keys(values), &Map.fetch!(values, &1))

  @doc "A value as JSON that can stand in a page's script."
  def script_json(value), do: SafeJson.encode_for_script(value)

  @doc "The path of a file in this package's `priv` folder."
  def priv!(name) do
    [Path.join([System.get_env("LYN_PACKAGE_ROOT") || "", "priv", name]), Path.join(to_string(:code.priv_dir(:lyn)), name), Path.expand("../../../priv/#{name}", __DIR__)]
    |> Enum.find(&File.regular?/1) || raise(RuntimeError, "Lyn's own file priv/#{name} is missing")
  end
end
