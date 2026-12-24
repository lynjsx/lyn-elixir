# Elixir in the Browser

Handlers, and the expressions that read state, run in the browser. Lyn compiles them from Elixir to JavaScript. This page lists what they
can use. A page only gets the functions it calls.

Everything else, such as the component's body and markup that never changes, runs on the server and can use all of Elixir.

```elixir
# ui/pages/index.lynx
def Index() do
  words = state("red green blue")
  list = words |> String.split() |> Enum.sort()

  <main>
    <input value={words} onInput={fn e -> words = e.target.value end} />
    <p>{Enum.count(list)} words: {Enum.join(list, ", ")}</p>
  </main>
end
```

> What the browser doesn't have is an error when you compile: `The browser can't run Enum.zip/2`. Compute it in a
> [server function](components.md#server-functions), or before it meets state: in an expression that reads no state, all of Elixir works.

## Syntax

| Works | Example |
| --- | --- |
| Assignment to state and to local names | `count = count + 1`, `next = count + 1` |
| Several statements | on lines of their own, or with `;` |
| `if`, `unless`, with `else` | `if n > 0, do: "yes", else: "no"` |
| `cond` | `cond do n > 9 -> "many"; true -> "few" end` |
| `case` and `with`, with patterns and `when` | `case pair do {:ok, v} when v > 1 -> v; [first \| _] -> first; %{"id" => id} -> id; _ -> nil end` |
| Taking values apart | `{a, b} = pair`, `%{"id" => id} = row`, `fn {item, i} -> ... end` |
| `for`, with filters | `for x <- xs, x > 1, do: x * 2` |
| Lists, ranges, word lists | `[item \| list]`, `1..3`, `~w(a b)` |
| `try`, `rescue e ->`, `rescue e in RpcError ->`, `after` | around a call to the server |
| Anonymous functions | `fn x -> x + 1 end`, `&(&1 + 1)`, `& &1["id"]` with up to three arguments |
| Calling a named function | `save.()` |
| Pipes and text with values in it | `name \|> String.trim()`, `"Hello, #{name}"` |
| Operators | `+ - * / <> ++ -- == != < <= > >= and or not && \|\| ! in` |
| Reading maps and lists | `task["title"]`, `task.title` |
| New maps | `%{"a" => 1}`, `%{task \| "done" => true}` |

A call to the server can stand anywhere in a handler. In the `fn` of `Enum.each`, `map` and `flat_map`, the next item waits for the answer to
the last one; other `Enum` functions can't wait, which is a compile error.

These are compile errors in browser code:

| Doesn't work | Write |
| --- | --- |
| `for` with `into:`, `reduce:` or `uniq:` | `Enum.reduce`, `Enum.uniq` |
| Patterns on structs and binaries | a map, `String.slice` |
| `~r/a/`, `=~`, `**` | `String.contains?`, a server function |
| `try` in markup, `raise` | `try` in a handler; set a state variable that holds the error |

## String

`String.capitalize`, `contains?`, `downcase`, `duplicate`, `ends_with?`, `first`, `last`, `at`, `length`, `pad_leading`, `pad_trailing`, `replace`,
`reverse`, `slice`, `split`, `starts_with?`, `to_float`, `to_integer`, `trim`, `trim_leading`, `trim_trailing`, `upcase`.

## Enum

`Enum.all?`, `any?`, `at`, `chunk_every`, `concat`, `count`, `drop`, `each`, `empty?`, `filter`, `find`, `find_index`, `flat_map`, `frequencies`, `group_by`,
`join`, `map`, `max`, `member?`, `min`, `reduce` (with a first value), `reject`, `reverse`, `slice` (with a start and a length), `sort`, `sort_by`, `sum`,
`take`, `uniq`, `uniq_by`, `with_index`.

A map can be gone through as well. Each entry is a pair: `elem(p, 0)` is its key.

## List and Map

`List.delete_at`, `first`, `flatten`, `insert_at`, `last`, `replace_at`, `wrap`.

`Map.delete`, `drop`, `get`, `has_key?`, `keys`, `merge`, `put`, `take`, `update`, `values`.

`++` and `List.*` need lists and `Map.*` needs a map, as on the server: `Map.put([1, 2], "x", 3)` or `%{"a" => 1} ++ [2]` stops the handler with an
error in the browser's console that says what was given, and the state stays as it was. `nil` is neither a list nor a map: start with `state([])` or
`state(%{})`.

## Numbers and checks

`abs`, `ceil`, `div`, `floor`, `max`, `min`, `rem`, `round`, `trunc`, `Float.round`, `Float.to_string`, `Integer.to_string`.

`elem`, `length`, `map_size`, `to_string`, `is_atom`, `is_binary`, `is_boolean`, `is_float`, `is_integer`, `is_list`, `is_map`, `is_nil`, `is_number`.

## Lyn's helpers

These are in every `.lynx` file, on the server and in the browser:

| Function | Example |
| --- | --- |
| `number_format(number, decimals, point, thousands)` | `number_format(1234.5, 2)` is `1,234.50` |
| `sprintf(format, values)` | `sprintf("%s-%03d", ["a", 7])` is `a-007` |
| `slugify(text)` | `slugify("Green Tea!")` is `green-tea` |
| `humanize(text)` | `humanize("due_date")` is `Due Date` |
| `json_encode(value)`, `json_decode(text)` | `json_decode` gives `nil` for text that isn't JSON |
| `escape_html(text)` | Markup does this already |
| `is_allowed(permission)` | See [Admin and Permissions](admin.md#permission-objects) |
| `z_index(layer)` and its family | See [Shared State](context.md#layers-z_index) |

Only on the server: `db`, `validate!`, `env`, `config`, `dispatch`, `job_progress`, `raw_html`.

`URI.encode_www_form` and `URI.encode_query` make text fit for an address. `navigate()`, `Page.title()`, `Page.path()` and `Page.redirect()` work too: see
[Pages](pages.md#navigation).

## The browser's own objects

Call them as you would an Elixir module or a map:

```elixir
def Copy(text) do
  copied = state(false)

  copy = fn ->
    navigator.clipboard.writeText(text)
    localStorage.setItem("last", text)
    copied = true
    setTimeout(fn -> copied = false end, 2000)
  end

  <button onClick={copy}>{if copied, do: "Copied", else: "Copy"}</button>
