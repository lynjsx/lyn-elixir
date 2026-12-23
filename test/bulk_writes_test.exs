defmodule Lyn.BulkWritesTest do
  @moduledoc "update, increment, decrement and delete refuse what they would leave out: limit, offset, join, group_by."
  use ExUnit.Case, async: false

  alias Lyn.Db
  alias Lyn.Db.{ModelQuery, Query, Schema, Table}

  defmodule Row do
    use Lyn.Db.Model, table: "bulk_rows", fillable: ["kind", "n"], timestamps: false, soft_deletes: true
  end

  setup do
    Db.reset()
    on_exit(&Db.reset/0)
    Db.connect("sqlite::memory:")

    Schema.create("bulk_rows", fn t ->
      t |> Table.id() |> Table.string("kind") |> Table.integer("n") |> Table.string("deleted_at") |> Table.nullable()
    end)

    for kind <- ~w(a a a b), do: Db.table("bulk_rows") |> Query.insert(%{"kind" => kind, "n" => 1})
    :ok
  end

  defp rows, do: Db.table("bulk_rows") |> Query.where("kind", "a")
  defp unchanged, do: rows() |> Query.where_null("deleted_at") |> Query.pluck("n")

  test "a write after limit, offset, join or group_by is refused and changes nothing" do
    parts = %{
      "limit" => &Query.limit(&1, 1),
      "offset" => &Query.offset(&1, 1),
      "join" => &Query.join(&1, "bulk_rows", "bulk_rows.id", "=", "bulk_rows.id"),
      "group_by" => &Query.group_by(&1, "kind")
    }

    writes = %{
      "update" => &Query.update(&1, %{"n" => 9}),
      "increment" => &Query.increment(&1, "n"),
      "decrement" => &Query.decrement(&1, "n"),
      "delete" => &Query.delete/1
    }

    for {part, add} <- parts, {name, write} <- writes do
      assert_raise ArgumentError, ~r/^#{name} can't follow #{part}, .*where_in/, fn -> rows() |> add.() |> write.() end
      assert unchanged() == [1, 1, 1], "#{name} after #{part}"
    end

    for add <- [&ModelQuery.limit(&1, 1), &ModelQuery.offset(&1, 1)],
        write <- [&ModelQuery.update(&1, %{"n" => 9}), &ModelQuery.delete/1, &ModelQuery.force_delete/1] do
      assert_raise ArgumentError, ~r/can't follow (limit|offset)/, fn -> Row.where("kind", "a") |> add.() |> write.() end
      assert unchanged() == [1, 1, 1]
    end
  end

  test "a write with where conditions alone works as before" do
    assert rows() |> Query.order_by("id") |> Query.update(%{"n" => 5}) == 3
    assert rows() |> Query.increment("n", 2) == 3
    assert rows() |> Query.decrement("n") == 3
    assert unchanged() == [6, 6, 6]
    ids = rows() |> Query.order_by("id") |> Query.limit(1) |> Query.pluck("id")
    assert Db.table("bulk_rows") |> Query.where_in("id", ids) |> Query.delete() == 1
    assert Row.where("kind", "a") |> ModelQuery.delete() == 2
    assert unchanged() == []
    assert rows() |> Query.delete() == 2
    assert Db.table("bulk_rows") |> Query.count() == 1
  end

  test "emptying the trash deletes only the rows in it, also with an OR" do
    assert Row.where("kind", "b") |> ModelQuery.delete() == 1
    assert Row.where("kind", "a") |> ModelQuery.or_where("kind", "b") |> ModelQuery.count() == 3
    assert Row.only_trashed() |> ModelQuery.where("kind", "a") |> ModelQuery.or_where("kind", "b") |> ModelQuery.force_delete() == 1
    assert Row.only_trashed() |> ModelQuery.force_delete() == 0
    assert unchanged() == [1, 1, 1]
    assert Row.where("kind", "a") |> ModelQuery.force_delete() == 3
  end
end
