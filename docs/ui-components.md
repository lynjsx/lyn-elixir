# Ready-Made Components

Lyn comes with four components for lists. The command line copies them into your project, where they are yours to change:

```bash
lynx ui:list
lynx ui:add DataTable      # makes ui/components/data_table.lynx
```

They use plain elements and a few inline styles, and each has a class to style: `.lyn-datatable`, `.lyn-pagination`, `.lyn-virtual-list`, `.lyn-crud-panel`.

`--force` replaces a file that is there. [`lynx make:crud`](cli.md#make) makes a page for a table of your database instead.

| | Rows come from | Good for |
| --- | --- | --- |
| [DataTable](#datatable) | The page: all of them at once | Up to some thousand rows |
| [Pagination](#pagination) | The server, one page at a time | Any number |
| [VirtualList](#virtuallist) | The page: all of them at once | Long lists to scroll through |
| [CrudPanel](#crudpanel) | The page, and they aren't saved | Trying an idea |

## DataTable

Search, sort and turn pages, without asking the server:

```elixir
# ui/pages/products.lynx
def products() do
  for i <- 1..12, do: %{"id" => i, "name" => "Product #{i}", "price" => i * 1.5}
end

def Products() do
  <main>
    <DataTable title="Products" per_page={5}
      rows={products()}
      columns={[%{"key" => "name", "label" => "Name"}, %{"key" => "price", "label" => "Price"}]} />
  </main>
end
```

| Prop | Default | |
| --- | --- | --- |
| `rows` | | Maps with string keys, each with an `"id"` |
| `columns` | | What to show: `%{"key" => "price", "label" => "Price"}` |
| `per_page` | `15` | |
| `title` | `""` | |
| `search_placeholder` | `"Search..."` | |

- Every row needs an `"id"`. Without it, the table stays as it is when you sort or turn a page, with `__pe.fn.hd is not a function` in the console.
- Columns sort as text, so `10.5` comes before `2`. In your copy, change `to_string(r[sort_col] || "")` to `r[sort_col]` to sort numbers as numbers.
- All rows, with all their keys, are in the page. Select only the columns that the visitor may see.

## Pagination

Links to the other pages of a list that the server splits. It needs no JavaScript:

```elixir
# ui/pages/orders.lynx
def Orders(page :: integer \\ 1) do
  result = db("orders") |> Query.order_by("id", "DESC") |> Query.paginate(20, page)

  <main>
    <ul>{for order <- result["items"], do: <li>{order["customer"]}</li>}</ul>
    <Pagination page={result["page"]} last_page={result["lastPage"]} total={result["total"]} per_page={20} />
  </main>
end
```

| Prop | Default | |
| --- | --- | --- |
| `page`, `last_page`, `total` | | As `Query.paginate` gives them |
| `per_page` | `20` | Must be the number you paginate with |
| `base_url` | `"?page="` | What the links begin with. Keep other values: `base_url={"?status=#{status}&page="}` |

It shows two pages on each side of the current one.

## VirtualList

A list that only makes the elements that fit on the screen, so that thousands of rows scroll smoothly:

```elixir
# ui/pages/log.lynx
def Log() do
  rows = for i <- 1..5000, do: %{"id" => i, "line" => "line #{i}"}

  <VirtualList rows={rows} columns={[%{"key" => "line", "label" => "Line"}]} height={300} row_height={30} />
end
```

| Prop | Default | |
| --- | --- | --- |
| `rows`, `columns` | | As for `DataTable` |
| `row_height` | `40` | Pixels. Every row has this height, so text must fit on one line |
| `height` | `460` | Pixels of the list |
| `overscan` | `6` | Rows to make above and below what is visible |
| `search_placeholder` | `"Filter rows..."` | |

The rows are still in the page as data. These 5,000 make it 190 KB.

## CrudPanel

A table with a field to add a row and a button to delete one:

```elixir
def Tags() do
  <CrudPanel title="Tags" columns={[%{"key" => "name", "label" => "Name"}]} initial_rows={[%{"id" => 1, "name" => "red"}]} />
end
```

Nothing is saved: the rows live in the browser until the page is loaded again. To keep them, call server functions from your copy, as `lynx make:crud` does in the page it makes.

## Your own table over the server

For searching and sorting in the database, a component of your own is short:

```elixir
# ui/pages/customers.lynx
def find_customers(search :: string, page :: integer) do
  q = db("customers") |> Query.select(["id", "name", "city"]) |> Query.order_by("name")
  q = if search == "", do: q, else: Query.where(q, "name", "LIKE", "%#{search}%")
  Query.paginate(q, 20, page)
end

def Customers() do
  search = state("")
  result = state(find_customers("", 1))

  <main>
    <input value={search} placeholder="Search"
           onInput={fn e -> search = e.target.value; result = find_customers(search, 1) end} />
    <table>
      <tbody>
        {Enum.map(result["items"], fn c -> <tr key={c["id"]}><td>{c["name"]}</td><td>{c["city"]}</td></tr> end)}
      </tbody>
    </table>
    <button disabled={result["page"] <= 1} onClick={fn -> result = find_customers(search, result["page"] - 1) end}>Back</button>
    <span>{result["page"]} of {result["lastPage"]}</span>
    <button disabled={!result["hasMore"]} onClick={fn -> result = find_customers(search, result["page"] + 1) end}>Next</button>
  </main>
end
```

## Share a component

A component can travel between projects as one JSON file:

```bash
lynx ui:export ui/components/data_table.lynx --version=1.2.0 --author=Ada
lynx ui:install dist/ui/data_table.lyn-ui.json ../other-app
```

`ui:install` checks that the file compiles, and puts it in `ui/components/`. Read what you install: a component is code that runs on your server.

[Studio](studio.md) shows your components and can install them from a GitHub repository. It writes where a file came from, with its checksum, to `lyn-ui.lock.json`.
