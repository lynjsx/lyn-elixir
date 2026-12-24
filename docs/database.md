# Database, Models and Migrations

Lyn talks to SQLite, through a small C program that `mix compile` builds. Other databases need a library of your own: see
[Limits](limits.md#database).

## Connect

Connect once, in the bootstrap file:

```elixir
# app/boot.exs
root = Path.expand("..", __DIR__)

Lyn.Db.connect("sqlite:" <> Path.join(root, "database/app.sqlite"), wal: true)
Lyn.Db.Migrator.new(Path.join(root, "database/migrations")) |> Lyn.Db.Migrator.migrate()
```

| | |
| --- | --- |
| `wal: true` | Write-ahead logging: readers don't wait for a writer. Use it for every app that serves visitors |
| `sqlite::memory:` | A database in memory, for tests |
| `name: "reports"` | A second connection. Functions take its name as their last argument: `Db.table("sales", "reports")`. [Studio](studio.md#things-to-do-with-it) shows it too |
| `Db.register(dsn)` | Like `connect`, but opens the file at the first query |

The folder of the file is created when it isn't there. Foreign keys are on, and a statement waits five seconds for a lock.

## Query

`db("notes")` in a `.lynx` file, or `Lyn.Db.table("notes")` anywhere, starts a query. The functions of `Lyn.Db.Query` add to it:

```elixir
def open_notes(user_id :: integer, search :: string) do
  db("notes")
  |> Query.select(["id", "title", "created_at"])
  |> Query.where("user_id", user_id)
  |> Query.where("title", "LIKE", "%#{search}%")
  |> Query.where_null("archived_at")
  |> Query.order_by("created_at", "DESC")
  |> Query.limit(20)
  |> Query.get()
end
```

Rows are maps with string keys: `%{"id" => 1, "title" => "Buy tea"}`. SQLite's types come through as Elixir's, so a date is text and a boolean is
`0` or `1`.

Values are always sent apart from the SQL, and names of tables and columns may only have letters, digits and `_`. Anything else raises, so text from a visitor
can't become SQL.

### Conditions

| Function | SQL |
| --- | --- |
| `where(q, "status", "open")` | `status = 'open'` |
| `where(q, "price", ">", 10)` | Operators: `= != <> < <= > >= LIKE`, `NOT LIKE` |
| `where(q, "deleted_at", nil)` | `deleted_at IS NULL` |
| `or_where(q, "status", "new")` | `OR status = 'new'` |
| `where_in(q, "id", [1, 2])`, `where_not_in` | `id IN (1, 2)`. An empty list matches nothing |
| `where_null(q, "x")`, `where_not_null(q, "x")` | `x IS NULL` |
| `where(q, fn q -> ... end)` | Parentheses around what the function adds |
| `join(q, "users", "users.id", "=", "notes.user_id")`, `left_join` | `INNER JOIN`, `LEFT JOIN` |
| `group_by`, `order_by(q, "id", "DESC")`, `limit`, `offset`, `distinct` | as in SQL |

```elixir
def todo_or_urgent(user_id :: integer) do
  db("notes")
  |> Query.where("user_id", user_id)
  |> Query.where(fn q -> q |> Query.where("status", "todo") |> Query.or_where("urgent", 1) end)
  |> Query.get()
end
```

### Read

| Function | Gives |
| --- | --- |
| `get(q)` | All rows |
| `first(q)` | The first row, or `nil` |
| `find(q, id)` | The row with that `id`, or `nil` |
| `value(q, "title")` | One column of the first row |
| `pluck(q, "title")` | One column of all rows. `pluck(q, "title", "id")` makes a map by id |
| `count(q)`, `exists?(q)` | |
| `paginate(q, 20, page)` | `%{"items" => [...], "total" => 93, "page" => 2, "perPage" => 20, "lastPage" => 5, "hasMore" => true}` |

### Write

| Function | Gives |
| --- | --- |
| `insert(q, %{...})`, or a list of maps | The number of rows |
| `insert_get_id(q, %{...})` | The new id, **as text**: `"7"` |
| `update(q, %{...})`, `delete(q)` | The number of rows. Without a `where`, all of them |
| `increment(q, "stock", 5)`, `decrement` | The number of rows |
| `upsert(q, rows, ["sku"], ["price"])` | Inserts, or updates `price` where `sku` is there already. It needs a unique index on `sku` |

`update`, `increment`, `decrement` and `delete` change every row that the `where` conditions match. After `limit`, `offset`, `join` or `group_by` they raise
an `ArgumentError` and change nothing: pick the ids first (`ids = Query.pluck(q, "id")`), then `where_in("id", ids)`. The same holds for a model's query.

### SQL

For what the builder can't say, write it. Question marks stand for the values:

```elixir
def totals() do
  Db.select("SELECT status, COUNT(*) AS n FROM notes GROUP BY status HAVING n > ?", [0])
end

def archive_old(before :: string) do
  Db.statement("UPDATE notes SET archived_at = CURRENT_TIMESTAMP WHERE created_at < ?", [before])
end
```

`Db.select_one` gives one row, `Db.statement` the number of changed rows. A mistake in SQL raises `Lyn.Db.Error` with SQLite's message and `code`.

## Transactions

Everything in the function happens, or nothing does. An exception undoes it and goes on to the caller:

```elixir
def move_stock(from :: string, to :: string, amount :: integer) do
  Db.transaction(fn ->
    left = db("stock") |> Query.where("place", from) |> Query.value("amount")
    if left < amount, do: raise(RpcError.new("Not enough stock", 409))

    db("stock") |> Query.where("place", from) |> Query.decrement("amount", amount)
    db("stock") |> Query.where("place", to) |> Query.increment("amount", amount)

    Db.after_commit(fn -> dispatch("restock_mail", %{"place" => to}) end)
  end)
end
```

`transaction` returns what the function returns. A transaction inside another is a savepoint: it can fail on its own. `after_commit` waits until the outermost one is
done, and is forgotten when it fails.

A `throw` or an `exit` out of the function undoes the transaction as well, and so does the end of its process.

All processes share one connection, and a transaction has it for itself. Other requests wait until it is done, also those that only read, so keep slow work out of it: no mails, no calls to other services. After 30 seconds they give up:

```text
Waited 30 seconds for the transaction of another process
```

A statement on SQLite is stopped after 30 seconds, and nothing of it stays. A migration takes as long as it needs; for other long work, put it into
`Lyn.Db.without_time_limit(fn -> ... end)`.

A `Task` that you start inside a transaction works in that transaction. It can't start one of its own. Any other process, such as a `GenServer` that you call, waits like everyone else, so don't have a transaction wait for one that uses the database.

## Migrations

```bash
lynx make:migration create_notes_table
```

This makes a file in `database/migrations/`. It returns a map with a function for each direction:

```elixir
# database/migrations/2026_12_18_090000_create_notes_table.exs
alias Lyn.Db.{Schema, Table}

%{
  up: fn ->
    Schema.create("notes", fn t ->
      t
      |> Table.id()
      |> Table.integer("user_id")
      |> Table.string("title")
      |> Table.text("body")
      |> Table.default("")
      |> Table.string("status")
      |> Table.default("todo")
      |> Table.boolean("urgent")
      |> Table.default(false)
      |> Table.timestamp("archived_at")
      |> Table.nullable()
      |> Table.timestamps()
      |> Table.foreign("user_id", "users", "id", "CASCADE")
      |> Table.index(["user_id", "status"])
    end)
  end,
  down: fn -> Schema.drop_if_exists("notes") end
}
```

| Function | Makes |
| --- | --- |
| `id`, `string`, `text`, `integer`, `float`, `boolean`, `timestamp`, `json` | A column. Columns are `NOT NULL` unless you say otherwise |
| `nullable`, `default(value)`, `default_current`, `unique_col` | Changes the column before it |
| `timestamps` | `created_at`, with the current time, and `updated_at` |
| `index(columns)`, `unique(columns)` | An index over one or more columns |
| `foreign(column, table, column, on_delete)` | A foreign key. `CASCADE`, `SET NULL`, `RESTRICT` or `NO ACTION` |

There is no function to change a table. Write that in SQL, in a `.sql` file or with `Db.statement`:

```sql
-- database/migrations/2026_12_19_090000_add_color_to_notes.sql
ALTER TABLE notes ADD COLUMN color TEXT NOT NULL DEFAULT 'gray';

-- down
ALTER TABLE notes DROP COLUMN color;
```

| Command | Does |
| --- | --- |
| `lynx migrate` | Runs what hasn't run yet. It stops at the first one that fails and names its file; those before it stay |
| `lynx migrate:status` | Lists the migrations |
| `lynx migrate:rollback --steps=2` | Undoes the last two batches. One batch is what one `migrate` ran |

These commands run the bootstrap file first. That of a new app migrates too, but only when a server starts (`if Lyn.Project.serving?()`), so what you roll back stays that way until
then. A bootstrap file without that condition migrates at every command.

A migration isn't wrapped in a transaction. When one fails halfway, what it did before stays.

## Models

A model gives a table a module with its rules:

```elixir
# app/models/note.ex
defmodule App.Models.Note do
  use Lyn.Db.Model,
    fillable: ["title", "body", "status", "user_id"],
    hidden: ["body"],
    casts: %{"urgent" => :bool, "user_id" => :integer},
    relations: %{
      "user" => {:belongs_to, App.Models.User, []},
      "tags" => {:belongs_to_many, App.Models.Tag, "note_tags", []}
    }
end
```

`lynx make:model Note --migration` makes the file. `lynx` doesn't compile `.ex` files by itself: load them in the bootstrap file, those that others refer to as well:

```elixir
for file <- Path.wildcard(Path.join(__DIR__, "models/*.ex")), do: Code.compile_file(file)
```

| Option | Default | Meaning |
| --- | --- | --- |
| `table` | the name in the plural: `Note` is `notes`, `Category` is `categories` | |
| `primary_key` | `"id"` | |
| `connection` | `"default"` | |
| `fillable` | `[]` | The columns that `create!` and `update!` may set |
| `guarded` | `["*"]` | Without `fillable`: the columns they may not set |
| `hidden` | `[]` | Columns left out of JSON and of the browser's state |
| `casts` | `%{}` | `:int`, `:float`, `:bool`, `:string` or `:json`, by column |
| `timestamps` | `true` | Fills `created_at` and `updated_at` |
| `soft_deletes` | `false` | Deleting sets `deleted_at`, and queries leave such rows out |
| `relations` | `%{}` | See below |

A model refuses to be filled until you say which columns may be: otherwise a visitor could send `role=admin` along with their name.

```text
Mass assignment is disabled on App.Models.Note; declare :fillable or clear :guarded
```

### Use a model

```elixir
alias App.Models.Note
alias Lyn.Db.{Model, ModelQuery}

note = Note.create!(%{"title" => "Buy tea", "user_id" => 1})
note = Model.update!(note, %{"title" => "Buy green tea"})
Model.get_attribute(note, "title")

Note.find(1)
Note.find_or_fail!(1)
Note.where("status", "todo") |> ModelQuery.latest() |> ModelQuery.limit(5) |> ModelQuery.get()
Note.where("status", "todo") |> ModelQuery.paginate(20, 1)
Note.first_or_create!(%{"title" => "Buy tea"}, %{"user_id" => 1})
Note.update_or_create!(%{"title" => "Buy tea"}, %{"status" => "done"})

Model.dirty?(note)
Model.delete!(note)
```

`find_or_fail!` raises an `RpcError` with status 404: `Note not found`. With soft deletes there are also `Note.with_trashed()`, `Note.only_trashed()`,
`Model.restore!(note)` and `Model.force_delete!(note)`.

A row of a model is a struct, so `note["title"]` doesn't work on it. Turn rows into maps before you put them in markup or in state. That also drops the hidden columns:

```elixir
# ui/pages/notes.lynx
alias App.Models.Note
alias Lyn.Db.{Model, ModelQuery}

def recent_notes() do
  Note.where("status", "todo") |> ModelQuery.latest("id") |> ModelQuery.limit(5) |> ModelQuery.get() |> Enum.map(&Model.to_map/1)
end

def Notes() do
  notes = state(recent_notes())

  <ul>
    {Enum.map(notes, fn note -> <li key={note["id"]}>{note["title"]}</li> end)}
  </ul>
end
```

### Relations

| Relation | Looks for |
| --- | --- |
| `{:has_one, App.Models.Profile, []}` | `profiles.user_id` |
| `{:has_many, App.Models.Note, []}` | `notes.user_id` |
| `{:belongs_to, App.Models.User, []}` | this table's `user_id` |
| `{:belongs_to_many, App.Models.Tag, "note_tags", []}` | `note_tags.note_id` and `note_tags.tag_id` |

Other names go in the options: `foreign_key`, `local_key`, `owner_key`, or `foreign_pivot_key` and `related_pivot_key`.

```elixir
note = Note.find(1)
Model.get_attribute(note, "user")                # one query, now

Note.with(["user", "tags"]) |> ModelQuery.get()  # one query for each relation, whatever the number of notes
Note.with("user.profile") |> ModelQuery.get()

tags = Note.relation!(note, "tags")
Relation.attach(tags, [1, 2])
Relation.detach(tags, [1])
Relation.sync(tags, [2, 3])
```

Load relations with `with` when you show a list. Loaded relations are in `Model.to_map(note)` as well: `map["user"]["name"]`.

## Common mistakes

| Message | Cause |
| --- | --- |
| `No database connection registered for 'default'` | `Db.connect` didn't run. Check `bootstrap` in `lyn.json` |
| `Invalid SQL identifier: "COUNT(*)"` | Only names go into `select`. Use `Query.count`, or `Db.select` with SQL |
| `SQL binding cannot be a list or map` | Use `where_in` for a list, and `json_encode` for a map |
| `where() value cannot be a list or map; use where_in()` | |
| `Database driver 'pgsql' requires an external adapter` | Only `sqlite:` is built in |
| The database is in another folder than you expected | A relative path counts from the folder of `lyn.json` |
