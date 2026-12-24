defmodule Lyn.Dev.Tables do
  @moduledoc """
  The tables of the database for Studio's browser, whatever their names are: `Lyn.Db` takes only plain names, and a table
  called `order-items` or `select` would hide the others. Everything here is read with `Lyn.Db.read/2`, which can't write.
  """

  alias Lyn.Db
  alias Lyn.Db.Schema
  alias Lyn.Dev.Mask

  @doc """
  Every table with its columns and how many rows it has; `nil` for a connection other than the default, whose tables may
  have billions. One that can't be read says why, and the others are still there.
  """
  def list(connection \\ "default") do
    Enum.map(Schema.tables(connection), fn name ->
      try do
        %{"name" => name, "rows" => if(connection == "default", do: count(name, connection)), "columns" => columns(name, connection)}
      rescue
        e -> %{"name" => name, "rows" => nil, "columns" => [], "error" => Mask.reason(e)}
      end
    end)
  end

  @doc "A page of a table's rows, each an object in the order of its columns."
  def page(name, page, per_page, connection \\ "default") do
    total = count(name, connection)
    last = max(1, div(total + per_page - 1, per_page))
    read = Db.read("SELECT * FROM #{quoted(name)} LIMIT #{per_page} OFFSET #{(page - 1) * per_page}", keep: per_page, connection: connection)

    %{
      "items" => objects(read),
      "total" => total,
      "page" => page,
      "perPage" => per_page,
      "lastPage" => last,
      "hasMore" => page < last,
      "columns" => columns(name, connection)
    }
  end

  def count(name, connection \\ "default") do
    %{rows: [[count]]} = Db.read("SELECT COUNT(*) FROM #{quoted(name)}", connection: connection)
    count
  end

  def columns(name, connection \\ "default") do
    %{columns: names, rows: rows} = Db.read("PRAGMA table_xinfo(#{quoted(name)})", keep: 10_000, connection: connection)

    for row <- rows, column = Map.new(Enum.zip(names, row)), column["hidden"] != 1 do
      %{
        "name" => column["name"],
        "type" => column["type"] || "",
        "nullable" => column["notnull"] == 0,
        "default" => column["dflt_value"],
        "pk" => (column["pk"] || 0) > 0
      }
    end
  end

  @doc "What `Lyn.Db.read/2` gave, as objects for JSON. Two columns of the same name both stay: `a` and `a (2)`."
  def objects(%{columns: columns, rows: rows}) do
    {names, _} =
      Enum.map_reduce(columns, %{}, fn name, seen ->
        n = Map.get(seen, name, 0) + 1
        {if(n == 1, do: name, else: "#{name} (#{n})"), Map.put(seen, name, n)}
      end)

    for row <- rows, do: {:object, Enum.zip(names, Enum.map(row, &cell/1))}
  end

  # A binary value as text that says so. (Lyn.Http.SafeJson makes a text of a number that JavaScript would round)
  defp cell(value) when is_binary(value) do
    if String.valid?(value) do
      value
    else
      part = binary_part(value, 0, min(32, byte_size(value)))
      "binary, #{thousands(byte_size(value))} bytes: 0x#{Base.encode16(part, case: :lower)}#{if byte_size(value) > 32, do: "..."}"
    end
  end

  defp cell(value), do: value

  defp thousands(number), do: number |> Integer.to_string() |> String.replace(~r/(?<=\d)(?=(?:\d{3})+\z)/, ",")

  @doc "A name in SQL, whatever is in it."
  def quoted(name), do: "\"" <> String.replace(name, "\"", "\"\"") <> "\""
end