end
```

Known names: `window`, `document`, `console`, `navigator`, `location`, `history`, `localStorage`, `sessionStorage`, `fetch`, `setTimeout`, `clearTimeout`,
`setInterval`, `clearInterval`, `requestAnimationFrame`, `alert`, `confirm`, `prompt`, `Math`, `Date`, `JSON`, `Array`, `Object`, `Number`, `String`, `Boolean`,
`Intl`, `Promise`, `RegExp`, `Error`, `URL`, `URLSearchParams`, `FormData`, `File`, `Blob`, `Event`, `CustomEvent`, `parseInt`, `parseFloat`, `encodeURIComponent`,
`decodeURIComponent`.

- `Math.random()`, `Date.now()` and `JSON.stringify(x)` read as in JavaScript. `Date.new()` is `new Date()`.
- `String` is Elixir's module here. Elixir's `Date` isn't available: `Date` is the browser's.
- A method without arguments needs its name to be one that Lyn knows as a method (`focus()`, `click()`, `getTime()`, `toISOString()` and other common ones).
  Any other is read as a property. When a call does nothing, give it an argument: `el.showModal(nil)`.

## Where the results differ

The functions above give what Elixir gives, except for these:

| Expression | Elixir | Browser |
| --- | --- | --- |
| `to_string(1.0)`, `"#{1.0}"` | `1.0` | `1`. JavaScript has one kind of number, so `is_integer(1.0)` is `true`. Use `number_format` |
| `%{a: 1}["a"]` | `nil` | `1`: keys are always text in the browser |
| `[a: 1] ++ [b: 2]` | a longer keyword list | an error: a keyword list is a map in the browser. Use `Map.merge` with maps |
| `%{map \| "new" => 1}` | raises when `"new"` isn't in the map | adds it |
| `Enum.map(nil, f)` and other `Enum` functions | raise | take `nil` as an empty list |
| `Map.keys(map)` | sorted | in the order they were added |
| `String.contains?(text, ["a", "b"])` | `true` if one fits | looks for `a,b`. `starts_with?` and `ends_with?` do take a list |
| `String.split(text, ",", trim: true)`, `String.replace(a, b, c, global: false)` | | options are ignored |
| `String.to_integer("x")` | raises | not a number (`NaN`) |
| `Enum.min([])`, `Enum.max([])` | raises | `nil` |
| `URI.encode_www_form("a b")` | `a+b` | `a%20b`. Servers read both the same |

If two such values meet, the page shows the server's text first, and the browser's after the first change.
