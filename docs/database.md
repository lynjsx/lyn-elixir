# Database, Migrations & ActiveRecord ORM

## Zero-Dependency SQLite 3 Port

`Lyn.Db` communicates with the bundled C port (`priv/lyn_sqlite_port`, linked against system `libsqlite3`) using `{:packet, 4}` binary framing, real `sqlite3_prepare_v2` / `sqlite3_bind_*` prepared statements, WAL mode, `busy_timeout = 5000`, and `PRAGMA foreign_keys = ON`.

```elixir
Lyn.Db.connect("sqlite:data/app.sqlite")

# Query Builder
tasks =
  Lyn.Db.table("tasks")
  |> Lyn.Db.Query.where("status", "todo")
  |> Lyn.Db.Query.order_by("id", "DESC")
  |> Lyn.Db.Query.paginate(20, 1)

# Nested savepoint transactions + after_commit hooks
Lyn.Db.transaction(fn ->
  Lyn.Db.table("tasks") |> Lyn.Db.Query.insert(%{"title" => "Ship"})
  Lyn.Db.after_commit(fn -> Lyn.Live.notify_table("tasks", :insert) end)
end)
```

## Schema & Migrations

```elixir
Lyn.Db.Schema.create("tasks", fn t ->
  t
  |> Lyn.Db.Table.id()
  |> Lyn.Db.Table.string("title")
  |> Lyn.Db.Table.string("status")
  |> Lyn.Db.Table.default("todo")
  |> Lyn.Db.Table.timestamps()
end)
```

Supports both `.sql` (`-- up` / `-- down`) and `.exs` (`%{up: fn -> ... end, down: fn -> ... end}`) migrations via `lynx migrate`, `lynx migrate:rollback`, and `lynx migrate:status`.

## ActiveRecord ORM (`use Lyn.Db.Model`)

Mass assignment is **fail-closed** (`guarded: ["*"]` by default, H-15). Declare `:fillable` explicitly:

```elixir
defmodule App.Models.Task do
  use Lyn.Db.Model,
    table: "tasks",
    fillable: ["title", "status", "user_id"],
    hidden: ["internal_secret"],
    casts: %{"done" => :bool, "meta" => :json},
    timestamps: true,
    soft_deletes: true,
    relations: %{
      "author" => {:belongs_to, App.Models.User, foreign_key: "user_id"}
    }
end
```
